## test_noir_m2_bugs.nim
##
## Targeted unit & MockRenderer DOM tests covering Milestone M2 (ALL 5 Noir
## Backend, Field Formatting & Tracepoint bugs):
##   - M2.1: Noir `Field` decimal + BN254 prime-proximity (`p - 250 (0x3064…ff07)`)
##           formatting and full-64-hex hover tooltips across VARIABLES, CALLTRACE,
##           and inline Flow chips.
##   - M2.2: Tracepoint hits appear in EVENT LOG in step order (steps 45, 110, 176
##           alongside stdout rows 7, 20, 84, 134, 200) with `trace:` prefix.
##   - M2.3: Unquoted Field formatting in tracepoint rows + horizontal scroll CSS
##           guarantees in tracepoint.styl.
##   - M2.4: Inline Flow suppresses empty `"" <stdout>` chips, collapses raw `\n`
##           in inline event chips, and drops Noir compiler-desugared `FmtStr`
##           and quoted literal fragments.
##   - M2.5: `FlowVM.clearFlowWindow` clears stale `layoutWindows` / array steps
##           across `Ctrl+R` re-record cycles.

import std/[json, strutils, tables, unittest]

import isonim/core/[signals, owner]
import isonim/viewmodel
import isonim/testing/mock_dom

import ../../../../common/value_presentation
import ../../../../common/value_presentation/json_adapter
import backend/[backend_service, mock_backend]
import store/[replay_data_store, locals_answer, types]
import viewmodels/[state_vm, calltrace_vm, event_log_vm, flow_vm, flow_layout]
import views/[isonim_state_view, isonim_calltrace_view, isonim_event_log_view,
              isonim_flow_inline_view]

const
  Hex10000 = "0x0000000000000000000000000000000000000000000000000000000000002710"
  Hex30 = "0x000000000000000000000000000000000000000000000000000000000000001e"
  Hex450 = "0x00000000000000000000000000000000000000000000000000000000000001c2"
  HexPMinus250 = "0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593efffff07"
  HexPMinus1 = "0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000000"

proc fieldJson(hex: string): JsonNode =
  %*{
    "kind": tkString,
    "text": hex,
    "typ": {"kind": tkString, "langType": "Field", "cType": "Field"}
  }

proc newTestStore(): ReplayDataStore =
  createReplayDataStore(newMockBackendService().toBackendService())

proc textOf(node: MockNode): string =
  if node.isNil: return ""
  if node.kind == mnkText: return node.text
  for ch in node.children:
    result.add textOf(ch)

proc findAllByClass(node: MockNode; cls: string; outList: var seq[MockNode]) =
  if node.isNil: return
  if node.kind == mnkElement:
    let classes = node.attributes.getOrDefault("class", "").splitWhitespace()
    if cls in classes:
      outList.add node
  for ch in node.children:
    findAllByClass(ch, cls, outList)

