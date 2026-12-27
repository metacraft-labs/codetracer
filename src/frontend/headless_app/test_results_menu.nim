## NOT-A-TEST-LANE-FILE: this is the native front-ends' Test Results ROW
## CONTEXT MENU — production code, imported by the GPUI window (gpui/main.nim)
## and the terminal's Test Results host, and named after the pane it serves,
## which is why its basename matches the guard's `test_*` name arm. It imports
## no `unittest` and declares no `suite`/`test` block. It is asserted by
## viewmodel/tests/unit/test_smart_test_panel_staleness_menu_and_shortcuts_vm.nim.
##
## headless_app/test_results_menu.nim — the Test Results pane's row context
## menu (`Test-Results-Pane.md` TR-AREQ2 / TR-AREQ3) for the native front-ends
## (TUI and GPUI), read off the shared `TestResultsVM`.
##
## Every entry is decided once by `TestResultsVM.rowContextMenuFor` with its
## live keymap-router shortcut (`chordOf`) and explicit disabled state + reason.
## This module is the single conversion between `TestResultsVM` and
## `ContextMenuModel` so Desktop/Web, GPUI, and TUI show the exact same items,
## ordering, disabled states, and live shortcuts.

import codetracer_embed
import ./pane_clicks

export pane_clicks

func contextActionOf*(action: TestRowMenuAction): ContextAction =
  case action
  of trmSmartOpenOrRecord: caTestSmartOpenOrRecord
  of trmRerecord: caTestRerecord
  of trmEnterLastRecording: caTestEnterLastRecording
  of trmRunWithoutRecording: caTestRunWithoutRecording
  of trmOpenInCurrentTab: caTestOpenInCurrentTab
  of trmGoToSource: caTestGoToSource
  of trmDeleteRecording: caTestDeleteRecording

func testRowMenuActionOf*(action: ContextAction):
    tuple[ok: bool; action: TestRowMenuAction] =
  case action
  of caTestSmartOpenOrRecord: (true, trmSmartOpenOrRecord)
  of caTestRerecord: (true, trmRerecord)
  of caTestEnterLastRecording: (true, trmEnterLastRecording)
  of caTestRunWithoutRecording: (true, trmRunWithoutRecording)
  of caTestOpenInCurrentTab: (true, trmOpenInCurrentTab)
  of caTestGoToSource: (true, trmGoToSource)
  of caTestDeleteRecording: (true, trmDeleteRecording)
  else: (false, trmSmartOpenOrRecord)

proc testResultsRowContextMenuOf*(vm: TestResultsVM; testId: string;
                                  chordOf: TestShortcutResolver = nil):
    ContextMenuModel =
  ## Build a native `ContextMenuModel` for test row `testId` with live
  ## router-resolved keyboard shortcuts (`TR-AREQ3`).
  var decided: seq[tuple[label: string; action: ContextAction; hint: string;
                         enabled: bool; reason: string]] = @[]
  if not vm.isNil:
    for item in vm.rowContextMenuFor(testId, chordOf):
      decided.add (item.label, contextActionOf(item.action), item.shortcut,
                   item.enabled, item.disabledReason)
  testResultsRowContextMenu(testId, decided)

proc runTestResultsMenuAction*(vm: TestResultsVM; action: ContextAction;
                               target: ContextTarget):
    tuple[handled: bool; refusal: string] =
  ## Dispatch a chosen `ContextAction` from a Test Results row context menu
  ## through `TestResultsVM.runRowMenuAction`. Disabled actions never execute
  ## and return their refusal reason.
  let (isOurs, wanted) = testRowMenuActionOf(action)
  if vm.isNil or not isOurs:
    return (false, "")
  (true, vm.runRowMenuAction(target.text, wanted))
