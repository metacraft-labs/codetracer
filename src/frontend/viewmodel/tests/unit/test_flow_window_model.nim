## test_flow_window_model.nim
##
## `FlowVM` holds the flow window every surface draws from (Shared-DOM-Front-
## Ends D7.4 (b)): the desktop's inline flow, the terminal's and GPUI's
## overlays, the VS Code host. This suite decodes a real captured window
## (`fixtures/flow/zk_shields_flow_window.json`, `noir_space_ship`'s
## `iterate_asteroids`, verbatim from the engine) and checks that the decoded
## model carries what the desktop's `ui/flow.nim` used to read off the wire
## itself: each value's recorded tree and its flow-budget text, the step's
## `return` value and events, the loops with their pass counts and per-pass
## tables, the line → steps index, the branch tables and the line facts, and
## which call and tick the window is of — for every view of the window.
##
## It also pins that the readers which existed before (the inline values the
## terminal and GPUI draw, `flow_line_values`) see exactly what they saw: the
## `return` pseudo-expression is carried beside the variables, not among them.
##
## The backend is a `MockBackendService` only so a `FlowVM` can be built; the
## windows are applied directly, as the `ct/updated-flow` handler applies them.

import std/[json, os, strutils, tables, unittest]

import isonim/core/[signals, owner]

import backend/[backend_service, mock_backend]
import store/replay_data_store
import viewmodels/[flow_vm, flow_layout, flow_line_values]

const fixturePath = currentSourcePath().parentDir / ".." / "fixtures" /
  "flow" / "zk_shields_flow_window.json"

const fixtureText = staticRead(fixturePath)
  ## Embedded at compile time, so the suite runs on the JS backend too.

proc fixtureView(): JsonNode =
  parseJson(fixtureText)["viewUpdate"]

proc stepAt(window: FlowLayoutWindow; stepCount: int): FlowLayoutStep =
  for step in window.steps:
    if step.stepCount == stepCount:
      return step
  doAssert false, "no step " & $stepCount

proc valueOf(values: seq[FlowValueText]; name: string): FlowValueText =
  for v in values:
    if v.expression == name:
      return v
  doAssert false, "no value " & name

proc names(values: seq[FlowValueText]): seq[string] =
  for v in values:
    result.add v.expression

