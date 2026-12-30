## src/tests/cli/credential_clients_test.nim
##
## The clients of `ct` that send a credential, each against a real loopback
## server (raw_http_fixture.nim):
##
## * the identity transport (`identity/http_transport`), which posts a
##   refresh token to an issuer: a redirect is the issuer's answer, returned
##   as it is, and the URL it names is never requested; any status comes
##   back as its number; an answer over `MaxIssuerAnswerBytes` and an
##   answer whose head never comes are a transport failure, within the
##   request's deadline;
## * the delete request of trace sharing (`online_sharing/delete`), whose
##   URL carries its credential: a redirect is a failed delete and is not
##   followed;
## * the review session's Agent Harbor transport (`review_session`): the
##   headers go with that one request, a redirect is returned as it is;
## * the storage reads of `ct host` (`trace/storage_fetch`): the token goes
##   only to the storage base URL's origin, a redirect is followed once,
##   without the token, and only to a URL `downloadUrlProblem` accepts, the
##   object is limited in size, and a failed read leaves no file; the private
##   folder an object is fetched into is removed when the fetch fails and
##   once the import returns or raises.

import std/[asyncdispatch, monotimes, os, strutils, times, unittest]

import nim_everywhere/http
import nim_everywhere/platform
import ../../ct/identity/http_transport
import ../../ct/online_sharing/delete
import ../../ct/review_session
import ../../ct/trace/storage_fetch
import raw_http_fixture

proc bodyOf(n: int): string =
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char(ord('a') + (i mod 26))

proc route(path: string): string {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    case path
    of "/token":
      return rawResponse("200 OK", [("Content-Type", "application/json"),
                                    ("Content-Length", "2")], "{}")
    of "/token-moved":
      return rawResponse("307 Temporary Redirect",
                         [("Location", fixtureUrl("/elsewhere")),
                          ("Content-Length", "0")], "")
    of "/token-big":
      let n = MaxIssuerAnswerBytes + 1
      return rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n))
    of "/token-700":
      return rawResponse("700 Unheard Of", [("Content-Length", "1")], "x")
    of "/silent":
      return silentFor(3000)
    of "/elsewhere":
      return rawResponse("200 OK", [("Content-Length", "9")], "elsewhere")
    of "/delete?ControlId=c-1":
      return rawResponse("200 OK", [("Content-Length", "0")], "")
    of "/delete-moved?ControlId=c-1":
      return rawResponse("302 Found", [("Location", fixtureUrl("/elsewhere")),
                                       ("Content-Length", "0")], "")
    of "/delete-refused?ControlId=c-1":
      return rawResponse("403 Forbidden", [("Content-Length", "0")], "")
    of "/harbor":
      return rawResponse("200 OK", [("Content-Length", "4")], "{\"\"}")
    of "/harbor-moved":
      return rawResponse("308 Permanent Redirect",
                         [("Location", fixtureUrl("/elsewhere")),
                          ("Content-Length", "0")], "")
    of "/obj":
      return rawResponse("200 OK", [("Content-Length", "12")], "OBJECT_BYTES")
    of "/obj-moved":
      # A relative Location, resolved against the storage URL.
      return rawResponse("302 Found", [("Location", "/blob"),
                                       ("Content-Length", "0")], "")
    of "/blob":
      return rawResponse("200 OK", [("Content-Length", "4")], "BLOB")
    of "/obj-twice":
      return rawResponse("302 Found", [("Location", fixtureUrl("/obj-moved")),
                                       ("Content-Length", "0")], "")
    of "/obj-away":
      return rawResponse("302 Found", [("Location", "http://storage.example/x"),
                                       ("Content-Length", "0")], "")
    of "/obj-404":
      return rawResponse("404 Not Found", [("Content-Length", "0")], "")
    of "/obj-700":
      return rawResponse("700 Unheard Of", [("Content-Length", "0")], "")
    of "/obj-big":
      return rawResponse("200 OK", [("Content-Length", "5000")], bodyOf(5000))
    else:
      return rawResponse("404 Not Found", [("Content-Length", "0")], "")

proc sentTo(path: string): string =
  fixtureLastRequest(path).toLowerAscii()

var fetchFolders: seq[string]   # the folders `fetchIntoPrivateFolder` gave
var importedBytes = ""

