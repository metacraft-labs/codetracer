## test_support/fake_inbox_harbor.nim -- a fake Agent Harbor server for the
## inbox's front-end tests (CTF-M7 slice 4: the terminal's and the window's).
##
## Why a fake (each test that uses it repeats this in its header): no Agent
## Harbor build serves the inbox stream or the cursor routes yet (`ah` 0.6.17
## answers both 404), so nothing real can answer a step. It serves
## `GET /api/v1/sessions` (three sessions, one per item, so the session strip
## lists them), each session's event history (empty) and event stream (no
## events), so an opened session's tab loads, each session's changes
## (`/changes`, `/diff` and `/diff/{path}`, one changed file, in the REST
## server's shapes: a released `ah` that serves them cannot be told to hold
## a change made in a test), the lifecycle stream,
## `GET /api/v1/inbox?cursor=`,
## `GET /api/v1/inbox/events` and `POST /api/v1/inbox/cursors/{name}/next|prev`
## in the REST contract's shapes, keeping the cursor by nim-agents' rules
## (`walkNext`, `walkPrev`, `aheadOf`). It can hold a post back
## (`holdPosts`), the only way to show a step that does not wait for the
## server, fail the change reads (`failChanges`) and remove a session
## (`removeSession`). Its cursor and `ahead` shapes are the published
## contract's. The tests move to a real `ah server` when one
## serves the routes (CTF-M7 slice 5).

import std/[asyncdispatch, asynchttpserver, asyncnet, atomics, json, locks,
            net, os, strutils]

import nim_agent_harbor/testing/real_server
import nim_agents/agent_harbor/[inbox, inbox_cursor]

export atomics

const
  Ids* = ["item-a", "item-b", "item-c"]
    ## The inbox's items in the server's order; item `x`'s session is
    ## `sessionOf(x)`.
  Epoch = "e1"
  ChangedPath* = "src/relay/queue.py"
    ## The one file each session changed.
  ChangedLines* = 40
    ## The lines it gained: more than a tab's panel shows at once.
  ChangesFailure* = "the change store is busy"
    ## Why a change read fails while `failChanges` is set.
  ChangedDiff = (block:
    var diff = "diff --git a/src/relay/queue.py b/src/relay/queue.py\n" &
      "--- a/src/relay/queue.py\n+++ b/src/relay/queue.py\n" &
      "@@ -1 +1," & $(ChangedLines + 1) & " @@\n import collections\n"
    for i in 1 .. ChangedLines: diff.add "+LIMIT_" & $i & " = 64\n"
    diff)


var
  stateLock: Lock
  cursor: InboxCursor          ## guarded by stateLock
  version: int64               ## guarded by stateLock
  frames: seq[string]          ## guarded by stateLock
  postBodies: seq[string]      ## guarded by stateLock
  changeReads: seq[string]     ## guarded by stateLock: the paths asked for
  lifecycleFrames: seq[string] ## guarded by stateLock
  removed: seq[string]         ## guarded by stateLock: sessions taken away
  holdPosts*: Atomic[bool]
  failChanges*: Atomic[bool]   ## every change read is answered HTTP 500
  stopServer: Atomic[bool]

initLock(stateLock)

proc sessionOf*(id: string): string = "s-" & id

proc order(): seq[InboxItemRef] =
  for id in Ids: result.add InboxItemRef(id: id)

proc itemJson(id: string): JsonNode =
  %*{"id": id, "kind": "blocked_question",
     "session": {"id": sessionOf(id), "title": "Session " & id, "host": "host-a",
                 "agent": "Claude", "status": "running", "label": "Session " & id},
     "priority": "normal", "effectivePriority": "normal",
     "position": Ids.find(id) + 1, "explanation": "Normal priority",
     "enteredAt": "2026-11-28T08:01:00Z", "question": "Which?"}

proc sessionJson(id: string): JsonNode =
  %*{"id": sessionOf(id), "task": {"prompt": "Session " & id},
     "status": "running", "createdAt": "2026-11-28T08:00:00Z",
     "updatedAt": "2026-11-28T08:00:00Z", "awaiting_input": true}

proc refsJson(refs: seq[InboxItemRef]): JsonNode =
  result = newJArray()
  for r in refs: result.add %r.id

