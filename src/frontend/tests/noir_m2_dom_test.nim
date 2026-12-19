## noir_m2_dom_test.nim
##
## Real JS-DOM verification of Milestone M2 (M2.1–M2.5) under WebRenderer +
## SharedEditor (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`):
##   - M2.1: Noir `Field` decimal + BN254 `p - 250 (0x3064…ff07)` formatting &
##           full 64-digit hex hover `title` across VARIABLES, CALLTRACE, and
##           inline Flow chips.
##   - M2.2: EVENT LOG DOM renders all tracepoint hits (steps 45, 110, 176) in
##           order alongside stdout rows with `trace:` prefix.
##   - M2.4: Inline Flow suppresses empty `"" <stdout>` chips and Noir `FmtStr`
##           fragments in real DOM output.
##   - M2.5: SharedEditor deduplicates widgets by `getId()` and purges all
##           `ct-flow-*` / `flow-status-widget-*` array widgets + view zones
##           across two simulated `Ctrl+R` re-record cycles, leaving zero
##           phantom array bar in the editor DOM.

import std/[json, jsffi, unittest]

import isonim/core/[owner, signals]
import isonim/viewmodel
import isonim/web/[dom_api, web_renderer]

import ../../common/value_presentation/json_adapter
import ../viewmodel/backend/mock_backend
import ../viewmodel/store/[replay_data_store, locals_answer, types]
import ../viewmodel/viewmodels/[state_vm, calltrace_vm, event_log_vm, flow_vm,
                                flow_layout]
import ../viewmodel/views/[isonim_state_view, isonim_calltrace_view,
                           isonim_event_log_view, isonim_flow_inline_view]
import ../ui/[shared_editor, shared_editor_facade]

const
  Hex10000 = "0x0000000000000000000000000000000000000000000000000000000000002710"
  Hex30 = "0x000000000000000000000000000000000000000000000000000000000000001e"
  HexPMinus250 = "0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593efffff07"

proc fieldJson(hex: string): JsonNode =
  %*{
    "kind": tkString,
    "text": hex,
    "typ": {"kind": tkString, "langType": "Field", "cType": "Field"}
  }

proc jsNew(): JsObject {.importjs: "({})".}
proc setBodyHtml(html: cstring) {.importjs: "document.body.innerHTML = #".}
proc qs(sel: cstring): JsObject {.importjs: "document.querySelector(#)".}
proc qsaLen(sel: cstring): int {.importjs: "document.querySelectorAll(#).length".}
proc qsaAt(sel: cstring; i: int): JsObject {.importjs: "document.querySelectorAll(#)[#]".}
proc textOf(el: JsObject): string =
  var s: cstring
  {.emit: [s, " = (", el, " && ", el, ".textContent) ? ", el, ".textContent : '';"].}
  $s
proc attrOf(el: JsObject; name: cstring): string =
  var s: cstring
  {.emit: [s, " = (", el, " && ", el, ".getAttribute) ? (", el, ".getAttribute(", name, ") || '') : '';"].}
  $s
proc installJsdomCanvasStub() {.importjs: """(function(){
  try {
    var probe = document.createElement('canvas');
    if (probe && probe.getContext && probe.getContext('2d')) return;
  } catch (_) {}
  var proto = (typeof window !== 'undefined' && window.HTMLCanvasElement && window.HTMLCanvasElement.prototype) ||
              (typeof HTMLCanvasElement !== 'undefined' && HTMLCanvasElement.prototype);
  if (proto) {
    proto.getContext = function() {
      return { font: '', measureText: function(s) { return { width: (s ? s.length : 0) * 8 }; } };
    };
  }
})()""".}
proc makeWidget(id, text: cstring; line: int): JsObject {.importjs: """(function(id, t, line){
  var d = document.createElement('div');
  d.className = 'flow-content-widget';
  d.textContent = t;
  return {
    getId: function() { return id; },
    getDomNode: function() { return d; },
    getPosition: function() { return { position: { lineNumber: line, column: 1 }, preference: [0] }; }
  };
})(#, #, #)""".}
proc appendEl(parent: JsObject; child: dom_api.Element) {.importjs: "#.appendChild(#)".}
proc clearWidgetsPrefix(facade: JsObject; prefix: cstring)
  {.importjs: "#.clearContentWidgetsByPrefix(#)".}
