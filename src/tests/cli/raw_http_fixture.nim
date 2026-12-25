## src/tests/cli/raw_http_fixture.nim
##
## A loopback HTTP server for download tests that need to send exactly the
## bytes a test chooses: redirects, chunked bodies, bodies without a
## `Content-Length`, a `Content-Length` larger than the body, and so on.
## `std/asynchttpserver` always writes its own `Content-Length`, so it cannot
## produce those answers.
##
## The server runs in a background thread on 127.0.0.1 and an ephemeral port.
## Every connection carries one request: the server reads the request line,
## the headers and any `Content-Length` body, asks `fixtureRoute` for the
## complete raw response (status line, headers and body), writes it and
## closes the connection. Answers built with `rawResponse` say so with
## `Connection: close`; `std/httpclient` closes its connection after reading
## the body of such an answer, so a request that follows it, such as a
## redirect, goes out on a new connection. An answer wrapped in `dripped` is
## sent slowly: its head at once, then its body one byte at a time. An answer
## from `silentFor` is no answer at all: the server holds the connection open
## for that long, sends nothing and closes it; one wrapped in `heldOpen` is
## sent at once, and the connection is then held open for that long before
## it is closed. A test configures
## `fixtureRoute` before `startFixture`, and reads `fixtureHits(path)` to see
## whether a URL was ever requested, and `fixtureLastRequest(path)` for the
## request line and headers of the last request to it, and
## `fixtureConnections()` for how many connections it accepted.

import std/[asyncdispatch, asyncnet, atomics, locks, net, os, strutils, tables]

type
  FixtureRoute* = proc (path: string): string {.nimcall, gcsafe.}
    ## The raw response for a request to `path` (the request target as sent,
    ## including any query string).

var
  fixtureRoute*: FixtureRoute
  gPort: Atomic[int]
  gStop: Atomic[bool]
  gHitsLock: Lock
  gHits: Table[string, int]
  gHeads: Table[string, string]
  gConnections: Atomic[int]
  gThread: Thread[void]

initLock(gHitsLock)

proc rawResponse*(status: string, headers: openArray[(string, string)],
                  body: string): string =
  ## `HTTP/1.1 <status>`, the given headers in order, a blank line, `body`.
  ## The only header added is `Connection: close`, when `headers` names no
  ## `Connection`: the server closes every connection after one answer. A
  ## test that wants a `Content-Length` names it.
  result = "HTTP/1.1 " & status & "\r\n"
  var connection = false
  for (k, v) in headers:
    result.add(k & ": " & v & "\r\n")
    if k.toLowerAscii() == "connection":
      connection = true
  if not connection:
    result.add("Connection: close\r\n")
  result.add("\r\n")
  result.add(body)

const DripMark = "\0drip:"

proc dripped*(response: string, everyMs: int): string =
  ## `response` (a complete raw answer, as `rawResponse` builds it) marked so
  ## that the server sends its head at once and then its body one byte every
  ## `everyMs` milliseconds, without holding up other connections.
  DripMark & $everyMs & "\n" & response

const SilentMark = "\0silent:"

proc silentFor*(ms: int): string =
  ## No answer: the server keeps the connection open for `ms` milliseconds
  ## without sending a byte, then closes it.
  SilentMark & $ms

const HeldMark = "\0held:"

proc heldOpen*(response: string, ms: int): string =
  ## `response`, sent at once, after which the server keeps the connection
  ## open for `ms` milliseconds before it closes it: a client that waits for
  ## the connection to close before it returns is held up that long.
  HeldMark & $ms & "\n" & response

proc chunkedBody*(parts: openArray[string]): string =
  ## `parts` in HTTP/1.1 chunked transfer coding, with the final empty chunk.
  for p in parts:
    result.add(toHex(p.len).strip(leading = true, trailing = false,
                                  chars = {'0'}) & "\r\n" & p & "\r\n")
  result.add("0\r\n\r\n")

proc fixturePort*(): int = gPort.load()

proc fixtureUrl*(path: string): string =
  "http://127.0.0.1:" & $fixturePort() & path

