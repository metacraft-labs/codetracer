## src/tests/cli/bounded_request_test.nim
##
## `bounded_http.boundedRequest`, the one exchange the HTTP clients of `ct`
## share:
##
## * it follows no redirect: a 3xx answer is returned as it is, and the URL
##   it names is never requested;
## * it reads the status with `statusCodeOf`, so a code of 600 or more is
##   returned as a number and a status line without one is refused;
## * the body of a 2xx answer is limited by the caller (a refusal names the
##   limit), whatever its framing, and can go to a sink instead of memory;
## * of any other answer only the first `MaxErrorTextBytes` are read;
## * a body still coming at the deadline is refused;
## * the method, the request body and the headers go out as given, on that
##   one request;
## * `boundedRequestAsync` keeps the same rules on the event loop, and its
##   deadline also covers an answer whose head never comes.
##
## Every case runs against a real loopback server (raw_http_fixture.nim) that
## sends the exact framing under test.

import std/[asyncdispatch, httpclient, monotimes, net, strutils, times, unittest]

import ../../ct/utilities/bounded_http
import raw_http_fixture

const Big = 300_000

proc bodyOf(n: int): string =
  ## `n` bytes of a fixed, position-dependent pattern.
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char(ord('a') + (i mod 26))

proc chunked(n, step: int): string =
  var parts: seq[string] = @[]
  let b = bodyOf(n)
  var i = 0
  while i < b.len:
    parts.add(b[i ..< min(i + step, b.len)])
    i += step
  chunkedBody(parts)

proc route(path: string): string {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    let q = path.find("?n=")
    let n = if q < 0: 0 else: parseInt(path[q + 3 .. ^1])
    if path.startsWith("/cl?"):
      return rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n))
    if path.startsWith("/chunked?"):
      return rawResponse("200 OK", [("Transfer-Encoding", "chunked")], chunked(n, 1000))
    if path.startsWith("/close?"):
      return rawResponse("200 OK", [("Connection", "close")], bodyOf(n))
    if path.startsWith("/drip?"):
      return dripped(rawResponse("200 OK", [("Content-Length", $n)], bodyOf(n)), 20)
    if path == "/redirect":
      return rawResponse("302 Found", [("Location", fixtureUrl("/elsewhere")),
                                       ("Content-Length", "0")], "")
    if path == "/redirect-big":
      return rawResponse("307 Temporary Redirect", [("Location", fixtureUrl("/elsewhere")),
                                                    ("Content-Length", $Big)], bodyOf(Big))
    if path == "/elsewhere":
      return rawResponse("200 OK", [("Content-Length", "9")], "elsewhere")
    if path.startsWith("/error-cl?"):
      return rawResponse("500 Internal Server Error", [("Content-Length", $n)], bodyOf(n))
    if path.startsWith("/error-chunked?"):
      return rawResponse("403 Forbidden", [("Transfer-Encoding", "chunked")], chunked(n, 1000))
    if path == "/error-stalls":
      # Declares 100 000 bytes, sends 5 000 and then sends nothing more.
      return heldOpen(rawResponse("500 Internal Server Error",
                                  [("Content-Length", "100000"),
                                   ("Connection", "keep-alive")], bodyOf(5000)), 3000)
    if path.startsWith("/error-close?"):
      return rawResponse("404 Not Found", [("Connection", "close")], bodyOf(n))
    if path == "/status-700":
      return rawResponse("700 Unheard Of", [("Content-Length", "4")], "oops")
    if path == "/status-short":
      return "HTTP/1.1 2\r\nContent-Length: 0\r\n\r\n"
    if path == "/no-content":
      # Held open after the answer, so a client that waited for a body
      # would wait for the connection to close.
      return heldOpen(rawResponse("204 No Content", [("Connection", "keep-alive")], ""), 3000)
    if path == "/head":
      # A HEAD answer declares the length of a body it does not send.
      return heldOpen(rawResponse("200 OK", [("Content-Length", "1000"),
                                           ("Connection", "keep-alive")], ""), 3000)
    if path == "/silent":
      return silentFor(3000)
    if path == "/created":
      return rawResponse("201 Created", [("Content-Length", "2")], "{}")
    rawResponse("404 Not Found", [("Content-Length", "0")], "")

