## CTF-M7 slice 4, the terminal: the operator's Agent Harbor inbox, walked
## with the window's `Alt+]` (Next) and `Alt+[` (Previous) over the live
## source the terminal builds at start-up (CTF-M3's `agent_harbor_source`).
## A step switches at once, opens the item's session as a tab through the
## session strip's `openSession` and shows it, and the top bar's inbox group
## (4b) shows the bell with the inbox's count. Previous from the first item,
## with nothing visited, wraps to the last.
##
## Through the product's own entry points: `TuiRuntime.handleToken` with the
## bytes a terminal sends for the chords (the Kitty keyboard protocol's
## `CSI 93;3u` and `CSI 91;3u`), `shellScreenOf` for the frame, and
## `tickAgentHarbor` as the terminal's loop calls it.
##
## Test doubles, and why each is justified:
##
## - `FakeHarbor` serves `GET /api/v1/sessions`, the lifecycle stream,
##   `GET /api/v1/inbox?cursor=`, `GET /api/v1/inbox/events` and
##   `POST /api/v1/inbox/cursors/{name}/next|prev` in the REST contract's
##   shapes, keeping the cursor by nim-agents' rules (`walkNext`, `walkPrev`,
##   `aheadOf`). No Agent Harbor build serves the inbox stream or the cursor
##   routes yet (`ah` 0.6.17 answers both 404), so nothing real can answer a
##   step. It can hold a post back, the only way to show a step that does not
##   wait for the server. Its cursor block and `ahead` shapes are the same
##   guesses nim-agents' readers make. These cases move to a real
##   `ah server` when one serves the routes (CTF-M7 slice 5).
## - The case with no server uses no double: the hooks are simply not
##   installed, as when the terminal finds no server.
##
## Checks sit outside closures: a `check` inside one records its failure in
## a global and the case still reports OK.

import std/[asyncdispatch, asynchttpserver, asyncnet, atomics, json, locks,
            monotimes, net, os, strutils, times, unittest]
import isonim_tui

import nim_agent_harbor/testing/real_server
import nim_agents/agent_harbor/[inbox, inbox_cursor]
import nim_agents_isonim_viewmodels

import ../app/runtime
import ../app/edit_binding
import codetracer_embed
import ../app/tui_app
import ../app/views/[shell, top_bar]
import ../app/theme/capabilities
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../host/agent_harbor_source
import ../../viewmodel/views/agent_harbor_sessions_bar_words
import headless_app/welcome_tabs

const
  NextChord = "\e[93;3u"       ## Alt+], Kitty keyboard protocol
  PreviousChord = "\e[91;3u"   ## Alt+[
  Ids = ["item-a", "item-b", "item-c"]
  Epoch = "e1"

# ---------------------------------------------------------------------------
# The fake server
# ---------------------------------------------------------------------------

var
  stateLock: Lock
  cursor: InboxCursor          ## guarded by stateLock
  version: int64               ## guarded by stateLock
  frames: seq[string]          ## guarded by stateLock
  postBodies: seq[string]      ## guarded by stateLock
  holdPosts: Atomic[bool]
  stopServer: Atomic[bool]

initLock(stateLock)

proc sessionOf(id: string): string = "s-" & id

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
                "visitedDepth": cursor.visited.len, "cursorVersion": version},
     "ahead": aheadJson()}

proc sseChunk(frame: string): string =
  toHex(frame.len).strip(chars = {'0'}, trailing = false) & "\r\n" & frame & "\r\n"

proc stream(req: Request; first: string; inbox: bool) {.async.} =
  ## An event stream: its first frame, then (for the inbox) each `changed`
  ## frame as the cursor moves, and a comment every half second of silence,
  ## as a server keeps a quiet stream open.
  await req.client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
    "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n")
  await req.client.send(sseChunk(first))
  var sent: int
  withLock stateLock: sent = frames.len
  var quietMs = 0
  while not stopServer.load and not req.client.isClosed:
    var next: seq[string]
    if inbox:
      withLock stateLock:
        if sent < frames.len: next = frames[sent .. ^1]
    for frame in next:
      await req.client.send(sseChunk(frame))
      inc sent
    if next.len > 0: quietMs = 0
    elif quietMs >= 500:
      await req.client.send(sseChunk(":keepalive\n\n"))
      quietMs = 0
    await sleepAsync(10)
    quietMs += 10

