## host_clients_reload_test.nim — a reloaded `ct host` page keeps the
## sessions of the replay tabs it lists (`index/host_clients`).
##
## A `ct host` client's page holds one replay, and one server session over
## it, per replay tab. When the page reloads — a client the server knows
## presents another page document (`ct_page`) — the page lists the replay tabs
## it still has in its tab manifest (`ct_tabs`, `index/host_tab_manifest`).
## The server must resume every listed tab the client still holds, with its
## replay and its last position, and release (close the session, stop the
## replay of) only the tabs the manifest omits, the first tab included. A
## reload without a manifest lists the first tab alone. A reconnect of the
## same page document is not a reload: it keeps every tab, whatever it lists,
## and is not sent its later tabs' loads again, which that page still has.
##
## The defect this pins: a reload kept the first tab only. Every other tab's
## replay was stopped, and nothing a later tab was told was kept, so a
## reloaded page had nothing to rebuild its later tabs from.
##
## What is real, and the stand-ins. Real: `host_clients` (`connect`, the
## routing it installs, the per-tab bookkeeping and the messages kept for a
## next socket), the DAP router a replay's events and a tab's requests go
## through (`ipc_subsystems/dap`, its server arm) and the served-client
## context. Stand-ins: the Backend Manager socket, which hands the router the
## frames a replay sends and records the frames written to it; the window's
## send, which does what `ct host`'s does (`ipc_utils`, its `server` arm):
## serialize, key a DAP event by its kind, and hand both to `ipc.route`; and
## each page, a socket that records what it is sent. No replay is started or
## stopped for real: `stopReplay` records the replay it was asked to stop.
## The same scenario against a real `ct host` and real replays is
## `src/tests/ct_host/test_ct_host_reload_resumes_every_listed_tab.nim`.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under
## node).

import std/[asyncjs, jsffi, strutils, unittest]

import ../../common/assertion_tally
# Before the index modules: one of them `require`s `./helpers` as it loads,
# which resolves beside the shipped `index.js`, not beside this suite.
import lib/src_relative_require
import ../lib/jslib
import ../index/[base_handlers, bootstrap_cache, electron_vars, host_clients,
                 host_tab_manifest, served_client]
import ../index/ipc_subsystems/dap

