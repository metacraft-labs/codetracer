## src/tests/cli/ci_download_size_limit_test.nim
##
## A download is streamed to a temporary file with a byte limit and never held
## in memory as a whole.
##
## `bounded_http.streamDownload` hands a body to its sink in chunks of at most
## `DownloadChunkBytes`, refuses a declared `Content-Length` above the limit
## before reading any of the body, and stops a chunked or close-delimited body
## as soon as it would pass the limit. `ct ci download` limits a trace to the
## size the server declared for it, and leaves no file behind when the limit
## is passed.
##
## Every case runs against a real loopback server (raw_http_fixture.nim) that
## sends the exact framing under test.

import std/[algorithm, json, options, os, strutils, times, unittest]

import ../../ct/online_sharing/api_client
import ../../ct/utilities/bounded_http
import ../../ct/ci/[mcl_credentials, ci_api_client, ci_commands]
import raw_http_fixture

const
  Jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEifQ.sig"
  RunId = "aaaa0002-0000-0000-0000-000000000048"
  TracePrefix = "/api/v1/ci/runs/" & RunId & "/traces/"
  TraceBytes = "TRACE_BYTES_12345"
  # sha256("TRACE_BYTES_12345"), computed independently with `sha256sum`.
  TraceSha256 = "bc2f56c53b285a3318da2dd5d453179f27285321860b52b8cccc708d71abe4f9"
  BigLen = 3 * 1024 * 1024 + 17

proc bodyOf(n: int): string =
  ## `n` bytes of a fixed, position-dependent pattern.
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char(ord('a') + (i mod 26))

proc queryN(path: string): int =
  let q = path.find("?n=")
  if q < 0: 0 else: parseInt(path[q + 3 .. ^1])

proc route(path: string): string {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let n = queryN(path)
    if path.startsWith("/cl?"):           # an honest Content-Length
      return rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n))
    if path.startsWith("/chunked?"):      # chunked: 7-byte chunks, or 100 KB ones for large bodies
      var parts: seq[string] = @[]
      let b = bodyOf(n)
      let step = if n <= 1000: 7 else: 100_000
      var i = 0
      while i < b.len:
        parts.add(b[i ..< min(i + step, b.len)])
        i += step
      return rawResponse("200 OK", [("Transfer-Encoding", "chunked")], chunkedBody(parts))
    if path.startsWith("/close?"):        # ends when the connection closes
      return rawResponse("200 OK", [("Connection", "close")], bodyOf(n))
    if path.startsWith("/drip?"):         # n bytes, one every 20 ms
      return dripped(rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n)), 20)
    if path.startsWith("/drip-close?"):   # the same, ending when the connection closes
      return dripped(rawResponse("200 OK", [("Connection", "close")], bodyOf(n)), 20)
    if path.startsWith("/short?"):        # declares n, sends n div 2
      return rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n div 2))
    if path == "/status-700":
      return "HTTP/1.1 700 Unheard Of\r\nContent-Length: 0\r\n\r\n"
    if path == "/status-short":
      return "HTTP/1.1 2\r\nContent-Length: 0\r\n\r\n"
    if path == "/two-codings":
      return rawResponse("200 OK", [("Transfer-Encoding", "chunked"),
                                    ("Transfer-Encoding", "gzip")], chunkedBody(["abc"]))
    if path == "/two-lengths":
      return rawResponse("200 OK", [("Content-Length", "3"),
                                    ("Content-Length", "300")], "abc")
    if path == "/blob":
      return rawResponse("200 OK", [("Content-Length", $TraceBytes.len)], TraceBytes)
    if path.startsWith(TracePrefix) and path.endsWith("/download-url"):
      let traceId = path[TracePrefix.len ..< path.len - "/download-url".len]
      let declared =
        case traceId
        of "t-under": TraceBytes.len + 1
        of "t-exact": TraceBytes.len
        of "t-over": TraceBytes.len - 1
        else: 0
      let meta = $(%*{
        "traceId": traceId, "runId": RunId, "fileName": traceId & ".trace",
        "sizeBytes": declared, "contentHash": "sha256:" & TraceSha256,
        "downloadUrl": "http://127.0.0.1:" & $fixturePort() & "/blob",
        "expiresAt": "2026-12-17T11:00:00Z"})
      return rawResponse("200 OK", [("Content-Type", "application/json"),
                                    ("Content-Length", $meta.len)], meta)
    rawResponse("404 Not Found", [("Content-Length", "2")], "{}")

