## The terminal lists the sessions of an Agent Harbor server that holds more
## than one page of them.
##
## Servers from 0.6.18 on name the next page by a cursor path
## (`/api/v1/sessions?after=<opaque value>&perPage=200`), and only when there
## is a next page. A client that cannot read that path must not lose the
## sessions it was sent: the terminal's list was unavailable on every such
## server that held more than 200 sessions. The desktop window's half is
## `src/frontend/tests/agent_harbor_long_session_list_test.nim`.
##
## THE SERVER is a fake in this process: a real one needs more than 200
## sessions, each of which starts an agent. Its answer has the shape measured
## with `ah` 0.6.28; the client library's own suite holds the shape against a
## real server. The source, its workers and HTTP are real. The test is the
## host and calls `tick`, as the terminal's loop does; what it drives is
## `headless_app/agent_harbor_host`, the half the terminal shares with the
## native window, so it needs neither the terminal's grammars nor its app.

import std/[algorithm, asyncdispatch, asynchttpserver, atomics, json, monotimes, os,
            sequtils, strutils, times, unittest, uri]
import nim_agents_isonim_viewmodels

import ../../headless_app/agent_harbor_host
import ../../headless_app/agent_harbor_words

const
  Held = 230   ## the sessions the server holds
  Page = 200   ## the most a server sends in one page

var
  stopServer: Atomic[bool]
  boundPort: Atomic[int]
  pagesAsked: Atomic[int]

proc answerOf(query: string): JsonNode =
  ## One page of the session list, in the server's form.
  var size = 50
  var first = 0
  for (name, value) in decodeQuery(query):
    if name == "perPage": size = parseInt(value)
    elif name == "after": first = parseInt(value)
  var items = newJArray()
  for i in first ..< min(Held, first + size):
    items.add %*{"id": "session-" & $i, "status": "running",
      "task": {"prompt": "Session " & $i},
      "createdAt": "2026-12-01T08:00:00Z", "updatedAt": "2026-12-01T08:00:00Z"}
  result = %*{"items": items, "total": Held, "nextPage": newJNull()}
  if first + size < Held:
    result["nextPage"] = %("/api/v1/sessions?after=" & $(first + size) &
      "&perPage=" & $size)

proc handle(req: Request) {.async, gcsafe.} =
  let headers = newHttpHeaders([("Content-Type", "application/json")])
  if req.url.path == "/api/v1/sessions":
    pagesAsked.atomicInc
    await req.respond(Http200, $answerOf(req.url.query), headers)
  else:
    await req.respond(Http404,
      """{"status":404,"detail":"API route not found"}""", headers)

proc serve() {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    server.listen(Port(0), "127.0.0.1")
    boundPort.store(server.getPort.int)
    var accepting: Future[void]
    while not stopServer.load:
      if accepting.isNil or accepting.finished:
        accepting = server.acceptRequest(handle)
      try: poll(10)
      except ValueError: discard
    server.close()

suite "the terminal's session list, from a server with more than one page":
  test "the newest page is listed, not an error":
    var thread: Thread[void]
    createThread(thread, serve)
    let deadline = getMonoTime() + initDuration(seconds = 20)
    while boundPort.load == 0 and getMonoTime() < deadline: sleep(5)
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $boundPort.load, origin: soConfiguration))
    while source.strip.state.val == asLoading and getMonoTime() < deadline:
      discard source.tick()
      sleep(10)
    let state = source.strip.state.val
    let error = source.strip.error.val
    let listed = source.strip.listedSessions.mapIt(it.id)
    let label = terminalItemWords(source.listedCount, source.unavailable).full
    let note = source.strip.partialListingNote
    source.close()
    stopServer.store(true)
    joinThread(thread)
    check error == ""
    check state == asReady
    check sorted(listed) == sorted(toSeq(0 ..< Page).mapIt("session-" & $it))
    check label == "[200 Agent Harbor sessions]"
    check note == "showing newest 200 of 230"
    check pagesAsked.load == 1