# One line: `ci/lib/run-nim-test-lane.sh` reads this spelling as the runtime
# assertion count.
const ExpectedAssertions = 72

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc jsonParse(text: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc jsonStringify(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc jsTypeOf(o: JsObject): cstring {.importjs: "(typeof #)".}

const
  Client = "client-reload"
  SelectionChannel = cstring"CODETRACER::dap-replay-selected"
  EventChannel = cstring"CODETRACER::dap-receive-event"
  Tabs = [0, 1, 2]
    ## The page's replay tabs: its first tab and two "+" tabs.
  Replays = [10, 11, 12]
    ## Each tab's replay. Not the tab ids: a replay id is the Backend
    ## Manager's, and a mix-up of the two must not pass.
  Ticks = [100, 200, 300]
    ## Where each tab's replay stopped last: three different positions.

# ---------------------------------------------------------------------------
# The Backend Manager socket
# ---------------------------------------------------------------------------

var written: seq[JsObject] = @[]
var streamHandler: proc(data: cstring)

proc frameBody(frame: cstring): JsObject =
  let text = $frame
  let headerEnd = text.find("\r\n\r\n")
  doAssert headerEnd > 0, "a frame without a Content-Length header: " & text
  jsonParse(cstring(text[headerEnd + 4 .. ^1]))

let backend = newJsObject()
backend["write"] = proc(frame: cstring) =
  written.add frameBody(frame)
backend["on"] = proc(event: cstring; handler: proc(data: cstring)) =
  doAssert event == cstring"data"
  streamHandler = handler
backendManagerSocket = backend
setupProxyForDap(backend)

proc replayStops(replayId: int; ticks: int) =
  ## Replay `replayId` stops at `ticks`: its `ct/complete-move`, tagged with
  ## the replay (`ctReplayId`) as the Backend Manager relays every message.
  let text = $jsonStringify(js{
    "type": cstring"event", "event": cstring"ct/complete-move",
    "body": js{"location": js{"rrTicks": ticks}}, "ctReplayId": replayId})
  streamHandler(cstring("Content-Length: " & $text.len & "\r\n\r\n" & text))

# ---------------------------------------------------------------------------
# The window, the server and its pages
# ---------------------------------------------------------------------------

var ipc: FrontendIPC
  ## The index's IPC of the server under test: `host_clients` routes through
  ## its `route`.
var stopped: seq[int] = @[]
  ## The replays the server under test stopped, in order.
var started = 0
  ## How many replays the server under test asked to start.

proc windowSend(channel: cstring; response: JsObject) =
  ## The index sends `response` on `channel`, as `ct host`'s window does it.
  let key =
    if channel == EventChannel:
      bootstrapDapEventKey(response["event"].to(cstring))
    else:
      cstring""
  ipc.route(channel, key, jsonStringify(response))

mainWindow = js{"webContents": js{"send": functionAsJS(windowSend)}}

type Page = ref object
  ## One page load: a socket recording what the server sends it.
  socket: WebSocket
  sent: seq[(cstring, JsObject)]

proc newPage(): Page =
  let page = Page()
  page.socket = WebSocket(
    emit: proc(id: cstring; value: cstring) =
      page.sent.add((id, jsonParse(value))),
    off: proc(id: cstring; handler: JsObject) = discard)
  page

proc noReplay(): Future[ReplayStart] {.async.} =
  inc started
  return ReplayStart(replayId: -1, error: cstring"no replay is started here")

proc newServer(): HostClients =
  ipc = initFrontendIPC()
  stopped = @[]
  started = 0
  result = newHostClients(ipc, -1)
  result.stopReplay = proc(replayId: int) = stopped.add replayId
  result.startReplay = noReplay
  result.installRouting()

proc selection(replayId: int; tab = -1): JsObject =
  ## A replay selection as the index sends it (`traces.announceReplaySelected`):
  ## stamped with the tab whose load opened it, when a tab's did.
  result = js{"trace": js{"program": cstring"calc"}, "replayId": replayId}
  if tab >= 0:
    result["tab"] = tab

proc threeTabs(): (HostClients, HostClient, Page) =
  ## A client whose page (document `doc-1`) has three replay tabs, each on
  ## its own replay, stopped at its own position.
  let hc = newServer()
  let page = newPage()
  let c = hc.connect(page.socket, Client, "doc-1")
  # The startup opens the trace the server serves; the waiting client's first
  # tab takes that replay.
  windowSend(SelectionChannel, selection(Replays[0]))
  # The page opens two more tabs, each of which loads the trace into a replay
  # of its own: the index answers the client's own request.
  for tab in 1 .. 2:
    let replayId = Replays[tab]
    runAsClient(c.toJs, proc() =
      windowSend(SelectionChannel, selection(replayId, tab)))
  for tab in Tabs:
    replayStops(Replays[tab], Ticks[tab])
  (hc, c, page)

proc manifestOf(tabs: openArray[int]): string =
  ## The page's tab manifest listing `tabs`, as the page sends it (`ct_tabs`).
  var entries: seq[TabManifestEntry] = @[]
  for tab in tabs:
    entries.add TabManifestEntry(tab: tab, recording: "recording-" & $tab)
  encodeTabManifest(entries)

# ---------------------------------------------------------------------------
# What a page was told, read per tab
# ---------------------------------------------------------------------------

proc tabOf(payload: JsObject): int =
  ## The tab a message is for: its `tab`, a DAP message's `sessionId`, or the
  ## first tab when it names none.
  for field in [cstring"tab", cstring"sessionId"]:
    let value = payload[field]
    if not value.isNil and not value.isUndefined and
       jsTypeOf(value) == cstring"number":
      return value.to(int)
  0

proc selectionsOf(page: Page; tab: int): seq[int] =
  ## The replays `page` was told its tab `tab` holds, in order.
  for (channel, payload) in page.sent:
    if channel == SelectionChannel and payload.tabOf == tab:
      result.add payload["replayId"].to(int)

proc positionsOf(page: Page; tab: int): seq[int] =
  ## The positions `page` was told its tab `tab` stopped at, in order.
  for (channel, payload) in page.sent:
    if channel == EventChannel and
       payload["event"].to(cstring) == cstring"ct/complete-move" and
       payload.tabOf == tab:
      result.add payload["body"]["location"]["rrTicks"].to(int)

proc replayOfRequest(c: HostClient; tab: int): int =
  ## The replay a request of `c`'s tab `tab` runs on: the one the router
  ## selects before forwarding it, or -1 when the router drops it.
  noteReplaySelected(-1)  # so the router writes the selection it makes
  written = @[]
  runAsClient(c.toJs, proc() =
    discard onDapRawMessage(nil, js{
      "seq": 1, "type": cstring"request", "command": cstring"ct/load-locals",
      "arguments": newJsObject(), "sessionId": tab}))
  result = -1
  var selected = -1
  for frame in written:
    let command = frame["command"].to(cstring)
    if command == cstring"ct/select-replay":
      selected = frame["arguments"].to(int)
    elif command == cstring"ct/load-locals":
      return selected

# ---------------------------------------------------------------------------
# The scenarios
# ---------------------------------------------------------------------------

suite "a reloaded ct host page keeps the replay tabs it lists":

  test "the three tabs hold three replays at three positions":
    let (_, c, page) = threeTabs()
    for tab in Tabs:
      ck page.selectionsOf(tab) == @[Replays[tab]]
      ck page.positionsOf(tab) == @[Ticks[tab]]
      ck c.replayOfRequest(tab) == Replays[tab]

  test "a reload listing all three tabs resumes each, at its position":
    let (hc, c, _) = threeTabs()
    let reloaded = newPage()
    let resumed = hc.connect(reloaded.socket, Client, "doc-2", manifestOf(Tabs))
    ck resumed == c
    # No replay was stopped, and none had to be started again.
    ck stopped.len == 0
    ck started == 0
    for tab in Tabs:
      # Each tab is told its own replay and where that replay stopped...
      ck reloaded.selectionsOf(tab) == @[Replays[tab]]
      ck reloaded.positionsOf(tab) == @[Ticks[tab]]
      # ...and its requests still run on that replay.
      ck c.replayOfRequest(tab) == Replays[tab]

  test "a reload listing the first and third tabs releases the second alone":
    let (hc, c, _) = threeTabs()
    let reloaded = newPage()
    # Tab 7 is listed but not the client's: it is ignored.
    discard hc.connect(reloaded.socket, Client, "doc-2", manifestOf([0, 2, 7]))
    ck stopped == @[Replays[1]]
    ck started == 0
    for tab in [0, 2]:
      ck reloaded.selectionsOf(tab) == @[Replays[tab]]
      ck reloaded.positionsOf(tab) == @[Ticks[tab]]
      ck c.replayOfRequest(tab) == Replays[tab]
    # The released tab is told nothing, and its requests reach no replay.
    ck reloaded.selectionsOf(1).len == 0
    ck reloaded.positionsOf(1).len == 0
    ck c.replayOfRequest(1) == -1
    ck reloaded.selectionsOf(7).len == 0
    ck c.replayOfRequest(7) == -1
    # Its replay's later events reach no page: the replay is no one's.
    replayStops(Replays[1], 999)
    ck reloaded.positionsOf(1).len == 0

  test "a reload without a manifest keeps the first tab alone":
    let (hc, c, _) = threeTabs()
    let reloaded = newPage()
    discard hc.connect(reloaded.socket, Client, "doc-2")
    ck stopped == @[Replays[1], Replays[2]]
    ck started == 0
    ck reloaded.selectionsOf(0) == @[Replays[0]]
    ck reloaded.positionsOf(0) == @[Ticks[0]]
    ck c.replayOfRequest(0) == Replays[0]
    for tab in [1, 2]:
      ck reloaded.selectionsOf(tab).len == 0
      ck reloaded.positionsOf(tab).len == 0
      ck c.replayOfRequest(tab) == -1

  test "a manifest that does not parse is no manifest":
    let (hc, _, _) = threeTabs()
    let reloaded = newPage()
    discard hc.connect(reloaded.socket, Client, "doc-2", "[{\"tab\": 1")
    ck stopped == @[Replays[1], Replays[2]]
    ck reloaded.selectionsOf(0) == @[Replays[0]]

  test "a reconnect of the same page keeps every tab, whatever it lists":
    let (hc, c, _) = threeTabs()
    # socket.io repeats the query its page was created with on every
    # reconnect, so what a reconnect lists is stale: it is not read.
    let again = newPage()
    discard hc.connect(again.socket, Client, "doc-1", manifestOf([0]))
    ck stopped.len == 0
    ck started == 0
    for tab in Tabs:
      ck c.replayOfRequest(tab) == Replays[tab]
    # Sent the first tab's replay and position with the client's messages,
    # as every new socket is...
    ck again.selectionsOf(0) == @[Replays[0]]
    ck again.positionsOf(0) == @[Ticks[0]]
    # ...but not the later tabs' loads again: the page still has them.
    for tab in [1, 2]:
      ck again.selectionsOf(tab).len == 0
      ck again.positionsOf(tab).len == 0

  test "a reload whose manifest leaves out the first tab releases it too":
    let (hc, c, _) = threeTabs()
    let reloaded = newPage()
    discard hc.connect(reloaded.socket, Client, "doc-2", manifestOf([1, 2]))
    ck stopped == @[Replays[0]]
    for tab in [1, 2]:
      ck reloaded.selectionsOf(tab) == @[Replays[tab]]
      ck reloaded.positionsOf(tab) == @[Ticks[tab]]
      ck c.replayOfRequest(tab) == Replays[tab]
    # The first tab's replay and position are no one's: not sent, and its
    # requests do not reach that replay.
    ck Replays[0] notin reloaded.selectionsOf(0)
    ck reloaded.positionsOf(0).len == 0
    ck c.replayOfRequest(0) != Replays[0]
    # The first tab is given a replay again, as a new client's is.
    ck started == 1

  test "a resumed tab keeps its own position, not another tab's":
    let (hc, _, _) = threeTabs()
    # Tab 2 steps on after the first page load; tab 1 does not.
    replayStops(Replays[2], 301)
    let reloaded = newPage()
    discard hc.connect(reloaded.socket, Client, "doc-2", manifestOf(Tabs))
    ck reloaded.positionsOf(1) == @[Ticks[1]]
    ck reloaded.positionsOf(2) == @[301]

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
