## ui/cell_history.nim — Real CodeTracer GUI Cell History pane.
##
## Mirrors `ui/pixel_history.nim` 1-to-1:
##   * registers `Content.CellHistory` with `ui/panel_host`
##   * renders `Event <e> · Cell (<col>, <row>)`, live glyph/fg/bg swatch,
##     clickable `.cell-history-entry` rows (`CellHistoryVM.activateEntry`),
##     Level 1 flush fallback, and `cell-history.show-value-origin`
##   * opens the additive Cell History tab in GoldenLayout's state stack beside
##     Variables / Watch and brings it forward whenever a terminal cell is picked.

import
  ui_imports,
  ../communication,
  ../viewmodel/store/replay_data_store,
  ../viewmodel/viewmodels/[terminal_output_model, cell_history_vm],
  ../viewmodel/views/isonim_cell_history_view

import std/[json, options]
import ../viewmodel/page_lifetime
import isonim/core/signals
import isonim/web/dom_api as dom_api
import isonim/web/web_renderer
import ./panel_host
import ../viewmodel/input/[dom_pointer, dom_pane_presses, pane_presses]
from ../viewmodel/session_vm import SessionViewModel
from ../viewmodel/viewmodels/terminal_output_vm import TerminalOutputVM
from ../context_menu_item import ContextMenuItem
from kdom import nil
import ./origin_chain_runtime

var cellHistoryVMInstance: CellHistoryVM
var cellHistorySource: TerminalOutputVM
  ## The Terminal Output pane the shown cell was picked from: its recording's
  ## writes are the ones the entries name, and its tab's store is the one a
  ## row's `ct/event-jump` goes to.
var onCellHistoryJumpHook*: proc(source: TerminalOutputVM;
                                 eventIndex: int) {.closure.}
  ## Installed by `ui/terminal_output` so jumping from Cell History while the
  ## Terminal Output pane is snapped to LIVE automatically enters Replay mode.
  ## `source` is the pane the cell was picked in (nil when none is known).

proc wireCellHistoryJumpCallbacks(vm: CellHistoryVM) =
  if vm.isNil:
    return
  if vm.onEntryActivated.isNil:
    vm.onEntryActivated = proc(entry: CellWriteRef; eventJump: JsonNode) =
      if not onCellHistoryJumpHook.isNil:
        onCellHistoryJumpHook(cellHistorySource, entry.attribution.eventIndex)
  if vm.onEmissionActivated.isNil:
    vm.onEmissionActivated = proc(entry: CellWriteRef; eventJump: JsonNode) =
      if not onCellHistoryJumpHook.isNil:
        onCellHistoryJumpHook(cellHistorySource, entry.attribution.eventIndex)

proc cellHistoryStore(fallback: ReplayDataStore): ReplayDataStore =
  ## The store Cell History's jumps go to: while a picked cell is shown, the
  ## store of the tab it was picked in, whichever tab's pane draws the panel;
  ## otherwise `fallback`, the store of the tab asking.
  if not cellHistorySource.isNil and not cellHistorySource.store.isNil:
    cellHistorySource.store
  else:
    fallback

proc initCellHistoryVM(store: ReplayDataStore = nil) =
  let store = cellHistoryStore(store)
  if not cellHistoryVMInstance.isNil:
    cellHistoryVMInstance.bindReplayStore(store)
    wireCellHistoryJumpCallbacks(cellHistoryVMInstance)
    return
  cellHistoryVMInstance = createPageLived(proc(): CellHistoryVM =
    createCellHistoryVM(store))
  wireCellHistoryJumpCallbacks(cellHistoryVMInstance)

proc initCellHistoryVMWithStore*(store: ReplayDataStore) =
  initCellHistoryVM(store)

proc selectCellFromTerminalOutput*(col, row: int;
                                   screenModel: TerminalScreenModel;
                                   atEventIndex = -1;
                                   upToWrite = -1;
                                   source: TerminalOutputVM = nil) =
  ## Pick cell `(col, row)` from Terminal Output's Screen view, populate
  ## `CellHistoryVM`, and add/bring forward the Cell History tab in
  ## GoldenLayout's state stack beside Variables / Watch. `source` is the
  ## pane's ViewModel: its tab's store takes the rows' jumps, whichever tab's
  ## pane draws the panel (`cellHistoryStore`), and that pane letting go of
  ## its recording drops the cell (`forgetTerminalOutputCell`).
  cellHistorySource = source
  initCellHistoryVM()
  if not cellHistoryVMInstance.isNil:
    cellHistoryVMInstance.selectCell(col, row, screenModel,
                                     atEventIndex = atEventIndex,
                                     upToWrite = upToWrite)
  when defined(ctRenderer):
    if not data.isNil and not data.ui.isNil and not data.ui.layout.isNil:
      data.openLayoutTab(Content.CellHistory)

proc forgetTerminalOutputCell*(source: TerminalOutputVM) =
  ## The Terminal Output pane `source` stops showing the recording its cells
  ## came from: a trace loaded into its tab and the web UI's rebuild
  ## (`update(build = true)`) restart the pane (`TerminalOutputComponent.
  ## restart`), and closing the tab disposes it (`session_switch.
  ## closeSession`). When the cell Cell History shows was picked there, its
  ## entries name writes that are gone, and activating one would jump a
  ## recording to an unrelated event, or a disposed tab's store: the panel
  ## goes back to its empty state and lets go of the pane. A cell picked in
  ## another tab's pane stays.
  if source.isNil or cellHistorySource != source:
    return
  cellHistorySource = nil
  if not cellHistoryVMInstance.isNil:
    cellHistoryVMInstance.clearSelection()

setPanelRenderer(Content.CellHistory,
  proc(r: WebRenderer; host: dom_api.Element;
       session: SessionViewModel): dom_api.Element =
    if not session.isNil and not session.store.isNil:
      initCellHistoryVM(session.store)
    else:
      initCellHistoryVM()
    renderCellHistoryPanel[WebRenderer, dom_api.Element](
      r, cellHistoryVMInstance,
      onShowValueOrigin = proc(index: int) =
        discard cellHistoryVMInstance.showValueOriginForEntry(
          index, originChainVM())))

method register*(self: CellHistoryComponent, api: MediatorWithSubscribers) =
  self.api = api
  initCellHistoryVM()

registerElementOperation("cell-history.activate", proc(p: ElementPress): bool =
  initCellHistoryVM()
  let index = intAttributeOf(p.element, "data-cell-history-index")
  if cellHistoryVMInstance.isNil or index < 0:
    return false
  cellHistoryVMInstance.activateEntry(index).isSome)

registerElementOperation("cell-history.show-value-origin", proc(p: ElementPress): bool =
  initCellHistoryVM()
  let index = intAttributeOf(p.element, "data-cell-history-index")
  if cellHistoryVMInstance.isNil or index < 0:
    return false
  cellHistoryVMInstance.showValueOriginForEntry(index, originChainVM()))

proc entryMenuItems(vm: CellHistoryVM; index: int): seq[ContextMenuItem] =
  if vm.isNil or vm.cellOriginQueryFor(index).isNone:
    return @[]
  let theVm = vm
  @[ContextMenuItem(
    name: cstring(ShowValueOriginLabel), hint: cstring"",
    handler: proc(ev: kdom.Event) =
      discard theVm.showValueOriginForEntry(index, originChainVM()))]

registerPaneOperation("context-menu.open", "cellHistory", proc(p: ElementPress): bool =
  let index = intAttributeOf(p.element, "data-cell-history-index")
  initCellHistoryVM()
  p.showMenuAt(entryMenuItems(cellHistoryVMInstance, index)))