suite "one decoded window":

  test "the window says which call and tick it is of":
    let window = flowLayoutWindowOf(fixtureView())
    check window.key == "1"
    check window.functionName == "iterate_asteroids"
    check window.rrTicks == 9
    check window.highLevelPath.endsWith("noir_space_ship/src/shield.nr")
    check window.location.functionFirst == 0
    check window.location.functionLast == 6

  test "the envelope's location and finished flag win over the view's":
    var envelope = %*{"finished": true, "location": {"key": "7",
      "path": "/p.nr", "highLevelPath": "/p.nr", "functionName": "f",
      "rrTicks": 42}}
    let window = flowLayoutWindowOf(fixtureView(), envelope)
    check window.key == "7"
    check window.rrTicks == 42
    check window.finished
    # The function extent is the view's own.
    check window.location.functionLast == 6

  test "each value carries its recorded tree beside its text":
    let window = flowLayoutWindowOf(fixtureView())
    let step = window.stepAt(3)
    check step.line == 5
    check step.loopIndex == 1
    let i = step.beforeValues.valueOf("i")
    check not i.value.isNil
    check i.value{"kind"}.getInt == 7
    check textOf(i).len > 0
    let masses = step.beforeValues.valueOf("masses")
    check masses.value{"kind"}.getInt == 0
    check textOf(masses).len > 0

  test "a value cut to the flow budget says so":
    let long = %*{"kind": 9, "text": "x".repeat(400), "typ": {"kind": 9,
      "langType": "String", "cType": "", "labels": [], "memberTypes": []}}
    var view = %*{"steps": [{"stepCount": 0, "position": 1, "loop": 0,
      "iteration": 0, "rrTicks": 1, "exprOrder": ["s"],
      "beforeValues": {"s": long}, "afterValues": {}, "events": []}]}
    let s = flowLayoutWindowOf(view).steps[0].beforeValues.valueOf("s")
    check truncatedOf(s)
    check textOf(s).len < 400

  test "the return value is beside the variables, not among them":
    # A `TypeKind.None` (`kind == 30`) sentinel return on the fixture's entry
    # step represents "no return value" and must not leak as `return nil`.
    let window = flowLayoutWindowOf(fixtureView())
    let entryStep = window.stepAt(0)
    check "return" notin entryStep.exprOrder
    check "return" notin entryStep.beforeValues.names
    check entryStep.beforeReturn.value.isNil
    check entryStep.afterReturn.value.isNil
    # A step that recorded no return value carries none.
    check window.stepAt(3).beforeReturn.value.isNil
    # A real (non-None) return value lives beside the variables, not among them.
    let retView = %*{
      "steps": [{
        "stepCount": 0, "position": 14, "loop": 0, "iteration": 0, "rrTicks": 9,
        "exprOrder": ["result", "return"],
        "beforeValues": {
          "result": {"kind": 7, "i": "42", "typ": {"kind": 7, "langType": "Int"}},
          "return": {"kind": 7, "i": "42", "typ": {"kind": 7, "langType": "Int"}}
        },
        "afterValues": {},
        "events": []
      }]
    }
    let retStep = flowLayoutWindowOf(retView).stepAt(0)
    check "return" in retStep.exprOrder
    check "return" notin retStep.beforeValues.names
    check not retStep.beforeReturn.value.isNil
    check retStep.beforeReturn.expression == "return"
    check textOf(retStep.beforeReturn) == "42"
    check retStep.afterReturn.value.isNil

  test "the loops carry their pass counts, ticks and per-pass tables":
    let window = flowLayoutWindowOf(fixtureView())
    check window.loops.len == 2
    let loop = window.loops[1]
    check loop.first == 4
    check loop.last == 15
    check loop.iteration == 8
    check loop.rrTicksForIterations.len == 9
    check loop.iterationSteps.len > 0

  test "the line → steps index is the engine's":
    let window = flowLayoutWindowOf(fixtureView())
    check window.positionStepCounts[1] == @[0]
    check window.positionStepCounts[10] == @[7, 16, 25, 34, 43, 52, 61, 70]
    for line, stepCounts in window.positionStepCounts:
      for stepCount in stepCounts:
        check window.stepAt(stepCount).line == line

  test "the branch tables and line facts are the engine's":
    let window = flowLayoutWindowOf(fixtureView())
    check window.branchesTaken.len == 2
    check window.branchesTaken[0].len == 1
    check window.branchesTaken[1].len == 9
    check window.branchesTaken[0][0].table[10] == 2
    check window.relevantStepCount[0 .. 3] == @[1, 2, 4, 5]
    check 17 in window.commentLines
    # The line facts read off the decoded window are the ones read off the
    # wire: one decoder.
    check flowLineFactsOf(window) == flowLineFacts(fixtureView())
    check flowStyledLinesOf(window, finished = false).len > 0

  test "a step's events are decoded":
    var view = %*{"steps": [{"stepCount": 4, "position": 2, "loop": 0,
      "iteration": 0, "rrTicks": 5, "exprOrder": [], "beforeValues": {},
      "afterValues": {}, "events": [
        {"kind": 0, "text": "hello\n", "metadata": "", "rrTicks": 5},
        {"kind": 11, "text": "boom", "metadata": "", "rrTicks": 5}]}]}
    let events = flowLayoutWindowOf(view).steps[0].events
    check events.len == 2
    check events[0].kind == 0
    check events[0].text == "hello\n"
    check events[1].kind == 11

  test "a step's event chips are presented on one line, and a blank write draws none":
    # The window keeps the program's output as written (the case above); the
    # chip the terminal and GPUI draw presents it as the desktop's
    # `flowEventValue` does (b39e640be moved that presentation into the
    # decode, which changed the window's text).
    let view = %*{"location": {"path": "src/main.nr"}, "steps": [
      {"stepCount": 4, "position": 2, "loop": 0, "iteration": 0, "events": [
        {"kind": 1, "text": "", "metadata": ""},
        {"kind": 1, "text": "\nNegative Test Case\n", "metadata": ""},
        {"kind": 14, "text": "err\r\nline\n", "metadata": ""},
        {"kind": 11, "text": "boom", "metadata": ""}]}]}
    let chips = flowStepEventsOf(view)
    check chips.len == 3
    if chips.len == 3:
      check chips[0].name == "stdout" and chips[0].text == "Negative Test Case"
      check chips[1].name == "stderr" and chips[1].text == "err line"
      check chips[2].name == "error" and chips[2].text == "boom"
    let window = flowLayoutWindowOf(view)
    check window.steps[0].events.len == 4
    check window.steps[0].events[1].text == "\nNegative Test Case\n"

