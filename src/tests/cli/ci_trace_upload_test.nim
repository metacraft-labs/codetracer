## src/tests/cli/ci_trace_upload_test.nim
##
## Trace upload for `ct ci`: the client registers a trace without choosing a
## storage key, receives a presigned `uploadUrl` with an `uploadUrlExpiresAt`
## expiry, and PUTs the bytes there.
##
## These suites pin that:
## - the registration request carries no `s3Key`;
## - `uploadUrl`, `uploadUrlExpiresAt` and `uploadHeaders` are read from the
##   response;
## - the PUT is made only to an https URL (http only for loopback hosts) whose
##   expiry parses and lies in the future, and only when `uploadHeaders` names
##   exactly `Content-Length` = the byte count and `x-amz-checksum-sha256` =
##   base64(SHA-256 of the bytes); it is refused otherwise without any
##   request being sent;
## - the PUT carries exactly those signed headers and no Authorization header
##   or cookie, does not follow redirects, and delivers the exact bytes;
## - a successful PUT is followed by `POST .../traces/{traceId}/confirm` with
##   the CI bearer token.
##
## - `ct ci exec --record` attaches the recording it made to the run: the
##   recording's trace-store folder, zipped, is registered under the recorded
##   program's name with the run's PID, PUT and confirmed. Which recording
##   that is does not depend on what the program prints. The archive is
##   written to a folder only the current user can enter, and no trace of it
##   is left, also when the upload fails. A run without `--record`, or a
##   recorder that registered no recording, attaches nothing.
##
## - a recorded command gets neither `CODETRACER_TOKEN` nor another variable
##   that holds the token of this step or the saved one, also inside a longer
##   value when the token isn't short; the names of those
##   others are printed. It gets every other variable, and the upload is made
##   with the token.
##
## - an upload has a deadline: a store that never answers, or reads very
##   slowly, does not hold the command, which keeps its exit code and says in
##   one line that the recording was not attached;
## - over TLS, the certificate must name the host of the upload URL; a host
##   whose name cannot be checked is refused before it is connected to.
##
## They run against a real loopback HTTP server (std/asynchttpserver in a
## background thread), which records every request it receives, and two small
## stores over real sockets. The certificates are made by the `openssl` command
## for one run.

import std/[asynchttpserver, asyncdispatch, atomics, base64, hashes, httpclient,
            json, nativesockets, net, options, os, osproc, strutils, tempfiles,
            times, unittest]
from std/posix import nil
import nimcrypto/[sha2, hash]

import ../../ct/online_sharing/api_client
import ./fixture_server_stop
import ../../ct/ci/[bpf_monitor, ci_api_client, ci_commands, ci_state]

const
  Jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEifQ.sig"
  RunId = "aaaa0002-0000-0000-0000-000000000046"
  Payload = "TRACE\x00\x01\x02BYTES\xff"
  # `ct ci exec --record`: the recording the run makes, and another one.
  RecordingOfRun = "01a1e000-0000-7000-8000-00000000000a"
  OtherRecording = "01a1e000-0000-7000-8000-00000000000b"
  OtherPayload = "ANOTHER RECORDING"
  ExitOfProgram = 3
  # The token an earlier `ct ci start` saved, when it is not this step's.
  SavedToken = "a-made-up-saved-token"
  # The part of an upload URL that carries the authorization.
  Signature = "X-Amz-Signature=5ec4e7"
  # A store that is stuck answers after this long, so that a client without a
  # deadline ends too, with a successful upload.
  StuckForMs = 20_000
  # The same for a CI service that is silent. A test can meet it several times.
  SilentForMs = 40_000
  # The size of a large recording: more than any other test of this file, or
  # an upload in blocks, holds in memory.
  LargeBytes = 64 * 1024 * 1024

type Question = enum
  ## What `ct` asks the CI service once a recorded command has ended.
  qNone = "nothing"
  qStatus = "the run's status"
  qRegistration = "the registration"
  qConfirmation = "the confirmation"
  qOther = "another question"
  qAny = "any question"

var
  gPort: Atomic[int]
  gStop: Atomic[bool]
  gRequests: Channel[string]
  gRefuseTraces: Atomic[bool]  ## answer trace registrations with 409
  gCancelled: Atomic[bool]     ## the run's status is Canceled
  gTempDuringUpload: Channel[string]  ## the temporary folder as a PUT arrived
  gStorePort: Atomic[int]      ## a store of its own that takes the PUT, or 0
  gStoreRelease: Atomic[bool]  ## the test is done with that store
  gStoreGotPut: Atomic[bool]   ## it received the beginning of a request
  gStoreAnswered: Atomic[bool] ## it answered
  gTlsBodies: Channel[string]  ## the bodies the TLS store received
  gSilentOn: Atomic[Question]  ## the question the CI service is stuck on
  gSilentAsked: Atomic[bool]   ## it was asked it
  gSilentAnswered: Atomic[bool] ## it answered it, after `SilentForMs`
  gBackAnswered: Atomic[bool]  ## it answered log lines that begin with "back"

proc b64Sha256(bytes: string): string =
  base64.encode(sha256.digest(bytes).data)

proc tempFolderListing(): JsonNode =
  ## Every entry of the temporary folder and what it holds, with permissions.
  result = newJArray()
  for kind, path in walkDir(getTempDir()):
    var inside = newJArray()
    var archive = ""
    if kind == pcDir:
      for _, sub in walkDir(path):
        inside.add(%sub.extractFilename)
        if sub.extractFilename == "trace.zip":
          archive = b64Sha256(readFile(sub))
    result.add(%*{
      "name": path.extractFilename,
      "isDir": kind == pcDir,
      "ownerOnly": getFilePermissions(path) == {fpUserRead, fpUserWrite, fpUserExec},
      "inside": inside,
      "archive": archive,
    })

proc dotnetTimestamp(t: Time): string =
  ## The shape System.Text.Json gives a UTC `DateTimeOffset`.
  t.utc().format("yyyy-MM-dd'T'HH:mm:ss'.'ffffff") & "0+00:00"

proc traceIdFor(recordingId: string): string =
  ## A server-assigned trace id (a UUID) per recording id.
  if recordingId == "r-badid": return "../../evil"
  "cccc0000-0000-0000-0000-" & toLowerAscii(toHex(hash(recordingId), 12))

proc signedHeadersFor(recordingId: string, sizeBytes: int, contentHash: string): JsonNode =
  ## What the server answers: the declared length and the base64 of the
  ## declared SHA-256 (`SingleObjectUploadHeaders.For`).
  var digest = newString(32)
  let hex = contentHash.replace("sha256:", "")
  for i in 0 ..< 32:
    digest[i] = char(parseHexInt(hex[2*i .. 2*i + 1]))
  let sum = base64.encode(digest)
  case recordingId
  of "r-nohdrs": newJNull()
  of "r-nosum": %*{"Content-Length": $sizeBytes}
  of "r-nolen": %*{"x-amz-checksum-sha256": sum}
  of "r-badsum": %*{"Content-Length": $sizeBytes, "x-amz-checksum-sha256": b64Sha256("other")}
  of "r-badlen": %*{"Content-Length": $(sizeBytes + 1), "x-amz-checksum-sha256": sum}
  of "r-extrahdr": %*{"Content-Length": $sizeBytes, "x-amz-checksum-sha256": sum,
                      "Authorization": "Bearer leak"}
  of "r-lowercase": %*{"content-length": $sizeBytes, "X-Amz-Checksum-Sha256": sum}
  else: %*{"Content-Length": $sizeBytes, "x-amz-checksum-sha256": sum}

