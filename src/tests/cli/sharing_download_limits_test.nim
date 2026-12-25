## src/tests/cli/sharing_download_limits_test.nim
##
## The sharing transfer (`file_transfer`, used by `artifact_store` for
## `ct upload` and `ct download`) and its API client follow the same rules as
## `ct ci download`:
##
## * a presigned URL is used only when it is `https://`, or `http://` to a
##   loopback host (`bounded_http.downloadUrlProblem`);
## * no redirect is followed, by the transfer or by the bearer-token API
##   client;
## * a download is streamed into a new temporary file beside its destination,
##   is limited in size, and is moved into place only once complete;
## * an upload reads only the status line and headers of the answer; a
##   status other than 2xx, also one of 600 or more, and a status line that
##   holds no status are a failed upload; and
## * `ct download` keeps the archive in a folder of its own with a name
##   nobody can guess (`bounded_http.newPrivateTempDir`), which is removed
##   when the work in it raises (`bounded_http.removingOnRaise`).
##
## Every case runs against a real loopback server (raw_http_fixture.nim).

import std/[algorithm, os, strutils, unittest]

import ../../ct/online_sharing/[api_client, file_transfer]
import ../../ct/utilities/bounded_http
import raw_http_fixture

const BigLen = 3 * 1024 * 1024 + 5

proc bodyOf(n: int): string =
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char(ord('a') + (i mod 26))

proc route(path: string): string {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let base = "http://127.0.0.1:" & $fixturePort()
    let q = path.find("?n=")
    let n = if q < 0: 0 else: parseInt(path[q + 3 .. ^1])
    if path.startsWith("/cl?"):
      return rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n))
    if path.startsWith("/close?"):
      return rawResponse("200 OK", [("Connection", "close")], bodyOf(n))
    case path
    of "/blob":
      return rawResponse("200 OK", [("Content-Length", "4")], "BLOB")
    of "/to-blob":
      return rawResponse("302 Found", [("Location", base & "/blob"),
                                       ("Content-Length", "0")], "")
    of "/to-file":
      return rawResponse("302 Found", [("Location", "file:///etc/passwd"),
                                       ("Content-Length", "0")], "")
    of "/put-ok":
      return rawResponse("200 OK", [("ETag", "\"etag-1\""),
                                    ("Content-Length", "0")], "")
    of "/put-700":
      return "HTTP/1.1 700 Unheard Of\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    of "/put-garbled":
      return "HTTP/1.1 2x0 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    of "/put-huge":
      # Declares 3 GiB and sends 4 bytes: an upload that read the body would
      # wait for the rest and fail when the connection closes.
      return rawResponse("200 OK", [("ETag", "\"etag-2\""),
                                    ("Content-Length", "3221225472")], "ONLY")
    of "/put-redirect":
      return rawResponse("307 Temporary Redirect",
                         [("Location", base & "/put-ok"), ("Content-Length", "0")], "")
    of "/api/v1/tenants":
      return rawResponse("302 Found", [("Location", base & "/elsewhere/tenants"),
                                       ("Content-Length", "0")], "")
    else:
      return rawResponse("404 Not Found", [("Content-Length", "0")], "")

proc listTree(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir, pcLinkToDir},
                      relative = true):
    result.add(p)
  result.sort()

let root = getTempDir() / "ct_sharing_download_limits_" & $getCurrentProcessId()
fixtureRoute = route
startFixture()

proc refused(url: string, maxBytes = DefaultMaxDownloadBytes): string =
  ## The message `downloadToFile` raises for `url`, or "" when it saved.
  try:
    downloadToFile(url, root / "dl" / "artifact.zip", maxBytes)
    ""
  except IOError as e:
    e.msg
  except CatchableError as e:
    "not an IOError: " & e.msg

