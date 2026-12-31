## ui/ci_log_tabs.nim — the desktop's `Content.CiLog` tabs and the
## `EditorVM` virtual file each one shows.
##
## A CI log tab draws a read-only virtual file (`ct-ci://...`) held in an
## `EditorVM` (`ui/ci_panel`'s renderer, through `editorVMForLogHost`). That
## `EditorVM` keeps the file, and which file is active, apart from the tab, so
## the layout has to tell it when the tab is shown, when a source tab is
## shown instead, and when the tab goes. This module is that bookkeeping:
## `ui/ci_panel` records the `EditorVM` and URI a tab rendered from, and the
## layout (`ui/layout`), the layout reset (`renderer.resetLayoutState`) and the
## closing of a tab group (`ui/session_switch.closeSession`) report what
## happened to the tab.
##
## A leaf with no DOM, so `src/frontend/tests/ci_log_tab_wiring_test.nim`
## runs it under node: `ui/layout` itself cannot be imported by a runnable
## lane.
##
## Keyed by component id: `Content.CiLog` ids are unique across every tab of
## the window (`utils.WindowUniqueIdContents`).

import std/[jsffi, tables]
import ../types
from ../viewmodel/viewmodels/editor_vm import EditorVM, activateVirtualFile,
  deactivateVirtualFile, closeVirtualFile
from isonim/core/signals import val

type
  CiLogTabRecord = object
    editor: EditorVM
    uri: string

var records = initTable[int, CiLogTabRecord]()

proc rememberCiLogTab*(id: int; editor: EditorVM; uri: string) =
  ## The CI log tab `id` rendered the virtual file `uri` of `editor`.
  if editor.isNil:
    return
  records[id] = CiLogTabRecord(editor: editor, uri: uri)

proc ciLogTabIds*(mapping: JsAssoc[int, Component]): seq[int] =
  ## The ids of the CI log tabs in a tab group's `componentMapping[Content.CiLog]`.
  if mapping.isNil:
    return
  for id, _ in mapping:
    result.add id

proc ciLogTabClosed*(id: int) =
  ## The CI log tab `id` is gone: its virtual file is closed in the `EditorVM`
  ## it rendered from, unless another open tab shows the same file of the same
  ## `EditorVM`.
  ##
  ## When the closed file was the active one, no file is active afterwards.
  ## GoldenLayout 2.6 shows a neighbour BEFORE it destroys the closed tab
  ## (`Stack.removeChild`), so a closed log is still active here only when
  ## its stack had no other tab, and `closeVirtualFile`'s own choice of a
  ## successor (the next open log) would make a log active that may sit
  ## hidden under a source tab of another stack.
  if not records.hasKey(id):
    return
  let closed = records[id]
  records.del(id)
  if closed.uri.len == 0:
    return
  for _, other in records:
    if other.editor == closed.editor and other.uri == closed.uri:
      return
  let wasActive = closed.editor.activeVirtualUri.val == closed.uri
  closed.editor.closeVirtualFile(closed.uri)
  if wasActive:
    closed.editor.deactivateVirtualFile()

proc ciLogTabsClosed*(ids: openArray[int]) =
  ## Every CI log tab in `ids` is gone (a layout reset, a closed tab group).
  for id in ids:
    ciLogTabClosed(id)

proc ciLogTabActivated*(id: int) =
  ## The CI log tab `id` became the shown tab of its stack: its virtual file
  ## is the active one. A tab whose file is no longer open shows "Virtual log
  ## closed.", and no virtual file is then active.
  if not records.hasKey(id):
    return
  let shown = records[id]
  shown.editor.activateVirtualFile(shown.uri)
  if shown.editor.activeVirtualUri.val != shown.uri:
    shown.editor.deactivateVirtualFile()

proc sourceTabActivated*(ciLogIds: openArray[int]) =
  ## A source tab became the shown tab of the tab group whose CI log tabs are
  ## `ciLogIds`: no virtual file of theirs is active any more.
  for id in ciLogIds:
    if records.hasKey(id):
      records[id].editor.deactivateVirtualFile()

proc ciLogTabsRearranged*(groupIds, shownIds: openArray[int]) =
  ## A whole new layout replaced the tab group's arrangement (a mode switch,
  ## `layout.swapLayout`). `groupIds` are the group's CI log tabs, kept
  ## across the swap whether or not the new layout holds them; `shownIds` the
  ## ones that are the shown tab of their stack in the new layout.
  ##
  ## Their files stay open, and only a shown log stays active: a log the new
  ## layout does not hold, or holds under another tab, is not the active file
  ## any more, and a shown one is. GoldenLayout's `itemDestroyed` and the
  ## stacks' `activeContentItemChanged` say nothing reliable during the swap
  ## (the first is suppressed, and the new layout's stacks may have no
  ## listener for the second yet), so the arrangement is read once built.
  for id in groupIds:
    if id notin shownIds and records.hasKey(id):
      let hidden = records[id]
      if hidden.editor.activeVirtualUri.val == hidden.uri:
        hidden.editor.deactivateVirtualFile()
  for id in shownIds:
    ciLogTabActivated(id)
