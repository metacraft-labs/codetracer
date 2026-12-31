## flow_present_on_draw_dom_test.nim
##
## THE DESKTOP PRESENTS A FLOW VALUE WHEN IT DRAWS IT.
##
## Adopting a flow window presented every value of every step, on every
## iteration of every loop, before the editor drew a line: 3.2 s of the Pascal
## sudoku flow load's 13.3 s main-thread task (codetracer-pm Omniscience-Flow.md
## "A flow value is presented when it is drawn"). The desktop draws each line's
## current step and the loops' active passes, so most of those values were
## never shown.
##
## Here a `FlowComponent` draws `noir_space_ship`'s `iterate_asteroids` window
## (`fixtures/flow/zk_shields_flow_window.json`: one loop, eight passes of nine
## steps), decoded by `FlowVM` as the session decodes it. What is counted is
## the presenter's work (`flowValuePresentations`) and which values have a
## text (`isPresented`), never time.
##
##   * the draw presents the values of the steps it drew, once each, and no
##     value of a step it did not draw;
##   * moving the loop to another pass, as the slider does
##     (`showLoopIteration`), presents that pass's steps as it draws them,
##     and nothing else.
##
## The editor is a stand-in for Monaco's surface: the component asks it for
## geometry and hands it widgets and zones, and none of that is under test.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).

import std/[dom, json, jsffi, os, sequtils, strutils, tables, unittest]
import ./legacy_loop_dom_bootstrap

import isonim/core/[owner, signals]

import ../types
import ../js_assoc
import ../lib/[jslib, monaco_lib]
import ../ui/flow
import ../viewmodel/backend/[backend_service, mock_backend]
import ../viewmodel/store/replay_data_store
import ../viewmodel/viewmodels/[flow_layout, flow_value_text, flow_vm]

const fixtureText = staticRead(currentSourcePath().parentDir / ".." /
  "viewmodel" / "tests" / "fixtures" / "flow" / "zk_shields_flow_window.json")

proc setBodyHtml(html: cstring) {.importjs: "document.body.innerHTML = #".}

proc makeEditorStandIn(): MonacoEditor {.importjs: """(function() {
  let zones = 0;
  return {
    config: { lineHeight: 20, layoutInfo: { minimapLeft: 900, contentLeft: 60 } },
    getModel: function() {
      return { getLineMaxColumn: function() { return 20; },
               getLineContent: function() { return "let x = asteroid.position;"; } };
    },
    getOffsetForColumn: function() { return 120; },
    getOption: function() { return { lineHeight: 20, fontSize: 14 }; },
    deltaDecorations: function() { return []; },
    removeContentWidget: function() {},
    addContentWidget: function() {},
    layoutContentWidget: function() {},
    changeViewZones: function(cb) {
      cb({ addZone: function() { zones += 1; return zones; },
           removeZone: function() {}, layoutZone: function() {} });
    }
  };
})()""".}

proc decodedWindow(): tuple[window: FlowLayoutWindow, ticks: int] =
  ## The window as the session decodes it: nothing presented.
  let view = parseJson(fixtureText)["viewUpdate"]
  var window: FlowLayoutWindow
  createRoot proc(dispose: proc()) =
    let mock = newMockBackendService(autoRespond = true)
    let vm = createFlowVM(createReplayDataStore(mock.toBackendService()))
    vm.applyFlowUpdate(%*{"finished": true, "location": view["location"],
                          "viewUpdates": [view]})
    window = vm.layoutWindow.val
    dispose()
  (window, view["location"]{"rrTicks"}.getInt(0))