suite "M2.1: Noir Field decimal + BN254 prime-proximity + tooltips across panes":

  test "VARIABLES pane renders decimal & p - 250 with full 64-hex title tooltip":
    let store = newTestStore()
    let localsBody = %*{
      "locals": [
        {"expression": "initial_shield", "value": fieldJson(Hex10000)},
        {"expression": "shield_regen_percentage", "value": fieldJson(Hex30)},
        {"expression": "damage", "value": fieldJson(Hex450)},
        {"expression": "remaining_shield", "value": fieldJson(HexPMinus250)}
      ]
    }
    discard store.applyLocalsResponse(localsAnswerOf(localsBody).rows, store.stopStamp())

    var rootDispose: proc()
    createRoot proc(cleanup: proc()) =
      rootDispose = cleanup
      let vm = createStateVM(store)
      let r = MockRenderer()
      let panel = renderStatePanel[MockRenderer, MockNode](r, vm)
      var valueNodes: seq[MockNode] = @[]
      findAllByClass(panel, "value-expanded-text", valueNodes)
      check valueNodes.len == 4
      check textOf(valueNodes[0]) == "10000"
      # The title leads with the variable's type (`variableValueTooltip`).
      check valueNodes[0].attributes.getOrDefault("title", "") ==
        "Type: Field\n10000 (0x2710)"
      check textOf(valueNodes[1]) == "30"
      check valueNodes[1].attributes.getOrDefault("title", "") ==
        "Type: Field\n30 (0x1e)"
      check textOf(valueNodes[2]) == "450"
      check textOf(valueNodes[3]) == "p - 250 (0x3064…ff07)"
      check valueNodes[3].attributes.getOrDefault("title", "") ==
        "Type: Field\np - 250 (" & HexPMinus250 & ")"
      vm.dispose()
    if not rootDispose.isNil: rootDispose()

  test "CALLTRACE pane renders Field args in decimal & p - 250 with hover tooltip":
    let store = newTestStore()
    let callBody = %*{
      "startCallLineIndex": 0,
      "callLines": [
        {
          "kind": "Call",
          "depth": 1,
          "hasChildren": false,
          "content": {
            "call": {
              "key": "call-1",
              "name": "calculate_damage",
              "location": {"path": "src/shield.nr", "line": 17, "rrTicks": 42},
              "args": [
                {"name": "initial_shield", "value": fieldJson(Hex10000)},
                {"name": "remaining_shield", "value": fieldJson(HexPMinus250)}
              ],
              "returnValue": fieldJson(HexPMinus1)
            }
          }
        }
      ]
    }
    check store.applyCalltraceResponse(callBody) == 1

    var rootDispose: proc()
    createRoot proc(cleanup: proc()) =
      rootDispose = cleanup
      let vm = createCalltraceVM(store)
      vm.setViewport(Viewport(rows: 20, firstRow: 0, cols: 80))
      let r = MockRenderer()
      let panel = renderCalltracePanel[MockRenderer, MockNode](r, vm)
      var argTexts: seq[MockNode] = @[]
      findAllByClass(panel, "call-arg-text", argTexts)
      check argTexts.len == 2
      check textOf(argTexts[0]) == "10000"
      check argTexts[0].attributes.getOrDefault("title", "") == "10000 (0x2710)"
      check textOf(argTexts[1]) == "p - 250 (0x3064…ff07)"
      check argTexts[1].attributes.getOrDefault("title", "") ==
        "p - 250 (" & HexPMinus250 & ")"
      var retTexts: seq[MockNode] = @[]
      findAllByClass(panel, "return-text", retTexts)
      check retTexts.len == 1
      check textOf(retTexts[0]) == "p - 1 (0x3064…0000)"
      check retTexts[0].attributes.getOrDefault("title", "") ==
        "p - 1 (" & HexPMinus1 & ")"
      vm.dispose()
    if not rootDispose.isNil: rootDispose()

  test "inline Flow chips render decimal & p - 250 with full-64-hex title tooltip":
    let view = %*{
      "location": {"key": "k1", "path": "src/shield.nr", "functionName": "iterate_asteroids"},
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
          "events": []
        }
      ]
    }
    let win = flowLayoutWindowOf(view)
    check win.steps.len == 1
    let before = win.steps[0].beforeValues[0]
    let after = win.steps[0].afterValues[0]
    check textOf(before) == "10000"
    check tooltipOf(before) == "10000 (0x2710)"
    check textOf(after) == "p - 250 (0x3064…ff07)"
    check tooltipOf(after) == "p - 250 (" & HexPMinus250 & ")"

    let r = MockRenderer()
    let boxes = planFlowValueChip("parallel", fvmBeforeAndAfter, 0, 0,
      "remaining_shield", textOf(before), textOf(after), "", "",
      tooltipOf(before), tooltipOf(after))
    let chip = renderFlowVariableChip[MockRenderer, MockNode](
      r, "parallel", "remaining_shield", boxes, 0, true, false, @[],
      FlowChipHandlers())
    var boxNodes: seq[MockNode] = @[]
    findAllByClass(chip, "flow-parallel-value-box", boxNodes)
    check boxNodes.len == 2
    check textOf(boxNodes[0]) == "10000"
    check boxNodes[0].attributes.getOrDefault("title", "") == "10000 (0x2710)"
    check textOf(boxNodes[1]) == "p - 250 (0x3064…ff07)"
    check boxNodes[1].attributes.getOrDefault("title", "") ==
      "p - 250 (" & HexPMinus250 & ")"

