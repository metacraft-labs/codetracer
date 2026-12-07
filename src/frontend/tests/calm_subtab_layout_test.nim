## calm_subtab_layout_test.nim
##
## A SAME-WORKSPACE RECORDING SUB-TAB OPENS WITH ITS RECORDING'S LAYOUT.
##
## A test opened from TESTS (or a Nim compile-time trace) opens as a calm
## sub-tab of the workspace's tab (Multi-Window-Tab-Management.md,
## "Same-workspace trace sub-tabs"). `createBackgroundSubTabSession` clones the
## workspace's arrangement into the new session's `savedLayoutConfig`, and the
## background branch of `ui_js.onInit` used that clone in preference to the
## layout the recording's init answer carries. So a recording opened from an
## edit workspace came up in the EDIT arrangement: FILES, VCS, TESTS, the
## editor and CONSTRAINTS, and none of the debugger panels the sub-tab must
## reveal when it becomes ready (rule 4 of "Smart calm in-place loading"). PLAT-62's
## capture spec measured it on the desktop: a Constraints pane in a recording's
## tab, where the Debug default places none (Noir-Studio.md §9.2.1).
##
## REAL: `ui/session_switch.backgroundSubTabLayout` (the choice `onInit`
## makes), over a sub-tab session holding the workspace's cloned arrangement
## as `createBackgroundSubTabSession` leaves it, the bundled per-mode
## defaults from `ui/mode_layouts.bundledLayoutForMode`, and the window's
## `data` from `types`, over jsdom's DOM.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import ./legacy_loop_dom_bootstrap
import std/[jsffi]

import ../types
import ../ui/[agent_activity, agent_workspace, layout, editor, trace, session_switch, session_tabs, mode_layouts]

proc failExit() {.importjs: "(function() { process.exitCode = 1; })()".}

const ExpectedChecks = 8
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

proc contents(layout: GoldenLayoutResolvedConfig): seq[int] =
  for c in layoutComponents(cast[js](layout)):
    result.add c.content

echo ""
echo "[Suite] a same-workspace recording sub-tab's layout"

block:
  let editLayout = cast[GoldenLayoutResolvedConfig](bundledLayoutForMode(EditMode))
  let debugLayout = cast[GoldenLayoutResolvedConfig](bundledLayoutForMode(DebugMode))
  ck not editLayout.isNil and not debugLayout.isNil, "both bundled defaults parse"
  # The fixture's premise: the Edit default places Constraints, the Debug
  # default places none and has the debugger's panels.
  ck ord(Content.Constraints) in contents(editLayout), "the Edit default places Constraints: " & $contents(editLayout)
  ck ord(Content.Constraints) notin contents(debugLayout) and
     ord(Content.EventLog) in contents(debugLayout),
    "the Debug default has the event log and no Constraints: " & $contents(debugLayout)

  # The workspace is an edit session showing the Edit default, and its
  # recording sub-tab carries the workspace's arrangement cloned into
  # `savedLayoutConfig`, as `createBackgroundSubTabSession` leaves it. (That
  # proc itself starts the window's feeds, which need Electron, so the
  # session is built here the way it builds it.)
  data.ui.resolvedConfig = editLayout
  let workspace = data.sessions[0]
  let sub = newReplaySession(ReplaySessionId(data.sessions.len))
  sub.startOptions = StartOptions()
  sub.parentSessionId = int(workspace.id)
  sub.subTabKind = cstring"test"
  sub.subTabLabel = cstring"Test: test_main"
  sub.subTabState = cstring"loading"
  sub.calmSubTabLoad = true
  sub.savedLayoutConfig = editLayout
  data.sessions.add sub
  ck ord(Content.Constraints) in contents(sub.savedLayoutConfig),
    "the sub-tab starts with the workspace's arrangement, Constraints included"

  # Its init answer carries the recording's (Debug) layout.
  let chosen = backgroundSubTabLayout(sub, debugLayout)
  let shown = contents(chosen)
  ck ord(Content.EventLog) in shown and ord(Content.Calltrace) in shown and
     ord(Content.State) in shown,
    "the sub-tab's layout has the debugger panels (event log, call trace, state): " & $shown
  ck ord(Content.Constraints) notin shown,
    "and not the workspace's Constraints pane: " & $shown
  ck sub.savedLayoutConfig == chosen,
    "it is the sub-tab's own, so its first activation builds it"
  ck data.ui.resolvedConfig == editLayout,
    "choosing it leaves the workspace's layout as it was"
  endCase("a recording sub-tab of an edit workspace opens with its recording's layout")

echo "CHECKS: " & $checks
if checks != ExpectedChecks:
  echo "  [FAILED] assertion count is " & $checks & ", expected " & $ExpectedChecks
  failExit()
if failedChecks > 0:
  failExit()
