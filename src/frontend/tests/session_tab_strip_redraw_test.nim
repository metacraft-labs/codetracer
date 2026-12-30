## session_tab_strip_redraw_test.nim
##
## A PRESS ON THE SESSION STRIP SURVIVES A REDRAW.
##
## Every redraw of the window asks for the session strip again
## (`ui/menu.nim`'s `requestSessionTabsRenderSoon`), and the strip used to be
## drawn anew each time: every node in it, "+" included, was replaced. A
## browser sends `click` only when the press and the release land on the same
## node, so a press on "+" whose release came after a redraw opened no tab. On
## a busy window, which redraws many times a second, the first click on "+"
## often did nothing (the multi-window scenario's `session-add` step, at load
## ~105).
##
## The strip is now drawn again only when what it shows changes: its tabs'
## labels, the active tab, or how many fit. This suite holds both halves: a
## redraw that changes nothing keeps the node a press went down on, in the
## document; a redraw after a new tab, a renamed tab or another active tab
## draws the new strip.
##
## REAL: `ui/session_tabs.requestSessionTabsRender` (the call every redraw
## makes) and the window's `data` from `types`, over jsdom's DOM. No stand-in:
## `legacy_loop_dom_bootstrap` supplies the import-time Monaco models the
## legacy UI tree builds when it loads, as for the other renderer suites.
## jsdom has no layout, so every width reads 0, and a strip without room
## holds no tab (`captionStripWebFitOf`): the suite gives it its width.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import ./legacy_loop_dom_bootstrap
import std/jsffi
import ../viewmodel/host/desktop_electron

# The strip's first render starts the window's Agent Harbor feed
# (`session_tabs` -> `agent_harbor_sessions.startAgentHarborSessions`), which
# listens on the main process's IPC. jsdom has no Electron, so the suite
# installs the renderer's IPC the way the other DOM suites do: a main process
# that names no server. The strip then holds only the recordings' tabs, which
# is what this suite measures.
desktop_electron.rendererIpc = RendererIpc(
  send: proc(channel: cstring; payload: JsObject) = discard,
  listen: proc(channel: cstring; handler: proc(payload: JsObject)) = discard)
import std/[dom]

import ../types
import ../ui/[agent_activity, agent_workspace, layout, editor, trace, session_switch, session_tabs]

proc failExit() {.importjs: "(function() { process.exitCode = 1; })()".}
proc isConnected(n: Element): bool {.importjs: "(!!#.isConnected)".}
proc setClientWidth(el: Element; w: int) {.importjs: "Object.defineProperty(#, 'clientWidth', { configurable: true, value: # })".}
proc dispatchWindowResize() {.importjs: "window.dispatchEvent(new window.Event('resize'))".}

const ExpectedChecks = 22
var checks = 0
var failedChecks = 0
var caseFailed = false

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    inc failedChecks
    caseFailed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

proc endCase(name: string) =
  echo(if caseFailed: "  [FAILED] " else: "  [OK] ", name)
  caseFailed = false

proc plus(): Element = document.querySelector(cstring"#session-tab-bar .session-tab-add")
proc tabLabels(): seq[string] =
  for el in document.querySelectorAll(cstring"#session-tab-bar .session-tab-label"):
    result.add $el.textContent

echo ""
echo "[Suite] the session strip and the redraws around a press"

block:
  requestSessionTabsRender(data)
  setClientWidth(document.getElementById(cstring"session-tab-bar"), 900)
  dispatchWindowResize()
  requestSessionTabsRender(data)
  let pressed = plus()
  ck not pressed.isNil, "the strip draws its \"+\""
  # A press goes down on "+", the window redraws, the press comes up.
  requestSessionTabsRender(data)
  requestSessionTabsRender(data)
  ck plus() == pressed, "a redraw that changes nothing keeps the \"+\" the press went down on"
  ck pressed.isConnected, "and it is still in the document, where the release lands"
  endCase("a redraw that changes nothing keeps the strip's nodes")

block:
  let before = plus()
  let second = newReplaySession(ReplaySessionId(data.sessions.len))
  second.startOptions = StartOptions()
  data.sessions.add second
  requestSessionTabsRender(data)
  ck tabLabels() == @["Trace 1", "Trace 2"], "a new tab is drawn: " & $tabLabels()
  ck plus() != before, "the strip was drawn again"
  data.activeSessionIndex = 1
  let beforeSwitch = plus()
  requestSessionTabsRender(data)
  ck plus() != beforeSwitch, "another active tab draws the strip again"
  data.activeSessionIndex = 0
  second.startOptions.edit = true
  second.startOptions.folder = cstring"/work/project"
  requestSessionTabsRender(data)
  ck tabLabels() == @["Trace 1", "project"], "a renamed tab is drawn: " & $tabLabels()
  endCase("a new, renamed or newly active tab draws the strip again")