proc registrationFor(recordingId: string, sizeBytes: int, contentHash: string,
                     port: int): JsonNode =
  let base = "http://127.0.0.1:" & $port
  var url = base & "/put/" & recordingId
  var expires = dotnetTimestamp(getTime() + initDuration(minutes = 10))
  case recordingId
  of "r-expired": expires = (getTime() - initDuration(minutes = 1)).utc().format(
                    "yyyy-MM-dd'T'HH:mm:ss") & "Z"
  of "r-missing": expires = ""
  of "r-garbage": expires = "next tuesday"
  of "r-nooffset": expires = (getTime() + initDuration(minutes = 10)).utc().format(
                     "yyyy-MM-dd'T'HH:mm:ss")
  of "r-file": url = "file:///etc/hostname"
  of "r-remote": url = "http://example.invalid/put/r-remote"
  of "r-ftp": url = "ftp://127.0.0.1/put/r-ftp"
  of "r-redirect": url = base & "/redirect"
  else: discard
  if gStorePort.load() > 0:
    url = "http://127.0.0.1:" & $gStorePort.load() & "/put/" & recordingId &
          "?" & Signature
  result = %*{"id": traceIdFor(recordingId), "runId": RunId, "fileName": "t.trace",
              "uploadUrl": url}
  if recordingId != "r-missing":
    result["uploadUrlExpiresAt"] = %expires
  let hdrs = signedHeadersFor(recordingId, sizeBytes, contentHash)
  if hdrs.kind != JNull:
    result["uploadHeaders"] = hdrs

proc questionOf(req: Request): Question =
  let run = "/api/v1/ci/runs/" & RunId
  if not req.url.path.startsWith("/api/"): qNone
  elif req.reqMethod == HttpGet and req.url.path == run: qStatus
  elif req.url.path == run & "/traces": qRegistration
  elif req.url.path.startsWith(run & "/traces/"): qConfirmation
  else: qOther