proc drawingComponent(window: FlowLayoutWindow; ticks: int;
                      ui = FlowParallel): FlowComponent =
  let path = window.highLevelPath
  setBodyHtml(cstring("""<div class="line-numbers" style="width:40px"></div>
    <div data-label="""" & path & """"><div id="editorComponent-7"><div class="monaco-editor">
      <div class="view-lines"></div><div class="view-overlays"></div>
      <div class="margin-view-overlays"></div></div></div></div>"""))
  let ed = EditorViewComponent(id: 7, name: cstring(path), path: cstring(path),
                               monacoEditor: makeEditorStandIn(),
                               tabInfo: TabInfo(name: cstring(path)))
  var source: seq[cstring]
  for i in 0 ..< 40: source.add cstring("let x = asteroid.position;")
  result = FlowComponent(
    id: 11,
    data: Data(config: Config(flow: FlowConfigObjWrapper(enabled: true,
                                                         realFlowUI: ui)),
               sessions: @[ReplaySession(services: Services(
                 editor: EditorService(active: cstring(path))))]),
    editorUI: ed,
    location: types.Location(highLevelPath: cstring(path), rrTicks: ticks),
    key: cstring(window.key),
    pendingRenderTimerId: -1,
    flowLines: JsAssoc[int, FlowLine]{},
    flowLoops: JsAssoc[int, FlowLoop]{},
    flowDom: JsAssoc[int, dom.Node]{},
    multilineZones: JsAssoc[int, MultilineZone]{},
    multilineValuesDoms: JsAssoc[int, JsAssoc[cstring, dom.Node]]{},
    viewZones: JsAssoc[int, int]{},
    loopViewZones: JsAssoc[int, int]{},
    lineWidgets: JsAssoc[int, JsObject]{},
    loopStates: JsAssoc[int, LoopState]{},
    stepNodes: JsAssoc[int, dom.Node]{},
    inlineDecorations: JsAssoc[int, InlineDecorations]{},
    tab: TabInfo(sourceLines: source),
  )
  ed.flow = result
  new(result.flow)
  result.flow[] = window

proc valuesOf(step: FlowLayoutStep): seq[FlowValueText] =
  for v in step.beforeValues: result.add v
  for v in step.afterValues: result.add v
  if not step.beforeReturn.value.isNil: result.add step.beforeReturn
  if not step.afterReturn.value.isNil: result.add step.afterReturn

proc presentedOf(window: FlowWindowRef; drawn: bool; fc: FlowComponent): int =
  ## How many values have a text, among the steps drawn (`drawn`) or not.
  for i in 0 ..< window.steps.len:
    if fc.stepNodes.hasKey(window.steps[i].stepCount) != drawn: continue
    for v in valuesOf(window.steps[i]):
      if isPresented(v) and not v.value.isNil: inc result

proc recorded(window: FlowWindowRef): int =
  for i in 0 ..< window.steps.len:
    result += valuesOf(window.steps[i]).len

var failed, checks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failed
  check cond

suite "the desktop presents a flow value when it draws it":

  test "drawing a window presents the values of the steps drawn, once, and no other":
    let (window, ticks) = decodedWindow()
    let fc = drawingComponent(window, ticks)
    flowValuePresentations = 0
    fc.redrawFlow()
    let drawn = presentedOf(fc.flow, true, fc)
    let undrawn = presentedOf(fc.flow, false, fc)
    echo "  recorded " & $recorded(fc.flow) & ", presented on drawn steps " &
      $drawn & ", on undrawn steps " & $undrawn & ", presenter passes " &
      $flowValuePresentations
    ck drawn > 0
    ck undrawn == 0
    ck flowValuePresentations == drawn
    ck drawn < recorded(fc.flow)
    # Drawn again (the deferred redraw, the active-pass renders): nothing new.
    fc.redrawFlow()
    ck flowValuePresentations == drawn
    # Retire it, so the deferred renders it queued stand down (`flowIsLive`).
    fc.clear()

  test "moving the loop to another pass presents that pass's steps as it draws them":
    let (window, ticks) = decodedWindow()
    let fc = drawingComponent(window, ticks)
    fc.redrawFlow()
    let loop = 1
    ck fc.flow.loops.len > loop
    let registeredLine = fc.flow.loops[loop].registeredLine
    let active = fc.loopStates[loop].activeIteration
    # A pass the draw did not show: none of its steps is drawn yet.
    var target = -1
    for it in 0 ..< fc.flow.loops[loop].iterationSteps.len:
      if it == active: continue
      var anyDrawn = false
      for i in 0 ..< fc.flow.steps.len:
        if fc.flow.steps[i].loopIndex == loop and fc.flow.steps[i].iteration == it and
           fc.stepNodes.hasKey(fc.flow.steps[i].stepCount):
          anyDrawn = true
      if not anyDrawn:
        target = it
        break
    echo "  active pass " & $active & ", moving to pass " & $target
    ck target >= 0
    var targetValues = 0
    for i in 0 ..< fc.flow.steps.len:
      if fc.flow.steps[i].loopIndex == loop and fc.flow.steps[i].iteration == target:
        for v in valuesOf(fc.flow.steps[i]):
          ck not isPresented(v)
          inc targetValues
    ck targetValues > 0
    var wasPresented: seq[bool]
    for i in 0 ..< fc.flow.steps.len:
      for v in valuesOf(fc.flow.steps[i]): wasPresented.add isPresented(v)
    let before = flowValuePresentations
    let header = fc.showLoopIteration(loop, target, registeredLine)
    ck header.iteration == target
    let added = flowValuePresentations - before
    # Every value the move presented is on a step of the target pass that it
    # drew; nothing else gained a text.
    var k = 0
    var newOnTarget, newElsewhere = 0
    for i in 0 ..< fc.flow.steps.len:
      let onTarget = fc.flow.steps[i].loopIndex == loop and
        fc.flow.steps[i].iteration == target and
        fc.stepNodes.hasKey(fc.flow.steps[i].stepCount)
      for v in valuesOf(fc.flow.steps[i]):
        if isPresented(v) and not wasPresented[k]:
          if onTarget: inc newOnTarget else: inc newElsewhere
        inc k
    echo "  pass " & $target & " records " & $targetValues & " values; the move presented " &
      $added & ": " & $newOnTarget & " on the pass's drawn steps, " & $newElsewhere & " elsewhere"
    ck newOnTarget > 0
    ck newElsewhere == 0
    ck added == newOnTarget
    fc.clear()