type Received = object
  bytes: string
  chunks: int
  largestChunk: int

proc fetch(path: string, limit: int64, got: var Received): string =
  ## Streams `path` with `limit` and returns "" when the whole body was
  ## passed on, or the name of the refusal (`$drTooLarge`, ...). No refusal
  ## stands for success, so a case cannot pass on a refusal it is not about.
  var r = Received()
  try:
    let n = streamDownload(fixtureUrl(path), limit, proc (chunk: string) =
      r.bytes.add(chunk)
      inc r.chunks
      r.largestChunk = max(r.largestChunk, chunk.len))
    doAssert n == r.bytes.len.int64
    result = ""
  except DownloadRefused as e:
    result = $e.refusal
  got = r

proc listTree(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir},
                      relative = true):
    result.add(p)
  result.sort()

suite "streamDownload enforces its byte limit":
  fixtureRoute = route
  startFixture()

  for framing in ["cl", "chunked", "close"]:
    test framing & ": a body just under, at and over the limit":
      var got: Received
      check fetch("/" & framing & "?n=100", 101, got) == ""
      check got.bytes == bodyOf(100)
      check fetch("/" & framing & "?n=100", 100, got) == ""
      check got.bytes == bodyOf(100)
      check fetch("/" & framing & "?n=100", 99, got) == $drTooLarge
      check got.bytes.len <= 99
      check fetch("/" & framing & "?n=0", 0, got) == ""
      check got.bytes.len == 0

    test framing & ": a large body is passed on in bounded chunks and stopped at the limit":
      var got: Received
      check fetch("/" & framing & "?n=" & $BigLen, BigLen.int64, got) == ""
      check got.bytes == bodyOf(BigLen)
      check got.chunks > 1
      check got.largestChunk <= DownloadChunkBytes
      check fetch("/" & framing & "?n=" & $BigLen, 1024 * 1024, got) == $drTooLarge
      check got.bytes.len <= 1024 * 1024

  test "close: a body without a length is counted as it streams and stopped at the limit":
    # No declared length and no chunk sizes: only the running total can stop
    # it. The limit is not a multiple of the chunk size.
    var got: Received
    check fetch("/close?n=200000", 100_001, got) == $drTooLarge
    check got.bytes.len <= 100_001
    check got.bytes == bodyOf(200_000)[0 ..< got.bytes.len]
    check fetch("/close?n=100001", 100_001, got) == ""
    check got.bytes == bodyOf(100_001)

  test "a declared Content-Length over the limit is refused before the body is read":
    var got: Received
    check fetch("/cl?n=" & $BigLen, 10, got) == $drTooLarge
    check got.bytes.len == 0
    check got.chunks == 0

  test "a body still coming at the download's deadline is refused, however steadily it comes":
    # 1000 bytes at one per 20 ms take 20 s, well within the 120 s read
    # timeout: only the deadline (400 ms) can stop them before they end.
    for path in ["/drip?n=1000", "/drip-close?n=1000"]:
      var got = ""
      var refusal = ""
      let t0 = epochTime()
      let sink = proc (chunk: string) = got.add(chunk)
      try:
        discard streamDownload(fixtureUrl(path), 10_000, sink, deadlineMs = 400)
      except DownloadRefused as e:
        refusal = $e.refusal
      check refusal == $drTimeout
      check epochTime() - t0 < 5.0
      check got.len < 1000
    # The same slow body with time to spare is passed on whole.
    var whole = ""
    let sink = proc (chunk: string) = whole.add(chunk)
    discard streamDownload(fixtureUrl("/drip?n=5"), 100, sink, deadlineMs = 10_000)
    check whole == bodyOf(5)
    check DefaultDownloadDeadlineMs == 2 * 60 * 60 * 1000

  test "a body shorter than its Content-Length is refused":
    var got: Received
    check fetch("/short?n=1000", 10_000, got) == $drTruncated

  test "a malformed answer is refused, not a crash":
    var got: Received
    check fetch("/status-700", 100, got) == $drStatus
    check fetch("/status-short", 100, got) == $drProtocol
    check fetch("/two-codings", 100, got) == $drProtocol
    check fetch("/two-lengths", 1000, got) == $drProtocol
    check got.bytes.len == 0

  test "a URL with whitespace, a control character or a bad port is refused unfetched":
    for url in [fixtureUrl("/blob\nX-Injected: 1"), fixtureUrl("/blob x"),
                "http://127.0.0.1:99999/blob", "http://127.0.0.1:0/blob",
                "http://127.0.0.1:8x/blob", "http://user:pw@127.0.0.1/blob",
                "https:///blob"]:
      check downloadUrlProblem(url).len > 0
      var refusal = drStatus
      try:
        discard streamDownload(url, 100, proc (chunk: string) = discard)
      except DownloadRefused as e:
        refusal = e.refusal
      check refusal == drUrl
    check downloadUrlProblem(fixtureUrl("/blob")) == ""
    check downloadUrlProblem("https://example.com:8443/blob") == ""

