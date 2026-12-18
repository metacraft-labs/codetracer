## src/tests/cli/ci_download_safety_test.nim
##
## Output-file handling for `ct ci download` and the on-disk hygiene of the
## CI run state file (`ci-run.json`).
##
## `ct ci download` writes bytes that a remote service describes: the trace's
## file name, its download URL and its content hash all come from the server's
## `download-url` response. These suites pin how the CLI treats that metadata:
##
## - server-supplied file names are reduced to a safe basename in the current
##   directory, falling back to `<traceId>.trace` when the name is unsuitable;
## - an existing output path is never overwritten (or followed, if it is a
##   symlink) unless `--force` is given, and `--force` replaces the path itself;
## - only `https://` download URLs are fetched (`http://` only on loopback);
## - the downloaded bytes must match the declared SHA-256 content hash, and
##   nothing is left on disk when they do not;
## - `ci-run.json` is written atomically with mode 0600 in a 0700 directory.
##
## The download suites run against a real loopback HTTP server
## (std/asynchttpserver in a background thread), so the real HTTP client,
## JSON parsing and file-system code paths are exercised end to end.

import std/[asynchttpserver, asyncdispatch, atomics, algorithm, httpclient, json, options,
            os, posix, strutils, unittest]

import ../../ct/online_sharing/api_client
import ../../ct/ci/[mcl_credentials, ci_api_client, ci_commands, ci_state]

const
  Jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEifQ.sig"
  RunId = "aaaa0002-0000-0000-0000-000000000046"
  TraceBytes = "TRACE_BYTES_12345"
  # sha256("TRACE_BYTES_12345"), computed independently with `sha256sum`.
  TraceSha256 = "bc2f56c53b285a3318da2dd5d453179f27285321860b52b8cccc708d71abe4f9"
  WrongSha256 = "0000000000000000000000000000000000000000000000000000000000000000"

var
  gPort: Atomic[int]
  gStop: Atomic[bool]

proc traceMeta(traceId, root: string, port: int): JsonNode =
  ## The server's `download-url` answer for each trace id used below.
  let blobUrl = "http://127.0.0.1:" & $port & "/blob/" & traceId
  var fileName = "good.trace"
  var hash = "sha256:" & TraceSha256
  var url = blobUrl
  case traceId
  of "t-dotdot": fileName = "../escape.txt"
  of "t-abs": fileName = root / "abs-target.txt"
  of "t-hidden": fileName = ".hidden"
  of "t-slash": fileName = "a/b"
  of "t-long": fileName = repeat('x', 300)
  of "t-empty": fileName = ""
  of "t-dot": fileName = "."
  of "t-valid": fileName = "good.trace"
  of "t-link": fileName = "link.trace"
  of "t-barehex": fileName = "bare.trace"; hash = TraceSha256.toUpperAscii()
  of ".bad-id": fileName = "../x"
  of "t-file": fileName = "copied.txt"; url = "file://" & root / "local-secret.txt"
  of "t-ftp": fileName = "ftp.trace"; url = "ftp://127.0.0.1/x"
  of "t-remote": fileName = "remote.trace"; url = "http://example.com/blob/t-remote"
  of "t-badhash": fileName = "badhash.trace"; hash = "sha256:" & WrongSha256
  of "t-nohash": fileName = "nohash.trace"; hash = ""
  of "t-md5": fileName = "md5.trace"; hash = "md5:0123456789abcdef0123456789abcdef"
  else: discard
  %*{
    "traceId": traceId, "runId": RunId,
    "fileName": fileName, "sizeBytes": TraceBytes.len,
    "contentHash": hash, "downloadUrl": url,
    "expiresAt": "2026-12-17T11:00:00Z",
  }

proc runServer(root: string) {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    proc cb(req: Request) {.async.} =
      let path = req.url.path
      let prefix = "/api/v1/ci/runs/" & RunId & "/traces/"
      if path == "/_shutdown":
        gStop.store(true)
        await req.respond(Http200, "ok")
      elif path.startsWith("/blob/"):
        await req.respond(Http200, TraceBytes)
      elif path.startsWith(prefix) and path.endsWith("/download-url"):
        if req.headers.getOrDefault("authorization") != "Bearer " & Jwt:
          await req.respond(Http401, "{}")
          return
        let traceId = path[prefix.len ..< path.len - "/download-url".len]
        await req.respond(Http200, $traceMeta(traceId, root, gPort.load()),
                          newHttpHeaders({"Content-Type": "application/json"}))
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

proc listTree(dir: string): seq[string] =
  ## Every entry under `dir` (relative), symlinks reported without following.
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir},
                      relative = true):
    result.add(p)
  result.sort()

