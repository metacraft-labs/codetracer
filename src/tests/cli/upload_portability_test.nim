## upload_portability_test.nim
##
## `ct upload` says whether the trace it uploaded is self-contained.
##
## ## What it pins
##
## A trace replays on another machine only when it carries the files it used
## ("Portable traces" in `docs/book/src/reference/ct_cli.md`).  `ct upload`
## tries to make an MCR recording portable before sending it
## (`mcr_enrichment.enrichMcrTraceIfNeeded` runs `ct-mcr export --portable`),
## and when that cannot happen -- `ct-mcr` is missing, the export fails or
## loses part of the recording, `--no-portable` was given -- the upload still
## goes ahead.  So does the upload of a recording whose backend has no portable
## mechanism yet (the source-level recorders, TTD).  Whoever receives such an
## upload has to be able to tell that it is not self-contained WITHOUT trying
## to replay it, and a console `WARNING:` reaches nobody but the person at the
## uploader's terminal.  So the declaration has to be in the two places a
## program reads:
##
## * the machine-readable result line `ct upload` prints when its stdout is
##   not a terminal (`uploadResultJson`), and
## * the artifact record the upload produced (`UploadedInfo.artifact`, which
##   the sharing view is rendered from and `artifact.toJson` serialises).
##
## Every row below is uploaded for real, through `uploadTrace`, to a stand-in
## for the sharing service on a loopback socket:
##
## | trace                                                 | self-contained |
## | ----------------------------------------------------- | -------------- |
## | Python (source-level), `ct-mcr` unavailable           | no             |
## | Python, a `ct-mcr export` that "succeeds" on it (1)   | no             |
## | MCR, `CODETRACER_CT_MCR_CMD` naming a missing binary  | no (2)         |
## | MCR, `--no-portable`                                  | no             |
## | MCR, a verified portable export (the control)         | yes            |
## | MCR, pre-split slices, zipped by the fallback (3)     | no             |
## | MCR, pre-split slices, through an upload session (3)  | no             |
## | rr (every rr recording is packed when it is recorded) | yes            |
## | TTD                                                   | no             |
##
## (1) An MCR export bundles native images, never a recorder's sources.
## (2) And the reason names `ct-mcr`.
## (3) The export rewrites the full container; the upload sends the slices.
##
## ## On mocking
##
## Nothing of CodeTracer's is substituted: `uploadTrace`, the enrichment and
## its member check, the zip, the HTTP client and the result builder are the
## shipped code.  Two counterparties are: the sharing service (a loopback
## stand-in speaking the same HTTP conversation, because the real one is a
## production SaaS holding other people's recordings) and `ct-mcr` (a shell
## script reached through the module's documented `CODETRACER_CT_MCR_CMD`
## hook, because the real exporter lives in another repository).  The
## containers are real, written by the production CTFS writers.
##
## The result line is composed here the way `uploadCommand` composes it --
## `uploadResultJson` over the `assShared` view of the stored artifact --
## because `uploadCommand` ends the process and cannot be called in-process.
##
## Runs in `just test-cli-record`, which globs `src/tests/cli`; alone:
##   bash ci/lib/run-nim-test-lane.sh cli-record \
##     --file src/tests/cli/upload_portability_test.nim
## `upload_portability_test.nim.cfg` supplies the SSL define `api_client.nim`
## needs.

import std/[algorithm, json, locks, net, options, os, strutils, unittest]

import results
import codetracer_ctfs/container
# A REAL source-level container, written by the production
# `MultiStreamTraceWriter` -- the shape the Python recorder writes.
import ../../ct_test/incremental/m1_ctfs_fixture
import ../../common/[lang, target_axes, types]
# `UploadedInfo`, what `uploadTrace` returns.  Two modules are called `types`;
# `upload.nim` imports both the same way.
import ../../ct/utilities/types
import ../../ct/online_sharing/[artifact_sharing, upload]