proc addFacadeWidget(facade: JsObject; w: JsObject)
  {.importjs: "#.addContentWidget(#)".}
proc finishProcess(code: int) {.importjs: """(function(c){
  if (typeof window !== 'undefined' && typeof window.ctFinish === 'function') {
    window.ctFinish(c);
  } else if (typeof process !== 'undefined' && process.exit && c !== 0) {
    process.exit(c);
  }
})(#)""".}

var failed = 0
template ck(cond: untyped) =
  let ok = cond
  if not ok:
    inc failed
  check ok

installJsdomCanvasStub()

suite "M2 JS-DOM verification":

  test "M2.1: VARIABLES, CALLTRACE, and Flow chips render decimal & BN254 p - 250 with title tooltips":
    setBodyHtml(cstring"""<div id="state-host"></div><div id="call-host"></div><div id="flow-host"></div>""")
    let store = createReplayDataStore(newMockBackendService().toBackendService())
    discard store.applyLocalsResponse(localsAnswerOf(%*{
      "locals": [
        {"expression": "initial_shield", "value": fieldJson(Hex10000)},
        {"expression": "shield_regen_percentage", "value": fieldJson(Hex30)},
        {"expression": "remaining_shield", "value": fieldJson(HexPMinus250)}
      ]
    }).rows, store.stopStamp())
    discard store.applyCalltraceResponse(%*{
      "startCallLineIndex": 0,
      "callLines": [
        {
          "kind": "Call",
          "depth": 1,
          "hasChildren": false,
          "content": {
            "call": {
              "key": "c0",
              "name": "calculate_damage",
              "location": {"path": "src/shield.nr", "line": 17, "rrTicks": 42},
              "args": [
                {"name": "initial_shield", "value": fieldJson(Hex10000)},
                {"name": "remaining_shield", "value": fieldJson(HexPMinus250)}
              ]
            }
          }
        }
      ]
    })

    var rootDispose: proc()
    createRoot proc(cleanup: proc()) =
      rootDispose = cleanup
      let r = WebRenderer()
      let stateVM = createStateVM(store)
      appendEl(qs(cstring"#state-host"),
        renderStatePanel[WebRenderer, dom_api.Element](r, stateVM))

      let callVM = createCalltraceVM(store)
      callVM.setViewport(Viewport(rows: 20, firstRow: 0, cols: 80))
      appendEl(qs(cstring"#call-host"),
        renderCalltracePanel[WebRenderer, dom_api.Element](r, callVM))

      let flowView = %*{
        "location": {"key": "f0", "path": "src/shield.nr", "functionName": "iterate_asteroids"},
        "steps": [
          {
            "stepCount": 0,
            "position": 6,
            "loop": 0,
            "iteration": 0,
            "rrTicks": 45,
            "exprOrder": ["remaining_shield"],
            "beforeValues": {"remaining_shield": fieldJson(Hex10000)},
            "afterValues": {"remaining_shield": fieldJson(HexPMinus250)},
            "events": [
              {"kind": 1, "text": "", "metadata": ""},
              {"kind": 1, "text": "\nNegative Test Case\n", "metadata": ""}
            ]
          }
        ]
      }
      let win = flowLayoutWindowOf(flowView)
      let before = win.steps[0].beforeValues[0]
      let after = win.steps[0].afterValues[0]
      let boxes = planFlowValueChip("parallel", fvmBeforeAndAfter, 0, 0,
        "remaining_shield", textOf(before), textOf(after), "", "",
        tooltipOf(before), tooltipOf(after))
      appendEl(qs(cstring"#flow-host"),
        renderFlowVariableChip[WebRenderer, dom_api.Element](
          r, "parallel", "remaining_shield", boxes, 0, true, false, @[],
          FlowChipHandlers()))

      # VARIABLES DOM assertions
      ck qsaLen(cstring"#state-host .value-expanded-text") == 3
      ck qsaLen(cstring"#state-host .value-type") == 0
      ck textOf(qsaAt(cstring"#state-host .value-expanded-text", 0)) == "10000"
      ck attrOf(qsaAt(cstring"#state-host .value-expanded-text", 0), cstring"title") ==
        "Type: Field\n10000 (0x2710)"
      ck textOf(qsaAt(cstring"#state-host .value-expanded-text", 1)) == "30"
      ck textOf(qsaAt(cstring"#state-host .value-expanded-text", 2)) == "p - 250 (0x3064…ff07)"
      ck attrOf(qsaAt(cstring"#state-host .value-expanded-text", 2), cstring"title") ==
        "Type: Field\np - 250 (" & HexPMinus250 & ")"

      # CALLTRACE DOM assertions
      ck qsaLen(cstring"#call-host .call-arg-text") == 2
      ck textOf(qsaAt(cstring"#call-host .call-arg-text", 0)) == "10000"
      ck textOf(qsaAt(cstring"#call-host .call-arg-text", 1)) == "p - 250 (0x3064…ff07)"
      ck attrOf(qsaAt(cstring"#call-host .call-arg-text", 1), cstring"title") ==
        "p - 250 (" & HexPMinus250 & ")"

      # FLOW DOM + M2.4 event assertions
      ck qsaLen(cstring"#flow-host .flow-parallel-value-box") == 2
      ck textOf(qsaAt(cstring"#flow-host .flow-parallel-value-box", 0)) == "10000"
      ck textOf(qsaAt(cstring"#flow-host .flow-parallel-value-box", 1)) == "p - 250 (0x3064…ff07)"
      ck attrOf(qsaAt(cstring"#flow-host .flow-parallel-value-box", 1), cstring"title") ==
        "p - 250 (" & HexPMinus250 & ")"
      # The window keeps what the program wrote; the chip presents it on one
      # line, and draws none for the blank write (`flowStepEventsOf`).
      ck win.steps[0].events.len == 2
      ck win.steps[0].events[1].text == "\nNegative Test Case\n"
      let chips = flowStepEventsOf(flowView)
      ck chips.len == 1 and chips[0].text == "Negative Test Case"

      stateVM.dispose()
      callVM.dispose()
    if not rootDispose.isNil: rootDispose()

  test "M2.2: EVENT LOG DOM renders all tracepoint rows (45, 110, 176) with trace: prefix":
    setBodyHtml(cstring"""<div id="ev-host"></div>""")
    let store = createReplayDataStore(newMockBackendService().toBackendService())
    store.applyEventLogResponse(%*{
      "events": [
        {"kind": 1, "stdout": true, "content": "Positive Test Case\n", "highLevelPath": "src/main.nr", "highLevelLine": 11, "directLocationRRTicks": 7, "eventIndex": 0},
        {"kind": 12, "stdout": false, "content": "damage=100 remaining_shield=10000 regeneration=100", "highLevelPath": "src/shield.nr", "highLevelLine": 10, "directLocationRRTicks": 45, "eventIndex": 1},
        {"kind": 1, "stdout": true, "content": "Shield status 90% 9000\n", "highLevelPath": "src/shield.nr", "highLevelLine": 50, "directLocationRRTicks": 84, "eventIndex": 2},
        {"kind": 12, "stdout": false, "content": "damage=2000 remaining_shield=p - 250 (0x3064…ff07) regeneration=1000", "highLevelPath": "src/shield.nr", "highLevelLine": 10, "directLocationRRTicks": 110, "eventIndex": 3},
        {"kind": 1, "stdout": true, "content": "Shield status 80% 8000\n", "highLevelPath": "src/shield.nr", "highLevelLine": 50, "directLocationRRTicks": 134, "eventIndex": 4},
        {"kind": 12, "stdout": false, "content": "damage=2000 remaining_shield=8000 regeneration=1000", "highLevelPath": "src/shield.nr", "highLevelLine": 10, "directLocationRRTicks": 176, "eventIndex": 5}
      ],
      "total": 6,
      "unfilteredTotal": 6
    }, start = 0)

    var rootDispose: proc()
    createRoot proc(cleanup: proc()) =
      rootDispose = cleanup
      let r = WebRenderer()
      let evVM = createEventLogVM(store)
      appendEl(qs(cstring"#ev-host"),
        renderEventLogPanel[WebRenderer, dom_api.Element](r, evVM))
      ck qsaLen(cstring"#ev-host td.eventLog-text") == 6
      ck textOf(qsaAt(cstring"#ev-host td.eventLog-text", 0)) == "stdout: Positive Test Case"
      ck textOf(qsaAt(cstring"#ev-host td.eventLog-text", 1)) ==
        "trace: damage=100 remaining_shield=10000 regeneration=100"
      ck textOf(qsaAt(cstring"#ev-host td.eventLog-text", 3)) ==
        "trace: damage=2000 remaining_shield=p - 250 (0x3064…ff07) regeneration=1000"
      ck textOf(qsaAt(cstring"#ev-host td.eventLog-text", 5)) ==
        "trace: damage=2000 remaining_shield=8000 regeneration=1000"
      evVM.dispose()
    if not rootDispose.isNil: rootDispose()

  test "M2.5: SharedEditor deduplicates widgets and purges all flow array widgets across two Ctrl+R cycles":
    setBodyHtml(cstring"""<div id="ed-host" style="width: 800px; height: 400px; position: relative"></div>""")
    let ed = newSharedEditor(qs(cstring"#ed-host"),
      "fn main() {\n    println(\"ok\");\n}\n",
      "/src/main.nr", "noir", true, 14, "monospace", true, jsNew())
    let facade = facadeOf(ed)

    # First recording: mount array flow widget + status widget + duplicate-id widget
    addFacadeWidget(facade, makeWidget(cstring"ct-flow-1-1-10",
      cstring"[] asteroid_masses_negative 500, 400... [] asteroid_masses_positive 10, 20...", 10))
    addFacadeWidget(facade, makeWidget(cstring"ct-flow-1-1-10",
      cstring"[] asteroid_masses_negative 500, 400... (updated)", 10))
    addFacadeWidget(facade, makeWidget(cstring"flow-status-widget-1-1-1",
      cstring"finished", 1))
    # Also mount a non-flow widget (e.g. test button) to verify prefix purge is selective
    addFacadeWidget(facade, makeWidget(cstring"ct-test-1-1", cstring"Run Test", 1))

    # Duplicate id must NOT produce two DOM nodes
    ck qsaLen(cstring"[widgetid='ct-flow-1-1-10']") == 1
    ck qsaLen(cstring"[widgetid^='ct-flow-']") == 1
    ck qsaLen(cstring"[widgetid^='flow-status-widget-']") == 1

    # First Ctrl+R teardown
    clearWidgetsPrefix(facade, cstring"ct-flow-")
    clearWidgetsPrefix(facade, cstring"flow-status-widget-")
    ck qsaLen(cstring"[widgetid^='ct-flow-']") == 0
    ck qsaLen(cstring"[widgetid^='flow-status-widget-']") == 0
    ck qsaLen(cstring"[widgetid='ct-test-1-1']") == 1

    # Second recording + second Ctrl+R teardown (exact bug scenario)
    addFacadeWidget(facade, makeWidget(cstring"ct-flow-1-2-10",
      cstring"[] asteroid_masses_negative 500, 400... [] asteroid_masses_positive 10, 20...", 10))
    addFacadeWidget(facade, makeWidget(cstring"flow-status-widget-1-2-1",
      cstring"finished", 1))
    ck qsaLen(cstring"[widgetid^='ct-flow-']") == 1

    clearWidgetsPrefix(facade, cstring"ct-flow-")
    clearWidgetsPrefix(facade, cstring"flow-status-widget-")
    ck qsaLen(cstring"[widgetid^='ct-flow-']") == 0
    ck qsaLen(cstring"[widgetid^='flow-status-widget-']") == 0
    ck qsaLen(cstring".flow-content-widget") == 1  # only the non-flow ct-test widget remains
    ed.dispose()

finishProcess(if failed > 0: 1 else: 0)
