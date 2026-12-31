## ci_log_tab_wiring_test.nim
##
## The desktop's CI log tabs (`Content.CiLog`) and the `EditorVM` virtual
## file each one shows (`ui/ci_log_tabs`).
##
## THE DEFECTS
##
## * Closing a CI log tab (`layout.closeLayoutTab`, GoldenLayout's x) left its
##   `ct-ci://` file in `EditorVM.virtualFiles` and active. `activeFileName`
##   returns the active virtual file before the debugger's file, so the tab
##   group's `activeFileName` — the source identity `SourceVM` reads — named
##   the closed log for good.
## * The editor stack's `activeContentItemChanged` handled source tabs only.
##   Switching between two CI log tabs did not move the active file, so
##   follow-output and `activeFileName` followed whichever log was opened
##   last, and showing a source tab left the log active.
## * A mode switch (`layout.swapLayout`) suppresses `itemDestroyed`, so a log
##   stayed active in a layout that no longer showed it.
## * Closing the last tab of a stack left `closeVirtualFile`'s successor
##   active: the next open log, which may be hidden in another stack.
##
## WHAT IS ASSERTED HERE
##
## The calls `ui/layout`, `renderer.resetLayoutState` and
## `ui/session_switch.closeSession` make, on a real `EditorVM`: a closed tab
## closes its file, a shown tab makes its file active, a shown source tab
## makes none active, a closed active log leaves none active, a layout reset
## or a closed tab group closes the files of all its CI log tabs, and after a
## mode switch only a shown log is active.
##
## What is not run, and is covered by review only: `ui/layout` (GoldenLayout,
## Monaco and the kdom tree; no runnable lane imports it), so its calls from
## `closeLayoutTab`, the stacks' `activeContentItemChanged`, the layout's
## `focus` and `swapLayout`'s walk of the new layout; the call from
## `renderer.resetLayoutState` and from `session_switch.closeSession`; and
## `ui/ci_panel`'s `rememberCiLogTab` call in its renderer, which this suite
## makes directly instead.
##
## Runs under `just test-frontend-js` (lane `frontend-js`): `types.nim` and
## the component maps are JS-only. Over jsdom, as
## `component_ids_across_sessions_test.nim` is: the `EditorVM` module graph
## reaches IsoNim's `core/nondet`.

import std/[jsffi, options, unittest]
import isonim/core/[signals, computation]
import isonim/viewmodel
import ../types
import ../ui/ci_log_tabs
import ../viewmodel/backend/mock_backend
import ../viewmodel/store/replay_data_store
import ../viewmodel/viewmodels/[editor_vm, virtual_file_model]

proc newEditor(): EditorVM =
  createEditorVM(createReplayDataStore(newMockBackendService().toBackendService()))

proc openLog(editor: EditorVM; runId: string; tabId: int): string =
  ## What a press on a CI row does (`CiPanelVM.openRunLog` opens the file,
  ## `ci_panel.openCiLogEditorTab` the tab), then the tab's first render.
  let tab = initCiVirtualLogTab(runId, "CI #1", "", @[
    parseAnsiLogLine(1, "$ make test", "10:15:01", "stdout", some(1))])
  editor.openVirtualFile(tab)
  rememberCiLogTab(tabId, editor, tab.uri)
  tab.uri

proc debuggerFile(editor: EditorVM): string =
  editor.store.debugger.val.location.file