const
  ServiceTenantId = "0194a000-2222-7abc-8def-000000000002"
    ## A GUID, so `resolveTenantId` uses it as given and the upload needs no
    ## `/tenants` round trip.
  ServiceToken = "test-bearer-token"
  FrozenUploadUrlKeys = ["contentLength", "contentType", "fileName",
    "recordingId"]
    ## The recording kind's `…/upload-url` body, frozen by the artifact store's
    ## compatibility guarantee.  Whatever the declaration adds, it must not
    ## add a key here: a deployed service reads exactly these.
  FrozenUploadSessionKeys = ["platform", "recordingMode"]
    ## The recording kind's `…/upload-session` body, frozen the same way
    ## (`artifact.buildRecordingUploadSessionBody`).
  FrozenFinalizeKeys = ["platform", "totalEvents", "totalSlices"]
    ## The recording kind's `…/finalize` body for a default-mode client,
    ## frozen the same way (`artifact.buildRecordingFinalizeBody`).
  SessionId = "0194a000-3333-7abc-8def-000000000003"
    ## The upload session the stand-in opens, when it speaks that protocol.
  SessionArtifactId = "0194a000-4444-7abc-8def-000000000004"
    ## The id the stand-in names a session's result by at `…/finalize`.

# ---------------------------------------------------------------------------
# A stand-in for the sharing service
# ---------------------------------------------------------------------------
#
# The single-file conversation always: `…/upload-url`, the presigned PUT and
# `…/confirm-upload`.  The upload-session conversation (`…/upload-session`,
# `…/slice-upload-url`, `…/finalize`) only once a case sets
# `serviceSpeaksSessions`; until then `…/upload-session` is a 404, which sends
# a pre-split upload down the client's documented fallback (the slices zipped
# into one file).  A split recording reaches a deployed service by either
# road, so the slice row is uploaded both ways.  Everything else is a 404.

type
  RecordedRequest = object
    httpMethod: string
    path: string
    body: string

var
  serviceLock: Lock
  serviceRequests {.guard: serviceLock.}: seq[RecordedRequest]
  servicePort: int
  serviceReady: bool
  serviceStop: bool
  serviceBucketDir: string
  serviceSpeaksSessions: bool
    ## Whether `…/upload-session` is answered; set by a case, before its
    ## upload, and cleared by `startService`.
  servicePartsIssued: int
    ## Slice URLs issued so far, so every part lands at its own object key.
    ## Touched only by the service thread.

initLock(serviceLock)

proc apiSegments(path: string): seq[string] =
  let trimmed = path.split('?')[0].strip(chars = {'/'})
  let parts = trimmed.split('/')
  if parts.len >= 2 and parts[0] == "api" and parts[1] == "v1":
    return parts[2 .. ^1]
  @[]