proc isSymlink(path: string): bool =
  var st: Stat
  lstat(path.cstring, st) == 0 and S_ISLNK(st.st_mode)

proc modeOf(path: string): int =
  var st: Stat
  doAssert stat(path.cstring, st) == 0
  int(st.st_mode) and 0o777

suite "ct ci download output handling":
  let root = getTempDir() / "ct_ci_download_safety_" & $getCurrentProcessId()
  let work = root / "work"
  let origDir = getCurrentDir()
  var thr: Thread[string]
  var auth: MclAuthResolution

  setup:
    removeDir(root)
    createDir(work)
    writeFile(root / "local-secret.txt", "LOCAL_SECRET")
    setCurrentDir(work)
    if gPort.load() == 0:
      gStop.store(false)
      createThread(thr, runServer, root)
      for _ in 0 .. 200:
        if gPort.load() > 0: break
        sleep(10)
    auth = MclAuthResolution(authenticated: true, token: Jwt, source: masMclEnv,
                             profile: "default",
                             baseUrl: "http://127.0.0.1:" & $gPort.load(),
                             org: "acme")

  teardown:
    setCurrentDir(origDir)
    removeDir(root)

  proc download(traceId: string, output = none(string), force = false): int =
    ciDownloadCommand(auth, RunId, traceId, output, false, asJson = true,
                      force = force)

  proc outsideWork(): seq[string] =
    ## Entries under the scratch root other than the working directory and
    ## the fixtures the test itself created there.
    for p in listTree(root):
      if p == "work" or p.startsWith("work" & DirSep) or
         p in ["local-secret.txt", "outside.txt"]:
        continue
      result.add(p)

  test "a valid server-supplied file name is used as a basename in the cwd":
    check download("t-valid") == 0
    check readFile(work / "good.trace") == TraceBytes
    check listTree(work) == @["good.trace"]

  for (traceId, label) in [("t-dotdot", "a parent-relative name"),
                           ("t-abs", "an absolute path"),
                           ("t-hidden", "a dot-file name"),
                           ("t-slash", "a name with a directory separator"),
                           ("t-long", "an over-long name"),
                           ("t-dot", "the name '.'"),
                           ("t-empty", "an empty name")]:
    test "server-supplied file names are reduced to a safe basename: " & label:
      check download(traceId) == 0
      check listTree(work) == @[traceId & ".trace"]
      check readFile(work / (traceId & ".trace")) == TraceBytes
      check outsideWork().len == 0

  test "an unsuitable file name with an unsuitable trace id is refused":
    check download(".bad-id") != 0
    check listTree(work).len == 0
    check outsideWork().len == 0

  test "a user-supplied -o path is used as given":
    createDir(root / "chosen")
    check download("t-dotdot", some(root / "chosen" / "mine.bin")) == 0
    check readFile(root / "chosen" / "mine.bin") == TraceBytes
    check listTree(work).len == 0

  test "an existing output file is not overwritten without --force":
    writeFile(work / "good.trace", "OLD")
    check download("t-valid") != 0
    check readFile(work / "good.trace") == "OLD"
    check listTree(work) == @["good.trace"]
    writeFile(work / "mine.bin", "OLD")
    check download("t-valid", some(work / "mine.bin")) != 0
    check readFile(work / "mine.bin") == "OLD"

  test "--force replaces an existing output file":
    writeFile(work / "good.trace", "OLD")
    check download("t-valid", force = true) == 0
    check readFile(work / "good.trace") == TraceBytes
    check listTree(work) == @["good.trace"]

  test "a symlink at the output path is not followed":
    writeFile(root / "outside.txt", "OUTSIDE")
    createSymlink(root / "outside.txt", work / "link.trace")
    check download("t-link") != 0
    check readFile(root / "outside.txt") == "OUTSIDE"
    check isSymlink(work / "link.trace")
    # A dangling symlink is refused as well rather than created through.
    createSymlink(root / "dangling-target.txt", work / "dangling.bin")
    check download("t-valid", some(work / "dangling.bin")) != 0
    check not fileExists(root / "dangling-target.txt")

  test "--force replaces a symlink itself, leaving its target unchanged":
    writeFile(root / "outside.txt", "OUTSIDE")
    createSymlink(root / "outside.txt", work / "link.trace")
    check download("t-link", force = true) == 0
    check readFile(root / "outside.txt") == "OUTSIDE"
    check not isSymlink(work / "link.trace")
    check readFile(work / "link.trace") == TraceBytes

  test "non-http(s) download URLs are refused":
    check download("t-file") != 0
    check download("t-ftp") != 0
    check listTree(work).len == 0

  test "a plain-http download URL to a non-loopback host is refused":
    check download("t-remote") != 0
    check listTree(work).len == 0
    for bad in ["http://example.com/blob/x", "http://10.0.0.1/x",
                "http://127.0.0.1.example.com/x", "http://127.0.0.1@example.com/x",
                "https:///x", ""]:
      var refused = false
      try:
        validateDownloadUrl(bad)
      except CIApiError as e:
        refused = e.errorCode == "unsupported_download_scheme"
      check refused
    for good in ["https://bucket.example.com/k?X-Amz-Signature=x",
                 "http://127.0.0.1:9000/k", "http://localhost/k", "http://[::1]:9000/k"]:
      validateDownloadUrl(good)

  test "a content hash mismatch is refused and leaves no file behind":
    check download("t-badhash") != 0
    check listTree(work).len == 0
    check download("t-badhash", some(work / "chosen.bin"), force = true) != 0
    check listTree(work).len == 0

  test "a missing or unsupported content hash is refused":
    check download("t-nohash") != 0
    check download("t-md5") != 0
    check listTree(work).len == 0

  test "a bare hex content hash is accepted case-insensitively":
    check download("t-barehex") == 0
    check readFile(work / "bare.trace") == TraceBytes

  test "shut down fixture server":
    gStop.store(true)
    try:
      var c = initApiClient("http://127.0.0.1:" & $gPort.load())
      discard c.httpClient.get("http://127.0.0.1:" & $gPort.load() & "/_shutdown")
      c.close()
    except CatchableError:
      discard
    joinThread(thr)