proc nestedWindow(): FlowLayoutWindow =
  ## A loop on lines 4..12 with three rounds (ticks 100, 200, 300) around one on
  ## lines 8..10 that ran twice in the first round, not at all in the second
  ## and once in the third. Steps 6, 13 and 14 are the checks that ended a
  ## loop, each a step of the code around it. Every step has one value.
  result = FlowLayoutWindow(
    key: "1", highLevelPath: "/tmp/demo/nested.py", functionName: "nested",
    finished: true,
    loops: @[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 12, registeredLine: 4, iteration: 3,
                     rrTicksForIterations: @[100, 200, 300]),
      FlowLayoutLoop(base: 1, first: 8, last: 10, registeredLine: 8, iteration: 3,
                     rrTicksForIterations: @[110, 120, 310])])
  for at in [(4, 1, 0, 100), (5, 1, 0, 101), (8, 2, 0, 110), (9, 2, 0, 111),
             (8, 2, 1, 120), (9, 2, 1, 121), (8, 1, 0, 130),
             (4, 1, 1, 200), (5, 1, 1, 201),
             (4, 1, 2, 300), (5, 1, 2, 301), (8, 2, 2, 310), (9, 2, 2, 311),
             (8, 1, 2, 320), (4, 0, 0, 400), (14, 0, 0, 401)]:
    let (line, loop, pass, ticks) = at
    let n = result.steps.len
    result.steps.add FlowLayoutStep(
      stepCount: n, line: line, loopIndex: loop, iteration: pass, rrTicks: ticks,
      beforeValues: @[FlowValueText(expression: "x", text: $n, value: %n)],
      exprOrder: @["x"])
    result.positionStepCounts.mgetOrPut(line, @[]).add n
    if loop > 0:
      result.loops[loop].stepCounts.add n
      # The check that ended the inner loop is in no table.
      if line != 8 or loop == 2:
        while result.loops[loop].iterationSteps.len <= pass:
          result.loops[loop].iterationSteps.add @[]
        result.loops[loop].iterationSteps[pass].add (line: line, stepCount: n)

type At = tuple[line, loop, pass, ticks: int]

proc windowOf(loops: seq[FlowLayoutLoop]; steps: openArray[At]): FlowLayoutWindow =
  ## A window whose step `n` has the value `n`. A step on a line of a loop it
  ## does not belong to is the check that ended that loop: it is in no table.
  result = FlowLayoutWindow(key: "1", highLevelPath: "/tmp/demo/header.py",
                            functionName: "header", finished: true, loops: loops)
  for (line, loop, pass, ticks) in steps:
    let n = result.steps.len
    result.steps.add FlowLayoutStep(
      stepCount: n, line: line, loopIndex: loop, iteration: pass, rrTicks: ticks,
      beforeValues: @[FlowValueText(expression: "x", text: $n, value: %n)],
      exprOrder: @["x"])
    result.positionStepCounts.mgetOrPut(line, @[]).add n
    if loop > 0:
      result.loops[loop].stepCounts.add n
      if result.innermostLoopAt(line) == loop:
        while result.loops[loop].iterationSteps.len <= pass:
          result.loops[loop].iterationSteps.add @[]
        result.loops[loop].iterationSteps[pass].add (line: line, stepCount: n)