proc handleRequest(httpMethod, path, body: string):
    tuple[status: int, payload: string, etag: string] {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock serviceLock:
      serviceRequests.add RecordedRequest(
        httpMethod: httpMethod, path: path, body: body)

    if path.startsWith("/object/") and httpMethod == "PUT":
      let key = path[len("/object/") .. ^1]
      writeFile(serviceBucketDir / key, body)
      return (200, "", "\"etag-" & key & "\"")

    let segments = apiSegments(path)
    let parsedBody =
      if body.len > 0:
        try: parseJson(body) except CatchableError: newJObject()
      else: newJObject()

    if segments.len == 4 and segments[0] == "tenants" and
        segments[3] == "upload-url" and httpMethod == "POST":
      let artifactId = parsedBody{"recordingId"}.getStr(
        parsedBody{"artifactId"}.getStr())
      let key = segments[2] & "-" & artifactId
      let echoed =
        if parsedBody.hasKey("recordingId"): "recordingId" else: "artifactId"
      return (200, $ %*{
        echoed: artifactId,
        "uploadUrl": "http://127.0.0.1:" & $servicePort & "/object/" & key,
        "expiresAt": "",
      }, "")

    if segments.len == 3 and segments[2] == "confirm-upload" and
        httpMethod == "POST":
      return (200, "{}", "")

    if serviceSpeaksSessions and httpMethod == "POST":
      if segments.len == 4 and segments[0] == "tenants" and
          segments[3] == "upload-session":
        # No `artifactId` in the reply: the recording kind's frozen session
        # body names none, so the service names the result itself, at
        # `…/finalize` -- as the deployed one does.
        return (200, $ %*{
          "sessionId": SessionId,
          "s3KeyPrefix": segments[2] & "/" & SessionId & "/",
        }, "")
      if segments.len == 3 and segments[1] == SessionId:
        case segments[2]
        of "slice-upload-url":
          inc servicePartsIssued
          let key = segments[0] & "-" & SessionId & "-part" &
            $servicePartsIssued
          return (200, $ %*{
            "uploadUrl": "http://127.0.0.1:" & $servicePort & "/object/" & key,
            "sliceIndex": parsedBody{"sliceIndex"}.getInt(),
          }, "")
        of "finalize":
          return (200, $ %*{"artifactId": SessionArtifactId}, "")
        else:
          discard

    (404, "{}", "")

proc serviceThread(unused: int) {.thread.} =
  {.cast(gcsafe).}:
    var listener = newSocket()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(0), "127.0.0.1")
    listener.listen()
    servicePort = listener.getLocalAddr()[1].int
    serviceReady = true
    while not serviceStop:
      var client: Socket
      try:
        listener.accept(client)
      except CatchableError:
        break
      try:
        var requestLine = ""
        client.readLine(requestLine)
        let head = requestLine.strip().split(' ')
        if head.len < 2:
          client.close()
          continue
        var contentLength = 0
        while true:
          var header = ""
          client.readLine(header)
          let trimmed = header.strip()
          if trimmed.len == 0:
            break
          if trimmed.toLowerAscii().startsWith("content-length:"):
            contentLength = parseInt(trimmed.split(':')[1].strip())
        var body = ""
        if contentLength > 0:
          body = client.recv(contentLength, timeout = 20_000)
        let answer = handleRequest(head[0], head[1], body)
        var response = "HTTP/1.1 " & $answer.status & " " &
          (if answer.status == 200: "OK" else: "Not Found") & "\c\L" &
          "Content-Length: " & $answer.payload.len & "\c\L" &
          "Connection: close\c\L"
        if answer.etag.len > 0:
          response &= "ETag: " & answer.etag & "\c\L"
        response &= "\c\L" & answer.payload
        client.send(response)
      except CatchableError:
        discard
      finally:
        client.close()
    listener.close()

var serviceWorker: Thread[int]

proc startService(bucketDir: string) =
  serviceBucketDir = bucketDir
  createDir(serviceBucketDir)
  withLock serviceLock:
    serviceRequests = @[]
  serviceReady = false
  serviceStop = false
  serviceSpeaksSessions = false
  servicePartsIssued = 0
  createThread(serviceWorker, serviceThread, 0)
  var waited = 0
  while not serviceReady and waited < 5000:
    sleep(10)
    waited += 10
  doAssert serviceReady, "the stand-in sharing service did not start"

proc stopService() =
  serviceStop = true
  try:
    # One connection to break the blocking `accept`.
    var poke = newSocket()
    poke.connect("127.0.0.1", Port(servicePort))
    poke.close()
  except CatchableError:
    discard
  joinThread(serviceWorker)

proc serviceBaseUrl(): string = "http://127.0.0.1:" & $servicePort

proc bodiesSentTo(suffix: string): seq[JsonNode] =
  ## Every POST body the stand-in received at a path ending in `suffix`
  ## (`"/upload-url"`, `"/upload-session"`, `"/finalize"`), parsed; `JNull`
  ## for one that was not JSON.
  result = @[]
  withLock serviceLock:
    for request in serviceRequests:
      if request.httpMethod == "POST" and
          request.path.split('?')[0].endsWith(suffix):
        result.add(
          try: parseJson(request.body) except CatchableError: newJNull())

proc sortedKeys(node: JsonNode): seq[string] =
  ## The keys of a JSON object, sorted; none for anything else.
  result = @[]
  if node.kind == JObject:
    for key, _ in node.pairs:
      result.add key
  result.sort()

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

const McrMembers = [
  ("meta.dat", "metadata bytes"),
  ("platform.bin", "platform bytes"),
  ("recordcfg", "record config"),
  ("t00000000001", "thread stream bytes"),
  ("eventlog.dat", "event log bytes"),
  ("eventlog.idx", "event log index"),
]
  ## The members `ct-mcr record` writes, as the enrichment's own member-check
  ## suite (`src/ct/online_sharing/mcr_enrichment_member_check_test.nim`)
  ## models them.