suite "the inline values the terminal and GPUI draw":

  test "no inline value is the return pseudo-expression":
    let window = flowLayoutWindowOf(fixtureView())
    for lineValue in flowLineValues(window, rrTicks = high(int), maxValues = 8):
      check "return=" notin lineValue.text

suite "FlowVM adopts every view of a window":

  test "an rr tick past 2^31 is read whole, and the window is adopted":
    # The ticks of a long rr recording pass 2^31: main's flow in the Pascal
    # sudoku solver ends at 9,276,738,568. On the JS backend reading one as
    # an `int` raised RangeDefect, the window was dropped, and the editor
    # drew no flow (codetracer-pm issue
    # `2026-11-26-pascal-sudoku-flow-of-main-makes-the-renderer-unresponsive-on-both-renderers`).
    # The tick is JSON text here because a literal past 2^31 does not
    # compile on the JS backend.
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      var view = fixtureView().copy
      view["loops"][1]["rrTicksForIterations"].add parseJson("9276738568")
      vm.applyFlowUpdate(%*{"finished": true,
        "location": fixtureView()["location"],
        "viewUpdates": [view]})
      check vm.layoutWindows.val.len == 1
      let ticks = vm.layoutWindow.val.loops[1].rrTicksForIterations
      check ticks.len == 10
      check float(ticks[^1]) == 9276738568.0
      dispose()

  test "each view is decoded, and the source view is layoutWindow":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      var second = fixtureView().copy
      second["location"]["functionLast"] = %20
      vm.applyFlowUpdate(%*{"finished": true,
        "location": fixtureView()["location"],
        "viewUpdates": [fixtureView(), second]})
      let windows = vm.layoutWindows.val
      check windows.len == 2
      check windows[0] == vm.layoutWindow.val
      check windows[1].location.functionLast == 20
      check windows[0].finished
      check vm.styledLines.val == flowLineFacts(fixtureView())
      check vm.loops.val.len == 2
      dispose()

suite "the engine's finished state reaches the window":
  # db-backend's completed flow says `status.kind == FlowFinished` (3), and
  # until it also set `finished` that was the only place it said so: no
  # window ever reported itself finished, and the desktop capture's wait on
  # it timed out on every run.

  test "a status of FlowFinished is finished, even with finished false":
    let window = flowLayoutWindowOf(fixtureView(),
      %*{"finished": false, "status": {"kind": FlowFinishedKind, "steps": 0}})
    check window.finished

  test "a status still loading, with finished false, is not finished":
    let window = flowLayoutWindowOf(fixtureView(),
      %*{"finished": false, "status": {"kind": 2, "steps": 120}})
    check not window.finished

  test "the VM reports the adopted window finished":
    createRoot proc(dispose: proc()) =
      let mock = newMockBackendService(autoRespond = true)
      let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
      vm.applyFlowUpdate(%*{"finished": false,
        "status": {"kind": FlowFinishedKind, "steps": 0},
        "location": fixtureView()["location"],
        "viewUpdates": [fixtureView()]})
      check vm.layoutWindow.val.finished
      dispose()
