## src/tests/cli/ci_download_redirect_test.nim
##
## `ct ci download` follows no redirect from a trace's download URL.
##
## The download URL comes from the server's `download-url` answer and is
## checked before it is fetched (https, or http on loopback only). A redirect
## names a second URL that nothing checked, so a 3xx answer is refused with
## `download_redirect_refused`, nothing is written, and the redirect target is
## never requested.
##
## The suites run against a real loopback server (raw_http_fixture.nim) and
## the real `ct ci download` code path (`ciDownloadCommand`, `downloadFromUrl`).

import std/[algorithm, json, options, os, strutils, unittest]

import ../../ct/online_sharing/api_client
import ../../ct/ci/[mcl_credentials, ci_api_client, ci_commands]
import raw_http_fixture

const
  Jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEifQ.sig"
  RunId = "aaaa0002-0000-0000-0000-000000000047"
  TraceBytes = "TRACE_BYTES_12345"
  # sha256("TRACE_BYTES_12345"), computed independently with `sha256sum`.
  TraceSha256 = "bc2f56c53b285a3318da2dd5d453179f27285321860b52b8cccc708d71abe4f9"
  TracePrefix = "/api/v1/ci/runs/" & RunId & "/traces/"

proc json200(body: JsonNode): string =
  let b = $body
  rawResponse("200 OK", [("Content-Type", "application/json"),
                         ("Content-Length", $b.len)], b)

proc redirect(status, location: string): string =
  rawResponse(status, [("Location", location), ("Content-Length", "0")], "")

proc route(path: string): string {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let base = "http://127.0.0.1:" & $fixturePort()
    if path == "/blob":
      return rawResponse("200 OK", [("Content-Length", $TraceBytes.len)], TraceBytes)
    if path.startsWith("/redirect/"):
      case path["/redirect/".len .. ^1]
      of "loopback": return redirect("302 Found", base & "/blob")
      of "temporary": return redirect("307 Temporary Redirect", base & "/blob")
      of "permanent": return redirect("301 Moved Permanently", base & "/blob")
      of "http-remote": return redirect("302 Found", "http://example.invalid/blob")
      of "file": return redirect("302 Found", "file:///etc/passwd")
      else: discard
    if path.startsWith(TracePrefix) and path.endsWith("/download-url"):
      let traceId = path[TracePrefix.len ..< path.len - "/download-url".len]
      let url =
        if traceId == "t-direct": base & "/blob"
        else: base & "/redirect/" & traceId
      return json200(%*{
        "traceId": traceId, "runId": RunId, "fileName": traceId & ".trace",
        "sizeBytes": TraceBytes.len, "contentHash": "sha256:" & TraceSha256,
        "downloadUrl": url, "expiresAt": "2026-12-17T11:00:00Z"})
    rawResponse("404 Not Found", [("Content-Length", "2")], "{}")

proc listTree(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir},
                      relative = true):
    result.add(p)
  result.sort()

suite "ct ci download does not follow redirects":
  let root = getTempDir() / "ct_ci_download_redirect_" & $getCurrentProcessId()
  let work = root / "work"
  let origDir = getCurrentDir()
  var auth: MclAuthResolution
  fixtureRoute = route
  startFixture()

  setup:
    removeDir(root)
    createDir(work)
    setCurrentDir(work)
    resetFixtureHits()
    auth = MclAuthResolution(authenticated: true, token: Jwt, source: masMclEnv,
                             profile: "default", baseUrl: fixtureUrl(""),
                             org: "acme")

  teardown:
    setCurrentDir(origDir)
    removeDir(root)

  proc download(traceId: string): int =
    ciDownloadCommand(auth, RunId, traceId, none(string), false, asJson = true)

  proc refusalCode(kind: string): string =
    ## The error code `downloadFromUrl` raises for `/redirect/<kind>`.
    var client = initApiClient(fixtureUrl(""))
    defer: client.close()
    try:
      downloadFromUrl(client, fixtureUrl("/redirect/" & kind),
                      work / ("lib-" & kind & ".trace"), "sha256:" & TraceSha256)
      return "downloaded"
    except CIApiError as e:
      return e.errorCode

  test "a direct download still works (the fixture serves the trace)":
    check download("t-direct") == 0
    check readFile(work / "t-direct.trace") == TraceBytes
    check fixtureHits("/blob") == 1

  for kind in ["loopback", "temporary", "permanent"]:
    test "a " & kind & " redirect to a loopback URL that would succeed is not followed":
      check download(kind) != 0
      check listTree(work).len == 0
      check fixtureHits("/redirect/" & kind) == 1
      check fixtureHits("/blob") == 0
      check refusalCode(kind) == "download_redirect_refused"
      check listTree(work).len == 0
      check fixtureHits("/blob") == 0

  test "a redirect to plain http on another host is refused":
    check download("http-remote") != 0
    check refusalCode("http-remote") == "download_redirect_refused"
    check listTree(work).len == 0

  test "a redirect to a file URL is refused and copies nothing":
    check download("file") != 0
    check refusalCode("file") == "download_redirect_refused"
    check listTree(work).len == 0

  test "shut down the fixture server":
    stopFixture()