proc writeContainer(path: string, members: openArray[(string, string)]) =
  ## A real CTFS container holding `(name, content)` members.
  var c = createCtfs(4096'u32, 32)
  for (name, content) in members:
    let added = c.addFile(name)
    doAssert added.isOk, "addFile " & name & " failed: " & added.error
    var f = added.get()
    var bytes = newSeq[byte](content.len)
    for i in 0 ..< content.len:
      bytes[i] = byte(content[i])
    let written = c.writeToFile(f, bytes)
    doAssert written.isOk, "writeToFile " & name & " failed: " & written.error
  let saved = c.writeCtfsToFile(path)
  doAssert saved.isOk, "writeCtfsToFile failed: " & saved.error

proc writeMcrTraceFolder(folder: string) =
  createDir(folder)
  writeContainer(folder / "trace.ct", McrMembers)

proc writeSlicedMcrTraceFolder(folder: string) =
  ## An MCR recording as `ct-mcr record --split` leaves it: the full container,
  ## and beside it the slices and their manifest in `<name>.ct_slices/`, which
  ## is what the upload sends.
  writeMcrTraceFolder(folder)
  let slices = folder / "trace.ct_slices"
  createDir(slices)
  for index in 0 ..< 2:
    writeFile(slices / ("slice_" & align($index, 4, '0') & ".ct"),
      "slice-" & $index & "-bytes")
  writeFile(slices / "manifest.smnf", "smnf")

proc writeSourceLevelTraceFolder(folder: string) =
  createDir(folder)
  let built = buildM1Fixture(folder / "trace.ct")
  doAssert built.isOk, "could not write the CTFS fixture: " & built.error

proc writeStubExporter(dir: string, body: string): string =
  ## A stand-in for `ct-mcr`, reached through `CODETRACER_CT_MCR_CMD`.  `body`
  ## sees `$OUT` (where the export must be written) and `$IN` (the input).
  let script = dir / "ct-mcr-stub.sh"
  writeFile(script, """#!/usr/bin/env bash
set -euo pipefail
# ct-mcr export --portable -o <output> <input>
OUT=""
IN=""
while [ $# -gt 0 ]; do
  case "$1" in
    export|--portable) shift ;;
    -o) OUT="$2"; shift 2 ;;
    *) IN="$1"; shift ;;
  esac
done
""" & body & "\n")
  setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
  script

proc pathWithoutCtMcr(): string =
  ## `PATH` minus every directory that holds a `ct-mcr`, so "no `ct-mcr`"
  ## means none: `findCtMcrBinary` falls back to `PATH` when
  ## `CODETRACER_CT_MCR_CMD` names a file that does not exist, and the dev
  ## shell puts the sibling's build there.
  var kept: seq[string] = @[]
  for dir in getEnv("PATH").split(PathSep):
    if dir.len > 0 and not fileExists(dir / "ct-mcr"):
      kept.add dir
  kept.join($PathSep)

proc traceFor(folder, recordingId: string, lang: Lang,
    approach: RecordingApproach): Trace =
  Trace(
    recordingId: recordingId,
    program: "prog",
    outputFolder: folder,
    lang: lang,
    approach: approach)

# ---------------------------------------------------------------------------
# The upload, and what a program reads from it
# ---------------------------------------------------------------------------

type
  Uploaded = object
    info: UploadedInfo
    line: JsonNode
      ## The machine-readable result line, parsed.
    stored: JsonNode
      ## The artifact record the upload produced, as `artifact.toJson` writes
      ## it.

proc upload(trace: Trace, noPortable = false): Uploaded =
  let info = uploadTrace(trace, some(ServiceTenantId), some(ServiceToken),
    some(serviceBaseUrl()), noPortable = noPortable)
  doAssert not info.isNil, "uploadTrace returned no result"
  result.info = info
  if info.exitCode != 0:
    result.line = newJObject()
    result.stored = newJObject()
    return
  # `uploadCommand`'s composition: the stored artifact's `assShared` view, and
  # the result line built over it.
  let shared = sharingView(info.artifact, assShared, link = info.shareUrl)
  result.line = parseJson(uploadResultJson(info, shared))
  result.stored = info.artifact.toJson()

proc selfContained(node: JsonNode): Option[bool] =
  ## `node.portability.selfContained` when it is a boolean, else `none` -- so
  ## an absent declaration is told apart from a `false` one.
  let flag = node{"portability"}{"selfContained"}
  if flag.isNil or flag.kind != JBool: none(bool) else: some(flag.getBool())

proc reason(node: JsonNode): string =
  node{"portability"}{"reason"}.getStr()

template checkDeclared(uploaded: Uploaded, expected: bool) =
  ## The declaration, in every place it has to be, agreeing with itself.  A
  ## template, not a proc: `check` marks the enclosing `test` failed only when
  ## it expands inside it.
  check uploaded.info.exitCode == 0
  checkpoint("result line: " & $uploaded.line)
  checkpoint("stored artifact: " & $uploaded.stored)
  # 1. The machine-readable result line.
  check uploaded.line.selfContained == some(expected)
  check uploaded.line.reason.len > 0
  # The recording kind's request bodies are frozen, so the service is not told
  # -- and the line says so rather than letting a caller assume it was.
  let sentToService = uploaded.line{"portability"}{"sentToService"}
  check not sentToService.isNil and sentToService.kind == JBool
  check not sentToService.getBool(true)
  # 2. The stored artifact's record, which the sharing view is rendered from.
  let metadata = uploaded.stored{"metadata"}
  check metadata.selfContained == some(expected)
  check metadata.reason == uploaded.line.reason
  # 3. The view a person is shown says the same thing, so a script and a human
  #    are not told different stories.
  let fact = uploaded.line{"view"}{"facts"}{"Self-contained"}.getStr()
  check fact.startsWith(if expected: "yes" else: "no")

# ---------------------------------------------------------------------------

var scratch: string

suite "ct upload declares whether the uploaded trace is self-contained":

  setup:
    scratch = getTempDir() / "ct-upload-portability"
    removeDir(scratch)
    createDir(scratch)
    startService(scratch / "bucket")
    let savedPath = getEnv("PATH")
    let savedCtMcr = getEnv("CODETRACER_CT_MCR_CMD")
    # "No `ct-mcr`" unless a case installs one.
    putEnv("PATH", pathWithoutCtMcr())
    putEnv("CODETRACER_CT_MCR_CMD", scratch / "no-such-ct-mcr")

  teardown:
    stopService()
    putEnv("PATH", savedPath)
    if savedCtMcr.len > 0:
      putEnv("CODETRACER_CT_MCR_CMD", savedCtMcr)
    else:
      delEnv("CODETRACER_CT_MCR_CMD")
    removeDir(scratch)

  test "a source-level (Python) trace is declared not self-contained":
    let folder = scratch / "python"
    writeSourceLevelTraceFolder(folder)
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000001", LangPythonDb,
      raInstrumentedRuntime))
    checkDeclared(uploaded, expected = false)
    check "Python" in uploaded.line.reason

  test "a source-level trace stays not self-contained when ct-mcr exports it":
    # The trap a check that trusts the enrichment would fall into: a Python
    # recording is a CTFS container too, so the MCR enrichment runs on it, and
    # an export that exits 0 bundles native images -- never the recorder's
    # sources.  The declaration follows the backend, not the exit code.
    let folder = scratch / "python-exported"
    writeSourceLevelTraceFolder(folder)
    putEnv("CODETRACER_CT_MCR_CMD",
      writeStubExporter(scratch, "cp \"$IN\" \"$OUT\"\nexit 0"))
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000002", LangPythonDb,
      raInstrumentedRuntime))
    checkDeclared(uploaded, expected = false)
    check "Python" in uploaded.line.reason

  test "an MCR trace uploaded without ct-mcr is declared not self-contained":
    # The reproducer: `CODETRACER_CT_MCR_CMD` names a binary that is not there
    # and none is on PATH, so the enrichment prints its WARNING and the upload
    # goes ahead with the trace as recorded.
    let folder = scratch / "mcr-no-ct-mcr"
    writeMcrTraceFolder(folder)
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000003", LangC, raMcr))
    checkDeclared(uploaded, expected = false)
    check "ct-mcr" in uploaded.line.reason

  test "an MCR trace sent with --no-portable is declared not self-contained":
    let folder = scratch / "mcr-no-portable"
    writeMcrTraceFolder(folder)
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000004", LangC, raMcr),
      noPortable = true)
    checkDeclared(uploaded, expected = false)
    check "--no-portable" in uploaded.line.reason

  test "an MCR trace whose portable export succeeds is declared self-contained":
    # The control: every member of the recording kept, plus the bundled
    # binary and the merged provenance carrier -- what a real `--portable`
    # export adds.
    let folder = scratch / "mcr-portable"
    writeMcrTraceFolder(folder)
    let exported = scratch / "portable-export.ct"
    writeContainer(exported, @McrMembers & @[
      ("b/0001", "the bundled main binary"),
      ("filemap.bin", "the merged provenance carrier")])
    putEnv("CODETRACER_CT_MCR_CMD", writeStubExporter(scratch,
      "cp " & exported.quoteShell & " \"$OUT\"\nexit 0"))
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000005", LangC, raMcr))
    checkDeclared(uploaded, expected = true)

  test "pre-split MCR slices are declared not self-contained":
    # `ct-mcr export --portable` rewrites the full container, while a split
    # recording is uploaded as its slices, which the export never touches.
    let folder = scratch / "mcr-sliced"
    writeSlicedMcrTraceFolder(folder)
    putEnv("CODETRACER_CT_MCR_CMD",
      writeStubExporter(scratch, "cp \"$IN\" \"$OUT\"\nexit 0"))
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000006", LangC, raMcr))
    checkDeclared(uploaded, expected = false)
    check "slice" in uploaded.line.reason
    # By the zip fallback: this stand-in does not speak sessions, so the
    # slices went up zipped, as one file.
    check uploaded.info.uploadSessionId.len == 0
    check bodiesSentTo("/upload-url").len == 1

  test "slices uploaded through a session are declared not self-contained":
    # The other road a split recording takes: a service that speaks the
    # upload-session protocol receives the slices one by one, and the
    # declaration has to arrive on the artifact that path returns.
    serviceSpeaksSessions = true
    let folder = scratch / "mcr-sliced-session"
    writeSlicedMcrTraceFolder(folder)
    putEnv("CODETRACER_CT_MCR_CMD",
      writeStubExporter(scratch, "cp \"$IN\" \"$OUT\"\nexit 0"))
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-00000000000a", LangC, raMcr))
    checkDeclared(uploaded, expected = false)
    check "slice" in uploaded.line.reason
    # Through the session, not the fallback...
    check uploaded.info.uploadSessionId == SessionId
    check bodiesSentTo("/upload-url").len == 0
    # ...whose frozen bodies the declaration left as they were.
    let opened = bodiesSentTo("/upload-session")
    check opened.len == 1
    for body in opened:
      checkpoint($body)
      check sortedKeys(body) == @FrozenUploadSessionKeys
    let finalized = bodiesSentTo("/finalize")
    check finalized.len == 1
    for body in finalized:
      checkpoint($body)
      check sortedKeys(body) == @FrozenFinalizeKeys

  test "an rr trace is declared self-contained, as rr packs every recording":
    let folder = scratch / "rr"
    createDir(folder / "rr")
    writeFile(folder / "rr" / "version", "85\n")
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000007", LangC, raRr))
    checkDeclared(uploaded, expected = true)

  test "a TTD trace is declared not self-contained":
    let folder = scratch / "ttd"
    createDir(folder)
    writeFile(folder / "prog01.run", "ttd bytes")
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000008", LangCpp, raTtd))
    checkDeclared(uploaded, expected = false)
    check "ttd" in uploaded.line.reason

  test "the declaration adds nothing to the recording's frozen request body":
    # The service is never told (`sentToService` above); this is the half a
    # result line cannot vouch for: what actually crossed the socket.
    let folder = scratch / "mcr-wire"
    writeMcrTraceFolder(folder)
    let uploaded = upload(traceFor(folder,
      "01949fcc-7d92-7e9c-aaaa-000000000009", LangC, raMcr))
    check uploaded.info.exitCode == 0
    let bodies = bodiesSentTo("/upload-url")
    check bodies.len == 1
    for body in bodies:
      checkpoint($body)
      check body.kind == JObject
      check sortedKeys(body) == @FrozenUploadUrlKeys