suite "CI log tabs and their EditorVM virtual files":

  test "closing a CI log tab closes its file, and activeFileName leaves ct-ci://":
    let editor = newEditor()
    defer: editor.dispose()
    let uri = editor.openLog("run-a", 11)
    check editor.activeFileName.val == uri

    ciLogTabClosed(11)

    check editor.virtualFiles.val.len == 0
    check editor.activeVirtualUri.val == ""
    check editor.activeFileName.val == editor.debuggerFile
    check editor.activeFileName.val != uri
    # The itemDestroyed of a tab already forgotten is harmless.
    ciLogTabClosed(11)
    check editor.virtualFiles.val.len == 0

  test "the shown CI log tab is the active file; a shown source tab makes none active":
    let editor = newEditor()
    defer: editor.dispose()
    let uriA = editor.openLog("run-a", 21)
    let uriB = editor.openLog("run-b", 22)
    check editor.activeFileName.val == uriB

    ciLogTabActivated(21)
    check editor.activeFileName.val == uriA

    sourceTabActivated([21, 22])
    check editor.activeVirtualUri.val == ""
    check editor.activeFileName.val == editor.debuggerFile
    check editor.virtualFiles.val.len == 2

    ciLogTabActivated(22)
    check editor.activeFileName.val == uriB

    # Closing the shown one, the last tab of its stack, leaves the other open
    # and NOT active: GoldenLayout shows a neighbour before it destroys a tab,
    # so the closed log is still active only when its stack had no other tab,
    # and the other log may be hidden under a source tab elsewhere.
    ciLogTabActivated(22)
    ciLogTabClosed(22)
    check editor.virtualFiles.val.len == 1
    check editor.virtualFiles.val[0].uri == uriA
    check editor.activeVirtualUri.val == ""
    check editor.activeFileName.val == editor.debuggerFile
    ciLogTabClosed(21)

  test "a closed log that is not the active one leaves the active one alone":
    let editor = newEditor()
    defer: editor.dispose()
    let uriA = editor.openLog("run-a", 71)
    discard editor.openLog("run-b", 72)
    ciLogTabActivated(71)

    # A neighbour was shown first, then the hidden tab destroyed.
    ciLogTabClosed(72)

    check editor.activeFileName.val == uriA
    ciLogTabClosed(71)

  test "after a mode switch only a CI log the new layout shows is active":
    let editor = newEditor()
    defer: editor.dispose()
    let uriA = editor.openLog("run-a", 61)
    let uriB = editor.openLog("run-b", 62)
    discard editor.openLog("run-c", 63)
    ciLogTabActivated(61)

    # Edit -> Run: the debugging layout holds none of the three.
    ciLogTabsRearranged([61, 62, 63], [])
    check editor.activeVirtualUri.val == ""
    check editor.activeFileName.val == editor.debuggerFile
    check editor.virtualFiles.val.len == 3

    # Back to Edit: the edit layout shows 62 in its stack, 61 hidden behind it.
    ciLogTabsRearranged([61, 62, 63], [62])
    check editor.activeFileName.val == uriB

    # A layout that shows 61 and holds 62 under another tab.
    ciLogTabsRearranged([61, 62, 63], [61])
    check editor.activeFileName.val == uriA

    # A shown log whose file is gone makes none active.
    editor.closeVirtualFile(uriA)
    ciLogTabsRearranged([61, 62, 63], [61])
    check editor.activeVirtualUri.val == ""
    ciLogTabsClosed([61, 62, 63])
    check editor.virtualFiles.val.len == 0

  test "a layout reset or a closed tab group closes the files of all its CI log tabs":
    let editor = newEditor()
    defer: editor.dispose()
    discard editor.openLog("run-a", 31)
    discard editor.openLog("run-b", 32)
    # The tab group's `componentMapping[Content.CiLog]`, as
    # `resetLayoutState` and `closeSession` read it.
    var mapping = JsAssoc[int, Component]{}
    mapping[31] = Component(CiLogTabComponent(id: 31))
    mapping[32] = Component(CiLogTabComponent(id: 32))

    ciLogTabsClosed(ciLogTabIds(mapping))

    check editor.virtualFiles.val.len == 0
    check editor.activeFileName.val == editor.debuggerFile
    var noMapping: JsAssoc[int, Component]
    check ciLogTabIds(noMapping).len == 0

  test "a shown tab whose log is no longer open makes no file active":
    let editor = newEditor()
    defer: editor.dispose()
    let uriA = editor.openLog("run-a", 41)
    discard editor.openLog("run-b", 42)
    editor.closeVirtualFile(uriA)
    check editor.activeVirtualUri.val != ""

    ciLogTabActivated(41)

    check editor.activeVirtualUri.val == ""
    ciLogTabsClosed([41, 42])

  test "two tabs on the same file of the same EditorVM: closing one keeps the file":
    let editor = newEditor()
    defer: editor.dispose()
    let uri = editor.openLog("run-a", 51)
    rememberCiLogTab(52, editor, uri)

    ciLogTabClosed(51)
    check editor.virtualFiles.val.len == 1
    ciLogTabClosed(52)
    check editor.virtualFiles.val.len == 0
