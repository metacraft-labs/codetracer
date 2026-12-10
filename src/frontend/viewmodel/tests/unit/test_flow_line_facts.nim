## PLAT-42 — the flow overlay's per-line facts, from a real captured window.
##
## `FlowVM.styledLines` is what retired `PLAT22-PG2` ("the flow has no
## per-line fact"). It is computed by `flow_vm.flowLineFacts`, which parses the
## wire's view update and hands it to the desktop editor's own dimming rule,
## `ui/flow_line_styles.flowStyledLines`. So what this suite checks is the
## ADAPTER and the COMPOSITION, not a second copy of the rule:
##
##   * the real window `fixtures/flow/zk_shields_flow_window.json` (captured
##     from a `noir_space_ship` recording by `capture_zk_shields_flow.nim`)
##     yields exactly the lines its `relevantStepCount` names inside the
##     function's extent — read off the fixture here, not typed in;
##   * a declined arm WITH an extent dims its interior and not its header, and
##     the header — whose test was evaluated — is reported as having run;
##   * `NotTaken`'s wire ordinal is the enum's, so a reordering of
##     `BranchState` fails here instead of inverting which arms are dimmed;
##   * the native hosts' `FlowOverlayShownByDefault` agrees with the shipped
##     `default_config.yaml`'s `flow.enabled`.
##
## No mocks: `flowLineFacts` is a pure function of a `JsonNode`, and the one
## window that matters is a real capture.
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_flow_line_facts.nim

import std/[algorithm, json, strutils, unittest]
import ../../../../common/assertion_tally

import ../../viewmodels/flow_vm
import ../../backend/[backend_service, mock_backend]
import ../../store/replay_data_store
import isonim/core/signals
import isonim/viewmodel
import ../../../view_vocabulary/editor_surface
import ../../../../common/types except NotTaken, Taken, Unknown
from ../../../../common/types import BranchState

const
  FixtureJson = staticRead("../fixtures/flow/zk_shields_flow_window.json")
  DefaultConfigYaml = staticRead("../../../../config/default_config.yaml")

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const ExpectedAssertions = 43
  ## Every `ck` one full run makes. Compared with `CHECKS` after the last
  ## test (`whenEveryTestRan` at the end), so a case that returns before its
  ## assertions fails the run, which `CHECKS > 0` could not see. Change it
  ## in the same commit as the assertions it counts.
  ##
  ## Two cases loop over the captured window (its taken lines, and its facts
  ## in order), so re-capturing `zk_shields_flow_window.json` can move it.

proc yamlFlowEnabled(raw: string): string =
  ## The value of `flow.enabled` in a flat two-level YAML file: the `enabled:`
  ## key indented UNDER the top-level `flow:` key. A top-level key ends the
  ## block, so an `enabled:` belonging to another section is not read.
  var inFlow = false
  for line in raw.splitLines():
    if line.len == 0 or line.strip().startsWith("#"):
      continue
    let indented = line[0] in {' ', '\t'}
    if not indented:
      inFlow = line.strip() == "flow:"
      continue
    if inFlow:
      let kv = line.strip().split(':', maxsplit = 1)
      if kv.len == 2 and kv[0].strip() == "enabled":
        return kv[1].strip()
  ""

proc positions(facts: seq[FlowStyledLine]; kind: FlowLineStyleKind): seq[int] =
  for f in facts:
    if f.kind == kind:
      result.add f.position

