## CellHistoryVM — ViewModel for Terminal Output per-cell write history.
##
## Spec: `codetracer-specs/spec/GUI/Core-Panes/Terminal-Output-Pane.md` §§5-6.
##
## Mirrors `PixelHistoryVM` (`pixel_history_vm.nim`, Visual-Replay.md) 1-to-1:
##   * header: `"Event <e> · Cell (<col>, <row>)"`
##   * additive tab activation (`onCellSelected`, `tabBringForwardCount`)
##   * row activation (`activateEntry` / `onEntryActivated`): jumps to Level 2
##     Originating Call Moment when resolved, falling back cleanly to Level 1
##     Emission / Flush; secondary `activateEmissionEntry` jumps explicitly to
##     Level 1 flush.
##   * `"Show value origin"` (`showValueOriginForEntry` /
##     `valueOriginWordsForEntry`): breadcrumb `"cell <col>, <row> event <e>"`
##     and exact named refusal when no CPU-side origin exists beyond the
##     emission syscall (never a fabricated chain).

import std/[json, options, unicode]

import isonim/core/signals
import isonim/viewmodel

import ../store/replay_data_store
import ./terminal_output_model
import ./origin_chain_types
from ./origin_chain_vm import OriginChainVM, onShowCellOrigin, refusalText

export ShowValueOriginLabel
export CellOriginQuery, cellOriginLabel, cellOriginRefusalText

type
  CellHistoryCell* = object
    col*: int
    row*: int
    eventIndex*: int

  CellHistoryVM* = ref object of ViewModel
    store*: ReplayDataStore

    selectedCell*: Signal[Option[CellHistoryCell]]
    selectedCol*: Signal[int]
    selectedRow*: Signal[int]
    selectedEventIndex*: Signal[int]
    entries*: Signal[seq[CellWriteRef]]
    selectedEntry*: Signal[Option[int]]
    selectedEntryIndex*: Signal[int]
    tabBringForwardCount*: Signal[int]
      ## Incremented whenever a cell is picked/clicked so additive state-view
      ## stacks bring the Cell History tab forward (Terminal-Output-Pane.md §5.1).

    onCellSelected*: proc(cell: CellHistoryCell) {.closure.}
    onEntrySelected*: proc(entry: CellWriteRef) {.closure.}
    onEntryActivated*: proc(entry: CellWriteRef; eventJump: JsonNode) {.closure.}
      ## Fired when a row is activated (`activateEntry`): jumps both the
      ## Terminal scrubber and the debugger (`ct/event-jump`), preferring the
      ## Level 2 Originating Call Moment when resolved.
    onEmissionActivated*: proc(entry: CellWriteRef; eventJump: JsonNode) {.closure.}
      ## Fired when the user clicks the secondary Level 1 flush link
      ## (`activateEmissionEntry`).
    originChainBuilder*: proc(entry: CellWriteRef): Option[OriginChain] {.closure.}
      ## Optional host/backend hook that resolves a full `OriginChain` for a
      ## cell write. When nil or returning `none`, `showValueOriginForEntry`
      ## refuses by name (never a fake chain).

const
  CellHistoryHeading* = "Cell History"
  CellHistoryEmptyText* = "Click a terminal cell"
  NoCellHistoryEntryText* =
    "No value origin: that cell write is no longer listed"

proc headerText*(vm: CellHistoryVM): string =
  ## Exact spec header: `"Event <e> · Cell (<col>, <row>)"`, or
  ## `"No cell selected"` when no cell is picked.
  if vm.selectedCell.val.isSome:
    let cell = vm.selectedCell.val.get
    "Event " & $cell.eventIndex & " · Cell (" & $cell.col & ", " & $cell.row & ")"
  else:
    "No cell selected"

proc glyphText*(ch: int32): string =
  if ch == 0: " " else: $Rune(ch)

proc attributionSummary*(entry: CellWriteRef): string =
  ## Human-readable Level 2 origin (or Level 1 flush fallback) for a history row.
  let a = entry.attribution
  if entry.kind == cwkResize and entry.resizeDetail.len > 0:
    return entry.resizeDetail & (if entry.outOfBounds: " [out-of-bounds]" else: "")
  if a.hasOrigin:
    let loc = a.originLocation
    if loc.procName.len > 0 and loc.line > 0:
      return loc.procName & ":" & $loc.line
    elif loc.procName.len > 0:
      return loc.procName
    elif loc.file.len > 0:
      return loc.file & ":" & $loc.line
  let fl = a.flushLocation
  if fl.procName.len > 0 and fl.line > 0:
    "flush: " & fl.procName & ":" & $fl.line
  else:
    "flush / syscall (fd=" & $a.fd & ")"

