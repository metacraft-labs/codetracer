## test_flow_value_presentations.nim
##
## ADOPTING A FLOW WINDOW PRESENTS EACH RECORDED VALUE ONCE.
##
## `FlowVM.applyFlowUpdate` decodes the window every surface draws from
## (`flowLayoutWindowOf`, which renders each value to text at the flow budget)
## and the flow pane's rows (`vm.steps`). The rows presented every value a
## second time, through the same pipeline, so a window's values went through
## PLAT-2's presenter twice on the thread that applies the update. In a
## profile of an Electron call-trace jump into a Noir loop, on a loaded host,
## the second pass alone was 560 ms of the renderer's time before the new
## editor mounted. Values that are large previews (a sudoku solver's boards)
## make each pass dearer.
##
## What is asserted: the number of presenter passes (`flowValuePresentations`)
## while adopting a real captured window equals the number of recorded values
## in it, and the rows carry the same texts the window does. The count is the
## subject; no timing is involved.
##
## The window is `fixtures/flow/zk_shields_flow_window.json`
## (`noir_space_ship`'s `iterate_asteroids`, verbatim from the engine). The
## backend is a `MockBackendService` only so a `FlowVM` can be built; the
## window is applied directly, as the `ct/updated-flow` handler applies it.

import std/[json, monotimes, os, strutils, tables, unittest]
from std/times import inNanoseconds

import ../../../../common/value_presentation/[presenter, value_model]

import isonim/core/[signals, owner]

import backend/[backend_service, mock_backend]
import store/replay_data_store
import viewmodels/[flow_vm, flow_layout]
import ../../../view_vocabulary/[editor_surface, pane_views]

const fixturePath = currentSourcePath().parentDir / ".." / "fixtures" /
  "flow" / "zk_shields_flow_window.json"

const fixtureText = staticRead(fixturePath)

proc fixtureView(): JsonNode =
  parseJson(fixtureText)["viewUpdate"]

proc recordedValues(view: JsonNode): int =
  ## The values the window records: every non-null entry of each step's
  ## before and after maps, excluding `TypeKind.None` (`kind == 30`) sentinel
  ## return placeholders which are suppressed rather than presented.
  const NoneValueKind = 30
  for st in view["steps"]:
    for field in ["beforeValues", "afterValues"]:
      let map = st{field}
      if map.isNil or map.kind != JObject: continue
      for name, value in map:
        if value.kind == JNull: continue
        if name == "return" and value.kind == JObject and
           value{"kind"}.getInt(-1) == NoneValueKind:
          continue
        inc result