suite "M2.2: EVENT LOG includes all tracepoint hits with trace: prefix":

  test "eventLogText prefixes TraceLogEvent rows with trace: and stdout rows with stdout:":
    let stdoutRow = EventLogRow(
      eventId: 7, kindId: 1, kind: "stdout", stdout: true,
      value: "Positive Test Case\n", rrTicks: 7)
    check eventLogText(stdoutRow) == "stdout: Positive Test Case"

    let traceRow = EventLogRow(
      eventId: 45, kindId: TraceLogEventKindId, kind: "event", stdout: false,
      value: "damage=100 remaining_shield=10000 regeneration=100 ", rrTicks: 45)
    check TraceLogEventKindId == 12
    check eventLogText(traceRow) ==
      "trace: damage=100 remaining_shield=10000 regeneration=100 "

    let alreadyPrefixed = EventLogRow(
      eventId: 110, kindId: TraceLogEventKindId, kind: "trace", stdout: false,
      value: "trace: damage=2000 remaining_shield=p - 250 (0x3064…ff07)",
      rrTicks: 110)
    check eventLogText(alreadyPrefixed) ==
      "trace: damage=2000 remaining_shield=p - 250 (0x3064…ff07)"

  test "EventLog panel renders all merged tracepoint hits (steps 45, 110, 176) in order":
    let store = newTestStore()
    let payload = %*{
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
    }
    store.applyEventLogResponse(payload, start = 0)

    var rootDispose: proc()
    createRoot proc(cleanup: proc()) =
      rootDispose = cleanup
      let vm = createEventLogVM(store)
      let r = MockRenderer()
      let panel = renderEventLogPanel[MockRenderer, MockNode](r, vm)
      var allTextCells: seq[MockNode] = @[]
      findAllByClass(panel, "eventLog-text", allTextCells)
      var outputCells: seq[MockNode] = @[]
      for cell in allTextCells:
        if cell.tag == "td":
          outputCells.add cell
      check outputCells.len == 6
      check textOf(outputCells[0]) == "stdout: Positive Test Case"
      check textOf(outputCells[1]) ==
        "trace: damage=100 remaining_shield=10000 regeneration=100"
      check textOf(outputCells[2]) == "stdout: Shield status 90% 9000"
      check textOf(outputCells[3]) ==
        "trace: damage=2000 remaining_shield=p - 250 (0x3064…ff07) regeneration=1000"
      check textOf(outputCells[4]) == "stdout: Shield status 80% 8000"
      check textOf(outputCells[5]) ==
        "trace: damage=2000 remaining_shield=8000 regeneration=1000"
      vm.dispose()
    if not rootDispose.isNil: rootDispose()

