## flow_redraw_and_location_dom_test.nim
##
## JS-DOM regression suite for flagship live-integration hotfixes:
##   1. `FlowComponent.redrawFlow` MUST NOT mark `superseded = true` or clear
##      `self.flow` (it resets/rebuilds overlays while staying live, whereas
##      `self.clear()` retires the component).
##   2. `FlowComponent.adoptWindows` MUST reject a flow window whose
##      `updateLocationName` does not match `self.editorUI.name` even when
##      `self.location.highLevelPath == self.editorUI.name`.
##   3. `TraceComponent.refreshTraceViewZoneDom` returns cleanly when
##      `viewZone.domNode` is disconnected from the document.
##   4. `jslib.hideDomElement(nil)` / `showDomElement(nil)` are null-safe.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).

import std/[dom, jsffi, json, unittest]
import ./legacy_loop_dom_bootstrap

import ../types
import ../js_assoc
import ../lib/[jslib, monaco_lib]
import ../ui/[flow, trace]
import ../viewmodel/viewmodels/flow_layout

proc failExit() {.importjs: "(function() { process.exitCode = 1; })()".}

proc makeFakeMonacoEditor(): MonacoEditor {.importjs: """(function() {
  return {
    config: { layoutInfo: { minimapLeft: 900, contentLeft: 60 } },
    getModel: function() {
      return { getLineMaxColumn: function() { return 20; } };
    },
    getOffsetForColumn: function() { return 120; },
    getOption: function() { return { lineHeight: 20, fontSize: 14 }; },
    deltaDecorations: function() { return []; },
    removeContentWidget: function() {},
    addContentWidget: function() {},
    changeViewZones: function() {}
  };
})()""".}

proc makeFlowWindowRef(path, fnName, key: string): FlowWindowRef =
  new(result)
  result[] = FlowLayoutWindow(
    key: key,
    highLevelPath: path,
    functionName: fnName,
    finished: true,
    steps: @[],
    loops: @[],
  )

proc makeLiveFlowFixture(editorName: string): tuple[ed: EditorViewComponent, fc: FlowComponent] =
  let cfg = Config(flow: FlowConfigObjWrapper(enabled: true, realFlowUI: FlowParallel))
  let appData = Data(
    config: cfg,
    sessions: @[ReplaySession(services: Services(
      editor: EditorService(active: cstring(editorName))))],
  )
  let ed = EditorViewComponent(
    id: 7,
    name: cstring(editorName),
    path: cstring(editorName),
    monacoEditor: makeFakeMonacoEditor(),
  )
  let fc = FlowComponent(
    id: 11,
    data: appData,
    editorUI: ed,
    location: types.Location(highLevelPath: cstring(editorName), highLevelLine: 1),
    flow: makeFlowWindowRef(editorName, "check_solvency", "k-1"),
    key: cstring"k-1",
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
    tab: TabInfo(sourceLines: @[cstring"fn check_solvency() {}"]),
  )
  ed.flow = fc
  (ed, fc)

var failed = 0
template ck(cond: untyped) =
  if not (cond):
    inc failed
  check cond