proc twoLineHeaders(): FlowLayoutWindow =
  ## `while (a and` / `b):` on lines 4..5 around another on lines 8..9. The
  ## inner loop is ended by its second line in the first round of the outer one
  ## (steps 9, 10) and by its first line in the second (step 17); the outer
  ## loop by its second line (steps 18, 19).
  windowOf(@[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 12, registeredLine: 4, iteration: 2,
                     rrTicksForIterations: @[100, 200]),
      FlowLayoutLoop(base: 1, first: 8, last: 10, registeredLine: 8, iteration: 3,
                     rrTicksForIterations: @[110, 120, 210])], [
    (4, 1, 0, 100), (5, 1, 0, 101), (6, 1, 0, 102),
    (8, 2, 0, 110), (9, 2, 0, 111), (10, 2, 0, 112),
    (8, 2, 1, 120), (9, 2, 1, 121), (10, 2, 1, 122), (8, 1, 0, 130), (9, 1, 0, 131),
    (4, 1, 1, 200), (5, 1, 1, 201), (6, 1, 1, 202),
    (8, 2, 2, 210), (9, 2, 2, 211), (10, 2, 2, 212), (8, 1, 1, 220),
    (4, 0, 0, 300), (5, 0, 0, 301), (14, 0, 0, 302)])

proc endedOnItsSecondLine(): FlowLayoutWindow =
  ## `while (a or` / `b):` on lines 4..5: only the check that ended the loop
  ## reached the second line.
  windowOf(@[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 6, registeredLine: 4, iteration: 2,
                     rrTicksForIterations: @[100, 110])], [
    (4, 1, 0, 100), (6, 1, 0, 101), (4, 1, 1, 110), (6, 1, 1, 111),
    (4, 0, 0, 120), (5, 0, 0, 121), (14, 0, 0, 122)])

proc secondLineInOneRound(): FlowLayoutWindow =
  ## The same loop, whose first round reached the second line and whose second
  ## round did not.
  windowOf(@[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 6, registeredLine: 4, iteration: 2,
                     rrTicksForIterations: @[100, 110])], [
    (4, 1, 0, 100), (5, 1, 0, 101), (6, 1, 0, 102), (4, 1, 1, 110), (6, 1, 1, 111),
    (4, 0, 0, 120), (5, 0, 0, 121), (14, 0, 0, 122)])

proc headerOnlyOnTheWayIn(): FlowLayoutWindow =
  ## A loop on lines 4..6 with three rounds whose header has a step only when
  ## the loop begins, as the Cadence recorder writes a `while` and PHP a
  ## `foreach`.
  windowOf(@[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 6, registeredLine: 4, iteration: 3,
                     rrTicksForIterations: @[100, 110, 120])], [
    (4, 1, 0, 100), (5, 1, 0, 101), (6, 1, 0, 102), (5, 1, 1, 110), (6, 1, 1, 111),
    (5, 1, 2, 120), (6, 1, 2, 121), (14, 0, 0, 130)])

proc sharedTicks(): FlowLayoutWindow =
  ## `for (i = 0; i < 3; i++)` on line 4 around line 5 in a native recording,
  ## whose tick counts conditional branches: each line of the body has the tick
  ## of the check that comes after it. Step 6 is the check that ended the loop.
  windowOf(@[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 6, registeredLine: 4, iteration: 3,
                     rrTicksForIterations: @[100, 101, 102])], [
    (4, 1, 0, 100), (5, 1, 0, 101), (4, 1, 1, 101), (5, 1, 1, 102), (4, 1, 2, 102),
    (5, 1, 2, 103), (4, 0, 0, 103), (7, 0, 0, 104)])