suite "downloadToFile":
  setup:
    removeDir(root)
    createDir(root / "dl")
    resetFixtureHits()

  teardown:
    removeDir(root)

  test "a direct download is saved (the fixture serves the body)":
    check refused(fixtureUrl("/blob")) == ""
    check readFile(root / "dl" / "artifact.zip") == "BLOB"
    check listTree(root / "dl") == @["artifact.zip"]

  test "a redirect is not followed and nothing is saved":
    check "Refusing to follow a redirect (HTTP 302)" in refused(fixtureUrl("/to-blob"))
    check "Refusing to follow a redirect (HTTP 302)" in refused(fixtureUrl("/to-file"))
    check fixtureHits("/blob") == 0
    check listTree(root / "dl").len == 0

  test "a URL that is not https (http only for loopback) is refused unfetched":
    check "must use https" in refused("http://example.com/artifact.zip")
    check "has no host" in refused("file:///etc/passwd")
    check "must use https" in refused("ftp://127.0.0.1/artifact.zip")
    check listTree(root / "dl").len == 0

  test "just under and at the limit is saved, over it leaves no file":
    check refused(fixtureUrl("/cl?n=100"), 101) == ""
    check refused(fixtureUrl("/cl?n=100"), 100) == ""
    check getFileSize(root / "dl" / "artifact.zip") == 100
    removeFile(root / "dl" / "artifact.zip")
    check "declares 100" in refused(fixtureUrl("/cl?n=100"), 99)
    check listTree(root / "dl").len == 0

  test "a large body without a length stops at the limit and leaves no file":
    check "larger than its limit" in refused(fixtureUrl("/close?n=" & $BigLen), 1024 * 1024)
    check listTree(root / "dl").len == 0
    check refused(fixtureUrl("/close?n=" & $BigLen), BigLen.int64) == ""
    check getFileSize(root / "dl" / "artifact.zip") == BigLen

  test "a refused download leaves a file already at the destination alone":
    writeFile(root / "dl" / "artifact.zip", "OLD")
    check "declares 100" in refused(fixtureUrl("/cl?n=100"), 50)
    check "Refusing to follow a redirect (HTTP 302)" in refused(fixtureUrl("/to-blob"))
    check readFile(root / "dl" / "artifact.zip") == "OLD"
    check listTree(root / "dl") == @["artifact.zip"]

proc putRefused(url: string): string =
  ## The message `putBytes` raises for `url`, or "" when the upload went
  ## through.
  try:
    discard putBytes(url, "PART")
    ""
  except IOError as e:
    e.msg
  except CatchableError as e:
    "not an IOError: " & e.msg

suite "putBytes":
  setup:
    resetFixtureHits()

  test "an upload to a checked URL returns the ETag":
    check putBytes(fixtureUrl("/put-ok"), "PART") == "etag-1"

  test "a redirect is not followed":
    check "status 307" in putRefused(fixtureUrl("/put-redirect"))
    check fixtureHits("/put-redirect") == 1
    check fixtureHits("/put-ok") == 0

  test "a URL that is not https (http only for loopback) is refused unsent":
    check "Refusing to upload" in putRefused("http://example.com/part")
    check "Refusing to upload" in putRefused("file:///tmp/part")

  test "a status of 600 or more, or a garbled status line, is a failed upload":
    check putRefused(fixtureUrl("/put-700")) == "Upload failed with status 700 Unheard Of"
    check "Upload failed: the server sent an invalid status line" in
      putRefused(fixtureUrl("/put-garbled"))

  test "the answer's body is not read, so its size does not matter":
    check putBytes(fixtureUrl("/put-huge"), "PART") == "etag-2"
    check fixtureHits("/put-huge") == 1

suite "the sharing API client":
  setup:
    resetFixtureHits()

  test "follows no redirect, so the bearer token goes nowhere else":
    var client = initApiClient(fixtureUrl(""))
    defer: client.close()
    var status = 0
    try:
      discard getTenants(client, "bearer-token-for-the-test")
    except ApiError as e:
      status = e.status
    check status == 302
    check fixtureHits("/api/v1/tenants") == 1
    check fixtureHits("/elsewhere/tenants") == 0

suite "newPrivateTempDir":
  test "makes a new folder only its owner can enter, with an unguessable name":
    let a = newPrivateTempDir("ct-download-")
    let b = newPrivateTempDir("ct-download-")
    defer:
      removeDir(a)
      removeDir(b)
    check a != b
    check dirExists(a) and dirExists(b)
    check a.parentDir == getTempDir().strip(leading = false, chars = {'/'})
    let c = newPrivateTempDir("ct-x-", root / "made" / "here")
    check c.parentDir == root / "made" / "here"
    removeDir(root)
    check a.extractFilename.startsWith("ct-download-")
    check a.extractFilename.len > "ct-download-".len + 5
    when defined(posix):
      check getFilePermissions(a) == {fpUserRead, fpUserWrite, fpUserExec}
    check listTree(a).len == 0

  test "removingOnRaise removes the folder when the work in it raises, and only then":
    let failed = newPrivateTempDir("ct-download-", root)
    var msg = ""
    try:
      removingOnRaise(failed):
        writeFile(failed / "artifact.zip", "PART")
        raise newException(IOError, "the download broke off")
    except IOError as e:
      msg = e.msg
    check msg == "the download broke off"
    check not dirExists(failed)
    let kept = newPrivateTempDir("ct-download-", root)
    removingOnRaise(kept):
      writeFile(kept / "artifact.zip", "WHOLE")
    check readFile(kept / "artifact.zip") == "WHOLE"
    removeDir(root)

  test "shut down the fixture server":
    stopFixture()
