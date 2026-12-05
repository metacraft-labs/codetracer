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

import std/[dom, json, jsffi, os, unittest]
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

proc drawingComponent(window: FlowLayoutWindow; ticks: int): FlowComponent =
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
                                                         realFlowUI: FlowParallel)),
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

echo "CHECKS: ", checks
if failed > 0:
  {.emit: "process.exitCode = 1;".}