suite "ci-run.json state file hygiene":
  let root = getTempDir() / "ct_ci_state_hygiene_" & $getCurrentProcessId()
  let state = CIRunState(runId: RunId, tenantId: "t", baseUrl: "http://x",
                         token: "secret-token", sequenceCounter: 7)

  setup:
    removeDir(root)
    createDir(root)
    putEnv("CODETRACER_STATE_DIR", root / "state")

  teardown:
    delEnv("CODETRACER_STATE_DIR")
    removeDir(root)

  test "the state directory is created 0700 and the file written 0600":
    saveState(state)
    check modeOf(root / "state") == 0o700
    check modeOf(root / "state" / "ci-run.json") == 0o600
    check loadState().token == "secret-token"
    check listTree(root / "state") == @["ci-run.json"]

  test "an existing state file is replaced atomically, not rewritten in place":
    saveState(state)
    var before: Stat
    check stat((root / "state" / "ci-run.json").cstring, before) == 0
    var next = state
    next.sequenceCounter = 8
    saveState(next)
    var after: Stat
    check stat((root / "state" / "ci-run.json").cstring, after) == 0
    # A rename-into-place gives the path a new inode; an in-place rewrite
    # (truncate + write) would keep the old one.
    check before.st_ino != after.st_ino
    check modeOf(root / "state" / "ci-run.json") == 0o600
    check loadState().sequenceCounter == 8
    check listTree(root / "state") == @["ci-run.json"]

  test "a symlink at the state file path is replaced, not written through":
    createDir(root / "state")
    writeFile(root / "elsewhere.json", "UNCHANGED")
    createSymlink(root / "elsewhere.json", root / "state" / "ci-run.json")
    saveState(state)
    check readFile(root / "elsewhere.json") == "UNCHANGED"
    check not isSymlink(root / "state" / "ci-run.json")
    check modeOf(root / "state" / "ci-run.json") == 0o600

  test "an existing world-readable state directory becomes 0700 on save":
    createDir(root / "state")
    setFilePermissions(root / "state",
                       {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
                        fpGroupExec, fpOthersRead, fpOthersExec})
    check modeOf(root / "state") == 0o755
    saveState(state)
    check modeOf(root / "state") == 0o700

  test "a previously world-readable state file becomes 0600 on save":
    createDir(root / "state")
    writeFile(root / "state" / "ci-run.json", "{}")
    setFilePermissions(root / "state" / "ci-run.json",
                       {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    saveState(state)
    check modeOf(root / "state" / "ci-run.json") == 0o600