proc runServer() {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    proc cb(req: Request) {.async.} =
      let path = req.url.path
      gRequests.send($ %*{
        "method": $req.reqMethod, "path": path,
        "authorization": req.headers.getOrDefault("authorization").toString,
        "cookie": req.headers.getOrDefault("cookie").toString,
        "contentType": req.headers.getOrDefault("content-type").toString,
        "contentLength": req.headers.getOrDefault("content-length").toString,
        "checksum": req.headers.getOrDefault("x-amz-checksum-sha256").toString,
        "body": req.body,
      })
      let jsonHdrs = newHttpHeaders({"Content-Type": "application/json"})
      let question = questionOf(req)
      let silentOn = gSilentOn.load()
      if question != qNone and silentOn in [question, qAny]:
        # Answered after `SilentForMs`, so that a client without a limit ends
        # too, or as soon as the test is done with it.
        gSilentAsked.store(true)
        let until = epochTime() + SilentForMs / 1000
        while gSilentOn.load() == silentOn and epochTime() < until:
          await sleepAsync(20)
        if gSilentOn.load() == silentOn:
          gSilentAnswered.store(true)
      if path == "/_shutdown":
        await req.respond(Http200, "ok")
        gStop.store(true)
      elif req.reqMethod == HttpPost and path == "/api/v1/ci/runs/" & RunId & "/traces":
        let body = parseJson(req.body)
        if body.hasKey("s3Key"):
          await req.respond(Http400, $ %*{"code": "s3_key_server_assigned"}, jsonHdrs)
          return
        if gRefuseTraces.load():
          await req.respond(Http409, $ %*{"code": "run_completed"}, jsonHdrs)
          return
        await req.respond(Http201,
          $registrationFor(body{"recordingId"}.getStr(), body{"sizeBytes"}.getInt(),
                           body{"contentHash"}.getStr(), gPort.load()), jsonHdrs)
      elif req.reqMethod == HttpPost and path.startsWith("/api/v1/ci/runs/" & RunId & "/traces/") and
           path.endsWith("/confirm"):
        # As the server: a CI token is required; 204 No Content.
        if req.headers.getOrDefault("authorization").toString != "Bearer " & Jwt:
          await req.respond(Http401, "{}", jsonHdrs)
        else:
          await req.respond(Http204, "")
      elif req.reqMethod == HttpPut and path.startsWith("/put/"):
        if path == "/put/" & RecordingOfRun:
          gTempDuringUpload.send($tempFolderListing())
        # As the store: the signed length and checksum must match the body.
        if req.headers.getOrDefault("content-length").toString != $req.body.len or
           req.headers.getOrDefault("x-amz-checksum-sha256").toString != b64Sha256(req.body):
          await req.respond(Http403, "SignatureDoesNotMatch")
        else:
          await req.respond(Http200, "")
      elif path == "/api/v1/ci/runs/" & RunId & "/logs":
        # `ct ci exec` streams the command's output here.
        await req.respond(Http200, "{}", jsonHdrs)
        if "\"back " in req.body: gBackAnswered.store(true)
      elif req.reqMethod == HttpGet and path == "/api/v1/ci/runs/" & RunId:
        # `ct ci exec` polls the run for a cancellation.
        await req.respond(Http200, $ %*{"runId": RunId,
          "status": (if gCancelled.load(): "Canceled" else: "Running")}, jsonHdrs)
      elif req.reqMethod == HttpPost and path == "/api/v1/tenants/t-1/ci/runs":
        # `ct ci run` creates the run, starts it and, at the end, completes it.
        await req.respond(Http201, $ %*{"runId": RunId, "tenantId": "t-1"}, jsonHdrs)
      elif req.reqMethod == HttpPost and path in [
          "/api/v1/ci/runs/" & RunId & "/start",
          "/api/v1/ci/runs/" & RunId & "/complete"]:
        await req.respond(Http200, "{}", jsonHdrs)
      elif path == "/redirect":
        await req.respond(Http307, "",
          newHttpHeaders({"Location": "http://127.0.0.1:" & $gPort.load() & "/put/redirected"}))
      else:
        await req.respond(Http404, "{}")
    server.listen(Port(0), "127.0.0.1")
    gPort.store(int(server.getPort()))
    var fut = server.acceptRequest(cb)
    while not gStop.load():
      poll(20)
      if fut.finished:
        fut = server.acceptRequest(cb)
    server.close()

proc readRequest(c: Socket; pause: proc () {.gcsafe.}): string =
  ## One request with a Content-Length, from a socket; `pause` runs before
  ## every read. Shorter when the client leaves.
  var chunk = newString(16 * 1024)
  var want = -1
  while want < 0 or result.len < want:
    pause()
    let n = c.recv(addr chunk[0], chunk.len)
    if n <= 0: return
    result.add(chunk[0 ..< n])
    gStoreGotPut.store(true)
    let headEnd = result.find("\r\n\r\n")
    if want < 0 and headEnd >= 0:
      for line in result[0 ..< headEnd].splitLines():
        if line.toLowerAscii().startsWith("content-length:"):
          want = headEnd + 4 + parseInt(line.split(':')[1].strip())

proc bodyOf(request: string): string =
  request[request.find("\r\n\r\n") + 4 .. ^1]

const EmptyOk = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"

proc listenOnLoopback(receiveBuffer = 0): Socket =
  result = newSocket(buffered = false)
  if receiveBuffer > 0:
    # Taken over by the accepted connection.
    result.getFd().setSockOptInt(posix.SOL_SOCKET.int, posix.SO_RCVBUF.int,
                                 receiveBuffer)
  result.bindAddr(Port(0), "127.0.0.1")
  result.listen()

proc acceptUpload(server: Socket, c: var Socket): bool =
  ## Waits for a client, until the test is done with the store. A read from
  ## the client gives up after 60 s, so that no store can hold the test.
  while not gStoreRelease.load():
    var ready = @[server.getFd()]
    if selectRead(ready, 100) > 0:
      server.accept(c)
      var limit = posix.Timeval(tv_sec: posix.Time(60))
      doAssert posix.setsockopt(c.getFd(), posix.SOL_SOCKET, posix.SO_RCVTIMEO,
        addr limit, posix.SockLen(sizeof(limit))) == 0
      return true

proc runStuckStore(readsSlowly: bool) {.thread.} =
  ## Takes one PUT. It reads the request and does not answer, or it reads
  ## 16 KiB every 100 ms. After `StuckForMs` it is a good store.
  {.cast(gcsafe).}:
    let server = listenOnLoopback(receiveBuffer = 16 * 1024)
    gStorePort.store(int(server.getLocalAddr()[1]))
    var c: Socket
    if not server.acceptUpload(c):
      server.close()
      return
    let until = epochTime() + StuckForMs / 1000
    proc stuck(): bool = not gStoreRelease.load() and epochTime() < until
    let request = readRequest(c, proc () =
      if readsSlowly and stuck(): sleep(100))
    while not readsSlowly and stuck(): sleep(20)
    if request.len > 0 and not gStoreRelease.load():
      gStoreAnswered.store(true)
      c.send(EmptyOk)
    c.close()
    server.close()

proc runCountingStore(received: ptr Atomic[int]) {.thread.} =
  ## Takes one PUT and keeps none of it: `received` is what came after the
  ## request's head.
  {.cast(gcsafe).}:
    let server = listenOnLoopback()
    gStorePort.store(int(server.getLocalAddr()[1]))
    var c: Socket
    if not server.acceptUpload(c):
      server.close()
      return
    var chunk = newString(256 * 1024)
    var head = ""
    var want = -1
    while want < 0 or received[].load() < want:
      let n = c.recv(addr chunk[0], chunk.len)
      if n <= 0: break
      if want >= 0:
        received[].store(received[].load() + n)
        continue
      head.add(chunk[0 ..< n])
      let headEnd = head.find("\r\n\r\n")
      if headEnd >= 0:
        for line in head[0 ..< headEnd].splitLines():
          if line.toLowerAscii().startsWith("content-length:"):
            want = parseInt(line.split(':')[1].strip())
        received[].store(head.len - headEnd - 4)
    if want >= 0 and received[].load() == want:
      c.send(EmptyOk)
    c.close()
    server.close()

proc runTlsStore(files: tuple[cert, key: string]) {.thread.} =
  ## Takes one PUT over TLS and passes its body on: "" when the client left
  ## during the handshake, or never came.
  {.cast(gcsafe).}:
    let server = listenOnLoopback()
    gStorePort.store(int(server.getLocalAddr()[1]))
    var c: Socket
    if not server.acceptUpload(c):
      gTlsBodies.send("")
      server.close()
      return
    var body = ""
    try:
      newContext(verifyMode = CVerifyNone, certFile = files.cert,
                 keyFile = files.key).wrapConnectedSocket(c, handshakeAsServer)
      let request = readRequest(c, proc () = discard)
      if request.len > 0:
        body = bodyOf(request)
        c.send(EmptyOk)
    except CatchableError:
      discard  # what the client made of it is what the test looks at
    gTlsBodies.send(body)
    c.close()
    server.close()

proc endSilence(marks: string) {.thread.} =
  ## The CI service answers again once the file `warned` is there. The file
  ## `answered` then says that it answered a line printed after that.
  while not fileExists(marks / "warned"): sleep(20)
  gSilentOn.store(qNone)
  while not gBackAnswered.load() and not fileExists(marks / "ended"): sleep(20)
  writeFile(marks / "answered", "")

proc waitForStore() =
  for _ in 0 .. 1000:
    if gStorePort.load() > 0: return
    sleep(10)
  doAssert false, "the store did not start"

proc variedBytes(count: int): string =
  ## Bytes in which a lost, repeated or moved part shows.
  result = newString(count)
  var x = 1'u32
  for i in 0 ..< count:
    x = x * 1664525'u32 + 1013904223'u32
    result[i] = char(x shr 24)

proc drainRequests(): seq[JsonNode] =
  while true:
    let (ok, msg) = gRequests.tryRecv()
    if not ok: break
    result.add(parseJson(msg))

proc puts(reqs: seq[JsonNode]): seq[JsonNode] =
  for r in reqs:
    if r["method"].getStr() == $HttpPut: result.add(r)

proc confirms(reqs: seq[JsonNode]): seq[JsonNode] =
  for r in reqs:
    if r["method"].getStr() == $HttpPost and r["path"].getStr().endsWith("/confirm"):
      result.add(r)

proc registrations(reqs: seq[JsonNode]): seq[JsonNode] =
  for r in reqs:
    if r["method"].getStr() == $HttpPost and
       r["path"].getStr() == "/api/v1/ci/runs/" & RunId & "/traces":
      result.add(parseJson(r["body"].getStr()))

type
  StandIn = object
    ## What the stand-in `ct record` does.
    prints: string            ## shell commands that print the program's output
    registers: bool           ## whether it registers a recording
    folderMissing: bool       ## the registered recording's folder is gone
    extraBytes: int           ## the size of a second file in the recording
    lookupFails: bool         ## `ct trace-metadata` fails
    succeeds: bool            ## it ends with 0, not with `ExitOfProgram`

  ExecResult = object
    exitCode: int
    output: string            ## what `ct ci exec` printed
    requests: seq[JsonNode]   ## what reached the CI service
    tempDuringUpload: JsonNode  ## the temporary folder as the PUT arrived
    tempAfter: JsonNode         ## the temporary folder after the command

proc execUnderStandInCt(base: string; record: bool; standIn: StandIn;
                        uploadDeadlineMs = 0; answerLimitMs = 0;
                        silencePauseMs = 300_000; token = Jwt;
                        savedToken = Jwt; plain = @["true"];
                        wholeRun = false): ExecResult =
  ## `ct ci exec [--record] tests/app.py` in an attached run, with a stand-in
  ## `ct` first on PATH and a temporary folder of its own. Without `record`
  ## the command is `plain`. `savedToken` is the token in the run's state file.
  ## With `wholeRun` it is `ct ci run`, which makes the run itself; it ends this
  ## process when the command fails, so the command has to succeed.
  ##
  ## The stand-in keeps a trace store as files, with the two rules of the real
  ## one that matter here: `ct record` registers its recording under the
  ## number in `CODETRACER_WRAPPER_PID` (its own process id without one)
  ## before the program's output, the first registration under a number
  ## winning, and `ct trace-metadata` answers with the row
  ## for `--record-pid=<number>` or `--id=<recording id>`, or `null`. The
  ## store also holds an older recording, `OtherRecording`, registered under
  ## the number this process's own environment names. It ends with
  ## `ExitOfProgram`: `ct ci exec` returns what `ct record` returned. What each
  ## language's recorder returns for a failed program is not shown here.
  let dir = createTempDir("ct-ci-exec-record-", "")
  let bin = dir / "bin"
  let store = dir / "store"
  for d in [bin, store, dir / "state", dir / "tmp", dir / "made", dir / "other"]:
    createDir(d)
  writeFile(dir / "made" / "trace.bin", Payload)
  if standIn.extraBytes > 0:
    # In parts: this process's memory is what one of the tests looks at.
    let more = open(dir / "made" / "more.bin", fmWrite)
    let part = variedBytes(min(standIn.extraBytes, 1024 * 1024))
    for at in countup(0, standIn.extraBytes - 1, part.len):
      more.write(part[0 ..< min(part.len, standIn.extraBytes - at)])
    more.close()
  writeFile(dir / "other" / "trace.bin", OtherPayload)
  proc row(id, folder, program: string): string =
    $ %*{"recordingId": id, "outputFolder": folder, "program": program} & "\n"
  let made = row(RecordingOfRun,
                 (if standIn.folderMissing: dir / "gone" else: dir / "made"),
                 "tests/app.py")
  let other = row(OtherRecording, dir / "other", "tests/other.py")
  writeFile(store / "row", made)
  writeFile(store / ("id-" & OtherRecording), other)
  writeFile(store / "pid-4242", other)
  let q = quoteShell(store)
  writeFile(bin / "ct", "#!/bin/sh\n" &
    "store=" & q & "\n" &
    "case \"$1\" in\n" &
    "  record)\n" &
    (if standIn.registers:
      "    pid=\"$store/pid-${CODETRACER_WRAPPER_PID:-$$}\"\n" &
      "    [ -e \"$pid\" ] || cp \"$store/row\" \"$pid\"\n" &
      "    cp \"$store/row\" \"$store/id-" & RecordingOfRun & "\"\n"
     else: "") &
    "    " & (if standIn.prints.len > 0: standIn.prints else: ":") & "\n" &
    "    exit " & $(if standIn.succeeds: 0 else: ExitOfProgram) & " ;;\n" &
    "  trace-metadata)\n" &
    (if standIn.lookupFails: "    echo 'cannot open the store' >&2; exit 9\n" else: "") &
    "    echo '{\"lvl\":\"INF\",\"msg\":\"a log line\"}'\n" &
    "    case \"$2\" in\n" &
    "      --record-pid=*) row=\"$store/pid-${2#--record-pid=}\" ;;\n" &
    "      --id=*) row=\"$store/id-${2#--id=}\" ;;\n" &
    "      *) exit 2 ;;\n" &
    "    esac\n" &
    "    if [ -f \"$row\" ]; then cat \"$row\"; else echo null; fi ;;\n" &
    "  *) exit 2 ;;\n" &
    "esac\n")
  setFilePermissions(bin / "ct", {fpUserRead, fpUserWrite, fpUserExec})
  let before = [("PATH", getEnv("PATH")), ("TMPDIR", getEnv("TMPDIR")),
                ("CODETRACER_STATE_DIR", getEnv("CODETRACER_STATE_DIR")),
                ("CODETRACER_WRAPPER_PID", getEnv("CODETRACER_WRAPPER_PID"))]
  putEnv("PATH", bin & ":" & before[0][1])
  putEnv("TMPDIR", dir / "tmp")
  putEnv("CODETRACER_STATE_DIR", dir / "state")
  putEnv("CODETRACER_WRAPPER_PID", "4242")
  try:
    if not wholeRun:
      saveState(CIRunState(runId: RunId, tenantId: "t-1", baseUrl: base,
                           token: savedToken))
    let printed = dir / "printed"
    let to = open(printed, fmWrite)
    flushFile(stdout)
    let realStdout = posix.dup(1)
    doAssert realStdout >= 0 and posix.dup2(to.getFileHandle(), 1) >= 0
    try:
      let program = if record: "tests/app.py" else: plain[0]
      let args = if record: newSeq[string]() else: plain[1 .. ^1]
      if wholeRun:
        ciRunCommand(token, base, repo = some("https://example.invalid/r"),
          commit = some("c0"), branch = some("main"), baseCommit = none(string),
          label = none(string), monitorProcesses = false, record = record,
          program = program, args = args, tenantId = "t-1")
      else:
        result.exitCode = ciExecCommand(
          token, base, program, args, record,
          uploadDeadlineMs = uploadDeadlineMs, answerLimitMs = answerLimitMs,
          silencePauseMs = silencePauseMs)
    finally:
      flushFile(stdout)
      discard posix.dup2(realStdout, 1)
      discard posix.close(realStdout)
      to.close()
    result.output = readFile(printed)
    result.tempAfter = tempFolderListing()
  finally:
    for (name, value) in before:
      if value.len > 0: putEnv(name, value)
      else: delEnv(name)
    removeDir(dir)
  result.requests = drainRequests()
  result.tempDuringUpload = newJArray()
  while true:
    let (got, listing) = gTempDuringUpload.tryRecv()
    if not got: break
    result.tempDuringUpload = parseJson(listing)

proc attachedOnly(r: ExecResult): bool =
  ## Whether the recording of the run, and nothing else, was attached.
  let regs = registrations(r.requests)
  let p = puts(r.requests)
  regs.len == 1 and p.len == 1 and confirms(r.requests).len == 1 and
    regs[0]["recordingId"].getStr() == RecordingOfRun and
    p[0]["path"].getStr() == "/put/" & RecordingOfRun and
    Payload in p[0]["body"].getStr() and
    OtherPayload notin p[0]["body"].getStr()

proc attachedNothing(r: ExecResult): bool =
  registrations(r.requests).len == 0 and puts(r.requests).len == 0 and
    confirms(r.requests).len == 0

proc attachLines(r: ExecResult): seq[string] =
  ## The lines about attaching the recording.
  for line in r.output.splitLines():
    if "attach" in line: result.add(line)

proc saysNothingAttached(r: ExecResult): bool =
  ## Whether exactly one line says that no trace was attached.
  var lines = 0
  for line in r.output.splitLines():
    if "no trace was attached" in line: inc lines
  lines == 1

const TokenNames = ["CODETRACER_TOKEN", "MCL_TOKEN", "CODETRACER_TOKEN_NOTE",
                    "codetracer_token"]
  ## The variables `commandsWithEnv` sets or removes. The last one differs from
  ## the first in case only.

proc asLines(env: seq[(string, string)]): seq[string] =
  ## As `env` prints them, in the order of `TokenNames`.
  for name in TokenNames:
    for (n, value) in env:
      if n == name: result.add(n & "=" & value)

proc tokenLines(r: ExecResult): seq[string] =
  ## The same for what a command printed.
  for name in TokenNames:
    for line in r.output.splitLines():
      if line.startsWith(name & "="): result.add(line)

proc commandsWithEnv(base: string; env: seq[(string, string)];
                     cliToken: Option[string]; savedToken = SavedToken;
                     wholeRun = false): tuple[recorded, plain: ExecResult] =
  ## The same command with and without `--record`, where of `TokenNames` only
  ## `env` is set. The token is read before the command starts, as `ct ci exec`
  ## reads it: `cliToken` is its `--token`, and an empty one stands for no token
  ## at all. The command prints these variables, and any with `Jwt` in it; only
  ## these, since a failed check prints them.
  var show = "env | grep -e '" & Jwt & "'"
  var before: seq[(string, string, bool)]
  for name in TokenNames:
    show.add(" -e '^" & name & "='")
    before.add((name, getEnv(name), existsEnv(name)))
    delEnv(name)
  try:
    for (name, value) in env: putEnv(name, value)
    let own = if cliToken == some(""): "" else: resolveToken(cliToken)
    result.recorded = execUnderStandInCt(base, record = true, token = own,
      savedToken = savedToken, wholeRun = wholeRun,
      standIn = StandIn(registers: true, prints: show, succeeds: wholeRun))
    result.plain = execUnderStandInCt(base, record = false, token = own,
      savedToken = savedToken, wholeRun = wholeRun,
      standIn = StandIn(), plain = @["sh", "-c", show])
  finally:
    for (name, value, present) in before:
      if present: putEnv(name, value)
      else: delEnv(name)

proc notPassedLines(r: ExecResult): seq[string] =
  ## The lines that name variables the command did not get.
  for line in r.output.splitLines():
    if line.startsWith("Not passed to the recorded command"): result.add(line)

proc notPassed(name: string): seq[string] =
  ## The one line expected for `name`.
  @["Not passed to the recorded command, because the value holds ct ci's token: " & name]

proc everyRequestCarriesTheToken(r: ExecResult): bool =
  ## Whether the service was asked, and always with `Jwt`.
  for q in r.requests:
    if q["path"].getStr().startsWith("/api/"):
      if q["authorization"].getStr() != "Bearer " & Jwt: return false
      result = true

proc refusedWith(body: proc (), code: string): bool =
  try:
    body()
    false
  except CIApiError as e:
    if e.errorCode != code:
      echo "unexpected error code ", e.errorCode, ": ", e.msg
    e.errorCode == code

suite "ct ci trace upload via presigned URL":
  gRequests.open()
  gTempDuringUpload.open()
  gTlsBodies.open()
  var thr: Thread[void]
  createThread(thr, runServer)
  for _ in 0 .. 200:
    if gPort.load() > 0: break
    sleep(10)
  let base = "http://127.0.0.1:" & $gPort.load()
  var client = initApiClient(base)
  # A bearer token configured on the API client's own HTTP client must not
  # reach the presigned upload.
  client.httpClient.headers = newHttpHeaders({"Authorization": "Bearer " & Jwt,
                                              "Cookie": "session=ci"})

  let payloadDir = createTempDir("ct-ci-upload-payload-", "")
  let payloadPath = payloadDir / "payload"
  writeFile(payloadPath, Payload)

  setup:
    discard drainRequests()

  test "a large archive is uploaded without being held in memory":
    # The first test, so that the most memory this thread ever used is still
    # small and grows when an archive is read as a whole.
    let before = getMaxMem()
    check before < LargeBytes div 2
    gStorePort.store(0)
    gStoreRelease.store(false)
    var received: Atomic[int]
    var store: Thread[ptr Atomic[int]]
    createThread(store, runCountingStore, addr received)
    waitForStore()
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true, extraBytes: LargeBytes))
    let after = getMaxMem()
    gStoreRelease.store(true)
    joinThread(store)
    gStorePort.store(0)
    checkpoint("most memory before: " & $before & ", after: " & $after)
    check after - before < LargeBytes div 2
    # Control: the whole archive was uploaded, and confirmed.
    check received.load() > LargeBytes
    let regs = registrations(r.requests)
    check regs.len == 1 and regs[0]["sizeBytes"].getInt() == received.load()
    check confirms(r.requests).len == 1

  test "the registration request carries no s3Key and the response yields uploadUrl, uploadUrlExpiresAt and uploadHeaders":
    let reg = uploadTraceMetadata(client, Jwt, RunId, "r-ok", "t.trace",
                                  Payload.len.int64, "sha256:" & repeat('0', 64))
    check reg.traceId == traceIdFor("r-ok")
    check reg.uploadUrl == base & "/put/r-ok"
    check parseIsoTimestamp(reg.uploadUrlExpiresAt).isSome
    check reg.uploadHeaders.len == 2
    check ("Content-Length", $Payload.len) in reg.uploadHeaders
    check ("x-amz-checksum-sha256", base64.encode(newString(32))) in reg.uploadHeaders
    let reqs = drainRequests()
    check reqs.len == 1
    let sent = parseJson(reqs[0]["body"].getStr())
    check not sent.hasKey("s3Key")
    check sent["fileName"].getStr() == "t.trace"
    check reqs[0]["authorization"].getStr() == "Bearer " & Jwt

  for rid in ["r-ok", "r-lowercase"]:
    test "a successful upload PUTs the exact bytes with the signed headers, no credential, then confirms (" & rid & ")":
      let reg = uploadTrace(client, Jwt, RunId, rid, "t.trace", payloadPath)
      check reg.traceId == traceIdFor(rid)
      let reqs = drainRequests()
      check reqs.len == 3
      # Order: register, PUT, confirm.
      check reqs[0]["method"].getStr() == $HttpPost
      check reqs[1]["method"].getStr() == $HttpPut
      check reqs[2]["path"].getStr() ==
        "/api/v1/ci/runs/" & RunId & "/traces/" & traceIdFor(rid) & "/confirm"
      let p = puts(reqs)
      check p.len == 1
      check p[0]["path"].getStr() == "/put/" & rid
      check p[0]["body"].getStr() == Payload
      check p[0]["contentLength"].getStr() == $Payload.len
      check p[0]["checksum"].getStr() == b64Sha256(Payload)
      check p[0]["authorization"].getStr() == ""
      check p[0]["cookie"].getStr() == ""
      check p[0]["contentType"].getStr() == ""   # only the signed headers
      let c = confirms(reqs)
      check c.len == 1
      check c[0]["method"].getStr() == $HttpPost
      check c[0]["authorization"].getStr() == "Bearer " & Jwt
      # The registration declared the matching size and SHA-256.
      let sent = parseJson(reqs[0]["body"].getStr())
      check sent["sizeBytes"].getInt() == Payload.len
      check sent["contentHash"].getStr().startsWith("sha256:")

  for (rid, code, label) in [
      ("r-nohdrs", "upload_headers_missing", "no uploadHeaders"),
      ("r-nosum", "upload_headers_missing", "uploadHeaders without x-amz-checksum-sha256"),
      ("r-nolen", "upload_headers_missing", "uploadHeaders without Content-Length"),
      ("r-badsum", "upload_headers_mismatch", "a checksum of other bytes"),
      ("r-badlen", "upload_headers_mismatch", "a Content-Length that is not the byte count"),
      ("r-extrahdr", "upload_headers_invalid", "an extra, unsigned header"),
      ("r-badid", "invalid_trace_id", "a trace id that is not a UUID")]:
    test "the upload is refused without a PUT or confirm for " & label:
      check refusedWith(proc () =
        discard uploadTrace(client, Jwt, RunId, rid, "t.trace", payloadPath), code)
      let reqs = drainRequests()
      check reqs.len == 1               # the registration only
      check puts(reqs).len == 0
      check confirms(reqs).len == 0

  for (rid, code, label) in [
      ("r-expired", "upload_url_expired", "an expired upload URL"),
      ("r-missing", "upload_url_expiry_missing", "a missing expiry"),
      ("r-garbage", "upload_url_expiry_invalid", "an unparseable expiry"),
      ("r-nooffset", "upload_url_expiry_invalid", "an expiry without a UTC offset"),
      ("r-file", "unsupported_upload_url", "a file:// upload URL"),
      ("r-ftp", "unsupported_upload_url", "an ftp:// upload URL"),
      ("r-remote", "unsupported_upload_url", "a plain-http upload URL to a non-loopback host")]:
    test "the upload is refused without a PUT for " & label:
      check refusedWith(proc () =
        discard uploadTrace(client, Jwt, RunId, rid, "t.trace", payloadPath), code)
      let reqs = drainRequests()
      check puts(reqs).len == 0
      check confirms(reqs).len == 0

  test "redirects from the upload URL are not followed":
    check refusedWith(proc () =
      discard uploadTrace(client, Jwt, RunId, "r-redirect", "t.trace", payloadPath),
      "upload_failed")
    let reqs = drainRequests()
    let p = puts(reqs)
    check p.len == 1
    check p[0]["path"].getStr() == "/redirect"
    check confirms(reqs).len == 0

  test "https and loopback http upload URLs pass validation; others do not":
    validatePresignedUploadUrl("https://bucket.example.com/k?X-Amz-Signature=x")
    validatePresignedUploadUrl("http://localhost:9000/k")
    validatePresignedUploadUrl("http://[::1]:9000/k")
    for bad in ["http://10.0.0.1/k", "http://127.0.0.1.example.com/k",
                "http://127.0.0.1@example.com/k", "file:///tmp/k", "s3://b/k",
                "https:///k", ""]:
      check refusedWith(proc () = validatePresignedUploadUrl(bad),
                        "unsupported_upload_url")

  test "expiry timestamps are parsed in ISO-8601 with an explicit offset":
    let t0 = parseIsoTimestamp("2026-12-17T10:00:00Z")
    check t0.isSome
    check parseIsoTimestamp("2026-12-17T10:00:00.1234567+00:00").get() ==
          t0.get() + initDuration(nanoseconds = 123456700)
    check parseIsoTimestamp("2026-12-17T12:00:00+02:00").get() == t0.get()
    check parseIsoTimestamp("2026-12-17T10:00:00").isNone
    check parseIsoTimestamp("2026-12-17 10:00:00Z").isNone
    check parseIsoTimestamp("2026-13-17T10:00:00Z").isNone
    check parseIsoTimestamp("").isNone

  test "an expiry less than the minimum remaining validity away is refused":
    let now = parseIsoTimestamp("2026-12-17T10:00:00Z").get()
    validateUploadUrlExpiry("2026-12-17T10:00:06Z", now)
    check refusedWith(proc () = validateUploadUrlExpiry("2026-12-17T10:00:05Z", now),
                      "upload_url_expired")
    check refusedWith(proc () = validateUploadUrlExpiry("2026-12-17T09:59:59Z", now),
                      "upload_url_expired")

  test "ct ci exec --record attaches the recording it made to the run":
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true,
      prints: "echo \"recording $2\"; echo \"recordingId:" & RecordingOfRun & "\""))
    # The exit code `ct record` returned is kept.
    check r.exitCode == ExitOfProgram
    check attachedOnly(r)
    let regs = registrations(r.requests)
    if regs.len == 1:
      check regs[0]["fileName"].getStr() == "app.zip"
      check regs[0]{"pid"}.getInt() > 0
    let p = puts(r.requests)
    if p.len == 1:
      # The trace-store folder, zipped (stored, so its bytes are verbatim).
      check p[0]["body"].getStr().startsWith("PK\x03\x04")

  test "a recorded command does not get ct ci's own token, and the upload uses it":
    let others = @[("CODETRACER_TOKEN_NOTE", "kept"), ("codetracer_token", "kept as well")]
    for (label, env, cliToken, kept, named) in [
        ("another credential in MCL_TOKEN stays",
         @[("CODETRACER_TOKEN", Jwt), ("MCL_TOKEN", "another-made-up-token")] & others,
         none(string),
         @[("MCL_TOKEN", "another-made-up-token")] & others, newSeq[string]()),
        ("the token is in MCL_TOKEN only, with a space behind it",
         @[("MCL_TOKEN", Jwt & " ")] & others, none(string), others,
         notPassed("MCL_TOKEN")),
        ("the token is from the command line",
         @[("CODETRACER_TOKEN", "a-made-up-token-not-used")] & others,
         some(Jwt), others, newSeq[string]()),
        ("a variable holds the token that ct ci start saved",
         @[("CODETRACER_TOKEN", Jwt), ("CODETRACER_TOKEN_NOTE", SavedToken),
           ("codetracer_token", "kept")],
         none(string), @[("codetracer_token", "kept")],
         notPassed("CODETRACER_TOKEN_NOTE"))]:
      checkpoint(label)
      let r = commandsWithEnv(base, env, cliToken)
      check tokenLines(r.recorded) == asLines(kept)
      # Names, and never a value.
      check notPassedLines(r.recorded) == named
      check Jwt notin r.recorded.output
      check SavedToken notin r.recorded.output
      check attachedOnly(r.recorded)
      check everyRequestCarriesTheToken(r.recorded)
      # Control: a command that is not recorded gets them all.
      check tokenLines(r.plain) == asLines(env)
      check notPassedLines(r.plain).len == 0

  test "ct ci run --record starts the command without the token too":
    let env = @[("CODETRACER_TOKEN", Jwt), ("MCL_TOKEN", Jwt),
                ("CODETRACER_TOKEN_NOTE", "kept")]
    let r = commandsWithEnv(base, env, none(string), wholeRun = true)
    check tokenLines(r.recorded) == @["CODETRACER_TOKEN_NOTE=kept"]
    check notPassedLines(r.recorded) == notPassed("MCL_TOKEN")
    check Jwt notin r.recorded.output
    check attachedOnly(r.recorded)
    check everyRequestCarriesTheToken(r.recorded)
    # Control: the run was made and completed here.
    var made, completed = 0
    for q in r.recorded.requests:
      let path = q["path"].getStr()
      if path == "/api/v1/tenants/t-1/ci/runs": inc made
      if path == "/api/v1/ci/runs/" & RunId & "/complete": inc completed
    check made == 1
    check completed == 1
    check tokenLines(r.plain) == asLines(env)

  test "a recorded command does not get a variable with ct ci's token inside either":
    const
      Short = "15-letters-only"
      Long = Short & "x"
    for (label, saved, env, kept, named) in [
        ("the token of this step is inside an address", SavedToken,
         @[("CODETRACER_TOKEN", Jwt),
           ("CODETRACER_TOKEN_NOTE", "https://ci:" & Jwt & "@example.invalid/")],
         newSeq[(string, string)](), "CODETRACER_TOKEN_NOTE"),
        ("a saved token of 16 characters, with a space behind it", Long & " ",
         @[("CODETRACER_TOKEN", Jwt),
           ("CODETRACER_TOKEN_NOTE", "https://ci:" & Long & "@example.invalid/")],
         newSeq[(string, string)](), "CODETRACER_TOKEN_NOTE"),
        ("a saved token of 15 characters counts as a whole value only", Short & " ",
         @[("CODETRACER_TOKEN", Jwt), ("MCL_TOKEN", Short & " "),
           ("CODETRACER_TOKEN_NOTE", "https://ci:" & Short & "@example.invalid/")],
         @[("CODETRACER_TOKEN_NOTE", "https://ci:" & Short & "@example.invalid/")],
         "MCL_TOKEN")]:
      checkpoint(label)
      let r = commandsWithEnv(base, env, none(string), savedToken = saved)
      check tokenLines(r.recorded) == asLines(kept)
      check notPassedLines(r.recorded) == notPassed(named)
      check Jwt notin r.recorded.output
      check attachedOnly(r.recorded)
      check everyRequestCarriesTheToken(r.recorded)
      # Control: a command that is not recorded gets them all.
      check tokenLines(r.plain) == asLines(env)
      check notPassedLines(r.plain).len == 0

  test "without a token of its own ct ci takes no empty variable from a recorded command":
    let env = @[("MCL_TOKEN", ""), ("CODETRACER_TOKEN_NOTE", "kept")]
    let r = commandsWithEnv(base, env, some(""), savedToken = "")
    check tokenLines(r.recorded) == asLines(env)
    check notPassedLines(r.recorded).len == 0

  test "a program that prints recording ids of its own does not change what is attached":
    let line = "echo \"recordingId:" & OtherRecording & "\""
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true,
      prints: line & "; echo \"recordingId:" & RecordingOfRun & "\"; " & line))
    check attachedOnly(r)
    # Control: both lines went by, before and after the real one.
    var logged = ""
    for q in r.requests:
      if q["path"].getStr() == "/api/v1/ci/runs/" & RunId & "/logs":
        logged.add(q["body"].getStr())
    check logged.count("recordingId:" & OtherRecording) == 2
    check logged.count("recordingId:" & RecordingOfRun) == 1

  test "a printed recording id attaches nothing when the run registered no recording":
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: false, prints: "echo \"recordingId:" & OtherRecording & "\""))
    check r.exitCode == ExitOfProgram
    check attachedNothing(r)
    check saysNothingAttached(r)

  test "the recording is attached when the command prints nothing at all":
    # No output is needed for it, so none is kept.
    check attachedOnly(execUnderStandInCt(base, record = true,
                                          standIn = StandIn(registers: true)))

  test "the archive is only ever in a private folder, which is removed":
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(registers: true))
    check attachedOnly(r)
    check r.tempDuringUpload.len == 1
    if r.tempDuringUpload.len == 1:
      let entry = r.tempDuringUpload[0]
      check entry["isDir"].getBool()
      check entry["ownerOnly"].getBool()
      check entry["inside"] == %*["trace.zip"]
      check RecordingOfRun notin entry["name"].getStr()
    check r.tempAfter.len == 0

  test "the stored bytes are the archive's":
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true, extraBytes: 3 * 1024 * 1024))
    check attachedOnly(r)
    let p = puts(r.requests)
    check p.len == 1 and r.tempDuringUpload.len == 1
    if p.len == 1 and r.tempDuringUpload.len == 1:
      let stored = p[0]["body"].getStr()
      check stored.len > 3 * 1024 * 1024
      check b64Sha256(stored) == r.tempDuringUpload[0]["archive"].getStr()

  for readsSlowly in [false, true]:
    test "the deadline ends an upload to a store that " &
        (if readsSlowly: "reads very slowly" else: "never answers"):
      gStorePort.store(0)
      gStoreRelease.store(false)
      gStoreGotPut.store(false)
      gStoreAnswered.store(false)
      var store: Thread[bool]
      createThread(store, runStuckStore, readsSlowly)
      waitForStore()
      # Slowly read, 8 MiB take 50 s.
      let r = execUnderStandInCt(base, record = true, standIn = StandIn(
        registers: true, extraBytes: (if readsSlowly: 8 * 1024 * 1024 else: 0)),
        uploadDeadlineMs = 2000)
      # The command ended first: the store had not answered yet.
      check not gStoreAnswered.load()
      # Control: the upload was under way.
      check gStoreGotPut.load()
      gStoreRelease.store(true)
      joinThread(store)
      gStorePort.store(0)
      check r.exitCode == ExitOfProgram
      check registrations(r.requests).len == 1
      check confirms(r.requests).len == 0
      check attachLines(r) == @["Warning: could not attach the recorded trace to the run: " &
                       "The trace upload did not finish within 2 s."]
      check Signature notin r.output
      check r.tempAfter.len == 0

  for question in [qStatus, qRegistration, qConfirmation]:
    test "a CI service that does not answer ends the wait, not the command's result (" &
        $question & ")":
      gSilentAsked.store(false)
      gSilentAnswered.store(false)
      gSilentOn.store(question)
      let r = execUnderStandInCt(base, record = true,
                                 standIn = StandIn(registers: true),
                                 answerLimitMs = 5000)
      # The command ended first: the service had not answered yet.
      check not gSilentAnswered.load()
      # Control: it was asked.
      check gSilentAsked.load()
      gSilentOn.store(qNone)
      check r.exitCode == ExitOfProgram
      const NotAnswered = "Warning: could not attach the recorded trace to the run: " &
                          "The CI service did not answer within 5 s "
      case question
      of qStatus:
        # Not known to be cancelled: the recording is attached.
        check attachedOnly(r)
      of qRegistration:
        check registrations(r.requests).len == 1   # not asked again
        check puts(r.requests).len == 0
        check attachLines(r) == @[NotAnswered & "(uploadTraceMetadata)."]
      else:
        check puts(r.requests).len == 1
        check confirms(r.requests).len == 1
        check attachLines(r) == @[NotAnswered & "(confirmTraceUpload)."]
      check r.tempAfter.len == 0

  test "a CI service that never answers anything does not hold a recorded command or its end":
    gSilentAnswered.store(false)
    gSilentOn.store(qAny)
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true,
      # The last line comes well after the first question was given up.
      prints: "echo tick; sleep 1; echo tick; sleep 10; echo tick"),
      answerLimitMs = 5000)
    check not gSilentAnswered.load()
    gSilentOn.store(qNone)
    check r.exitCode == ExitOfProgram
    check r.output.count("tick") == 3
    var asked: seq[string]
    for q in r.requests:
      asked.add(q["path"].getStr().rsplit('/', maxsplit = 1)[^1])
    # Once while the command runs, and at its end each question once.
    check asked == @["logs", "logs", RunId, "traces"]
    check r.output.count("the CI service does not answer") == 1
    check attachLines(r) == @["Warning: could not attach the recorded trace to the run: " &
                              "The CI service did not answer within 5 s (uploadTraceMetadata)."]

  test "a CI service that answers again gets the output that is printed from then on":
    # The program and the service wait for each other, so that no line depends on
    # how fast either is. A hundred lines are sent at once: with what follows
    # them, every "paused" line is read, and its turn comes, within the pause.
    let marks = createTempDir("ct-ci-silence-", "")
    proc mark(name: string): string = quoteShell(marks / name)
    gBackAnswered.store(false)
    gSilentOn.store(qAny)
    var helper: Thread[string]
    createThread(helper, endSilence, marks)
    var r: ExecResult
    try:
      r = execUnderStandInCt(base, record = true, standIn = StandIn(
        registers: true,
        prints:
          "hundred() { i=1; while [ $i -le 100 ]; do echo \"$1 $i\"; i=$((i+1)); done; }; " &
          "hundred asked; hundred paused; hundred filler; " &
          # Until ct's warning is there, or for 20 s: less than the service is
          # silent for, so that it never answers of its own accord.
          "end=$(($(date +%s) + 20)); while [ $(date +%s) -lt $end ] && " &
          "! grep -q 'the CI service does not answer' \"$store/../printed\"; " &
          "do sleep 0.1; done; : > " & mark("warned") & "; " &
          # Until one of these lines was answered, or for 40 s.
          "i=0; while [ $i -lt 200 ] && [ ! -e " & mark("answered") & " ]; " &
          "do echo \"back $i\"; sleep 0.2; i=$((i+1)); done; echo last"),
        answerLimitMs = 5000, silencePauseMs = 5000)
    finally:
      writeFile(marks / "warned", "")
      writeFile(marks / "ended", "")
      joinThread(helper)
      removeDir(marks)
    check r.output.count("the CI service does not answer") == 1
    var asked, paused, back, last = false
    for q in r.requests:
      if q["path"].getStr() == "/api/v1/ci/runs/" & RunId & "/logs":
        let lines = q["body"].getStr()
        if "\"asked 1\"" in lines: asked = true
        if "\"paused " in lines: paused = true
        if "\"last\"" in lines: last = true
        elif "\"back " in lines: back = true   # while the command still ran
    check asked        # control: the lines without an answer were sent
    check not paused
    check back
    check last
    check r.exitCode == ExitOfProgram
    check attachedOnly(r)

  test "the end of a run and the report of its processes wait no longer than their limit":
    gSilentOn.store(qAny)
    check refusedWith(proc () =
      completeRun(client, Jwt, RunId, "Completed", 0, 1.0, limitMs = 1000), "answer_timed_out")
    check refusedWith(proc () =
      reportProcessEvents(client, Jwt, RunId, @[], @[], @[], @[], limitMs = 1000),
      "answer_timed_out")
    # The process monitor passes on that there was no answer.
    var monitor = BPFMonitor(pendingStarts: @[ProcessStartEvent(pid: 1)])
    let answered = flushEvents(monitor, client, Jwt, RunId, limitMs = 1000)
    check not answered
    gSilentOn.store(qNone)
    monitor.pendingStarts.add(ProcessStartEvent(pid: 1))
    let refused = flushEvents(monitor, client, Jwt, RunId, limitMs = 30_000)
    check refused   # an answer, though not a good one: this server has no such route

  test "the deadline grows with the size of the archive":
    check uploadDeadlineMs(0) == 120_000
    check uploadDeadlineMs(256 * 1024) == 121_000
    check uploadDeadlineMs(1024 * 1024 * 1024) == 120_000 + 4096 * 1000

  test "an upload URL with a space or a line break is refused":
    let headers = {"Content-Length": $Payload.len, "x-amz-checksum-sha256": b64Sha256(Payload)}
    let upload = openUploadFile(payloadPath)
    for bad in [" HTTP/1.1", "\r\nX-Other: 1", "\n"]:
      check refusedWith(proc () =
        putPresignedUpload(base & "/put/r-ok" & bad,
                           dotnetTimestamp(getTime() + initDuration(minutes = 10)),
                           headers, upload), "unsupported_upload_url")
    upload.close()
    check drainRequests().len == 0

  test "over TLS the certificate must name the upload URL's host":
    let openssl = findExe("openssl")
    doAssert openssl.len > 0, "this test needs the `openssl` command"
    let dir = createTempDir("ct-ci-upload-tls-", "")
    let body = variedBytes(3 * 1024 * 1024)
    let headers = {"Content-Length": $body.len, "x-amz-checksum-sha256": b64Sha256(body)}
    writeFile(dir / "body", body)
    let upload = openUploadFile(dir / "body")
    let expires = dotnetTimestamp(getTime() + initDuration(minutes = 10))
    var certificates = 0
    for (names, host, accepted) in [
        ("DNS:localhost", "localhost", true),
        ("DNS:other.example", "localhost", false),
        ("IP:127.0.0.1", "127.0.0.1", true),
        ("DNS:localhost", "127.0.0.1", false)]:
      checkpoint(names & " for " & host)
      # A file of its own: a thread reads a CA file once for each host.
      inc certificates
      let cert = dir / ("cert-" & $certificates & ".pem")
      let key = dir / ("key-" & $certificates & ".pem")
      # Its own CA, so only the name can be wrong.
      let made = execCmdEx(quoteShellCommand([openssl, "req", "-x509", "-newkey",
        "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=ct test store",
        "-addext", "subjectAltName=" & names, "-keyout", key, "-out", cert]))
      doAssert made.exitCode == 0, made.output
      gStorePort.store(0)
      gStoreRelease.store(false)
      var store: Thread[tuple[cert, key: string]]
      createThread(store, runTlsStore, (cert: cert, key: key))
      waitForStore()
      let url = "https://" & host & ":" & $gStorePort.load() & "/put/tls?" & Signature
      var refusal = ""
      try:
        putPresignedUpload(url, expires, headers, upload, deadlineMs = 30_000, caFile = cert)
      except CIApiError as e:
        refusal = e.msg
      gStoreRelease.store(true)
      joinThread(store)
      gStorePort.store(0)
      let stored = gTlsBodies.recv()
      if accepted:
        check refusal == ""
        check stored.len == body.len
        check b64Sha256(stored) == b64Sha256(body)
      else:
        check "certificate verify failed" in refusal
        check '\n' notin refusal
        check Signature notin refusal
        check stored.len == 0
    upload.close()
    removeDir(dir)

  test "a host whose name cannot be checked is refused before it is connected to":
    let headers = {"Content-Length": $Payload.len, "x-amz-checksum-sha256": b64Sha256(Payload)}
    let upload = openUploadFile(payloadPath)
    check refusedWith(proc () =
      putPresignedUpload("https://127.1:1/put/r-ok?" & Signature,
                         dotnetTimestamp(getTime() + initDuration(minutes = 10)),
                         headers, upload), "upload_refused")
    upload.close()

  test "a refused upload leaves nothing in the temporary folder":
    gRefuseTraces.store(true)
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(registers: true))
    gRefuseTraces.store(false)
    check r.exitCode == ExitOfProgram
    # Control: the upload was tried.
    check registrations(r.requests).len == 1
    check puts(r.requests).len == 0
    check "could not attach the recorded trace" in r.output
    check r.tempAfter.len == 0

  test "a recording whose folder is missing attaches nothing":
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true, folderMissing: true))
    check r.exitCode == ExitOfProgram
    check attachedNothing(r)
    check saysNothingAttached(r)

  test "a recording that cannot be looked up is reported as that":
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true, lookupFails: true))
    check r.exitCode == ExitOfProgram
    check attachedNothing(r)
    check attachLines(r) == @["Warning: the recording could not be looked up " &
      "(ct trace-metadata exited with code 9); no trace was attached to the run."]

  test "a run cancelled while its command runs gets no recording, and says so":
    # It takes about 15 s: the run's status is asked for every 10 s, and the
    # command has 5 s to end. Left alone the command would take 40 s.
    gCancelled.store(true)
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(
      registers: true,
      prints: "i=0; while [ $i -lt 40 ]; do echo tick; sleep 1; i=$((i+1)); done"))
    gCancelled.store(false)
    # Control: it was ended while it ran.
    check "Child process terminated due to cancellation." in r.output
    check r.output.count("tick") in 1 .. 39
    check attachedNothing(r)
    check saysNothingAttached(r)

  test "a run cancelled by the time its command ends gets no recording":
    gCancelled.store(true)
    let r = execUnderStandInCt(base, record = true, standIn = StandIn(registers: true))
    gCancelled.store(false)
    check r.exitCode == ExitOfProgram
    check attachedNothing(r)
    check saysNothingAttached(r)

  test "ct ci exec without --record attaches nothing":
    let r = execUnderStandInCt(base, record = false, standIn = StandIn(registers: true))
    check r.exitCode == 0
    check attachedNothing(r)
    # Control: the command did reach the run (its output was streamed).
    var logged = false
    for q in r.requests:
      if q["path"].getStr() == "/api/v1/ci/runs/" & RunId & "/logs":
        logged = true
    check logged

  test "shut down fixture server":
    check stopFixtureServer(thr, gStop, base & "/_shutdown")
    client.close()
    removeDir(payloadDir)