suite "flow value presentations":

  test "adopting a window presents no value; a band presents its own, once":
    # Omniscience-Flow.md "A flow value is presented when its line can be
    # seen": decoding presented every value of every step (3.2 s of the
    # Pascal sudoku flow load's 13.3 s main-thread task). Now nothing is
    # presented until a front-end asks for the band it draws
    # (`FlowVM.presentBand`, which `editor_surface.flowValuesByLine` calls
    # for the terminal and GPUI).
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      let view = fixtureView()
      check recordedValues(view) > 0
      flowValuePresentations = 0
      vm.applyFlowUpdate(%*{"finished": true, "location": view["location"],
                            "viewUpdates": [view]})
      check vm.steps.val.len > 0
      check flowValuePresentations == 0
      # A band of three lines: exactly the values its rows carry.
      var lines: seq[int]
      for row in vm.steps.val:
        if row.line > 0 and row.line notin lines: lines.add row.line
      check lines.len >= 2
      let first = min(lines)
      let last = first + 2
      var inBand = 0
      for row in vm.steps.val:
        if row.line >= first and row.line <= last:
          if row.hasBefore: inc inBand
          if row.hasAfter: inc inBand
      check inBand > 0
      check vm.presentBand(first, last) == inBand
      check flowValuePresentations == inBand
      # Once: the band's texts are cached on the rows.
      check vm.presentBand(first, last) == 0
      check flowValuePresentations == inBand
      dispose()

  test "the pane's rows read the window's own texts":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      let view = fixtureView()
      vm.applyFlowUpdate(%*{"finished": true, "location": view["location"],
                            "viewUpdates": [view]})
      let window = vm.layoutWindow.val
      var checked = 0
      for row in vm.steps.val:
        for st in window.steps:
          if st.stepCount != row.step: continue
          for v in st.afterValues:
            if v.expression == row.expression:
              check row.afterText == textOf(v)
              inc checked
      check checked > 0
      dispose()

  test "a value is presented once, whichever copy of it is drawn first":
    # The session's window, the desktop editor's own copy of it and the flow
    # pane's rows each hold a copy of every value. The presentation is shared
    # by the copies (`FlowValueText.presented`): the pane drawing its rows
    # after the editor drew the window presents nothing again, and neither
    # does the pane drawing them a second time.
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      let view = fixtureView()
      vm.applyFlowUpdate(%*{"finished": true, "location": view["location"],
                            "viewUpdates": [view]})
      flowValuePresentations = 0
      let window = vm.layoutWindow.val
      var read = 0
      for i in 0 ..< window.steps.len:
        for v in window.steps[i].beforeValues & window.steps[i].afterValues &
                 @[window.steps[i].beforeReturn, window.steps[i].afterReturn]:
          if not v.value.isNil:
            discard textOf(v); inc read
      check read > 0
      check flowValuePresentations == read
      discard flowPaneView(vm)
      discard flowPaneView(vm)
      for row in vm.steps.val:
        discard row.beforeText
        discard row.afterText
      check flowValuePresentations == read
      dispose()

  test "the terminal's and GPUI's inline values present only their band":
    # `editor_surface.flowValuesByLine` is what both front-ends draw an
    # editor's inline flow values from; given the band they draw, it presents
    # that band's values and nothing else.
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      let view = fixtureView()
      vm.applyFlowUpdate(%*{"finished": true, "location": view["location"],
                            "viewUpdates": [view]})
      let location = vm.steps.val[0].location
      let path = "/src/" & location[0 ..< location.rfind(':')]
      var lines: seq[int]
      for row in vm.steps.val:
        if row.line > 0 and row.line notin lines: lines.add row.line
      let first = min(lines)
      let last = first + 2
      var inBand = 0
      for row in vm.steps.val:
        if row.line >= first and row.line <= last:
          if row.hasBefore: inc inBand
          if row.hasAfter: inc inBand
      flowValuePresentations = 0
      let byLine = flowValuesByLine(vm, path, 0, true, firstLine = first,
                                    lastLine = last)
      check byLine.len > 0
      for line in byLine.keys:
        check line >= first and line <= last
      check flowValuePresentations == inBand
      check flowValuePresentations < recordedValues(view)
      dispose()

suite "the cost of choosing a value's presenter":
  # `resolveBuiltin` read the precedence table with `for i, rule in
  # presenters.rules`, which on the JS backend copied every rule for every
  # value presented: 1.3 s of a flow load's 13.3 s main-thread task in the
  # Pascal sudoku scenario. It now reads the rules in place, so its cost does
  # not grow with what a rule holds.

  proc setWithIds(idLen: int): PresenterSet =
    ## The built-in rules, behind 60 rules that claim no kind a value has,
    ## each named by an `idLen`-byte id.
    result = BuiltinPresenters
    var extra: seq[PresenterRule]
    for i in 0 ..< 60:
      extra.add PresenterRule(id: "x" & $i & repeat('k', idLen), kinds: {})
    result.rules = extra & result.rules

  proc resolveNanos(set: PresenterSet; v: PValue): int64 =
    result = int64.high
    for _ in 0 ..< 5:
      let start = getMonoTime()
      for _ in 0 ..< 2000:
        discard resolveBuiltin(v, set)
      result = min(result, (getMonoTime() - start).inNanoseconds)

  test "choosing a presenter does not copy the rules":
    let v = PValue(kind: pvkInt, text: "7")
    let shortIds = setWithIds(1)
    let longIds = setWithIds(4000)
    check resolveBuiltin(v, longIds).presenter == resolveBuiltin(v, BuiltinPresenters).presenter
    let shortNs = resolveNanos(shortIds, v)
    let longNs = resolveNanos(longIds, v)
    checkpoint "short ids: " & $shortNs & " ns, long ids: " & $longNs & " ns"
    check longNs <= 3 * shortNs + 2_000_000