proc fetchMissing(dir: string): string =
  fetchFolders.add dir
  result = dir / "object.ct"
  fetchStorageUrlTo(fixtureUrl("/obj-404"), result, "object", fixtureUrl(""), "s-1")

proc fetchPresent(dir: string): string =
  fetchFolders.add dir
  result = dir / "object.ct"
  fetchStorageUrlTo(fixtureUrl("/obj"), result, "object", fixtureUrl(""), "s-1")

proc importCopy(path: string): string =
  importedBytes = readFile(path)
  "imported"

proc importFails(path: string): string =
  importedBytes = readFile(path)
  raise newException(ValueError, "the import failed")

suite "the clients that send a credential":
  fixtureRoute = route
  startFixture()
  let scratch = getTempDir() / "credential-clients-test-" & $getCurrentProcessId()
  createDir(scratch)

  setup:
    resetFixtureHits()

  test "identity: an issuer's answer comes back, its headers went with the request":
    let transport = newIssuerHttpTransport()
    let reply = waitFor transport(newRequest(hmPost, fixtureUrl("/token"),
      "grant_type=refresh_token&refresh_token=r-1",
      @[HttpHeader(name: "Content-Type", value: "application/x-www-form-urlencoded")]))
    check reply.status == 200
    check reply.body == "{}"
    check sentTo("/token").startsWith("post /token http/1.1")
    check "content-type: application/x-www-form-urlencoded" in sentTo("/token")

  test "identity: a redirect is returned as it is and its URL is never requested":
    let transport = newIssuerHttpTransport()
    let reply = waitFor transport(newRequest(hmPost, fixtureUrl("/token-moved"),
      "grant_type=refresh_token&refresh_token=r-1", @[]))
    check reply.status == 307
    check not isTransportFailure(reply)
    check fixtureHits("/token-moved") == 1
    check fixtureHits("/elsewhere") == 0

  test "identity: any status comes back as its number":
    let transport = newIssuerHttpTransport()
    let reply = waitFor transport(newRequest(hmGet, fixtureUrl("/token-700"), "", @[]))
    check reply.status == 700

  test "identity: an answer over its limit is a transport failure that names the limit":
    let transport = newIssuerHttpTransport()
    let reply = waitFor transport(newRequest(hmGet, fixtureUrl("/token-big"), "", @[]))
    check isTransportFailure(reply)
    check $MaxIssuerAnswerBytes in reply.body

  test "identity: an answer whose head never comes is a failure at the deadline":
    let transport = newIssuerHttpTransport(timeoutMs = 300)
    let started = getMonoTime()
    let reply = waitFor transport(newRequest(hmGet, fixtureUrl("/silent"), "", @[]))
    check isTransportFailure(reply)
    check "300 ms" in reply.body
    check (getMonoTime() - started).inMilliseconds < 2500

  test "delete: a 2xx answer is a delete, anything else is not, and no redirect is followed":
    requestRemoteDelete(fixtureUrl("/delete?ControlId=c-1"))
    check fixtureHits("/delete?ControlId=c-1") == 1
    expect ValueError:
      requestRemoteDelete(fixtureUrl("/delete-moved?ControlId=c-1"))
    check fixtureHits("/elsewhere") == 0
    expect ValueError:
      requestRemoteDelete(fixtureUrl("/delete-refused?ControlId=c-1"))

  test "Agent Harbor: headers go with the request, a redirect is returned as it is":
    let transport = harborHttpTransport()
    let reply = transport(newRequest(hmGet, fixtureUrl("/harbor"), "",
      @[HttpHeader(name: "Authorization", value: "Bearer h-1")]))
    check reply.status == 200
    check reply.body == "{\"\"}"
    check "authorization: bearer h-1" in sentTo("/harbor")
    let moved = transport(newRequest(hmGet, fixtureUrl("/harbor-moved"), "",
      @[HttpHeader(name: "Authorization", value: "Bearer h-1")]))
    check moved.status == 308
    check fixtureHits("/elsewhere") == 0

  test "storage: an object on the base URL's origin is fetched with the token":
    let path = scratch / "obj"
    fetchStorageUrlTo(fixtureUrl("/obj"), path, "object", fixtureUrl(""), "s-1")
    check readFile(path) == "OBJECT_BYTES"
    check "authorization: bearer s-1" in sentTo("/obj")

  test "storage: an object on another origin is fetched without the token":
    let path = scratch / "obj-other"
    fetchStorageUrlTo(fixtureUrl("/obj"), path, "object", "http://127.0.0.1:1", "s-1")
    check readFile(path) == "OBJECT_BYTES"
    check "authorization" notin sentTo("/obj")
    check urlOrigin("HTTPS://Storage.Example/x") == "https://storage.example:443"
    check urlOrigin("http://127.0.0.1:8080/x") == "http://127.0.0.1:8080"
    check urlOrigin("ftp://storage.example/x") == ""

  test "storage: a redirect is followed once, without the token":
    let path = scratch / "moved"
    fetchStorageUrlTo(fixtureUrl("/obj-moved"), path, "object", fixtureUrl(""), "s-1")
    check readFile(path) == "BLOB"
    check fixtureHits("/blob") == 1
    check "authorization" notin sentTo("/blob")

  test "storage: a second redirect, or one to a URL that is refused, leaves no file":
    let twice = scratch / "twice"
    expect ValueError:
      fetchStorageUrlTo(fixtureUrl("/obj-twice"), twice, "object", fixtureUrl(""), "s-1")
    check not fileExists(twice)
    check fixtureHits("/blob") == 0
    let away = scratch / "away"
    var message = ""
    try:
      fetchStorageUrlTo(fixtureUrl("/obj-away"), away, "object", fixtureUrl(""), "s-1")
    except ValueError as e:
      message = e.msg
    check "storage protocol error" in message
    check "Refusing to download" in message
    check not fileExists(away)

  test "storage: a status other than 200, also one of 600 or more, is a read failure":
    for p in ["/obj-404", "/obj-700"]:
      let path = scratch / p.strip(chars = {'/'})
      var message = ""
      try:
        fetchStorageUrlTo(fixtureUrl(p), path, "object", fixtureUrl(""), "s-1")
      except ValueError as e:
        message = e.msg
      check "storage read failed" in message
      check not fileExists(path)

  test "storage: an object over its limit is refused, naming the limit, and leaves no file":
    let path = scratch / "big"
    var message = ""
    try:
      fetchStorageUrlTo(fixtureUrl("/obj-big"), path, "object", fixtureUrl(""), "s-1",
                        maxBytes = 4999)
    except ValueError as e:
      message = e.msg
    check "4999" in message
    check not fileExists(path)

  test "storage: a fetch that fails removes its private folder, one that works keeps it":
    let parent = scratch / "folders"
    fetchFolders = @[]
    expect ValueError:
      discard fetchIntoPrivateFolder(fetchMissing, parent)
    check fetchFolders.len == 1
    check not dirExists(fetchFolders[0])
    let path = fetchIntoPrivateFolder(fetchPresent, parent)
    check fetchFolders.len == 2
    check fetchFolders[0] != fetchFolders[1]
    check fetchFolders[1].parentDir == parent
    check path.parentDir == fetchFolders[1]
    check readFile(path) == "OBJECT_BYTES"
    when defined(posix):
      check getFilePermissions(fetchFolders[1]) == {fpUserRead, fpUserWrite, fpUserExec}

  test "storage: the private folder is removed once the import returns, or raises":
    let parent = scratch / "imports"
    let kept = fetchIntoPrivateFolder(fetchPresent, parent)
    importedBytes = ""
    check importFromPrivateFolder(kept, importCopy) == "imported"
    check importedBytes == "OBJECT_BYTES"
    check not dirExists(kept.parentDir)
    let failing = fetchIntoPrivateFolder(fetchPresent, parent)
    importedBytes = ""
    expect ValueError:
      discard importFromPrivateFolder(failing, importFails)
    check importedBytes == "OBJECT_BYTES"
    check not dirExists(failing.parentDir)
    check dirExists(parent)

  test "storage: a file in any other folder is refused, and its folder is kept":
    let own = scratch / "own-folder"
    createDir(own)
    writeFile(own / "object.ct", "MINE")
    importedBytes = ""
    expect ValueError:
      discard importFromPrivateFolder(own / "object.ct", importCopy)
    check importedBytes == ""
    check readFile(own / "object.ct") == "MINE"

  test "shut down the fixture server":
    removeDir(scratch)
    stopFixture()