suite "PLAT-42: the flow overlay's per-line facts":

  test "the real captured window yields the lines that ran, and only those":
    let view = parseJson(FixtureJson)["viewUpdate"]
    let first = view["location"]["functionFirst"].getInt
    let last = view["location"]["functionLast"].getInt
    # The expectation is READ OFF THE FIXTURE rather than typed in, so it is
    # the wire's own statement of which lines have a step: every
    # `relevantStepCount` entry inside `(functionFirst, functionLast]`, minus
    # comment lines, once each.
    var comments: seq[int] = @[]
    for n in view["commentLines"]: comments.add n.getInt
    var expected: seq[int] = @[]
    for n in view["relevantStepCount"]:
      let line = n.getInt
      if line > first and line <= last and line notin comments and
         line notin expected:
        expected.add line
    ck expected.len > 0
    let facts = flowLineFacts(view)
    var hits = facts.positions(flskHit)
    hits.sort()
    expected.sort()
    ck hits == expected
    # This window records no arm extents, so nothing may be dimmed: a state
    # without a span is not a claim about any line.
    ck facts.positions(flskSkip).len == 0
    # And the translation every medium uses agrees.
    for line in expected:
      ck flowStateOf(facts, line) == efsTaken
    ck notTakenLinesOf(facts).len == 0

  test "a declined arm dims its interior, and its header counts as having run":
    # The captured window, with one if/else added inside the function's
    # extent: the header on line 3 declined the arm spanning lines 4-5. The
    # rest of the window is the capture's.
    var view = parseJson(FixtureJson)["viewUpdate"]
    view["location"]["functionFirst"] = %0
    view["location"]["functionLast"] = %8
    view["branchesTaken"][0].elems[0] = %*{
      "table": {"3": FlowWireNotTakenOrdinal},
      "extents": {"3": {"firstLine": 4, "lastLine": 5}}}
    let facts = flowLineFacts(view)
    ck facts.positions(flskSkip) == @[4, 5]
    ck 3 in facts.positions(flskHit)
    ck 4 notin facts.positions(flskHit)
    ck flowStateOf(facts, 4) == efsNotTaken
    ck flowStateOf(facts, 3) == efsTaken
    ck notTakenLinesOf(facts) == @[4, 5]
    # One entry per line, in line order — `notTakenLinesOf` and every reader
    # of `styledLines` rely on it.
    for i in 1 ..< facts.len:
      ck facts[i - 1].position < facts[i].position

  test "an Unknown header carries no claim, and a header outside the function is ignored":
    var view = parseJson(FixtureJson)["viewUpdate"]
    view["location"]["functionFirst"] = %0
    view["location"]["functionLast"] = %8
    view["relevantStepCount"] = %*[]
    view["branchesTaken"][0].elems[0] = %*{"table": {"3": 0, "40": 1}}
    ck flowLineFacts(view).len == 0

  test "malformed input answers empty rather than raising":
    ck flowLineFacts(nil).len == 0
    ck flowLineFacts(%*[]).len == 0
    ck flowLineFacts(%*{}).len == 0
    ck flowLineFacts(%*{"branchesTaken": [], "location": {}}).len == 0

  test "the wire ordinals of NotTaken and Taken are the enum's":
    ck FlowWireNotTakenOrdinal == ord(BranchState.NotTaken)
    # `Taken` joined `NotTaken` as a `mixin`ed constant when the dimming rule
    # learned that an arm entered on ANY pass outranks the file-wide sweep's
    # claim that it was not (issue #758). Both are ordinals duplicated out of
    # the enum, so both are pinned to it here: a reordering of `BranchState`
    # would otherwise silently swap which arms are dimmed.
    ck FlowWireTakenOrdinal == ord(BranchState.Taken)
    ck FlowWireTakenOrdinal != FlowWireNotTakenOrdinal

  test "the native hosts' overlay default is the shipped config's":
    let enabled = yamlFlowEnabled(DefaultConfigYaml)
    ck enabled in ["true", "false"]
    ck FlowOverlayShownByDefault == (enabled == "true")

suite "the flow window as the inline-value layout reads it (Shared-DOM-Front-Ends D8)":
  # `flowLayoutWindowOf` is BlockTracer's window decoder, moved into the SDK so
  # a consumer drawing its own overlay keeps no second decoder of the wire.
  # Checked against the window the engine wrote, not one invented here.

  test "every recorded (line, expression, pass) reaches the layout window":
    let view = parseJson(FixtureJson)["viewUpdate"]
    let window = flowLayoutWindowOf(view)
    ck window.steps.len == view["steps"].len
    ck window.loops.len == view["loops"].len
    ck window.sourceLines.len == 0          # the source is the consumer's
    # The naive reading of the wire, beside the decoder's.
    var wire, decoded: seq[string] = @[]
    for st in view["steps"]:
      for field in ["beforeValues", "afterValues"]:
        let map = st{field}
        if map.isNil or map.kind != JObject: continue
        for name, _ in map:
          if name == "return": continue
          wire.add $st["position"].getInt & ":" & name & ":" & field
    for st in window.steps:
      for v in st.beforeValues: decoded.add $st.line & ":" & v.expression & ":beforeValues"
      for v in st.afterValues: decoded.add $st.line & ":" & v.expression & ":afterValues"
    wire.sort(); decoded.sort()
    ck wire.len > 0
    ck decoded == wire
    # A real loop carries its passes' line tables.
    var withPasses = 0
    for loop in window.loops:
      if loop.iterationSteps.len > 0: inc withPasses
    ck withPasses >= 1

  test "applying the window keeps it on the ViewModel with its file and function":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let vm = createFlowVM(store)
    let capture = parseJson(FixtureJson)
    vm.applyFlowUpdate(%*{"viewUpdates": [capture["viewUpdate"]],
                          "location": capture["viewUpdate"]["location"]})
    ck vm.layoutWindow.val.steps.len == capture["viewUpdate"]["steps"].len
    ck vm.windowPath.val.len > 0
    ck vm.windowPath.val.endsWith(".nr")
    vm.dispose()
    store.dispose()

  test "malformed input answers an empty window rather than raising":
    ck flowLayoutWindowOf(nil).steps.len == 0
    ck flowLayoutWindowOf(%*{"steps": 3}).steps.len == 0
    ck flowWindowReturnsOf(%*[]).len == 0

whenEveryTestRan "CHECKS":
  echo "CHECKS: ", CHECKS
  check CHECKS == ExpectedAssertions