proc refusalOf(body: proc ()): tuple[refusal: string, msg: string] =
  ## The refusal `body` raised, as a name, and its message; "none" if it
  ## raised none.
  result = ("none", "")
  try:
    body()
  except DownloadRefused as e:
    result = ($e.refusal, e.msg)

suite "boundedRequest":
  fixtureRoute = route
  startFixture()

  setup:
    resetFixtureHits()

  test "a 2xx body within the limit is returned whole, in every framing":
    for path in ["/cl?n=", "/chunked?n=", "/close?n="]:
      let r = boundedRequest(fixtureUrl(path & $Big), Big)
      check r.code == 200
      check r.status == "200 OK"
      check r.body == bodyOf(Big)
      check not r.bodyCut

  test "a 2xx body over the limit is refused, naming the limit, in every framing":
    for path in ["/cl?n=", "/chunked?n=", "/close?n="]:
      let (refusal, msg) = refusalOf(proc () =
        discard boundedRequest(fixtureUrl(path & $Big), Big - 1))
      check refusal == $drTooLarge
      check ($(Big - 1)) in msg

  test "with a sink, a 2xx body goes to it in chunks and is not kept":
    var got = ""
    var largest = 0
    var chunks = 0
    let r = boundedRequest(fixtureUrl("/cl?n=" & $Big), Big,
      sink = proc (chunk: string) =
        got.add chunk
        inc chunks
        largest = max(largest, chunk.len))
    check r.code == 200
    check r.body.len == 0
    check got == bodyOf(Big)
    check largest <= DownloadChunkBytes
    check chunks > 1

  test "a redirect is returned as it is and the URL it names is never requested":
    let r = boundedRequest(fixtureUrl("/redirect"), 1000)
    check r.code == 302
    check r.headers.getOrDefault("Location") == fixtureUrl("/elsewhere")
    check fixtureHits("/redirect") == 1
    check fixtureHits("/elsewhere") == 0
    let big = boundedRequest(fixtureUrl("/redirect-big"), 1000)
    check big.code == 307
    check big.body.len == MaxErrorTextBytes
    check big.bodyCut
    check fixtureHits("/elsewhere") == 0

  test "of an answer other than 2xx only the first MaxErrorTextBytes are kept":
    for path in ["/error-cl?n=", "/error-chunked?n=", "/error-close?n="]:
      let r = boundedRequest(fixtureUrl(path & $Big), 10)
      check r.code in [500, 403, 404]
      check r.body == bodyOf(Big)[0 ..< MaxErrorTextBytes]
      check r.bodyCut
    let stalled = boundedRequest(fixtureUrl("/error-stalls"), 10, deadlineMs = 2000)
    check stalled.body == bodyOf(MaxErrorTextBytes)
    check stalled.bodyCut
    let small = boundedRequest(fixtureUrl("/error-cl?n=100"), 10)
    check small.code == 500
    check small.body == bodyOf(100)
    check not small.bodyCut

  test "a status of 600 or more is returned as its number":
    let r = boundedRequest(fixtureUrl("/status-700"), 100)
    check r.code == 700
    check r.body == "oops"

  test "a status line without a status is refused":
    check refusalOf(proc () =
      discard boundedRequest(fixtureUrl("/status-short"), 100)).refusal == $drProtocol

  test "a 204 answer and the answer to HEAD have no body to wait for":
    let started = getMonoTime()
    let none = boundedRequest(fixtureUrl("/no-content"), 100, deadlineMs = 2000)
    check none.code == 204
    check none.body.len == 0
    let head = boundedRequest(fixtureUrl("/head"), 100, httpMethod = HttpHead,
                              deadlineMs = 2000)
    check head.code == 200
    check head.headers.getOrDefault("Content-Length") == "1000"
    check head.body.len == 0
    check (getMonoTime() - started).inMilliseconds < 1500

  test "a body still coming at the deadline is refused":
    let (refusal, msg) = refusalOf(proc () =
      discard boundedRequest(fixtureUrl("/drip?n=200"), 1000, deadlineMs = 500))
    check refusal == $drTimeout
    check "500 ms" in msg

  test "the method, the body and the headers go out on that one request":
    let r = boundedRequest(fixtureUrl("/created"), 100, httpMethod = HttpPost,
      body = "{\"a\":1}",
      headers = newHttpHeaders({"Authorization": "Bearer one-request",
                                "Content-Type": "application/json"}))
    check r.code == 201
    check r.body == "{}"
    let sent = fixtureLastRequest("/created").toLowerAscii()
    check sent.startsWith("post /created http/1.1")
    check "authorization: bearer one-request" in sent
    check "content-length: 7" in sent

  test "a negative limit or a deadline that is not positive is refused unsent":
    check refusalOf(proc () =
      discard boundedRequest(fixtureUrl("/cl?n=1"), -1)).refusal == $drTooLarge
    check refusalOf(proc () =
      discard boundedRequest(fixtureUrl("/cl?n=1"), 10, deadlineMs = 0)).refusal == $drTimeout
    check fixtureHits("/cl?n=1") == 0

  test "a blocking request whose head never comes ends after one read timeout":
    let started = getMonoTime()
    var timedOut = false
    try:
      discard boundedRequest(fixtureUrl("/silent"), 100, deadlineMs = 300)
    except TimeoutError:
      timedOut = true
    check timedOut
    check (getMonoTime() - started).inMilliseconds < 2500

  test "async: the same answers as the blocking request":
    let ok = waitFor boundedRequestAsync(fixtureUrl("/chunked?n=" & $Big), Big)
    check ok.code == 200
    check ok.body == bodyOf(Big)
    for path in ["/cl?n=", "/chunked?n=", "/close?n="]:
      let (refusal, msg) = refusalOf(proc () =
        discard waitFor boundedRequestAsync(fixtureUrl(path & $Big), Big - 1))
      check refusal == $drTooLarge
      check ($(Big - 1)) in msg
    let moved = waitFor boundedRequestAsync(fixtureUrl("/redirect-big"), 1000)
    check moved.code == 307
    check moved.body.len == MaxErrorTextBytes
    check moved.bodyCut
    check fixtureHits("/elsewhere") == 0
    let odd = waitFor boundedRequestAsync(fixtureUrl("/status-700"), 100)
    check odd.code == 700
    check odd.body == "oops"
    check refusalOf(proc () =
      discard waitFor boundedRequestAsync(fixtureUrl("/status-short"), 100)).refusal == $drProtocol
    let posted = waitFor boundedRequestAsync(fixtureUrl("/created"), 100,
      httpMethod = HttpPost, body = "{\"a\":1}",
      headers = newHttpHeaders({"Authorization": "Bearer one-request"}))
    check posted.code == 201
    check "authorization: bearer one-request" in fixtureLastRequest("/created").toLowerAscii()

  test "async: the request goes out on the connection made for it, the only one":
    let r = waitFor boundedRequestAsync(fixtureUrl("/created"), 100, httpMethod = HttpPost,
                                        body = "{}")
    check r.code == 201
    check fixtureHits("/created") == 1
    check fixtureConnections() == 1

  test "a port that is not a number from 1 to 65535 is refused unsent":
    for url in ["http://127.0.0.1:70000/x", "http://127.0.0.1:0/x", "http://127.0.0.1:8x/x"]:
      check refusalOf(proc () = discard boundedRequest(url, 10)).refusal == $drUrl
      check refusalOf(proc () =
        discard waitFor boundedRequestAsync(url, 10)).refusal == $drUrl

  test "async: a body still coming at the deadline is refused":
    let (refusal, msg) = refusalOf(proc () =
      discard waitFor boundedRequestAsync(fixtureUrl("/drip?n=200"), 1000, deadlineMs = 500))
    check refusal == $drTimeout
    check "500 ms" in msg

  test "async: an answer whose head never comes is refused at the deadline":
    let started = getMonoTime()
    let (refusal, msg) = refusalOf(proc () =
      discard waitFor boundedRequestAsync(fixtureUrl("/silent"), 100, deadlineMs = 300))
    check refusal == $drTimeout
    check "300 ms" in msg
    check (getMonoTime() - started).inMilliseconds < 2500

  test "shut down the fixture server":
    stopFixture()