proc fixtureHits*(path: string): int =
  withLock gHitsLock:
    {.cast(gcsafe).}:
      result = gHits.getOrDefault(path, 0)

proc fixtureLastRequest*(path: string): string =
  ## The request line and header lines, as received, of the last request to
  ## `path`; empty if there was none.
  withLock gHitsLock:
    {.cast(gcsafe).}:
      result = gHeads.getOrDefault(path, "")

proc fixtureConnections*(): int =
  ## How many connections the server has accepted since the last
  ## `resetFixtureHits`.
  gConnections.load()

proc resetFixtureHits*() =
  gConnections.store(0)
  withLock gHitsLock:
    {.cast(gcsafe).}:
      gHits.clear()
      gHeads.clear()

proc handle(client: AsyncSocket) {.async.} =
  try:
    let requestLine = await client.recvLine()
    var head = requestLine & "\n"
    var bodyLen = 0
    while true:
      let line = await client.recvLine()
      if line.len == 0 or line == "\r\n":
        break
      head.add(line & "\n")
      let colon = line.find(':')
      if colon > 0 and line[0 ..< colon].strip().toLowerAscii() == "content-length":
        bodyLen = min(parseInt(line[colon + 1 .. ^1].strip()), 16 * 1024 * 1024)
    # Read a request body before answering, so that closing the connection
    # does not reset it while the client is still sending.
    while bodyLen > 0:
      let got = await client.recv(min(bodyLen, 65536))
      if got.len == 0: break
      bodyLen -= got.len
    let parts = requestLine.split(' ')
    let path = if parts.len >= 2: parts[1] else: ""
    withLock gHitsLock:
      {.cast(gcsafe).}:
        gHits[path] = gHits.getOrDefault(path, 0) + 1
        gHeads[path] = head
    let route = fixtureRoute
    let response =
      if route.isNil: rawResponse("500 No Route", [("Content-Length", "0")], "")
      else: route(path)
    if response.startsWith(HeldMark):
      let rest = response[HeldMark.len .. ^1]
      let nl = rest.find('\n')
      let ms = parseInt(rest[0 ..< nl])
      await client.send(rest[nl + 1 .. ^1])
      var waited = 0
      while waited < ms and not gStop.load():
        await sleepAsync(20)
        waited += 20
    elif response.startsWith(SilentMark):
      var waited = 0
      let ms = parseInt(response[SilentMark.len .. ^1])
      while waited < ms and not gStop.load():
        await sleepAsync(20)
        waited += 20
    elif response.startsWith(DripMark):
      let rest = response[DripMark.len .. ^1]
      let nl = rest.find('\n')
      let everyMs = parseInt(rest[0 ..< nl])
      let raw = rest[nl + 1 .. ^1]
      let bodyAt = raw.find("\r\n\r\n") + 4
      await client.send(raw[0 ..< bodyAt])
      for i in bodyAt ..< raw.len:
        if gStop.load():
          break
        await sleepAsync(everyMs)
        await client.send(raw[i .. i])
    else:
      await client.send(response)
  except CatchableError:
    # The client may close early, e.g. after refusing a declared size.
    discard
  finally:
    try: client.close() except CatchableError: discard

proc runFixture() {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncSocket()
    server.setSockOpt(OptReuseAddr, true)
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    gPort.store(int(server.getLocalAddr()[1]))
    var fut = server.accept()
    while not gStop.load():
      poll(20)
      if fut.finished:
        if not fut.failed:
          gConnections.atomicInc()
          asyncCheck handle(fut.read())
        fut = server.accept()
    server.close()

proc startFixture*() =
  ## Starts the server once per process; later calls do nothing.
  if fixturePort() != 0:
    return
  gStop.store(false)
  createThread(gThread, runFixture)
  for _ in 0 .. 500:
    if fixturePort() > 0: break
    sleep(10)
  doAssert fixturePort() > 0, "the fixture server did not start"

proc stopFixture*() =
  ## Stops the server. It needs no request to notice: its loop polls the
  ## flag every 20 ms.
  if fixturePort() == 0:
    return
  gStop.store(true)
  joinThread(gThread)
  gPort.store(0)
