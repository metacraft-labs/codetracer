## cell_history_across_recordings_dom_test.nim
##
## A CELL IN CELL HISTORY BELONGS TO THE TAB IT WAS PICKED IN.
##
## ## The defect this pins
##
## Clicking a cell of the Terminal Output pane's screen fills the Cell History
## pane with that cell's writes (`ui/terminal_output` -> `ui/cell_history.
## selectCellFromTerminalOutput` -> `CellHistoryVM.selectCell`) and rings the
## cell (`TerminalOutputVM.selectedCellCol` / `selectedCellRow`). A trace
## loaded into the tab restarts the pane (`TerminalOutputComponent.restart`),
## which cleared its lines and screen and nothing else: Cell History kept
## listing the replaced recording's writes, and activating a row sent the NEW
## recording a `ct/event-jump` to the old recording's event index. The ring
## stayed on the new screen at the old coordinates. Closing the tab
## (`session_switch.closeSession`) disposed its ViewModels and restarted no
## pane, so the closed tab's cell stayed listed too.
##
## Cell History is one panel for the window, and its jumps went to whichever
## tab's store its pane was last rendered over: the pick bound none. A cell
## picked in tab 1 and activated from a pane drawn over tab 0 moved tab 0's
## recording.
##
## ## What is asserted
##
## * CONTROL: a cell picked on tab 0's screen lists the cell's write in
##   the Cell History pane, under its header, and rings the cell.
## * Tab 0's pane restarts (a trace loaded into the tab): the Cell History
##   pane is back to its empty hint, and the ring is gone.
## * A cell picked in tab 1's pane stays listed when tab 0's pane restarts.
## * With that cell shown and the panel rendered again over tab 0, a click on
##   its row sends `ct/event-jump` over tab 1's backend and not tab 0's.
## * Tab 1's pane restarting drops the cell; so does closing tab 1.
##
## Against the base, the second, fourth, fifth and sixth scenarios fail: the
## entry is still listed (`data-empty` "false", one `.cell-history-entry`),
## the ring is still on column 0, and the jump goes over tab 0's backend.
##
## ## What is real, and the one stand-in
##
## REAL: `types`' window `Data`, its first session and a second tab built as
## `session_switch.createNewSession` builds one (`event_helpers.
## attachSessionApis`); each tab's `DebuggerSession` and panel ViewModels;
## each tab's Terminal Output component (`utils.makeTerminalOutputComponent`)
## over its tab's `TerminalOutputVM`, wired as `ui_js` wires it
## (`initTerminalOutputVMFromSession`); the pick through the screen view's
## cell-press entry (`TerminalOutputVM.selectScreenCell`); the component's
## `restart`, which `ui_js.onTraceLoaded` calls; `session_switch.
## closeSession`; the Cell History pane rendered by the panel host into
## jsdom's DOM, and its row's click. Each tab's requests are read where
## `newDapBackendService` reports them (`onSend`, the renderer's test-mode
## request recorder).
##
## THE ONE STAND-IN: the `ipc` object's `send` discards frames. There is no
## main process here, and nothing under test goes through it.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import ./legacy_loop_dom_bootstrap
import std/[unittest, jsffi, dom]

import ../types
import ../utils
import ../dap_backend
import ../event_helpers
# `session_switch` compiles only when entered where the renderer enters it:
# at `renderer`, then `ui/layout` (`debug_toolbar_follows_active_tab_test`).
import ../renderer
import ../ui/layout
import ../ui/session_switch
import ../ui/session_viewmodels
import ../ui/panel_host
import ../ui/terminal_output
from ../ui/pane_host_lookup import tabOfPaneHost
import ../viewmodel/session_vm
import ../viewmodel/sdk/debugger_session
from ../viewmodel/store/types as vmtypes import TerminalOutputEvent
from ../viewmodel/viewmodels/terminal_output_vm import TerminalOutputVM,
  setEvents, selectScreenCell
from isonim/web/dom_api as isonim_dom import nil
import isonim/core/signals

const ExpectedChecks = 18

var checks = 0
var failedChecks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failedChecks
  check cond

template scenario(name: string; body: untyped) =
  block:
    let failedBefore = failedChecks
    body
    echo(if failedChecks == failedBefore: "  [OK] " else: "  [FAILED] ", name)

proc queryText(host: Element; selector: cstring): cstring {.importjs:
  "((#.querySelector(#) || {}).textContent || '')".}
proc queryAttr(host: Element; selector, name: cstring): cstring {.importjs:
  "((#.querySelector(#) || {getAttribute: function() { return ''; }}).getAttribute(#) || '')".}
proc countMatching(host: Element; selector: cstring): int {.importjs:
  "#.querySelectorAll(#).length".}
proc clickFirst(host: Element; selector: cstring) {.importjs:
  "#.querySelector(#).click()".}

proc initComponentRegistry(ui: Components) =
  for content in Content:
    ui.componentMapping[content] = JsAssoc[int, Component]{}
    ui.openComponentIds[content] = @[]

# ---------------------------------------------------------------------------
# The window: two tabs with their sessions, a Terminal Output component in
# each, and the Cell History pane in tab 0's container
# ---------------------------------------------------------------------------

let ipc = JsObject{}
ipc.send = proc(channel: cstring, packet: JsObject) = discard
data.ipc = ipc
data.dapApi.ipc = ipc
data.ui.initComponentRegistry()