proc oneAfterTheOther(): FlowLayoutWindow =
  ## Two loops, on lines 4..5 and 8..9, with two rounds each.
  windowOf(@[
      FlowLayoutLoop(base: -1),
      FlowLayoutLoop(base: -1, first: 4, last: 5, registeredLine: 4, iteration: 2,
                     rrTicksForIterations: @[100, 110]),
      FlowLayoutLoop(base: -1, first: 8, last: 9, registeredLine: 8, iteration: 2,
                     rrTicksForIterations: @[200, 210])], [
    (4, 1, 0, 100), (5, 1, 0, 101), (4, 1, 1, 110), (5, 1, 1, 111), (4, 0, 0, 120),
    (8, 2, 0, 200), (9, 2, 0, 201), (8, 2, 1, 210), (9, 2, 1, 211), (8, 0, 0, 220),
    (14, 0, 0, 221)])

proc stoppedIn(window: FlowLayoutWindow; ticks: int; ui = FlowParallel): FlowComponent =
  result = drawingComponent(window, ticks, ui)
  # No step chosen by hand yet, as `loadFlow` starts a component.
  result.activeStep = FlowLayoutStep(rrTicks: -1)
  for step in window.steps:
    if step.rrTicks == ticks:
      result.location.line = step.line
      result.location.highLevelLine = step.line
      break
  result.redrawFlow()

proc stoppedAt(ticks: int; ui = FlowParallel): FlowComponent =
  stoppedIn(nestedWindow(), ticks, ui)

proc shownOn(fc: FlowComponent; line: int): seq[int] =
  ## The steps whose values stand beside `line`, where the user sees them.
  if fc.flowLines.hasKey(line) and not fc.flowLines[line].contentWidget.isNil:
    let widget = cast[JsObject](fc.flowLines[line].contentWidget).getDomNode()
    if widget.style.display.to(cstring) == cstring"none": return
  for step in fc.flow.steps:
    if step.line == line and fc.stepNodes.hasKey(step.stepCount) and
       cast[JsObject](fc.stepNodes[step.stepCount]).style.display.to(cstring) != cstring"none":
      result.add step.stepCount

proc moveTo(fc: FlowComponent; ticks, line: int) =
  ## A stop in the same call: the window stays and is updated in place.
  fc.activeStep = FlowLayoutStep(rrTicks: -1) # as the editor does on a move
  fc.location.rrTicks = ticks
  fc.location.line = line
  fc.location.highLevelLine = line
  fc.updateFlowOnMove(ticks, line)

proc multilineOn(fc: FlowComponent; line: int): seq[string] =
  ## The values the multiline display shows under `line`.
  if fc.multilineValuesDoms.hasKey(line):
    for _, node in fc.multilineValuesDoms[line]:
      let element = cast[Element](node)
      if cast[JsObject](element).style.display.to(cstring) == cstring"none": continue
      for value in element.querySelectorAll(cstring".ct-omni-value"):
        var digits = ""
        for c in $value.textContent:
          if c in {'0' .. '9'}: digits.add c
        result.add digits

proc roundOf(fc: FlowComponent; line: int): string =
  ## The round the loop control at `line` says is shown.
  $fc.flowLoops[line].flowDom.querySelector(cstring".flow-loop-textarea").toJs.value.to(cstring)