suite "Flagship integration Flow, Trace, and jslib JS-DOM regressions":

  test "FlowComponent.redrawFlow keeps component live and preserves self.flow":
    let (_, fc) = makeLiveFlowFixture("/tmp/demo/src/settlement.nr")
    ck not fc.superseded
    ck not fc.flow.isNil
    ck fc.flowIsLive()

    fc.redrawFlow()

    ck not fc.superseded
    ck not fc.flow.isNil
    ck fc.flowIsLive()
    ck $fc.key == "k-1"

    # Contrast: full teardown via clear() retires the component and drops self.flow.
    fc.clear()
    ck fc.superseded
    ck fc.flow.isNil
    ck not fc.flowIsLive()

  test "FlowComponent.adoptWindows rejects mismatched updateLocationName even when self.location matches editor":
    let (_, fc) = makeLiveFlowFixture("/tmp/demo/src/main.nr")
    # self.location.highLevelPath deliberately matches self.editorUI.name
    ck $fc.location.highLevelPath == $fc.editorUI.name

    let foreignWindow = FlowLayoutWindow(
      key: "k-foreign",
      highLevelPath: "/tmp/demo/src/settlement.nr",
      functionName: "check_solvency",
      finished: true,
      steps: @[],
      loops: @[],
    )
    let adopted = fc.adoptWindows(@[foreignWindow])
    ck not adopted
    ck $fc.key == "k-1"

  test "FlowComponent.adoptWindows takes another call's window in place of the one it holds":
    let path = "/tmp/demo/src/settlement.nr"
    let (_, fc) = makeLiveFlowFixture(path)
    fc.flow.steps = @[FlowLayoutStep(line: 1, rrTicks: 5)]
    fc.activeStep = fc.flow.steps[0]
    fc.selectedLine = 1
    fc.selectedLineInGroup = 0
    fc.selectedStepCount = 0
    fc.loopLineSteps = JsAssoc[int, int]{}
    fc.loopLineSteps[1] = 0
    proc window(key: string; ticks: int): FlowLayoutWindow =
      FlowLayoutWindow(key: key, highLevelPath: path, functionName: "check_solvency",
                       finished: true, steps: @[FlowLayoutStep(line: 1, rrTicks: ticks)])

    # The same call: the window held stays, its step indices are in use.
    ck fc.adoptWindows(@[window("k-1", 7)])
    ck fc.flow.steps[0].rrTicks == 5

    # Another call of the same function, or a function called from this one.
    ck fc.adoptWindows(@[window("k-2", 9)])
    ck $fc.key == "k-2"
    ck fc.flow.steps.len == 1 and fc.flow.steps[0].rrTicks == 9
    # Nothing still names a step or a line of the window it replaced.
    ck fc.activeStep.rrTicks == -1
    ck fc.selectedLine == -1
    ck fc.selectedLineInGroup == -1
    ck fc.selectedStepCount == -1
    ck not fc.loopLineSteps.hasKey(1)
    # Retired, so that its deferred redraws end with the test.
    fc.clear()

  test "TraceComponent.refreshTraceViewZoneDom skips disconnected viewZone.domNode safely":
    let detached = document.createElement(cstring"div")
    detached.innerHTML = cstring"<span class='keep'>untouched</span>"
    let tc = TraceComponent(
      id: 99,
      viewZone: js{ domNode: detached },
    )
    tc.refreshTraceViewZoneDom()
    ck $detached.innerHTML == "<span class=\"keep\">untouched</span>"

  test "jslib.hideDomElement and showDomElement tolerate nil elements":
    hideDomElement(nil)
    showDomElement(nil)
    let el = document.createElement(cstring"div")
    hideDomElement(el)
    ck el.classList.contains(cstring"hidden")
    showDomElement(el)
    ck not el.classList.contains(cstring"hidden")

  test "FlowInline: scrubbing from a taken iteration to a skipped iteration clears stale inline pills":
    let (_, fc) = makeLiveFlowFixture("/tmp/demo/src/settlement.nr")
    fc.data.config.flow.realFlowUI = FlowInline
    fc.tab = TabInfo(sourceLines: @[
      cstring"fn settle() {",
      cstring"  for i in 0..3 {",
      cstring"    let note = notes[i];",
      cstring"    if note.is_active {",
      cstring"      debit = note.amount;",
      cstring"    }",
      cstring"  }",
      cstring"}",
    ])
    # Loop 1 spans lines 2..7; iteration 0 runs line 5 (ticks 100..110),
    # iteration 1 skips line 5 (ticks 200..210).
    let step0 = FlowLayoutStep(
      stepCount: 0, line: 2, loopIndex: 1, iteration: 0, rrTicks: 100,
    )
    let step1 = FlowLayoutStep(
      stepCount: 1, line: 5, loopIndex: 1, iteration: 0, rrTicks: 105,
      beforeValues: @[FlowValueText(expression: "debit", text: "0", value: %0)],
      afterValues: @[FlowValueText(expression: "debit", text: "150", value: %150)],
      exprOrder: @["debit"],
    )
    let step2 = FlowLayoutStep(
      stepCount: 2, line: 2, loopIndex: 1, iteration: 1, rrTicks: 200,
    )
    fc.flow[] = FlowLayoutWindow(
      key: "k-inline-skip",
      highLevelPath: "/tmp/demo/src/settlement.nr",
      functionName: "settle",
      finished: true,
      steps: @[step0, step1, step2],
      loops: @[
        FlowLayoutLoop(base: -1, first: 0, last: 0),
        FlowLayoutLoop(
          base: -1, first: 2, last: 7, registeredLine: 2, iteration: 2,
          stepCounts: @[0, 1, 2],
          rrTicksForIterations: @[100, 200],
        ),
      ],
    )
    fc.loopStates[1] = LoopState(
      activeIteration: 0,
      containerDoms: JsAssoc[int, dom.Node]{},
    )

    let anchorNode = document.createElement(cstring"span")
    let stalePill = document.createElement(cstring"div")
    stalePill.textContent = cstring"0 => 150"
    anchorNode.appendChild(stalePill)

    var fl = FlowLine(
      number: 5,
      decorationsIds: @[cstring"dec-5"],
      decorationsDoms: JsAssoc[cstring, dom.Node]{},
      stepLoopCells: JsAssoc[int, JsAssoc[int, dom.Node]]{},
      loopStepCounts: JsAssoc[int, seq[int]]{},
      activeLoopIteration: (loopIndex: -1, iteration: -1),
    )
    fl.decorationsDoms[cstring"debit"] = cast[dom.Node](anchorNode)
    fc.flowLines[5] = fl

    # Taken iteration (iter 0, rrTicks 105): inline pill is populated and visible.
    fc.updateFlowOnMove(105, 2)
    ck not anchorNode.firstChild.isNil
    ck not anchorNode.classList.contains(cstring"hidden")

    # Scrub to skipped iteration (iter 1, rrTicks 200): steps.len == 0 on line 5,
    # so the stale pill MUST be cleared and hidden.
    fc.updateFlowOnMove(200, 2)
    ck anchorNode.firstChild.isNil
    ck anchorNode.classList.contains(cstring"hidden")

    # Scrub back to taken iteration (iter 0, rrTicks 105): inline pill returns!
    fc.updateFlowOnMove(105, 2)
    ck not anchorNode.firstChild.isNil
    ck not anchorNode.classList.contains(cstring"hidden")

  test "FlowMultiline: scrubbing to a skipped iteration clears stale multiline value pill":
    let (_, fc) = makeLiveFlowFixture("/tmp/demo/src/settlement.nr")
    fc.data.config.flow.realFlowUI = FlowMultiline
    fc.flow[] = FlowLayoutWindow(
      key: "k-multiline-skip",
      highLevelPath: "/tmp/demo/src/settlement.nr",
      functionName: "settle",
      finished: true,
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 2, loopIndex: 1, iteration: 0, rrTicks: 100),
        FlowLayoutStep(
          stepCount: 1, line: 5, loopIndex: 1, iteration: 0, rrTicks: 105,
          beforeValues: @[FlowValueText(expression: "debit", text: "0", value: %0)],
          afterValues: @[FlowValueText(expression: "debit", text: "150", value: %150)],
          exprOrder: @["debit"],
        ),
        FlowLayoutStep(stepCount: 2, line: 2, loopIndex: 1, iteration: 1, rrTicks: 200),
      ],
      loops: @[
        FlowLayoutLoop(base: -1, first: 0, last: 0),
        FlowLayoutLoop(base: -1, first: 2, last: 7, registeredLine: 2, iteration: 2,
                       stepCounts: @[0, 1, 2], rrTicksForIterations: @[100, 200]),
      ],
    )
    fc.loopStates[1] = LoopState(
      activeIteration: 0,
      containerDoms: JsAssoc[int, dom.Node]{},
    )

    let box = document.createElement(cstring"div")
    let valChild = document.createElement(cstring"div")
    valChild.classList.add(cstring"ct-omni-value")
    valChild.textContent = cstring"0 => 150"
    box.appendChild(valChild)

    fc.multilineValuesDoms[5] = JsAssoc[cstring, dom.Node]{}
    fc.multilineValuesDoms[5][cstring"debit"] = cast[dom.Node](box)
    fc.flowLines[5] = FlowLine(
      number: 5,
      stepLoopCells: JsAssoc[int, JsAssoc[int, dom.Node]]{},
      loopStepCounts: JsAssoc[int, seq[int]]{},
      activeLoopIteration: (loopIndex: -1, iteration: -1),
    )

    # Move to skipped iteration (rrTicks 200 -> iter 1): stale pill removed & hidden.
    fc.updateFlowOnMove(200, 2)
    ck box.querySelector(cstring".ct-omni-value").isNil
    ck box.classList.contains(cstring"hidden")

    # Scrub back to taken iteration (rrTicks 105 -> iter 0): pill restored & visible.
    fc.updateFlowOnMove(105, 2)
    ck not box.firstChild.isNil
    ck not box.classList.contains(cstring"hidden")

  test "FlowParallel: scrubbing to a skipped iteration removes stale stepNodes on skipped line":
    let (_, fc) = makeLiveFlowFixture("/tmp/demo/src/settlement.nr")
    fc.data.config.flow.realFlowUI = FlowParallel
    fc.flow[] = FlowLayoutWindow(
      key: "k-parallel-skip",
      highLevelPath: "/tmp/demo/src/settlement.nr",
      functionName: "settle",
      finished: true,
      steps: @[
        FlowLayoutStep(stepCount: 0, line: 2, loopIndex: 1, iteration: 0, rrTicks: 100),
        FlowLayoutStep(stepCount: 1, line: 5, loopIndex: 1, iteration: 0, rrTicks: 105),
        FlowLayoutStep(stepCount: 2, line: 2, loopIndex: 1, iteration: 1, rrTicks: 200),
      ],
      loops: @[
        FlowLayoutLoop(base: -1, first: 0, last: 0),
        FlowLayoutLoop(base: -1, first: 2, last: 7, registeredLine: 2, iteration: 2,
                       stepCounts: @[0, 1, 2], rrTicksForIterations: @[100, 200]),
      ],
    )
    fc.loopStates[1] = LoopState(
      activeIteration: 0,
      containerDoms: JsAssoc[int, dom.Node]{},
    )

    let host = document.createElement(cstring"div")
    let stepDom = document.createElement(cstring"div")
    stepDom.textContent = cstring"debit 0 => 150"
    host.appendChild(stepDom)
    fc.flowDom[5] = cast[dom.Node](host)
    fc.stepNodes[1] = cast[dom.Node](stepDom)

    # Scrub to skipped iteration 1 (rrTicks 200): step 1 (iter 0) on line 5 is removed!
    fc.updateFlowOnMove(200, 2)
    ck host.childNodes.len == 0
    ck not fc.stepNodes.hasKey(1)

if failed > 0:
  failExit()