suite "ct ci download keeps a trace within its size limit":
  let root = getTempDir() / "ct_ci_download_limit_" & $getCurrentProcessId()
  let work = root / "work"
  let origDir = getCurrentDir()
  var auth: MclAuthResolution
  fixtureRoute = route
  startFixture()

  setup:
    removeDir(root)
    createDir(work)
    setCurrentDir(work)
    auth = MclAuthResolution(authenticated: true, token: Jwt, source: masMclEnv,
                             profile: "default", baseUrl: fixtureUrl(""),
                             org: "acme")

  teardown:
    setCurrentDir(origDir)
    removeDir(root)

  proc download(traceId: string): int =
    ciDownloadCommand(auth, RunId, traceId, none(string), false, asJson = true)

  proc libDownload(path: string, maxBytes: int64, hash: string): string =
    ## The error code `downloadFromUrl` raises, or "saved".
    var client = initApiClient(fixtureUrl(""))
    defer: client.close()
    try:
      downloadFromUrl(client, fixtureUrl(path), work / "lib.trace", hash,
                      maxBytes = maxBytes)
      "saved"
    except CIApiError as e:
      e.errorCode

  test "a trace no larger than its declared size is saved":
    check download("t-under") == 0
    check readFile(work / "t-under.trace") == TraceBytes
    check download("t-exact") == 0
    check readFile(work / "t-exact.trace") == TraceBytes

  test "a trace larger than its declared size is refused and leaves no file":
    check download("t-over") != 0
    check listTree(work).len == 0

  test "downloadFromUrl: just under and at the limit saves, over it leaves no file":
    let h = "sha256:" & TraceSha256
    check libDownload("/blob", TraceBytes.len.int64 + 1, h) == "saved"
    check readFile(work / "lib.trace") == TraceBytes
    removeFile(work / "lib.trace")
    check libDownload("/blob", TraceBytes.len.int64, h) == "saved"
    removeFile(work / "lib.trace")
    check libDownload("/blob", TraceBytes.len.int64 - 1, h) == "download_too_large"
    check listTree(work).len == 0

  test "a large close-delimited body over the limit leaves no file, not even a temporary one":
    # The hash is irrelevant: the limit stops the download first.
    check libDownload("/close?n=" & $BigLen, 1024 * 1024,
                      "sha256:" & TraceSha256) == "download_too_large"
    check listTree(work).len == 0

  test "shut down the fixture server":
    stopFixture()