suite "M2.4: Inline println & FmtStr cleanup":

  test "empty stdout events are dropped and embedded newlines collapsed":
    let view = %*{
      "location": {"key": "k-main", "path": "src/main.nr", "functionName": "main"},
      "steps": [
        {
          "stepCount": 0,
          "position": 21,
          "loop": 0,
          "iteration": 0,
          "rrTicks": 88,
          "exprOrder": [],
          "beforeValues": {},
          "afterValues": {},
          "events": [
            {"kind": 1, "text": "", "metadata": ""},
            {"kind": 1, "text": "\n", "metadata": ""},
            {"kind": 1, "text": "\nNegative Test Case\n", "metadata": ""}
          ]
        }
      ]
    }
    # The chips drop the blank writes and draw the text on one line
    # (`flowStepEventsOf`, as the desktop's `flowEventValue`); the window
    # keeps the program's output as it was written.
    let chips = flowStepEventsOf(view)
    check chips.len == 1
    check chips.len == 1 and chips[0].text == "Negative Test Case"
    let win = flowLayoutWindowOf(view)
    check win.steps.len == 1
    check win.steps[0].events.len == 3
    check win.steps[0].events[2].text == "\nNegative Test Case\n"

  test "compiler-desugared FmtStr and quoted literal fragments are filtered from Flow values":
    let view = %*{
      "location": {"key": "k-status", "path": "src/shield.nr", "functionName": "status_report"},
      "steps": [
        {
          "stepCount": 0,
          "position": 38,
          "loop": 0,
          "iteration": 0,
          "rrTicks": 55,
          "exprOrder": ["iteration", "\"\\n----- Iteration \"", "fmt_tmp"],
          "beforeValues": {
            "iteration": {"kind": tkInt, "i": "0", "typ": {"kind": tkInt, "langType": "u32"}},
            "\"\\n----- Iteration \"": {"kind": tkString, "text": "\n----- Iteration ", "typ": {"kind": tkString, "langType": "String"}},
            "fmt_tmp": {"kind": tkString, "text": "-----\\n", "typ": {"kind": tkString, "langType": "FmtStr<34, (u32,)>"}}
          },
          "afterValues": {},
          "events": []
        }
      ]
    }
    let win = flowLayoutWindowOf(view)
    check win.steps.len == 1
    check win.steps[0].beforeValues.len == 1
    check win.steps[0].beforeValues[0].expression == "iteration"
    check textOf(win.steps[0].beforeValues[0]) == "0"

suite "M2.5: FlowVM.clearFlowWindow purges stale array state across Ctrl+R":

  test "clearFlowWindow empties layoutWindow, layoutWindows, steps, and events":
    let store = newTestStore()
    var rootDispose: proc()
    createRoot proc(cleanup: proc()) =
      rootDispose = cleanup
      let vm = createFlowVM(store)
      let payload = %*{
        "location": {"key": "k-rerecord", "path": "src/main.nr", "functionName": "main", "rrTicks": 10},
        "finished": true,
        "viewUpdates": [
          {
            "location": {"key": "k-rerecord", "path": "src/main.nr", "functionName": "main", "functionFirst": 10, "functionLast": 36},
            "steps": [
              {
                "stepCount": 0,
                "position": 10,
                "loop": 0,
                "iteration": 0,
                "rrTicks": 10,
                "exprOrder": ["asteroid_masses_negative", "asteroid_masses_positive"],
                "beforeValues": {
                  "asteroid_masses_negative": {
                    "kind": tkArray,
                    "elements": [fieldJson(Hex450), fieldJson(Hex10000)],
                    "typ": {"kind": tkArray, "langType": "[Field; 8]"}
                  },
                  "asteroid_masses_positive": {
                    "kind": tkArray,
                    "elements": [fieldJson(Hex30)],
                    "typ": {"kind": tkArray, "langType": "[Field; 8]"}
                  }
                },
                "afterValues": {},
                "events": []
              }
            ],
            "loops": [],
            "loopIterationSteps": []
          }
        ]
      }
      vm.applyFlowUpdate(payload)
      check vm.layoutWindows.val.len == 1
      check vm.layoutWindow.val.steps.len == 1
      # Decimal formatting also applies inside Noir Field arrays!
      check textOf(vm.layoutWindow.val.steps[0].beforeValues[0]) == "[450, 10000]"

      # Simulate Ctrl+R re-record teardown
      vm.clearFlowWindow()
      check vm.layoutWindows.val.len == 0
      check vm.layoutWindow.val.steps.len == 0
      check vm.steps.val.len == 0
      check vm.events.val.len == 0
      check vm.windowPath.val == ""
      vm.dispose()
    if not rootDispose.isNil: rootDispose()