proc showsEmptyHint*(vm: CellHistoryVM): bool =
  vm.entries.val.len == 0

proc eventJumpPayloadFor*(entry: CellWriteRef; useOrigin = true): JsonNode =
  ## Build the `ct/event-jump` payload for `entry`. When `useOrigin` is true
  ## and Level 2 provenance resolved (`entry.attribution.hasOrigin`), targets
  ## the Level 2 Originating Call Moment; otherwise targets Level 1 Emission /
  ## Flush.
  let a = entry.attribution
  if useOrigin and a.hasOrigin:
    let loc = a.originLocation
    %*{
      "kind": 0,
      "content": "",
      "highLevelPath": loc.file,
      "highLevelLine": loc.line,
      "procName": loc.procName,
      "metadata": "cell-origin",
      "maxRRTicks": 0,
      "directLocationRRTicks": loc.rrTicks,
      "eventIndex": loc.eventIndex,
      "attributionLevel": 2,
      "mechanism": $a.mechanism,
    }
  else:
    let fl = a.flushLocation
    %*{
      "kind": 0,
      "content": "",
      "highLevelPath": fl.file,
      "highLevelLine": fl.line,
      "procName": fl.procName,
      "metadata": "cell-emission",
      "maxRRTicks": 0,
      "directLocationRRTicks": a.rrTicks,
      "eventIndex": a.eventIndex,
      "fd": a.fd,
      "byteOffset": a.byteOffset,
      "byteLen": a.byteLen,
      "attributionLevel": 1,
      "mechanism": $a.mechanism,
    }

proc selectCell*(vm: CellHistoryVM; col, row: int;
                 screenModel: TerminalScreenModel;
                 atEventIndex = -1; upToWrite = -1) =
  ## Pick cell `(col, row)` in `screenModel`: enables sparse attribution on
  ## demand, populates `entries`, updates selection signals, bumps
  ## `tabBringForwardCount`, and emits `onCellSelected`.
  let c = max(0, col)
  let r = max(0, row)
  let hist =
    if screenModel.isNil: newSeq[CellWriteRef]()
    else: screenModel.cellHistoryAt(c, r, upToWrite)
  var evIdx = atEventIndex
  if evIdx < 0:
    if hist.len > 0:
      evIdx = hist[^1].attribution.eventIndex
    else:
      evIdx = 0
  let picked = CellHistoryCell(col: c, row: r, eventIndex: evIdx)
  vm.selectedCell.val = some(picked)
  vm.selectedCol.val = c
  vm.selectedRow.val = r
  vm.selectedEventIndex.val = evIdx
  vm.entries.val = hist
  if hist.len > 0:
    vm.selectedEntry.val = some(hist.len - 1)
    vm.selectedEntryIndex.val = hist.len - 1
  else:
    vm.selectedEntry.val = none(int)
    vm.selectedEntryIndex.val = -1
  vm.tabBringForwardCount.val = vm.tabBringForwardCount.val + 1
  if not vm.onCellSelected.isNil:
    vm.onCellSelected(picked)

proc clearSelection*(vm: CellHistoryVM) =
  vm.selectedCell.val = none(CellHistoryCell)
  vm.selectedCol.val = -1
  vm.selectedRow.val = -1
  vm.selectedEventIndex.val = -1
  vm.entries.val = @[]
  vm.selectedEntry.val = none(int)
  vm.selectedEntryIndex.val = -1

proc activateEntry*(vm: CellHistoryVM; index: int;
                    seekSource = true): Option[JsonNode] =
  ## Activate history row `index`: jumps to Level 2 Originating Call Moment
  ## when resolved, else Level 1 Emission / Flush (`ct/event-jump`).
  let list = vm.entries.val
  if index < 0 or index >= list.len:
    vm.selectedEntry.val = none(int)
    vm.selectedEntryIndex.val = -1
    return none(JsonNode)
  let entry = list[index]
  vm.selectedEntry.val = some(index)
  vm.selectedEntryIndex.val = index
  let payload = eventJumpPayloadFor(entry, useOrigin = true)
  if seekSource:
    if not vm.store.isNil:
      vm.store.requestHistoricalNavigation("ct/event-jump", payload)
    if not vm.onEntryActivated.isNil:
      vm.onEntryActivated(entry, payload)
  if not vm.onEntrySelected.isNil:
    vm.onEntrySelected(entry)
  some(payload)

