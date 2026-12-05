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

import std/[dom, jsffi, unittest]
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
  let appData = Data(config: cfg)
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

if failed > 0:
  failExit()