proc handle(req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    let path = req.url.path
    let json = newHttpHeaders([("Content-Type", "application/json")])
    if req.reqMethod == HttpGet and path == "/api/v1/sessions":
      var items = newJArray()
      for id in Ids: items.add sessionJson(id)
      await req.respond(Http200, $(%*{"items": items, "total": Ids.len}), json)
    elif req.reqMethod == HttpGet and path == "/api/v1/session-lifecycle/events":
      await stream(req, "event: resync\nid: " & Epoch & ":0\ndata: {\"reason\":\"connected\"}\n\n",
                   inbox = false)
    elif req.reqMethod == HttpGet and path == "/api/v1/inbox":
      var body: string
      withLock stateLock: body = $readJson()
      await req.respond(Http200, body, json)
    elif req.reqMethod == HttpGet and path == "/api/v1/inbox/events":
      await stream(req, "event: resync\nid: " & Epoch & ":0\ndata: {\"reason\":\"connected\"}\n\n",
                   inbox = true)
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
            "itemId": itemIdJson(), "cursorVersion": version, "ahead": aheadJson()}]}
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

type FakeHarbor = object
  port: Port
  thread: ref Thread[Port]

proc startFake(): FakeHarbor =
  withLock stateLock:
    cursor = InboxCursor()
    version = 0
    frames = @[]
    postBodies = @[]
  holdPosts.store(false)
  stopServer.store(false)
  result.port = freePort()
  new result.thread
  createThread(result.thread[], serve, result.port)
  sleep(100)

proc stop(fake: FakeHarbor) =
  stopServer.store(true)
  joinThread(fake.thread[])

proc posted(): int =
  withLock stateLock: result = postBodies.len

# ---------------------------------------------------------------------------
# The terminal
# ---------------------------------------------------------------------------

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), 200, 40)
  discard result.enableLayoutBinding()
  result.selectBase(bkVim, ksFlag)
  result.refreshMenuForKeymap()

proc row0(rt: TuiRuntime): string = rt.shellScreenOf().rows[0]

proc tickUntil(rt: TuiRuntime; source: AgentHarborSource;
               done: proc(): bool; seconds = 15): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard rt.tickAgentHarbor(source)
    if done(): return true
    sleep(10)
  false

proc shownSession(rt: TuiRuntime): string =
  let shown = rt.app.welcomeTabs.shownTab
  if shown.kind == wtkAgentSession: shown.agentSessionId else: ""

proc ready(rt: TuiRuntime; source: AgentHarborSource): bool =
  ## Listed, read, and the stream's resync read again (a step before that
  ## read would wait for it, as it should).
  rt.tickUntil(source, proc(): bool =
    source.listedCount == Ids.len and source.inbox.state.val == asReady and
      source.live.connected(skInbox) and source.inbox.heldAhead.known and
      source.inbox.heldAhead.next.len == 3)