suite "each line of a loop shows the round shown, its own line included":

  test "inside a nested round: that round's steps, one on each line":
    let fc = stoppedAt(111)
    ck fc.shownOn(4) == @[0]
    ck fc.shownOn(5) == @[1]
    ck fc.shownOn(8) == @[2]
    ck fc.shownOn(9) == @[3]
    fc.clear()

  test "after the nested loop, in the same outer round: the check that ended it":
    let fc = stoppedAt(135)
    ck fc.shownOn(4) == @[0]
    ck fc.shownOn(8) == @[6]
    ck fc.shownOn(9) == @[5]
    fc.clear()

  test "an outer round that skipped the nested loop shows nothing on its lines":
    let fc = stoppedAt(201)
    ck fc.shownOn(4) == @[7]
    ck fc.shownOn(5) == @[8]
    ck fc.shownOn(8).len == 0
    ck fc.shownOn(9).len == 0
    # Its control is there, to go to a round it did run.
    ck fc.flowLoops.hasKey(8)
    fc.clear()

  test "stepping on into the round that skipped it takes the values down":
    let fc = stoppedAt(111)
    fc.location.rrTicks = 201
    fc.updateFlowOnMove(201, 5)
    ck fc.shownOn(8).len == 0
    ck fc.shownOn(9).len == 0
    fc.clear()

  test "after both loops: their last rounds, and the check that ended the outer one":
    let fc = stoppedAt(401)
    ck fc.shownOn(4) == @[14]
    ck fc.shownOn(5) == @[10]
    ck fc.shownOn(8) == @[13]
    ck fc.shownOn(9) == @[12]
    ck fc.shownOn(14) == @[15]
    fc.clear()

  test "a nested round of another outer round is drawn as soon as it is chosen":
    let fc = stoppedAt(111)
    ck fc.showLoopIteration(2, 2, 8).iteration == 2
    ck fc.shownOn(8) == @[11]
    ck fc.shownOn(9) == @[12]
    ck fc.shownOn(4) == @[9]
    ck fc.shownOn(5) == @[10]
    ck fc.roundOf(4) == "2"
    fc.clear()

  test "a round chosen after the loop replaces the check that ended it":
    let fc = stoppedAt(401)
    ck fc.showLoopIteration(1, 0, 4).iteration == 0
    ck fc.shownOn(4) == @[0]
    ck fc.shownOn(5) == @[1]
    fc.clear()

  test "moving in place, into, out of and past the loops: one step on each own line":
    let fc = stoppedAt(111)
    for (ticks, line, outer, inner) in [
        (121, 9, @[0], @[4]), (135, 11, @[0], @[6]), (201, 5, @[7], newSeq[int]()),
        (311, 9, @[9], @[11]), (401, 14, @[14], @[13]), (111, 9, @[0], @[2]),
        (401, 14, @[14], @[13]), (135, 11, @[0], @[6]), (121, 9, @[0], @[4])]:
      fc.moveTo(ticks, line)
      checkpoint "at " & $ticks
      ck fc.shownOn(4) == outer
      ck fc.shownOn(8) == inner
    fc.clear()

  test "stopped on the very check that ended a loop: the line shows that check":
    for ui in [FlowParallel, FlowMultiline]:
      let fc = stoppedAt(311, ui)
      for (ticks, line, outer, inner) in [
          (320, 8, 9, @[13]), (400, 4, 14, @[13]), (320, 8, 9, @[13]),
          (130, 8, 0, @[6]), (120, 8, 0, @[4]), (200, 4, 7, newSeq[int]())]:
        fc.moveTo(ticks, line)
        checkpoint $ui & " at " & $ticks
        if ui == FlowParallel:
          ck fc.shownOn(4) == @[outer]
          ck fc.shownOn(8) == inner
        else:
          ck fc.multilineOn(4) == @[$outer]
          ck fc.multilineOn(8) == inner.mapIt($it)
      fc.clear()
      let fresh = stoppedAt(400, ui)
      if ui == FlowMultiline: fresh.updateFlowOnMove(400, 4)
      if ui == FlowParallel: ck fresh.shownOn(4) == @[14]
      else: ck fresh.multilineOn(4) == @["14"]
      fresh.clear()

  test "a line that shares its tick with the check that ended the loop: its round's step":
    for ui in [FlowParallel, FlowMultiline]:
      let fc = stoppedIn(sharedTicks(), 100, ui)
      for (ticks, line, header) in [(103, 5, 4), (103, 4, 6), (104, 7, 6), (103, 5, 4)]:
        fc.moveTo(ticks, line)
        checkpoint $ui & " at " & $ticks & " on line " & $line
        if ui == FlowParallel: ck fc.shownOn(4) == @[header]
        else: ck fc.multilineOn(4) == @[$header]
      fc.clear()

  test "a nested round chosen from outside its loop is drawn on the loop's line too":
    for (ticks, line) in [(135, 11), (401, 14)]:
      let fc = stoppedAt(ticks)
      ck fc.showLoopIteration(2, 0, 8).iteration == 0
      checkpoint "from " & $ticks
      ck fc.shownOn(8) == @[2]
      ck fc.shownOn(9) == @[3]
      ck fc.shownOn(4) == @[0]
      # There, and on: the choice is over.
      fc.moveTo(ticks, line)
      ck fc.shownOn(8) == (if ticks == 135: @[6] else: @[13])
      fc.clear()

  test "the multiline display shows the same steps":
    let fc = stoppedAt(111, FlowMultiline)
    ck fc.multilineOn(4) == @["0"]
    ck fc.multilineOn(8) == @["2"]
    for (ticks, line, outer, inner) in [
        (121, 9, @["0"], @["4"]), (135, 11, @["0"], @["6"]),
        (201, 5, @["7"], newSeq[string]()), (401, 14, @["14"], @["13"]),
        (111, 9, @["0"], @["2"])]:
      fc.moveTo(ticks, line)
      checkpoint "at " & $ticks
      ck fc.multilineOn(4) == outer
      ck fc.multilineOn(8) == inner
    fc.clear()
    let after = stoppedAt(401, FlowMultiline)
    after.updateFlowOnMove(401, 14) # as `adoptWindows` does after drawing
    ck after.multilineOn(4) == @["14"]
    ck after.multilineOn(8) == @["13"]
    after.clear()

