## test_async_calltrace_units.nim
##
## Unit cases for the Call Trace's async ViewModel logic, over hand-made
## sections and links:
## - async connectors: one button per link, each pressable, an unresolved
##   one explaining itself instead of sending anything;
## - the shared `ct/async-links` auto-load every front-end's CalltraceVM runs;
## - Step Into Async that does not move: the debugger returns to idle and the
##   reason / candidates are published (`asyncStepNotice`);
## - the async-keyword click resolving the CLICKED line's link and sending its
##   id;
## - Logical mode: structural (not by-name) hiding of interleaved frames,
##   linked-only stitching, the engine's fork-join groups;
## - the Physical / Logical choice: remembered through `onViewModeChosen`,
##   relayed from a mirror, inert without links.
##
## Mock justification: `MockBackend` gives each case a deterministic answer
## for the protocol edge it isolates (a non-moving `ct/step-into-async`, an
## `ct/async-links` body) without a recording. The same behaviours are proved
## against the real `replay-server` and real recordings by
## `tests/integration/test_async_connectors_logical_calltrace_and_fork_join_vm.nim`.

import std/[json, options, sequtils, sets, strutils, tables, unittest]
from std/unicode import runeLen

import isonim/core/[signals, computation, owner, async_compat]
import isonim/testing/mock_dom

import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, types]
import ../../viewmodels/[calltrace_vm, debug_controls_vm, async_click_motion,
                         origin_chain_types]
import ../../views/isonim_calltrace_view
import ../../input/pane_presses
import ../../session_vm
import ../../sync/action_relay

proc findNodesByClass(root: MockNode; cls: string): seq[MockNode] =
  if root.isNil:
    return @[]
  if cls in root.attributes.getOrDefault("class", "").splitWhitespace():
    result.add root
  for ch in root.children:
    result.add findNodesByClass(ch, cls)

proc textContentOf(n: MockNode): string =
  if n.isNil:
    return ""
  if n.kind == mnkText:
    return n.text
  for ch in n.children:
    result.add textContentOf(ch)

proc attrReaderFor(n: MockNode): AttributeReader =
  result = proc(name: string): string =
    var cur = n
    while not cur.isNil:
      if name in cur.attributes:
        return cur.attributes[name]
      cur = cur.parent
    ""

template withRoot(body: untyped) =
  createRoot proc(dispose: proc()) =
    defer: dispose()
    body

proc mkLine(idx: int64; name, key, file: string; line, depth: int;
            ticks: uint64; hasChildren = false): CallLine =
  CallLine(index: idx, name: name, displayName: name, callKey: key,
           location: Location(file: file, line: line), depth: depth,
           rrTicks: ticks, hasChildren: hasChildren, isExpanded: hasChildren)

proc awaitLink(id: uint64; regKey, contKey: string; regStep, contStep: int64;
               regLine = 0; contLine = 0; regFn = "", contFn = "";
               outcome = aloLinked; path = "app.gd"): AsyncContinuationLink =
  AsyncContinuationLink(
    id: id, registrationStep: regStep, continuationStep: contStep,
    registrationCallKey: regKey, continuationCallKey: contKey,
    registrationFunction: regFn, continuationFunction: contFn,
    registrationPath: path, registrationLine: regLine,
    continuationPath: (if outcome == aloUnresolved: "" else: path),
    continuationLine: contLine, contextId: "0x" & $id, linkType: altAwait,
    outcome: outcome, pattern: "gdscript-coroutine",
    concurrencyModel: cmAsyncTask)

proc commandsNamed(mock: MockBackendService; name: string): int =
  mock.receivedCommands.countIt(it.command == name)