proc activateEmissionEntry*(vm: CellHistoryVM; index: int;
                            seekSource = true): Option[JsonNode] =
  ## Secondary Level 1 jump action: jumps explicitly to the Emission / Flush
  ## `write(fd)` syscall moment even when Level 2 origin is resolved (§6.3).
  let list = vm.entries.val
  if index < 0 or index >= list.len:
    return none(JsonNode)
  let entry = list[index]
  vm.selectedEntry.val = some(index)
  vm.selectedEntryIndex.val = index
  let payload = eventJumpPayloadFor(entry, useOrigin = false)
  if seekSource:
    if not vm.store.isNil:
      vm.store.requestHistoricalNavigation("ct/event-jump", payload)
    if not vm.onEmissionActivated.isNil:
      vm.onEmissionActivated(entry, payload)
  some(payload)

proc cellOriginQueryFor*(vm: CellHistoryVM;
                         index: int): Option[CellOriginQuery] =
  ## The origin question of the entry at `index`: the bytes written at
  ## `eventIndex` that produced the picked cell. `none` when out of range or no
  ## cell is picked.
  let list = vm.entries.val
  if index < 0 or index >= list.len or vm.selectedCell.val.isNone:
    return none(CellOriginQuery)
  let cell = vm.selectedCell.val.get
  let entry = list[index]
  let a = entry.attribution
  some(CellOriginQuery(
    col: cell.col,
    row: cell.row,
    eventIndex: a.eventIndex,
    fd: (if a.fd > 0: a.fd else: (if a.stdout: 1 else: 2)),
    byteOffset: a.byteOffset,
    byteLength: a.byteLen,
  ))

proc showValueOriginForEntry*(vm: CellHistoryVM; index: int;
                              origin: OriginChainVM): bool =
  ## `"Show value origin"` (`cell-history.show-value-origin`) on entry `index`:
  ## mirrors `PixelHistoryVM.showValueOriginForEntry` 1-to-1. Pushes breadcrumb
  ## `"cell <col>, <row> event <e>"` and either displays a resolved chain (when
  ## `originChainBuilder` returns one) or refuses by name (`cellOriginRefusalText`)
  ## — never a fake chain.
  if origin.isNil:
    return false
  let query = vm.cellOriginQueryFor(index)
  if query.isNone:
    return false
  let resolved =
    if not vm.originChainBuilder.isNil:
      vm.originChainBuilder(vm.entries.val[index])
    else:
      none(OriginChain)
  origin.onShowCellOrigin(query.get, resolved)
  true

proc valueOriginWordsForEntry*(vm: CellHistoryVM; index: int;
                               origin: OriginChainVM): string =
  ## Shared status-line / footer text for front-ends without an Origin Chain
  ## side panel (TUI, GPUI, zgui), mirroring
  ## `PixelHistoryVM.valueOriginWordsForEntry`.
  let query = vm.cellOriginQueryFor(index)
  if query.isNone:
    return NoCellHistoryEntryText
  if origin.isNil or not vm.showValueOriginForEntry(index, origin):
    return cellOriginRefusalText(query.get)
  origin.refusalText()

proc bindReplayStore*(vm: CellHistoryVM; store: ReplayDataStore) =
  if store.isNil or vm.store == store:
    return
  vm.store = store

proc createCellHistoryVM*(store: ReplayDataStore = nil): CellHistoryVM =
  withViewModel proc(dispose: proc()): CellHistoryVM =
    let vm = CellHistoryVM(
      selectedCell: createSignal(none(CellHistoryCell)),
      selectedCol: createSignal(-1),
      selectedRow: createSignal(-1),
      selectedEventIndex: createSignal(-1),
      entries: createSignal(newSeq[CellWriteRef]()),
      selectedEntry: createSignal(none(int)),
      selectedEntryIndex: createSignal(-1),
      tabBringForwardCount: createSignal(0),
      disposeProc: dispose,
    )
    vm.bindReplayStore(store)
    vm