suite "a loop's header over two lines":

  const stops = [ # ticks, line of the stop, and the step beside lines 4, 5, 8, 9
    (112, 10, 0, 1, 3, 4), (122, 10, 0, 1, 6, 7), (135, 12, 0, 1, 9, 10),
    (212, 10, 11, 12, 14, 15), (225, 12, 11, 12, 17, 15), (302, 14, 18, 19, 17, 15)]

  test "each line of it shows one step, where the debugger stops":
    for (ticks, line, a, b, c, d) in stops:
      let fc = stoppedIn(twoLineHeaders(), ticks)
      checkpoint "at " & $ticks
      for drawing in 1 .. 2:
        ck fc.shownOn(4) == @[a]
        ck fc.shownOn(5) == @[b]
        ck fc.shownOn(8) == @[c]
        ck fc.shownOn(9) == @[d]
        fc.reloadFlow() # as the timers do
      fc.clear()

  test "and after moving in place, forwards and back":
    for start in stops:
      let fc = stoppedIn(twoLineHeaders(), start[0])
      for (ticks, line, a, b, c, d) in stops:
        fc.moveTo(ticks, line)
        checkpoint "from " & $start[0] & " to " & $ticks
        for drawing in 1 .. 2:
          ck fc.shownOn(4) == @[a]
          ck fc.shownOn(5) == @[b]
          ck fc.shownOn(8) == @[c]
          ck fc.shownOn(9) == @[d]
          fc.reloadFlow() # as the timers do
      fc.clear()

  test "in the multiline display too":
    for start in stops:
      let fc = stoppedIn(twoLineHeaders(), start[0], FlowMultiline)
      for (ticks, line, a, b, c, d) in stops:
        fc.moveTo(ticks, line)
        checkpoint "from " & $start[0] & " to " & $ticks
        for drawing in 1 .. 2:
          ck fc.multilineOn(4) == @[$a]
          ck fc.multilineOn(5) == @[$b]
          ck fc.multilineOn(8) == @[$c]
          ck fc.multilineOn(9) == @[$d]
          fc.reloadFlow() # as the timers do
      fc.clear()

  test "a round chosen after the loops is shown on all of it":
    let fc = stoppedIn(twoLineHeaders(), 302)
    ck fc.showLoopIteration(2, 0, 8).iteration == 0
    ck fc.shownOn(4) == @[0]
    ck fc.shownOn(5) == @[1]
    ck fc.shownOn(8) == @[3]
    ck fc.shownOn(9) == @[4]
    fc.clear()

  test "a line only the ending check reached has a value only after the loop":
    for ui in [FlowParallel, FlowMultiline]:
      let fc = stoppedIn(endedOnItsSecondLine(), 101, ui)
      proc second(): int =
        if ui == FlowParallel: fc.shownOn(5).len else: fc.multilineOn(5).len
      ck second() == 0
      fc.moveTo(122, 14)
      ck second() == 1
      ck fc.showLoopIteration(1, 0, 4).iteration == 0
      ck second() == 0
      fc.moveTo(111, 6)
      ck second() == 0
      fc.clear()

  test "a second line that some rounds reached stays after a second drawing":
    for ui in [FlowParallel, FlowMultiline]:
      let fc = stoppedIn(secondLineInOneRound(), 122, ui)
      proc second(): string =
        if ui == FlowParallel: $fc.shownOn(5) else: "@[" & fc.multilineOn(5).join(", ") & "]"
      for (ticks, line, shown) in [(122, 14, "@[6]"), (111, 6, "@[]"),
                                   (102, 6, "@[1]"), (122, 14, "@[6]")]:
        fc.moveTo(ticks, line)
        for drawing in 1 .. 2:
          checkpoint $ui & " at " & $ticks & ", drawing " & $drawing
          ck second() == shown
          fc.reloadFlow()
      ck fc.showLoopIteration(1, 0, 4).iteration == 0
      ck second() == "@[1]"
      ck fc.showLoopIteration(1, 1, 4).iteration == 1
      ck second() == "@[]"
      fc.clear()
      let fresh = stoppedIn(secondLineInOneRound(), 122, ui)
      fresh.reloadFlow()
      ck (if ui == FlowParallel: fresh.shownOn(5).len else: fresh.multilineOn(5).len) == 1
      fresh.clear()

