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
from ../context_menu_item import ContextMenuItem
from kdom import nil
import ./origin_chain_runtime

var cellHistoryVMInstance: CellHistoryVM
var onCellHistoryJumpHook*: proc(eventIndex: int) {.closure.}
  ## Installed by `ui/terminal_output` so jumping from Cell History while the
  ## Terminal Output pane is snapped to LIVE automatically enters Replay mode.

proc wireCellHistoryJumpCallbacks(vm: CellHistoryVM) =
  if vm.isNil:
    return
  if vm.onEntryActivated.isNil:
    vm.onEntryActivated = proc(entry: CellWriteRef; eventJump: JsonNode) =
      if not onCellHistoryJumpHook.isNil:
        onCellHistoryJumpHook(entry.attribution.eventIndex)
  if vm.onEmissionActivated.isNil:
    vm.onEmissionActivated = proc(entry: CellWriteRef; eventJump: JsonNode) =
      if not onCellHistoryJumpHook.isNil:
        onCellHistoryJumpHook(entry.attribution.eventIndex)

proc initCellHistoryVM(store: ReplayDataStore = nil) =
  if not cellHistoryVMInstance.isNil:
    cellHistoryVMInstance.bindReplayStore(store)
    wireCellHistoryJumpCallbacks(cellHistoryVMInstance)
    return
  cellHistoryVMInstance = createPageLived(proc(): CellHistoryVM =
    createCellHistoryVM(store))
  wireCellHistoryJumpCallbacks(cellHistoryVMInstance)

proc cellHistoryVM*(): CellHistoryVM =
  initCellHistoryVM()
  cellHistoryVMInstance

proc initCellHistoryVMWithStore*(store: ReplayDataStore) =
  initCellHistoryVM(store)

proc selectCellFromTerminalOutput*(col, row: int;
                                   screenModel: TerminalScreenModel;
                                   atEventIndex = -1;
                                   upToWrite = -1) =
  ## Pick cell `(col, row)` from Terminal Output's Screen view, populate
  ## `CellHistoryVM`, and add/bring forward the Cell History tab in
  ## GoldenLayout's state stack beside Variables / Watch.
  initCellHistoryVM()
  if not cellHistoryVMInstance.isNil:
    cellHistoryVMInstance.selectCell(col, row, screenModel,
                                     atEventIndex = atEventIndex,
                                     upToWrite = upToWrite)
  when defined(ctRenderer):
    if not data.isNil and not data.ui.isNil and not data.ui.layout.isNil:
      data.openLayoutTab(Content.CellHistory)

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