proc aheadJson(): JsonNode =
  let ahead = aheadOf(order(), cursor, AheadDepth, version)
  %*{"next": refsJson(ahead.next), "prev": refsJson(ahead.prev), "basedOn": version}

proc itemIdJson(): JsonNode =
  if cursor.current.isNone: newJNull() else: %cursor.current.id

proc readJson(): JsonNode =
  var items = newJArray()
  for id in Ids: items.add itemJson(id)
  %*{"items": items, "generatedAt": "2026-11-28T08:05:00Z",
     "cursor": {"name": "default", "itemId": itemIdJson(),
                "visitedDepth": cursor.visited.len, "cursorVersion": version,
                "ahead": aheadJson()}}

proc sseChunk(frame: string): string =
  toHex(frame.len).strip(chars = {'0'}, trailing = false) & "\r\n" & frame & "\r\n"

type StreamFeed = enum
  sfQuiet      ## a session's events: none
  sfInbox      ## a `changed` frame as the cursor moves
  sfLifecycle  ## a `session_removed` frame per session taken away

proc framesOf(feed: StreamFeed): seq[string] =
  withLock stateLock:
    case feed
    of sfQuiet: discard
    of sfInbox: result = frames
    of sfLifecycle: result = lifecycleFrames

proc stream(req: Request; first: string; feed: StreamFeed) {.async.} =
  ## An event stream: its first frame, then each of `feed`'s frames as they
  ## come, and a comment every half second of silence, as a server keeps a
  ## quiet stream open.
  await req.client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
    "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n")
  await req.client.send(sseChunk(first))
  var sent = framesOf(feed).len
  var quietMs = 0
  while not stopServer.load and not req.client.isClosed:
    let written = framesOf(feed)
    let next = if sent < written.len: written[sent .. ^1] else: @[]
    for frame in next:
      await req.client.send(sseChunk(frame))
      inc sent
    if next.len > 0: quietMs = 0
    elif quietMs >= 500:
      await req.client.send(sseChunk(":keepalive\n\n"))
      quietMs = 0
    await sleepAsync(10)
    quietMs += 10

proc knownSession(path: string): bool =
  ## Whether `/api/v1/sessions/{id}/…` names one of the fake's sessions.
  let parts = path.split('/')
  parts.len >= 5 and parts[4] in (block:
    var ids: seq[string]
    for id in Ids: ids.add sessionOf(id)
    ids)