suite "Async connectors on Call Trace rows":
  test "one connector per link, pressable, unresolved explains itself":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      let r = MockRenderer()
      store.calltrace.lines.val = @[
        mkLine(0, "_initialize", "10", "app.gd", 50, 0, 10'u64, hasChildren = true),
        mkLine(1, "work", "11", "app.gd", 43, 1, 12'u64),
        mkLine(2, "work", "12", "app.gd", 46, 0, 30'u64),
      ]
      store.calltrace.totalCallsCount.val = 3
      let panel = renderCalltracePanel[MockRenderer, MockNode](r, vm)
      check findNodesByClass(panel, "call-async-connector").len == 0
      # `_initialize` awaited TWICE (two links), one of which never resumed.
      store.calltrace.asyncLinks.val = @[
        awaitLink(1, "10", "12", 14, 30, 51, 46, "_initialize", "work"),
        awaitLink(2, "10", "", 16, -1, 53, 0, "_initialize", "",
                  outcome = aloUnresolved),
      ]
      let rows = vm.callRows()
      # Each link of `_initialize` is its own button (the review's finding 13).
      check rows[0].asyncConnectors.len == 2
      check rows[0].asyncConnectors.mapIt(it.linkId) == @[1'u64, 2'u64]
      check rows[2].asyncConnectors.len == 1 and rows[2].asyncConnectors[0].reverse
      # Each connector part of the text medium names its connector.
      let segs = callRowSegments(rows[0]).filterIt(it.kind == csAsyncConnector)
      check segs.mapIt(it.connector) == @[1, 2]
      var width = 0
      for seg in callRowSegments(rows[0]):
        if seg.kind == csAsyncConnector and seg.connector == 2:
          break
        width += seg.text.runeLen
      check rows[0].connectorAtColumn(width) == 2
      check rows[0].connectorAtColumn(0) == 0

      let outBtns = findNodesByClass(panel, "call-async-connector-out")
      let inBtns = findNodesByClass(panel, "call-async-connector-in")
      let unres = findNodesByClass(panel, "call-async-connector-unresolved")
      check outBtns.len == 1 and inBtns.len == 1 and unres.len == 1
      # Pressed through the routed operation only: no `onclick` doubling it.
      check "onclick" notin outBtns[0].attributes
      check pressCalltrace(vm, "calltrace.follow-async-connector",
                           attrReaderFor(outBtns[0]))
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"linkId"}.getInt(-1) == 1
      check mock.receivedCommands[^1].args{"reverse"}.getBool(true) == false
      check pressCalltrace(vm, "calltrace.follow-async-connector",
                           attrReaderFor(inBtns[0]))
      check mock.receivedCommands[^1].args{"reverse"}.getBool(false) == true
      # The unresolved one sends nothing and says why.
      let before = mock.receivedCommands.len
      check not pressCalltrace(vm, "calltrace.follow-async-connector",
                               attrReaderFor(unres[0]))
      check mock.receivedCommands.len == before
      check store.calltrace.asyncStepNotice.val.kind == asnUnresolved
      check "never resumed" in vm.asyncNoticeText()

suite "ct/async-links reaches every front-end without a host call":
  test "the CalltraceVM asks once the engine reports a position":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      mock.expect("ct/async-links", %*{
        "links": [{"id": 4, "registrationStep": 3, "continuationStep": 9,
                   "registrationCallKey": "1", "continuationCallKey": "2",
                   "linkType": "await", "outcome": "linked",
                   "concurrencyModel": "async_task"}],
        "forkJoinGroups": []})
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      drainPlatformCallbacks()
      # Nothing before the engine has spoken.
      check mock.commandsNamed("ct/async-links") == 0
      check not vm.hasAsyncLinks.val
      store.updateDebuggerPosition(0'u64, "app.gd", 5)
      drainPlatformCallbacks()
      check mock.commandsNamed("ct/async-links") == 1
      check vm.hasAsyncLinks.val
      check store.calltrace.asyncLinks.val[0].id == 4'u64
      # Further moves on a finished recording do not ask again.
      store.updateDebuggerPosition(0'u64, "app.gd", 9)
      drainPlatformCallbacks()
      check mock.commandsNamed("ct/async-links") == 1
      # A new session does.
      store.resetForNewSession()
      store.updateDebuggerPosition(0'u64, "app.gd", 12)
      drainPlatformCallbacks()
      check mock.commandsNamed("ct/async-links") == 2

suite "Step Into Async that does not move":
  proc idleStore(mock: MockBackendService): ReplayDataStore =
    result = createReplayDataStore(mock.toBackendService())
    result.debugger.val = DebuggerState(status: dsIdle, rrTicks: 0'u64,
      location: Location(file: "app.gd", line: 10))

  test "unresolved: back to idle, the reason published, the controls usable":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      mock.expect("ct/step-into-async", %*{
        "status": "unresolved", "moved": false, "direction": "forward",
        "reason": "Async continuation was never resumed (cancelled or timed out)",
        "link": {"id": 2, "registrationStep": 16, "continuationStep": -1,
                 "outcome": "unresolved", "linkType": "await"}})
      let store = idleStore(mock)
      let controls = createDebugControlsVM(store)
      check controls.canStepForward.val
      controls.stepIntoAsync()
      drainPlatformCallbacks()
      check mock.commandsNamed("ct/step-into-async") == 1
      check store.debugger.val.status == dsIdle
      check controls.canStepForward.val
      check controls.asyncStepNotice.val.kind == asnUnresolved
      check controls.asyncStepNotice.val.candidates.len == 1
      check "never resumed" in controls.statusText.val
      # The next reported stop retires the notice.
      store.updateDebuggerPosition(0'u64, "app.gd", 11)
      check controls.asyncStepNotice.val.kind == asnNone
      check controls.statusText.val == "Idle"

  test "ambiguous: the candidates are offered and one can be followed":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      mock.expect("ct/step-into-async", %*{
        "status": "ambiguous", "moved": false, "direction": "forward",
        "reason": "Multiple candidate async continuations match this execution point",
        "candidates": [
          {"id": 5, "continuationFunction": "a", "continuationLine": 3, "outcome": "ambiguous"},
          {"id": 6, "continuationFunction": "b", "continuationLine": 7, "outcome": "ambiguous"}]})
      let store = idleStore(mock)
      let controls = createDebugControlsVM(store)
      controls.stepIntoAsync()
      drainPlatformCallbacks()
      check store.debugger.val.status == dsIdle
      let notice = controls.asyncStepNotice.val
      check notice.kind == asnAmbiguous
      check notice.candidates.mapIt(it.id) == @[5'u64, 6'u64]
      check "a:3" in controls.statusText.val and "b:7" in controls.statusText.val
      controls.chooseAsyncCandidate(6)
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"linkId"}.getInt(-1) == 6

  test "a step that moved leaves the debugger stepping until its stop":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      mock.expect("ct/step-into-async", %*{"status": "linked", "moved": true,
                                           "targetStepId": 30})
      let store = idleStore(mock)
      let controls = createDebugControlsVM(store)
      controls.stepIntoAsync()
      drainPlatformCallbacks()
      # The stop event (`ct/complete-move`) is what returns it to idle.
      check store.debugger.val.status == dsStepping
      check controls.asyncStepNotice.val.kind == asnNone

suite "Async-keyword click follows the clicked line's link":
  test "the link registered on the clicked line is sent by id":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      # Two awaits in one call, on lines 30 and 45; the debugger is elsewhere.
      store.calltrace.asyncLinks.val = @[
        awaitLink(1, "7", "8", 100, 140, 30, 60, "main", "a"),
        awaitLink(2, "7", "9", 120, 160, 45, 70, "main", "b"),
      ]
      let tok = classifyTokenAt("    var x = await b()", 45, 14)
      check tok.kind == ctkAsyncKeyword
      let res = performAsyncClick(store, tok, "7", "app.gd", 45)
      check res.kind == actStepIntoAsync
      check res.asyncLinkId == 2'u64
      check mock.receivedCommands[^1].command == "ct/step-into-async"
      check mock.receivedCommands[^1].args{"linkId"}.getInt(-1) == 2
      # Negative control: an `await` on a line with no link sends nothing and
      # says so — no guess from the debugger's step.
      let before = mock.receivedCommands.len
      let none = performAsyncClick(store, tok, "7", "app.gd", 46)
      check none.kind == actNone
      check mock.receivedCommands.len == before
      check store.calltrace.asyncStepNotice.val.kind == asnNoLink

suite "Logical Call Trace":
  test "hides only the frames that interleaved, never by name":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      store.calltrace.lines.val = @[
        mkLine(0, "main", "1", "app.gd", 1, 0, 1'u64, hasChildren = true),
        # A USER function called `poll`, run before any suspension: shown.
        mkLine(1, "poll", "2", "app.gd", 5, 1, 2'u64),
        mkLine(2, "fetch", "3", "app.gd", 10, 1, 4'u64),
        # Ran between `fetch`'s suspension (6) and its resume (20), part of
        # neither call: hidden, with its child.
        mkLine(3, "tick", "4", "loop.gd", 95, 0, 12'u64, hasChildren = true),
        mkLine(4, "drain", "5", "loop.gd", 99, 1, 13'u64),
        mkLine(5, "onFetched", "6", "app.gd", 24, 0, 20'u64),
        # After the resume: shown.
        mkLine(6, "schedule", "7", "app.gd", 40, 0, 30'u64),
      ]
      store.calltrace.asyncLinks.val = @[
        awaitLink(10, "3", "6", 6, 20, 11, 24, "fetch", "onFetched")]
      vm.setViewMode(ctmLogical)
      check vm.showsLogical.val
      let names = vm.logicalRows.val.filterIt(it.kind == lcrCall).mapIt(it.line.name)
      check names == @["main", "poll", "fetch", "onFetched", "schedule"]
      # The continuation is stitched under its registration.
      let rows = vm.logicalRows.val
      let fetchAt = rows.mapIt(it.line.name).find("fetch")
      check rows[fetchAt + 1].kind == lcrAsyncStitch
      check rows[fetchAt + 2].line.name == "onFetched"
      check rows[fetchAt + 2].depth == rows[fetchAt].depth + 1
      # Negative control: without the link nothing is hidden or moved.
      store.calltrace.asyncLinks.val = @[]
      check not vm.showsLogical.val
      check interleavedFrameKeys(store.calltrace.lines.val, @[], @[]).len == 0
      let plain = reconstructLogicalCallTrace(store.calltrace.lines.val, @[], @[])
      check plain.mapIt(it.line.name) == store.calltrace.lines.val.mapIt(it.name)

  test "an ambiguous link is never stitched under a parent":
    let lines = @[
      mkLine(0, "a", "1", "app.gd", 1, 0, 1'u64),
      mkLine(1, "b", "2", "app.gd", 5, 0, 3'u64),
      mkLine(2, "resumed", "3", "app.gd", 9, 0, 9'u64),
    ]
    let ambiguous = @[
      awaitLink(1, "1", "3", 2, 9, outcome = aloAmbiguous),
      awaitLink(2, "2", "3", 4, 9, outcome = aloAmbiguous),
    ]
    let rows = reconstructLogicalCallTrace(lines, ambiguous, @[])
    check rows.filterIt(it.kind == lcrAsyncStitch).len == 0
    check rows.mapIt(it.line.name) == @["a", "b", "resumed"]
    check rows.allIt(it.depth == 0)
    # The same pair, linked, IS stitched (the positive control).
    var linked = ambiguous
    linked[1].outcome = aloLinked
    let stitched = reconstructLogicalCallTrace(lines, linked, @[])
    check stitched.filterIt(it.kind == lcrAsyncStitch).len == 1

  test "fork-join groups come from the engine and collapse":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      store.calltrace.lines.val = @[
        mkLine(0, "main", "1", "main.c", 1, 0, 1'u64, hasChildren = true),
        mkLine(1, "worker", "2", "main.c", 20, 0, 5'u64),
        mkLine(2, "worker", "3", "main.c", 20, 0, 6'u64),
      ]
      store.calltrace.asyncLinks.val = @[
        AsyncContinuationLink(id: 1, registrationStep: 2, continuationStep: 5,
          registrationCallKey: "1", continuationCallKey: "2", linkType: altFork,
          outcome: aloLinked, concurrencyModel: cmOsThread),
        AsyncContinuationLink(id: 2, registrationStep: 3, continuationStep: 6,
          registrationCallKey: "1", continuationCallKey: "3", linkType: altFork,
          outcome: aloLinked, concurrencyModel: cmOsThread)]
      store.calltrace.forkJoinGroups.val = @[ForkJoinGroup(
        id: "fj:1:os_thread:0", label: "OS Thread Fork-Join",
        concurrencyModel: cmOsThread, parentCallKey: "1", forkStepId: 2,
        joinStepId: 9, branches: @[
          ForkJoinBranch(branchId: "b0", label: "thread 2", linkId: 1,
                         entryCallKey: "2", entryStepId: 5, callKeys: @["2"],
                         callKeyCount: 1, concurrencyModel: cmOsThread),
          ForkJoinBranch(branchId: "b1", label: "thread 3", linkId: 2,
                         entryCallKey: "3", entryStepId: 6, callKeys: @["3"],
                         callKeyCount: 1, concurrencyModel: cmOsThread)])]
      vm.setViewMode(ctmLogical)
      let rows = vm.logicalRows.val
      check rows.countIt(it.kind == lcrForkHeader) == 1
      check rows.countIt(it.kind == lcrForkBranch) == 2
      check rows.countIt(it.kind == lcrJoinFooter) == 1
      check "[OS Thread]" in logicalRowText(rows.filterIt(it.kind == lcrForkHeader)[0])
      let n = rows.len
      check vm.toggleLogicalRow(rows.filterIt(it.kind == lcrForkHeader)[0])
      check vm.logicalRows.val.countIt(it.kind == lcrForkBranch) == 0
      check vm.logicalRows.val.len < n
      # Negative control: without the engine's group the two threads are
      # plain calls — the front-end no longer invents groups of its own.
      store.calltrace.forkJoinGroups.val = @[]
      check vm.logicalRows.val.countIt(it.kind == lcrForkHeader) == 0

  test "a Logical row's press runs that row, through the routed operation":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let store = createReplayDataStore(mock.toBackendService())
      let vm = createCalltraceVM(store)
      let r = MockRenderer()
      store.calltrace.lines.val = @[
        mkLine(0, "fetch", "3", "app.gd", 10, 0, 4'u64),
        mkLine(1, "other", "4", "app.gd", 90, 0, 12'u64),
        mkLine(2, "onFetched", "6", "app.gd", 24, 0, 20'u64),
      ]
      store.calltrace.totalCallsCount.val = 3
      store.calltrace.asyncLinks.val = @[
        awaitLink(10, "3", "6", 6, 20, 11, 24, "fetch", "onFetched")]
      let panel = renderCalltracePanel[MockRenderer, MockNode](r, vm)
      vm.setViewMode(ctmLogical)
      let logicalRowsDom = findNodesByClass(panel, "logical-call-row")
      check logicalRowsDom.len == 2
      check "onclick" notin logicalRowsDom[1].attributes
      check logicalRowsDom[1].attributes["data-ct-operation"] == "calltrace.go-to-logical-row"
      check pressCalltrace(vm, "calltrace.go-to-logical-row",
                           attrReaderFor(logicalRowsDom[1]))
      let jump = mock.receivedCommands[^1]
      check jump.command == "ct/calltrace-jump"
      check jump.args{"rrTicks"}.getInt(-1) == 20

suite "Physical / Logical choice":
  test "remembered through the host hook, relayed, inert without links":
    withRoot:
      let mock = newMockBackendService(autoRespond = true)
      let session = createSessionVM(mock.toBackendService())
      session.initializePanelViewModels()
      let vm = session.calltraceVM
      var chosen: seq[CallTraceViewMode] = @[]
      vm.onViewModeChosen = proc(m: CallTraceViewMode) = chosen.add m
      # No links: the keyboard toggle does nothing, the choice is not made.
      vm.toggleViewMode()
      check vm.viewMode.val == ctmPhysical
      check chosen.len == 0
      session.store.calltrace.asyncLinks.val = @[awaitLink(1, "1", "2", 1, 5)]
      vm.toggleViewMode()
      check vm.viewMode.val == ctmLogical
      check chosen == @[ctmLogical]
      # A mirror's toggle reaches the primary (`action_relay`).
      check session.applyAction(serializeAction("calltrace", "setViewMode",
                                                %*{"mode": "physical"}))
      check vm.viewMode.val == ctmPhysical
      check chosen == @[ctmLogical, ctmPhysical]
      # A remembered mode is adopted without being reported as a new choice.
      vm.restoreViewMode(ctmLogical)
      check chosen.len == 2
      check parseCallTraceViewMode("Logical") == ctmLogical
      check parseCallTraceViewMode("bogus") == ctmPhysical