block:
  let child = newReplaySession(ReplaySessionId(data.sessions.len))
  child.startOptions = StartOptions()
  child.parentSessionId = int(data.sessions[0].id)
  child.subTabKind = cstring"macro"
  child.subTabLabel = cstring"Macro: defOpcodes"
  child.subTabState = cstring"loading"
  child.calmSubTabLoad = true
  data.sessions.add child
  requestSessionTabsRender(data)
  let loadingPill = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='2']")
  ck not loadingPill.isNil, "child sub-tab 2 is rendered inside workspace tab 0"
  ck loadingPill.getAttribute(cstring"data-state") == cstring"loading",
    "sub-tab 2 renders in loading state"
  # Unchanged redraw preserves the pill node.
  requestSessionTabsRender(data)
  ck document.querySelector(cstring"#session-tab-0 [data-ct-subtab='2']") == loadingPill,
    "unchanged sub-tab redraw preserves DOM node"
  # Transitioning loading -> ready redraws cleanly.
  child.subTabState = cstring"ready"
  child.calmSubTabLoad = false
  data.activeSessionIndex = data.sessions.len - 1
  requestSessionTabsRender(data)
  let readyPill = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='2']")
  ck not readyPill.isNil and readyPill.getAttribute(cstring"data-state") == cstring"ready",
    "sub-tab 2 transitions to ready state"
  ck readyPill.getAttribute(cstring"data-active") == cstring"true",
    "sub-tab 2 becomes active"
  endCase("same-workspace sub-tab loading -> ready transitions redraw cleanly")

block:
  # Workspace tab shows workspace folder name (`failing-test`) instead of
  # `static@19`, test runs open as `kind="test"` sub-tabs, and sub-tabs adapt
  # between expanded descriptive labels (wide strip) and compact numeric pills
  # with tooltips (narrow strip).
  data.sessions[0].trace = Trace(
    program: cstring"/tmp/failing-test/static@19",
    workdir: cstring"/tmp/failing-test")
  let testChild = newReplaySession(ReplaySessionId(data.sessions.len))
  testChild.startOptions = StartOptions()
  testChild.parentSessionId = int(data.sessions[0].id)
  testChild.subTabKind = cstring"test"
  testChild.subTabLabel = cstring"Test: decodes positive sensor deltas"
  testChild.subTabState = cstring"ready"
  data.sessions.add testChild
  data.activeSessionIndex = data.sessions.len - 1

  let bar = document.getElementById(cstring"session-tab-bar")
  setClientWidth(bar, 900)
  dispatchWindowResize()
  requestSessionTabsRender(data)
  ck tabLabels()[0] == "failing-test",
    "workspace tab shows workspace folder name, got: " & tabLabels()[0]
  ck bar.getAttribute(cstring"data-subtab-mode") == cstring"expanded",
    "wide strip renders expanded sub-tab labels"
  let sub1 = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='1']")
  let sub2 = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='2']")
  let sub3 = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='3']")
  ck not sub1.isNil and $sub1.textContent == "static@19",
    "sub-tab 1 shows primary recording label static@19, got: " & (if sub1.isNil: "<nil>" else: $sub1.textContent)
  ck not sub2.isNil and $sub2.textContent == "defOpcodes",
    "sub-tab 2 shows macro label defOpcodes, got: " & (if sub2.isNil: "<nil>" else: $sub2.textContent)
  ck not sub3.isNil and $sub3.textContent == "decodes positive sensor deltas",
    "sub-tab 3 shows test label, got: " & (if sub3.isNil: "<nil>" else: $sub3.textContent)
  ck sub3.getAttribute(cstring"data-subtab-kind") == cstring"test",
    "sub-tab 3 carries data-subtab-kind=test"

  # Shrink strip -> collapses to compact numeric pills (`1`, `2`, `3`) with full tooltips.
  setClientWidth(bar, 240)
  dispatchWindowResize()
  requestSessionTabsRender(data)
  ck bar.getAttribute(cstring"data-subtab-mode") == cstring"compact",
    "narrow strip collapses sub-tabs to compact numeric pills"
  let cSub1 = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='1']")
  let cSub2 = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='2']")
  let cSub3 = document.querySelector(cstring"#session-tab-0 [data-ct-subtab='3']")
  ck not cSub1.isNil and $cSub1.textContent == "1" and cSub1.getAttribute(cstring"title") == cstring"static@19",
    "compact sub-tab 1 shows '1' with static@19 tooltip"
  ck not cSub2.isNil and $cSub2.textContent == "2" and cSub2.getAttribute(cstring"title") == cstring"Macro: defOpcodes",
    "compact sub-tab 2 shows '2' with Macro: defOpcodes tooltip"
  ck not cSub3.isNil and $cSub3.textContent == "3" and cSub3.getAttribute(cstring"title") == cstring"Test: decodes positive sensor deltas",
    "compact sub-tab 3 shows '3' with full test tooltip"
  endCase("workspace tab name and adaptive expanded/compact sub-tab labels")

echo "CHECKS: " & $checks
if checks != ExpectedChecks:
  echo "  [FAILED] assertion count is " & $checks & ", expected " & $ExpectedChecks
  failExit()
if failedChecks > 0:
  failExit()