suite "CTF-M7: the inbox in the terminal, over the live source":
  test "Alt+] opens the first item's session as a tab, before the server answers":
    let fake = startFake()
    defer: fake.stop()
    let rt = newRuntime()
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $fake.port.int, origin: soConfiguration))
    defer: source.close()
    rt.wireAgentHarbor(source)
    let isReady = rt.ready(source)
    let rowBefore = rt.row0()
    holdPosts.store(true)
    discard rt.handleToken(NextChord, 0)
    # No tick between the press and these reads: nothing waited.
    let shown = rt.shownSession()
    let tabs = source.strip.tabs.len
    let inFlight = source.inbox.inFlight
    discard rt.tickAgentHarbor(source)
    let rowAfter = rt.row0()
    let position = source.inbox.positionText
    holdPosts.store(false)
    let settled = rt.tickUntil(source, proc(): bool = source.inbox.inFlight == 0)
    check isReady
    check "\xE2\x8D\xBE3" in rowBefore
    check rt.app.agentHarborInbox.shown
    check shown == sessionOf("item-a")
    check tabs == 1
    check inFlight == 1
    check "\xE2\x8D\xBE3" in rowAfter
    check position == "1 of 3"
    check settled
    check posted() == 1

  test "the group's tooltips: the bell's count and place, the keys or why they cannot be typed":
    let fake = startFake()
    defer: fake.stop()
    let rt = newRuntime()
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $fake.port.int, origin: soConfiguration))
    defer: source.close()
    rt.wireAgentHarbor(source)
    let isReady = rt.ready(source)
    discard rt.tickAgentHarbor(source)
    let before = rt.app.agentHarborInbox
    discard rt.handleToken(NextChord, 0)
    discard rt.tickAgentHarbor(source)
    let after = rt.app.agentHarborInbox
    # This test's terminal (xterm, no keyboard protocol negotiated) cannot
    # send Alt+[ / Alt+] as one key, so the steps say so.
    let classic = not inboxChordsAvailable(rt.keyDelivery)
    check isReady
    check "3" in before.bellTitle
    check " of 3" notin before.bellTitle
    check "1 of 3" in after.bellTitle
    if classic:
      check InboxChordsUnavailableText in after.bellTitle
      check (InboxPreviousChord & " is unavailable") in after.prevTitle
      check (InboxNextChord & " is unavailable") in after.nextTitle
    else:
      check InboxPreviousChord in after.prevTitle
      check InboxNextChord in after.nextTitle

  test "Alt+[ from the first item, with nothing visited, wraps to the last":
    let fake = startFake()
    defer: fake.stop()
    let rt = newRuntime()
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $fake.port.int, origin: soConfiguration))
    defer: source.close()
    rt.wireAgentHarbor(source)
    let isReady = rt.ready(source)
    discard rt.handleToken(NextChord, 0)
    let first = rt.shownSession()
    discard rt.tickUntil(source, proc(): bool = source.inbox.inFlight == 0)
    discard rt.handleToken(PreviousChord, 0)
    let wrapped = rt.shownSession()
    discard rt.tickUntil(source, proc(): bool = source.inbox.inFlight == 0)
    check isReady
    check first == sessionOf("item-a")
    check wrapped == sessionOf("item-c")
    check source.inbox.positionText == "3 of 3"
    check source.strip.tabs.len == 2

  test "a click on the top bar's Next steps and opens the item's tab":
    let fake = startFake()
    defer: fake.stop()
    let rt = newRuntime()
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $fake.port.int, origin: soConfiguration))
    defer: source.close()
    rt.wireAgentHarbor(source)
    let isReady = rt.ready(source)
    discard rt.tickAgentHarbor(source)
    let next = rt.shellScreenOf().topBarLayout.segmentOf(tpInboxNext)
    # A left press and release on Next (SGR mouse, 1-based).
    discard rt.handleToken("\e[<0;" & $(next.col + 1) & ";1M", 0)
    discard rt.handleToken("\e[<0;" & $(next.col + 1) & ";1m", 0)
    let shown = rt.shownSession()
    check isReady
    check next.width == 1
    check shown == sessionOf("item-a")

  test "the bell opens the inbox popover; a row opens its session and closes it; Esc closes it":
    let fake = startFake()
    defer: fake.stop()
    let rt = newRuntime()
    let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: "http://127.0.0.1:" & $fake.port.int, origin: soConfiguration))
    defer: source.close()
    rt.wireAgentHarbor(source)
    let isReady = rt.ready(source)
    discard rt.tickAgentHarbor(source)
    let bell = rt.shellScreenOf().topBarLayout.segmentOf(tpInboxBell)
    proc click(row, col: int) =
      discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "M", 0)
      discard rt.handleToken("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "m", 0)
    click(0, bell.col)
    let opened = rt.app.inboxPopover.open
    let area = rt.app.inboxPopover.area
    let screen = rt.shellScreenOf().visibleRows().join("\n")
    # Esc closes it, and the bell opens it again.
    discard rt.handleToken("\e", 0)
    let closedByEsc = not rt.app.inboxPopover.open
    click(0, bell.col)
    let reopened = rt.app.inboxPopover.open
    # A press on item-b's row (its label is on the screen).
    var rowAt = -1
    let rows = rt.shellScreenOf().visibleRows()
    for r in area.row ..< min(rows.len, area.row + area.height):
      if "Session item-b" in rows[r]: rowAt = r
    if rowAt >= 0: click(rowAt, area.col + 4)
    discard rt.tickAgentHarbor(source)
    let shown = rt.shownSession()
    let closedByRow = not rt.app.inboxPopover.open
    check isReady
    check opened
    check area.row == 1
    check area.width > 0 and area.height > 0
    check "Session item-a" in screen and "Session item-c" in screen
    check closedByEsc
    check reopened
    check rowAt >= 0
    check shown == sessionOf("item-b")
    check closedByRow

  test "with no Agent Harbor server, the bell's operation says why and opens nothing":
    let rt = newRuntime()
    var outcome = RuntimeOutcome()
    rt.openInboxPopover(outcome)
    check not rt.app.inboxPopover.open
    check "no Agent Harbor server is followed" in rt.app.notification

  test "a step another front-end takes on the same cursor opens its tab here":
    let fake = startFake()
    defer: fake.stop()
    let here = newRuntime()
    let there = newRuntime()
    let url = "http://127.0.0.1:" & $fake.port.int
    let a = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: url, origin: soConfiguration))
    let b = newAgentHarborSource(AgentHarborServerChoice(found: true,
      baseUrl: url, origin: soConfiguration))
    defer: a.close()
    defer: b.close()
    here.wireAgentHarbor(a)
    there.wireAgentHarbor(b)
    let isReady = here.ready(a) and there.ready(b)
    discard there.handleToken(NextChord, 0)
    let followed = here.tickUntil(a, proc(): bool =
      discard there.tickAgentHarbor(b)
      here.shownSession() == sessionOf("item-a"))
    check isReady
    check followed

  test "the screens, for review, when CTF_M7_SCREENS_OUT names a directory":
    # Not an assertion of its own: the cases above are. With the variable
    # set, the frames of the walk are written there through the real
    # compositor (`renderShellTree` into a `ScreenBuffer`), as SVG in the
    # screen's colours and as plain text, for the review screenshots.
    let dir = getEnv("CTF_M7_SCREENS_OUT")
    if dir.len == 0:
      skip()
    else:
      createDir(dir)
      let fake = startFake()
      defer: fake.stop()
      let rt = newRuntime()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: "http://127.0.0.1:" & $fake.port.int, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      let isReady = rt.ready(source)
      proc shot(name: string) =
        discard rt.tickAgentHarbor(source)
        let model = rt.app.shellModel(200, 40)
        let h = newTerminalTestHarness(200, 40)
        defer: h.dispose()
        h.mount(proc(r: TerminalRenderer): TerminalNode =
          renderShellTree(model, r, 200, 40))
        let buf = h.screenBuffer()
        writeFile(dir / name & ".svg", encodeSvg(buf))
        writeFile(dir / name & ".txt", encodePlaintext(buf))
      shot("ctf-m7-tui-1-group")
      discard rt.handleToken(NextChord, 0)
      discard rt.tickUntil(source, proc(): bool = source.inbox.inFlight == 0)
      shot("ctf-m7-tui-2-next")
      discard rt.handleToken(PreviousChord, 0)
      discard rt.tickUntil(source, proc(): bool = source.inbox.inFlight == 0)
      shot("ctf-m7-tui-3-prev-wraps")
      var outcome = RuntimeOutcome()
      rt.openInboxPopover(outcome)
      shot("ctf-m7-tui-4-popover")
      check isReady
      check fileExists(dir / "ctf-m7-tui-4-popover.svg")

  test "with no Agent Harbor server, Alt+] is inert and says why":
    let rt = newRuntime()
    let outcome = rt.handleToken(NextChord, 0)
    check rt.shownSession() == ""
    check "no Agent Harbor server is followed" in rt.app.notification or
      "no Agent Harbor server is followed" in outcome.refused