proc addTab(): ReplaySession =
  let sessionId = data.sessions.len
  result = newReplaySession(ReplaySessionId(sessionId))
  attachSessionApis(result, sessionId, data.ipc)
  result.services = Services(debugger: DebuggerService(),
    editor: EditorService(open: JsAssoc[cstring, TabInfo]{}))
  result.ui = Components(editors: JsAssoc[cstring, EditorViewComponent]{})
  result.ui.initComponentRegistry()
  result.startOptions = StartOptions()
  data.sessions.add(result)

var jumpsSent: array[2, int]
  ## The `ct/event-jump` requests each tab's backend was handed.

proc buildSessionVMs(session: ReplaySession; tab: int): SessionViewModel =
  ## What `configureSessionMiddleware` builds for a page-owned tab, its
  ## backend reporting each request it sends.
  let vms = ensureViewModels(session)
  vms.debuggerSession = newDebuggerSession(newDapBackendService(session.dapApi,
    onSend = proc(command: cstring; args: JsObject) =
      if command == cstring"ct/event-jump":
        inc jumpsSent[tab]))
  vms.vm = vms.debuggerSession.session
  vms.vm.initializePanelViewModels()
  vms.vm

let tab0 = data.sessions[0]
let tab1 = addTab()
let vm0 = buildSessionVMs(tab0, 0)
let vm1 = buildSessionVMs(tab1, 1)

proc terminalOf(tab: int; vms: SessionViewModel): TerminalOutputComponent =
  ## The tab's Terminal Output component, registered in that tab's registry
  ## as `utils.makeComponent` does while the tab is active, over the tab's
  ## ViewModel as `ui_js.initPanelViewModels` hands it.
  data.activeSessionIndex = tab
  result = data.makeTerminalOutputComponent(0)
  initTerminalOutputVMFromSession(vms.terminalOutputVM)
  data.activeSessionIndex = 0

let terminal0 = terminalOf(0, vm0)
let terminal1 = terminalOf(1, vm1)
let out0 = vm0.terminalOutputVM
let out1 = vm1.terminalOutputVM

proc writes(text: string): seq[TerminalOutputEvent] =
  ## A recording whose one write puts `text` at the top left of the screen.
  @[TerminalOutputEvent(content: text, rrTicks: 1, eventIndex: 0,
                        logIndex: 0, stdout: true)]

out0.setEvents(writes("A"), cols = 20, rows = 4)
out1.setEvents(writes("B"), cols = 20, rows = 4)

let container = document.createElement("div")
container.id = "session-container-0"
container.class = "session-container"
document.body.appendChild(container)
let host = document.createElement("div")
host.id = "cellHistoryComponent-0"
container.appendChild(host)

setPanelSessionResolver(proc(h: isonim_dom.Element): SessionViewModel =
  data.sessionVMOfTab(tabOfPaneHost(h)))

var mount = mountPanel(cast[isonim_dom.Element](host), Content.CellHistory)

proc listedEntries(): int =
  countMatching(host, ".cell-history-entry")

proc panelEmpty(): cstring =
  queryAttr(host, ".cell-history-component", "data-empty")

scenario "CONTROL: a cell picked on tab 0's screen lists its write":
  out0.selectScreenCell(0, 0)
  ck listedEntries() == 1
  ck panelEmpty() == "false"
  ck $queryText(host, ".cell-history-cell") == "Event 0 · Cell (0, 0)"
  ck out0.selectedCellCol.val == 0

scenario "a trace loaded into tab 0 drops the cell picked in it":
  terminal0.restart()
  ck listedEntries() == 0
  ck panelEmpty() == "true"
  ck out0.selectedCellCol.val == -1
  ck out0.selectedCellRow.val == -1

scenario "a cell picked in tab 1 stays when tab 0 loads a trace":
  out1.selectScreenCell(0, 0)
  ck listedEntries() == 1
  terminal0.restart()
  ck listedEntries() == 1
  ck out1.selectedCellCol.val == 0

scenario "a row of tab 1's cell jumps tab 1, from a panel drawn over tab 0":
  # The panel is rendered again over tab 0 (a layout reset, the panel closed
  # and opened) while it shows tab 1's cell.
  mount.dispose()
  mount = mountPanel(cast[isonim_dom.Element](host), Content.CellHistory)
  ck listedEntries() == 1
  jumpsSent = [0, 0]
  clickFirst(host, ".cell-history-entry")
  ck jumpsSent[1] >= 1
  ck jumpsSent[0] == 0

scenario "and goes when tab 1 loads a trace":
  terminal1.restart()
  ck listedEntries() == 0

scenario "closing the tab a cell came from empties the panel in the other tab":
  # The trace tab 1 loaded arrives, and a cell of it is picked.
  out1.setEvents(writes("C"), cols = 20, rows = 4)
  out1.selectScreenCell(0, 0)
  ck listedEntries() == 1
  closeSession(data, 1)
  ck data.sessions.len == 1
  ck listedEntries() == 0

mount.dispose()

if checks != ExpectedChecks:
  echo "  [FAILED] every check ran: expected ", ExpectedChecks, ", ran ", checks
  inc failedChecks
echo "CHECKS: ", checks
if failedChecks > 0:
  {.emit: "process.exitCode = 1;".}