proc handle(req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    let path = req.url.path
    let json = newHttpHeaders([("Content-Type", "application/json")])
    if req.reqMethod == HttpGet and path == "/api/v1/sessions":
      var items = newJArray()
      withLock stateLock:
        for id in Ids:
          if sessionOf(id) notin removed: items.add sessionJson(id)
      await req.respond(Http200, $(%*{"items": items, "total": items.len}), json)
    elif req.reqMethod == HttpGet and path.startsWith("/api/v1/sessions/") and
        path.endsWith("/events/history") and knownSession(path):
      # An opened session's tab reads its history first (`eventHistoryJsonOf`'s
      # page): these sessions have written nothing yet.
      await req.respond(Http200,
        $(%*{"events": newJArray(), "total_count": 0, "has_more": false}), json)
    elif req.reqMethod == HttpGet and path.startsWith("/api/v1/sessions/") and
        path.endsWith("/events") and knownSession(path):
      # Then it follows the session's stream, which stays open and quiet.
      await stream(req, ":connected\n\n", sfQuiet)
    elif req.reqMethod == HttpGet and knownSession(path) and
        (path.endsWith("/changes") or "/diff" in path):
      withLock stateLock: changeReads.add path
      let session = path.split('/')[4]
      if failChanges.load:
        await req.respond(Http500, "{\"status\":500,\"detail\":\"" & ChangesFailure & "\"}", json)
        return
      await req.respond(Http200, $(
        if path.endsWith("/changes"):
          %*{"repo": "relay", "branch": "relay-backpressure", "sessionId": session,
             "sessionAlias": "relay-fix", "stage": "working",
             "record": {"spec_files": [], "test_files": [], "other_files": [],
               "implementation_files": [{"path": ChangedPath, "status": "modified",
                                         "category": "implementation"}]},
             "byMilestone": [], "byCommit": []}
        elif path.endsWith("/diff"):
          %*{"subject": {"id": session}, "from": {"kind": "git", "id": "start"},
             "to": {"kind": "git", "id": "worktree"}, "diff": ChangedDiff, "stat": "",
             "filesChanged": 1, "linesAdded": ChangedLines, "linesRemoved": 0, "files": []}
        else:
          %*{"path": ChangedPath, "status": "modified", "diff": ChangedDiff,
             "linesAdded": ChangedLines, "linesRemoved": 0, "binary": false}), json)
    elif req.reqMethod == HttpGet and path == "/api/v1/session-lifecycle/events":
      await stream(req, "event: resync\nid: " & Epoch & ":0\ndata: {\"reason\":\"connected\"}\n\n",
                   sfLifecycle)
    elif req.reqMethod == HttpGet and path == "/api/v1/inbox":
      var body: string
      withLock stateLock: body = $readJson()
      await req.respond(Http200, body, json)
    elif req.reqMethod == HttpGet and path == "/api/v1/inbox/events":
      await stream(req, "event: resync\nid: " & Epoch & ":0\ndata: {\"reason\":\"connected\"}\n\n",
                   sfInbox)
    elif req.reqMethod == HttpPost and path.startsWith("/api/v1/inbox/cursors/default/"):
      withLock stateLock: postBodies.add req.body
      while holdPosts.load and not stopServer.load:
        await sleepAsync(5)
      var answer: JsonNode
      withLock stateLock:
        let moved =
          if path.endsWith("/next"): walkNext(order(), cursor).moved
          else: walkPrev(order(), cursor).moved
        if moved: inc version
        answer = %*{"item": (if cursor.current.isNone: newJNull()
                             else: itemJson(cursor.current.id)),
                    "visitedDepth": cursor.visited.len, "cursorVersion": version,
                    "ahead": aheadJson()}
        if moved:
          let data = %*{"reasons": ["cursor"], "cursors": [{"name": "default",
            "itemId": itemIdJson(), "visitedDepth": cursor.visited.len,
            "cursorVersion": version, "ahead": aheadJson()}]}
          frames.add "event: changed\nid: " & Epoch & ":" & $(frames.len + 1) &
            "\ndata: " & $data & "\n\n"
      await req.respond(Http200, $answer, json)
    else:
      await req.respond(Http404, "{\"status\":404,\"detail\":\"API route not found\"}", json)

proc serve(port: Port) {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    server.listen(port, "127.0.0.1")
    var accepting: Future[void]
    while not stopServer.load:
      if accepting.isNil or accepting.finished:
        accepting = server.acceptRequest(handle)
      try: poll(10)
      except ValueError: discard
    server.close()

type FakeHarbor* = object
  port*: Port
  thread: ref Thread[Port]

proc startFake*(): FakeHarbor =
  withLock stateLock:
    cursor = InboxCursor()
    version = 0
    frames = @[]
    postBodies = @[]
    changeReads = @[]
    lifecycleFrames = @[]
    removed = @[]
  holdPosts.store(false)
  failChanges.store(false)
  stopServer.store(false)
  result.port = freePort()
  new result.thread
  createThread(result.thread[], serve, result.port)
  sleep(100)

proc stop*(fake: FakeHarbor) =
  stopServer.store(true)
  joinThread(fake.thread[])

proc posted*(): int =
  withLock stateLock: result = postBodies.len

proc changesRead*(): seq[string] =
  ## The paths of the change reads the server took, in order.
  withLock stateLock: result = changeReads

proc removeSession*(id: string) =
  ## Takes session `id` away and says so on the lifecycle stream.
  withLock stateLock:
    removed.add id
    lifecycleFrames.add "event: message\nid: " & Epoch & ":" & $(lifecycleFrames.len + 1) &
      "\ndata: " & $(%*{"kind": "session_removed", "sessionId": id,
                        "at": "2026-11-28T08:06:00Z"}) & "\n\n"

proc baseUrl*(fake: FakeHarbor): string =
  ## The fake's address, for a `HarborClient` or an `AgentHarborSource`.
  "http://127.0.0.1:" & $fake.port.int