suite "a loop whose header has a step only on the way in":

  const stops = [ # ticks, line of the stop, and the step beside lines 5 and 6
    (101, 5, 1, 2), (110, 5, 3, 4), (121, 6, 5, 6), (130, 14, 5, 6), (111, 6, 3, 4), (102, 6, 1, 2)]

  test "the later rounds show their values, moving in place and drawn anew":
    for ui in [FlowParallel, FlowMultiline]:
      let moved = stoppedIn(headerOnlyOnTheWayIn(), 100, ui)
      for (ticks, line, first, second) in stops:
        checkpoint $ui & " at " & $ticks
        moved.moveTo(ticks, line)
        moved.reloadFlow() # as the editor's deferred drawing does after a move
        let fresh = stoppedIn(headerOnlyOnTheWayIn(), ticks, ui)
        for fc in [moved, fresh]:
          if ui == FlowParallel:
            ck fc.shownOn(5) == @[first]
            ck fc.shownOn(6) == @[second]
          else:
            ck fc.multilineOn(5) == @[$first]
            ck fc.multilineOn(6) == @[$second]
        fresh.clear()
      moved.clear()

  test "a round chosen by hand shows its values once the debugger is there":
    let fc = stoppedIn(headerOnlyOnTheWayIn(), 101)
    discard fc.showLoopIteration(1, 2, 4)
    fc.moveTo(120, 5) # the round's first body line, where the choice jumps to
    fc.reloadFlow()
    ck fc.shownOn(5) == @[5]
    ck fc.shownOn(6) == @[6]
    fc.clear()

suite "a round chosen by hand, until the debugger has arrived":

  test "leaves a loop beside the chosen one as it is":
    let fc = stoppedIn(oneAfterTheOther(), 221)
    ck fc.shownOn(4) == @[4]
    ck fc.shownOn(8) == @[9]
    ck fc.showLoopIteration(1, 0, 4).iteration == 0
    ck fc.shownOn(4) == @[0]
    ck fc.shownOn(5) == @[1]
    ck fc.shownOn(8) == @[9]
    ck fc.shownOn(9) == @[8]
    fc.clear()

  test "stays chosen through a redraw":
    let fc = stoppedIn(oneAfterTheOther(), 221)
    ck fc.showLoopIteration(1, 0, 4).iteration == 0
    fc.redrawFlow()
    ck fc.roundOf(4) == "0"
    ck fc.shownOn(4) == @[0]
    ck fc.shownOn(5) == @[1]
    ck fc.shownOn(8) == @[9]
    ck fc.shownOn(9) == @[8]
    fc.clear()

  test "is over with the next move, in another file too":
    let fc = stoppedIn(oneAfterTheOther(), 221)
    ck fc.showLoopIteration(1, 0, 4).iteration == 0
    discard fc.onCompleteMove(MoveState(location: types.Location(
      highLevelPath: cstring"/tmp/demo/other.py", rrTicks: 221, line: 3)))
    ck fc.activeStep.rrTicks == -1
    ck fc.shownOn(4) == @[4]
    ck fc.roundOf(4) == "1"
    fc.clear()

echo "CHECKS: ", checks
if failed > 0:
  {.emit: "process.exitCode = 1;".}
