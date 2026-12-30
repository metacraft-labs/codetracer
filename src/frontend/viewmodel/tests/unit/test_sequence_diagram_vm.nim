## Unit tests for SequenceDiagramVM & isonim_sequence_diagram_view
##
## Covers:
## 1. Pure window-planning logic (`computeNeededWindow`, `needsFetch`, `shouldRefreshForDelta`)
## 2. Strictly bounded lazy scroll fetching (zero redundant fetches inside overscan;
##    just-in-time slice fetch when approaching window edge)
## 3. Cross-process jump handlers (`jumpToEdgeSender` & `jumpToEdgeReceiver` on 1:1 & 1:N multicast)
## 4. Playhead sync (`onDebuggerMoved` in-window update vs out-of-window `anchorToCurrentStep`)
## 5. Live streaming delta viewport intersection (`applyStreamingDelta`)
## 6. Bounded visible-window Mermaid export (`renderVisibleWindowAsMermaid`)
## 7. MockDOM rendering of `renderSequenceDiagramPanel` (spacer height for 100,000 edges,
##    `translateY` window offset, ONLY loaded slice rendered, clickable sender/receiver hits,
##    live playhead bar & future-row dimming)
## 8. SessionViewModel lifecycle (`initializePanelViewModels` + `dispose`)
##
## Compile + run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_sequence_diagram_vm.nim

import std/[json, options, strutils, tables, unittest]

import isonim/core/[async_compat, owner, signals, computation]
import isonim/viewmodel
import isonim/testing/mock_dom

import ../../backend/mock_backend
import ../../store/[replay_data_store, types]
import ../../session_vm
import ../../viewmodels/[sequence_diagram_vm, event_log_vm]
import ../../views/isonim_sequence_diagram_view
import ../../input/element_operations

proc drain() =
  drainPlatformCallbacks()

proc findAllByClass(node: MockNode; cls: string): seq[MockNode] =
  if node.isNil:
    return @[]
  let attr = node.attributes.getOrDefault("class", "")
  for tok in attr.splitWhitespace():
    if tok == cls:
      result.add node
      break
  for ch in node.children:
    result.add findAllByClass(ch, cls)

proc findAllByAttr(node: MockNode; key, val: string): seq[MockNode] =
  if node.isNil:
    return @[]
  if node.attributes.getOrDefault(key, "") == val:
    result.add node
  for ch in node.children:
    result.add findAllByAttr(ch, key, val)

proc textContent(node: MockNode): string =
  if node.isNil:
    return ""
  if node.kind == mnkText:
    return node.text
  for ch in node.children:
    result.add textContent(ch)

proc makeWindowResponse(startIdx, count, totalCount: int;
                        playheadIdx: int = -1;
                        isLive: bool = false): JsonNode =
  let actualEnd = min(totalCount, startIdx + min(count, SequenceMaxWindowCount))
  let edges = newJArray()
  for idx in startIdx ..< actualEnd:
    let isMulticast = (idx mod 3 == 0)
    let isUnmatched = (idx mod 5 == 4)
    let kindStr =
      if isUnmatched: "unmatched"
      elif isMulticast: "multicast"
      else: "matched"
    let stateStr =
      if isUnmatched: "undelivered"
      else: "delivered"
    let toParts =
      if isUnmatched: %*[]
      elif isMulticast: %*[1, 2]
      else: %*[1]
    let targetJumps = newJArray()
    if not isUnmatched:
      targetJumps.add(%*{
        "processId": "prysm-id",
        "tick": int64(idx * 10 + 3),
        "stepId": int64(idx * 10 + 3),
        "timestampNs": 1_000_000_000'i64 + int64(idx) * 1_000_000 + 400_000,
        "sourcePath": "sync.go",
        "sourceLine": 42,
      })
      if isMulticast:
        targetJumps.add(%*{
          "processId": "lighthouse-id",
          "tick": int64(idx * 10 + 5),
          "stepId": int64(idx * 10 + 5),
          "timestampNs": 1_000_000_000'i64 + int64(idx) * 1_000_000 + 800_000,
          "sourcePath": "network.rs",
          "sourceLine": 99,
        })
    edges.add(%*{
      "index": idx,
      "kind": kindStr,
      "deliveryState": stateStr,
      "topic": if isMulticast: "block-gossip" else: "engine-new-payload",
      "label": "slot=" & $idx,
      "key": "0x" & $idx,
      "detail": "detail-" & $idx,
      "fromParticipant": 0,
      "toParticipants": toParts,
      "sourceJump": {
        "processId": "nimbus-id",
        "tick": int64(idx * 10),
        "stepId": int64(idx * 10),
        "timestampNs": 1_000_000_000'i64 + int64(idx) * 1_000_000,
        "sourcePath": "gossip.nim",
        "sourceLine": 12,
      },
      "targetJumps": targetJumps,
      "latencyUs": if isUnmatched: newJNull() else: %400,
      "isFuture": playheadIdx >= 0 and idx > playheadIdx,
    })

  %* {
    "success": true,
    "body": {
      "participants": [
        {"index": 0, "processId": "nimbus-id", "label": "Nimbus", "language": "Nim", "role": "nimbus-cl", "edgeCount": totalCount},
        {"index": 1, "processId": "prysm-id", "label": "Prysm", "language": "Go", "role": "prysm-cl", "edgeCount": totalCount div 2},
        {"index": 2, "processId": "lighthouse-id", "label": "Lighthouse", "language": "Rust", "role": "lighthouse-cl", "edgeCount": totalCount div 3},
      ],
      "topics": [
        {"topic": "block-gossip", "count": totalCount div 3},
        {"topic": "engine-new-payload", "count": totalCount - (totalCount div 3)},
      ],
      "totalCount": totalCount,
      "startIndex": startIdx,
      "hasMoreBefore": startIdx > 0,
      "hasMoreAfter": actualEnd < totalCount,
      "currentPlayheadIndex": if playheadIdx >= 0: %playheadIdx else: newJNull(),
      "isLive": isLive,
      "edges": edges,
    }
  }

suite "SequenceDiagramVM & Strictly Virtualized View":

  test "pure window planning computes bounded overscan slices and fetch triggers":
    # Empty trace -> (0, 0)
    check computeNeededWindow(0, 600, 44, 15, 0) == (0, 0)
    check not needsFetch(0, 10, 0, 0, 6, 0)

    # Top of a 100,000-edge trace: viewport ~14 rows + 15 overscan below = 29 rows
    let topWin = computeNeededWindow(0, 616, 44, 15, 100_000)
    check topWin.startIdx == 0
    check topWin.count == 29
    check topWin.count <= SequenceMaxWindowCount

    # Middle scroll: scrollTop = 50_000 * 44
    let midWin = computeNeededWindow(50_000 * 44, 440, 44, 15, 100_000)
    check midWin.startIdx == 49_985
    check midWin.count == 40

    # Oversized viewport is hard-capped at SequenceMaxWindowCount (200)
    let hugeWin = computeNeededWindow(0, 50_000, 44, 50, 100_000)
    check hugeWin.count == SequenceMaxWindowCount

    # needsFetch: comfortably inside loaded [100..160) -> false
    check not needsFetch(115, 130, 100, 160, 6, 100_000)
    # Approaching lower edge (visibleEnd 156 > 160 - 6) -> true
    check needsFetch(142, 156, 100, 160, 6, 100_000)
    # Approaching upper edge (visibleStart 103 < 100 + 6, loadedStart > 0) -> true
    check needsFetch(103, 118, 100, 160, 6, 100_000)
    # At absolute top (loadedStart == 0): no need to fetch before 0!
    check not needsFetch(0, 14, 0, 60, 6, 100_000)
    # At absolute bottom (loadedEnd == totalCount): no need to fetch after end!
    check not needsFetch(99_985, 100_000, 99_940, 100_000, 6, 100_000)

    # Streaming delta viewport intersection
    check shouldRefreshForDelta([105], 100, 160)
    check not shouldRefreshForDelta([99, 160, 500], 100, 160)

  test "lazy virtual scrolling fetches slices just-in-time and skips redundant fetches":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(0, 60, 100_000, playheadIdx = 10))
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(49_985, 42, 100_000, playheadIdx = 10))

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    defer:
      vm.dispose()
      store.dispose()

    # Passive construction issues zero requests.
    check vm.fetchCount.val == 0

    # Initial load of window [0..60)
    vm.fetchWindow(0, 60)
    drain()
    check vm.fetchCount.val == 1
    check vm.totalCount.val == 100_000
    check vm.windowStart.val == 0
    check vm.windowEdges.val.len == 60
    check vm.hasMoreAfter.val
    check not vm.hasMoreBefore.val

    # Scrolling inside the overscan cushion (rows 5..18) triggers ZERO backend calls!
    vm.onViewportScroll(5 * SequenceRowHeightPx, 13 * SequenceRowHeightPx)
    drain()
    check vm.fetchCount.val == 1

    # Scrolling deep into the trace (row 50_000) fetches ONLY that viewport + overscan!
    vm.onViewportScroll(50_000 * SequenceRowHeightPx, 12 * SequenceRowHeightPx)
    drain()
    check vm.fetchCount.val == 2
    check mock.receivedCommands.len == 2
    check mock.receivedCommands[1].command == "ct/sequence-diagram-load"
    check mock.receivedCommands[1].args{"startIndex"}.getInt(-1) == 49_985
    check mock.receivedCommands[1].args{"count"}.getInt(-1) == 42
    check vm.windowStart.val == 49_985
    check vm.windowEdges.val.len == 42
    check vm.windowEdges.val[0].index == 49_985
    check vm.hasMoreBefore.val
    check vm.hasMoreAfter.val

  test "clickable sender tail and individual 1:N receiver arrowheads jump cross-process":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(0, 10, 10, playheadIdx = 3))
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    defer:
      vm.dispose()
      store.dispose()

    var switchedProcesses: seq[string] = @[]
    vm.onSwitchProcessProc = proc(pid: string) =
      switchedProcesses.add(pid)

    vm.fetchWindow(0, 10)
    drain()

    # Edge 0 is a 1:2 multicast (Nimbus -> Prysm, Lighthouse)
    check vm.windowEdges.val[0].kind == sekMulticast
    check vm.windowEdges.val[0].targetJumps.len == 2

    # Click sender tail (Nimbus @ tick 0)
    vm.jumpToEdgeSender(0)
    check switchedProcesses == @["nimbus-id"]

    # Click 2nd receiver arrowhead (Lighthouse @ tick 5)
    vm.jumpToEdgeReceiver(0, 1)
    check switchedProcesses == @["nimbus-id", "lighthouse-id"]

    # Click 1st receiver arrowhead (Prysm @ tick 3)
    vm.jumpToEdgeReceiver(0, 0)
    check switchedProcesses == @["nimbus-id", "lighthouse-id", "prysm-id"]

    var gotoTicks: seq[int] = @[]
    for rec in mock.receivedCommands:
      if rec.command == "ct/goto-ticks":
        gotoTicks.add(rec.args{"ticks"}.getInt(-1))
    check gotoTicks == @[0, 5, 3]

  test "playhead sync updates in-window without re-fetch and anchors when out-of-window":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(0, 40, 1_000, playheadIdx = 20))
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(480, 40, 1_000, playheadIdx = 500))

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    defer:
      vm.dispose()
      store.dispose()

    vm.fetchWindow(0, 40)
    drain()
    check vm.fetchCount.val == 1

    # Debugger steps to tick 150 (edge 15, well inside [0..40) with margin 6) -> NO fetch!
    vm.onDebuggerMoved("nimbus-id", 150)
    drain()
    check vm.fetchCount.val == 1
    check vm.playheadIndex.val == some(15)
    check not vm.windowEdges.val[15].isFuture
    check vm.windowEdges.val[16].isFuture

    # Debugger jumps far away to tick 5000 (edge 500, outside [0..40)) -> anchored fetch!
    vm.onDebuggerMoved("nimbus-id", 5000)
    drain()
    check vm.fetchCount.val == 2
    check mock.receivedCommands[1].args{"anchorToCurrentStep"}.getBool(false)
    check vm.playheadIndex.val == some(500)
    check vm.windowStart.val == 480

  test "live streaming delta only re-fetches when mutated indices intersect viewport":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(10, 20, 50, isLive = true))
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(10, 20, 51, isLive = true))

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    defer:
      vm.dispose()
      store.dispose()

    vm.fetchWindow(10, 20) # loaded [10..30)
    drain()
    check vm.fetchCount.val == 1
    check vm.isLive.val

    # Mutation at index 45 (outside [10..30)) -> updates totalCount only, ZERO fetch!
    vm.applyStreamingDelta(51, [45])
    drain()
    check vm.totalCount.val == 51
    check vm.fetchCount.val == 1

    # Mutation at index 18 (inside [10..30)) -> refreshes visible slice!
    vm.applyStreamingDelta(51, [18])
    drain()
    check vm.fetchCount.val == 2

  test "bounded Mermaid export renders only visible window with valid syntax":
    let parts = @[
      SequenceParticipantItem(index: 0, processId: "p0", label: "Nimbus", language: "Nim", role: "nimbus-cl"),
      SequenceParticipantItem(index: 1, processId: "p1", label: "Prysm", language: "Go", role: "prysm-cl"),
      SequenceParticipantItem(index: 2, processId: "p2", label: "Geth", language: "Go", role: "geth-el-0"),
    ]
    let edges = @[
      SequenceEdgeItem(
        index: 0, kind: sekMulticast, deliveryState: sdsDelivered,
        topic: "block-gossip", label: "slot=1",
        fromParticipant: 0, toParticipants: @[1, 2], latencyUs: some(1200'i64)),
      SequenceEdgeItem(
        index: 1, kind: sekUnmatched, deliveryState: sdsUndelivered,
        topic: "engine-fcu", label: "blk#2",
        fromParticipant: 0, toParticipants: @[]),
    ]
    let mmd = renderVisibleWindowAsMermaid(parts, edges)
    check mmd.startsWith("sequenceDiagram\n")
    check "participant P0 as Nimbus (Nim)" in mmd
    check "P0->>P1: block-gossip: slot=1 (1.2ms)" in mmd
    check "P0->>P2: block-gossip: slot=1 (1.2ms)" in mmd
    check "Note over P0: [undelivered] engine-fcu: blk#2" in mmd

  test "MockDOM renders strictly virtualized 100k-edge canvas with clickable sender/receiver hits":
    let mock = newMockBackendService(autoRespond = true)
    mock.expect("ct/sequence-diagram-load", makeWindowResponse(500, 20, 100_000, playheadIdx = 505))
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    var jumpedTarget = ""
    vm.onSwitchProcessProc = proc(pid: string) = jumpedTarget = pid

    var disposeRoot: proc()
    var root: MockNode
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      let r = MockRenderer()
      root = renderSequenceDiagramPanel[MockRenderer, MockNode](r, vm)
    defer:
      disposeRoot()
      vm.dispose()
      store.dispose()

    vm.fetchWindow(500, 20)
    drain()

    # Virtual spacer carries full 100,000 * 44px height, window translates by 500 * 44px
    let spacers = findAllByClass(root, "ct-seq-spacer")
    check spacers.len == 1
    check "height:" & $(100_000 * SequenceRowHeightPx) & "px" in spacers[0].attributes["style"]

    let windows = findAllByClass(root, "ct-seq-window")
    check windows.len == 1
    check "translateY(" & $(500 * SequenceRowHeightPx) & "px)" in windows[0].attributes["style"]

    # ONLY 20 rows materialized for a 100,000-edge trace!
    let rows = findAllByClass(root, "ct-seq-row")
    check rows.len == 20

    # Sticky header renders all 3 participants + language pills
    let headerCols = findAllByClass(root, "ct-seq-participant")
    check headerCols.len == 3
    check "Nimbus" in textContent(headerCols[0])
    check "Nim" in textContent(headerCols[0])

    # Live playhead bar present and future rows dimmed
    check findAllByClass(root, "ct-seq-playhead-bar").len == 1
    let futureRows = findAllByClass(root, "is-future")
    check futureRows.len == 14 # edges 506..519

    # Click receiver arrowhead button on first matched/multicast edge -> jumps to Prysm
    let recvHits = findAllByAttr(root, "data-role", "receiver-jump")
    check recvHits.len > 0
    fireEvent(recvHits[0], "click")
    check jumpedTarget == "prysm-id"

  test "SessionViewModel initializes and disposes sequenceDiagramVM cleanly":
    let mock = newMockBackendService(autoRespond = true)
    let session = createSessionVM(mock.toBackendService())
    session.initializePanelViewModels()
    check not session.sequenceDiagramVM.isNil
    check session.sequenceDiagramVM.fetchCount.val == 0
    session.dispose()

  test "Milestone edges render as full-width horizontal dividers, export to Mermaid, and jump on click":
    let mock = newMockBackendService(autoRespond = true)
    let resp = %*{
      "success": true,
      "body": {
        "participants": [
          {"index": 0, "processId": "nimbus-id", "label": "Nimbus", "language": "Nim", "role": "nimbus-cl", "edgeCount": 2},
          {"index": 1, "processId": "prysm-id", "label": "Prysm", "language": "Go", "role": "prysm-cl", "edgeCount": 1},
        ],
        "topics": [
          {"topic": "eth-slot", "count": 1},
          {"topic": "block-gossip", "count": 1},
        ],
        "totalCount": 2,
        "startIndex": 0,
        "hasMoreBefore": false,
        "hasMoreAfter": false,
        "currentPlayheadIndex": 0,
        "isLive": false,
        "edges": [
          {
            "index": 0,
            "kind": "milestone",
            "deliveryState": "delivered",
            "topic": "eth-slot",
            "label": "Slot 1 · Epoch 0",
            "key": "1",
            "detail": "slot=1 · slot_clock.nim:42",
            "fromParticipant": 0,
            "toParticipants": [],
            "sourceJump": {"processId": "nimbus-id", "tick": 100, "stepId": 100, "sourcePath": "slot_clock.nim", "sourceLine": 42},
            "targetJumps": [],
            "isFuture": false,
          },
          {
            "index": 1,
            "kind": "matched",
            "deliveryState": "delivered",
            "topic": "block-gossip",
            "label": "Block #1",
            "key": "0xblk1",
            "fromParticipant": 0,
            "toParticipants": [1],
            "sourceJump": {"processId": "nimbus-id", "tick": 150, "stepId": 150},
            "targetJumps": [{"processId": "prysm-id", "tick": 160, "stepId": 160}],
            "isFuture": true,
          },
        ],
      },
    }
    mock.expect("ct/sequence-diagram-load", resp)
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    var jumpedPid = ""
    var jumpedTick = 0'i64
    vm.onSwitchProcessProc = proc(pid: string) = jumpedPid = pid
    vm.onJumpDispatchedProc = proc(t: SequenceJumpTargetItem) = jumpedTick = t.tick

    var disposeRoot: proc()
    var root: MockNode
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      root = renderSequenceDiagramPanel[MockRenderer, MockNode](MockRenderer(), vm)
    defer:
      disposeRoot()
      vm.dispose()
      store.dispose()

    vm.fetchWindow(0, 20)
    drain()

    check vm.windowEdges.val.len == 2
    check vm.windowEdges.val[0].kind == sekMilestone

    let milestoneRows = findAllByClass(root, "ct-seq-row-milestone")
    check milestoneRows.len == 1
    let pills = findAllByClass(root, "ct-seq-milestone-pill")
    check pills.len == 1
    check "Slot 1 · Epoch 0" in textContent(pills[0])
    check findAllByClass(root, "ct-seq-milestone-line").len == 2

    # Clicking the milestone divider jumps straight to that tracepoint moment
    fireEvent(pills[0], "click")
    check jumpedPid == "nimbus-id"
    check jumpedTick == 100'i64

    # Mermaid export renders milestone as full-span Note over P0,P1
    let mmd = vm.copyVisibleWindowAsMermaid()
    check "Note over P0,P1: Slot 1 · Epoch 0" in mmd

  test "Bidirectional synced scrolling aligns Sequence Diagram <-> Event Log without feedback loops":
    let mock = newMockBackendService(autoRespond = true)
    let session = createSessionVM(mock.toBackendService())
    session.initializePanelViewModels()
    defer: session.dispose()

    let seqVm = session.sequenceDiagramVM
    let evVm = session.eventLogVM

    # Seed Event Log rows with ticks 100, 200, 300, 400
    evVm.eventRows.val = @[
      EventLogRow(eventId: 1'u64, eventIndex: 0, value: "slot 1", rrTicks: 100'u64, processName: "nimbus-id"),
      EventLogRow(eventId: 2'u64, eventIndex: 1, value: "gossip send", rrTicks: 200'u64, processName: "nimbus-id"),
      EventLogRow(eventId: 3'u64, eventIndex: 2, value: "gossip recv", rrTicks: 300'u64, processName: "prysm-id"),
      EventLogRow(eventId: 4'u64, eventIndex: 3, value: "slot 2", rrTicks: 400'u64, processName: "nimbus-id"),
    ]
    evVm.totalEventCount.val = 4

    # Seed Sequence Diagram edges matching those ticks
    seqVm.applyLoadResponse(%*{
      "participants": [
        {"index": 0, "processId": "nimbus-id", "label": "Nimbus", "language": "Nim", "role": "nimbus-cl", "edgeCount": 4},
      ],
      "topics": [],
      "totalCount": 4,
      "startIndex": 0,
      "hasMoreBefore": false,
      "hasMoreAfter": false,
      "isLive": false,
      "edges": [
        {"index": 0, "kind": "milestone", "deliveryState": "delivered", "topic": "slot", "label": "Slot 1", "key": "1",
         "fromParticipant": 0, "toParticipants": [], "sourceJump": {"processId": "nimbus-id", "tick": 100, "stepId": 100}, "targetJumps": []},
        {"index": 1, "kind": "matched", "deliveryState": "delivered", "topic": "gossip", "label": "Msg A", "key": "a",
         "fromParticipant": 0, "toParticipants": [], "sourceJump": {"processId": "nimbus-id", "tick": 200, "stepId": 200}, "targetJumps": []},
        {"index": 2, "kind": "matched", "deliveryState": "delivered", "topic": "gossip", "label": "Msg B", "key": "b",
         "fromParticipant": 0, "toParticipants": [], "sourceJump": {"processId": "prysm-id", "tick": 300, "stepId": 300}, "targetJumps": []},
        {"index": 3, "kind": "milestone", "deliveryState": "delivered", "topic": "slot", "label": "Slot 2", "key": "2",
         "fromParticipant": 0, "toParticipants": [], "sourceJump": {"processId": "nimbus-id", "tick": 400, "stepId": 400}, "targetJumps": []},
      ],
    })

    check session.syncScrollTimeline.val == true
    let initialSeqSerial = seqVm.syncScrollRequest.val.serial
    let initialEvSerial = evVm.syncScrollRequest.val.serial

    # Direction A: User scrolls Sequence Diagram around row 2 (tick 300) -> Event Log follows to row 2,
    # and does NOT bounce back to Sequence Diagram!
    seqVm.onViewportScroll(2 * SequenceRowHeightPx, SequenceRowHeightPx)
    check evVm.syncScrollRequest.val.serial == initialEvSerial + 1
    check evVm.syncScrollRequest.val.targetRow == 2
    check evVm.syncScrollRequest.val.targetTick == 300'u64
    check seqVm.syncScrollRequest.val.serial == initialSeqSerial # zero loop feedback!

    # Direction B: User scrolls Event Log to row 3 (tick 400) -> Sequence Diagram aligns to edge 3,
    # and does NOT bounce back to Event Log!
    let evSerialBeforeB = evVm.syncScrollRequest.val.serial
    evVm.emitVisibleAnchorForRow(3)
    check seqVm.syncScrollRequest.val.serial == initialSeqSerial + 1
    check seqVm.syncScrollRequest.val.targetIndex == 3
    check evVm.syncScrollRequest.val.serial == evSerialBeforeB # zero loop feedback!

    # Toggling Sync Scroll off disables cross-pane propagation cleanly
    seqVm.toggleSyncScroll()
    check session.syncScrollTimeline.val == false
    let evSerialOff = evVm.syncScrollRequest.val.serial
    let seqSerialOff = seqVm.syncScrollRequest.val.serial
    seqVm.onViewportScroll(0, SequenceRowHeightPx)
    evVm.emitVisibleAnchorForRow(0)
    check evVm.syncScrollRequest.val.serial == evSerialOff
    check seqVm.syncScrollRequest.val.serial == seqSerialOff

  test "Phase 2: Activation spans, SLA badges, notes, config selector & anomaly counter quick-jump":
    let mock = newMockBackendService(autoRespond = true)
    let phase2Resp = %*{
      "success": true,
      "body": {
        "participants": [
          {"index": 0, "processId": "nimbus-id", "label": "Nimbus", "language": "Nim", "role": "nimbus-cl", "edgeCount": 4},
          {"index": 1, "processId": "geth-id", "label": "Geth", "language": "Go", "role": "geth-el-0", "edgeCount": 2},
        ],
        "topics": [
          {"topic": "produce-block", "count": 2},
          {"topic": "builder-note", "count": 1},
        ],
        "totalCount": 3,
        "startIndex": 0,
        "hasMoreBefore": false,
        "hasMoreAfter": false,
        "isLive": false,
        "availableConfigs": ["eth-honest-validator", "engine-latency"],
        "activeConfig": "eth-honest-validator",
        "activeConfigDescription": "Slot-relative SLA rules",
        "headerCounters": [
          {
            "id": "late-duties",
            "label": "Late Duties",
            "query": "status:late",
            "count": 2,
            "severity": "error",
            "showStepper": true,
            "currentMatchPos": 0,
            "prevIndex": 2,
            "nextIndex": 1
          },
          {
            "id": "undelivered",
            "label": "Undelivered",
            "query": "status:undelivered",
            "count": 0,
            "severity": "error",
            "showStepper": true
          }
        ],
        "edges": [
          {
            "index": 0,
            "kind": "span",
            "deliveryState": "delivered",
            "topic": "produce-block",
            "label": "Produce Slot 1",
            "key": "slot-1",
            "fromParticipant": 0,
            "toParticipants": [],
            "sourceJump": {"processId": "nimbus-id", "tick": 100, "stepId": 100, "timestampNs": 10840000000},
            "targetJumps": [],
            "startJump": {"processId": "nimbus-id", "tick": 100, "stepId": 100, "timestampNs": 10840000000},
            "endJump": {"processId": "nimbus-id", "tick": 165, "stepId": 165, "timestampNs": 10940000000},
            "durationUs": 100000,
            "depth": 1,
            "slaStatus": "late_start",
            "slaSeverity": "error",
            "slaDeltaMs": 640,
            "slaBadge": "+640ms late",
            "slaColor": "#ef4444"
          },
          {
            "index": 1,
            "kind": "span",
            "deliveryState": "delivered",
            "topic": "produce-block",
            "label": "Produce Slot 2",
            "key": "slot-2",
            "fromParticipant": 0,
            "toParticipants": [],
            "sourceJump": {"processId": "nimbus-id", "tick": 200, "stepId": 200, "timestampNs": 20050000000},
            "targetJumps": [],
            "startJump": {"processId": "nimbus-id", "tick": 200, "stepId": 200, "timestampNs": 20050000000},
            "endJump": {"processId": "nimbus-id", "tick": 290, "stepId": 290, "timestampNs": 20670000000},
            "durationUs": 620000,
            "depth": 0,
            "slaStatus": "slow",
            "slaSeverity": "warn",
            "slaDeltaMs": 120,
            "slaBadge": "+120ms slow"
          },
          {
            "index": 2,
            "kind": "note",
            "deliveryState": "delivered",
            "topic": "builder-note",
            "label": "Local payload built",
            "key": "",
            "fromParticipant": 1,
            "toParticipants": [],
            "sourceJump": {"processId": "geth-id", "tick": 250, "stepId": 250, "timestampNs": 20300000000},
            "targetJumps": []
          }
        ]
      }
    }
    mock.expect("ct/sequence-diagram-load", phase2Resp)
    mock.expect("ct/sequence-diagram-load", phase2Resp)
    mock.expect("ct/sequence-diagram-load", phase2Resp)
    mock.expect("ct/sequence-diagram-load", phase2Resp)
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})
    mock.expect("ct/goto-ticks", %*{"success": true, "body": {}})

    let store = createReplayDataStore(mock.toBackendService())
    let vm = createSequenceDiagramVM(store)
    defer:
      vm.dispose()
      store.dispose()

    var jumpedTicks: seq[int64] = @[]
    var syncedAnchors: seq[int] = @[]
    vm.onJumpDispatchedProc = proc(t: SequenceJumpTargetItem) =
      jumpedTicks.add(t.tick)
    vm.onVisibleAnchorChangedProc = proc(a: SequenceVisibleAnchor) =
      syncedAnchors.add(a.edgeIndex)

    var disposeView: proc()
    var root: MockNode
    createRoot proc(d: proc()) =
      disposeView = d
      root = renderSequenceDiagramPanel[MockRenderer, MockNode](MockRenderer(), vm)
    defer: disposeView()

    vm.fetchWindow(0, 20)
    drain()

    # 1. Config selector dropdown populated with discovered configs
    let cfgSelects = findAllByClass(root, "ct-seq-config-select")
    check cfgSelects.len == 1
    check vm.availableConfigs.val == @["eth-honest-validator", "engine-latency"]
    check vm.activeConfig.val == "eth-honest-validator"
    check "display:none" notin cfgSelects[0].attributes.getOrDefault("style", "")

    # The preset picker is the design system's Dropdown, never a native
    # <select> (whose open list the OS draws): its trigger opens a menu of
    # `ct-menu-item` rows, Default plus each config, the chosen one marked.
    check cfgSelects[0].tag != "select"
    check runBoundOperation(cfgSelects[0], "dropdown.toggle", PressInfo())
    let rows = findAllByClass(root, "ah-dropdown-item")
    check rows.len == 3
    check textContent(rows[0]) == "Default"
    check "ct-menu-item--chosen" in rows[1].attributes.getOrDefault("class", "")

    # Choosing a row passes `config` in `ct/sequence-diagram-load`
    check runBoundOperation(rows[2], "dropdown.choose", PressInfo())
    drain()
    check mock.receivedCommands[^1].command == "ct/sequence-diagram-load"
    check mock.receivedCommands[^1].args{"config"}.getStr("") == "engine-latency"
    check mock.receivedCommands[^1].command == "ct/sequence-diagram-load"
    check mock.receivedCommands[^1].args{"config"}.getStr("") == "engine-latency"

    # 2. Lifeline activation bars (.ct-seq-span-bar, .is-late, .is-slow) & clickable start/end caps
    let spanBars = findAllByClass(root, "ct-seq-span-bar")
    check spanBars.len == 2
    check "is-late" in spanBars[0].attributes.getOrDefault("class", "")
    check spanBars[0].attributes.getOrDefault("data-depth", "") == "1"
    check "is-slow" in spanBars[1].attributes.getOrDefault("class", "")

    let slaBadges = findAllByClass(root, "ct-seq-sla-badge")
    check slaBadges.len == 2
    check textContent(slaBadges[0]) == "+640ms late"
    check textContent(slaBadges[1]) == "+120ms slow"

    let startCaps = findAllByAttr(root, "data-role", "span-start-jump")
    let endCaps = findAllByAttr(root, "data-role", "span-end-jump")
    check startCaps.len == 2
    check endCaps.len == 2

    # Click top (start) cap -> jumps to tick 100; click bottom (end) cap -> jumps to tick 165!
    fireEvent(startCaps[0], "click")
    fireEvent(endCaps[0], "click")
    check jumpedTicks == @[100'i64, 165'i64]

    # 3. Inline point note pill (.ct-seq-note-pill) clickable jump -> tick 250
    let notePills = findAllByClass(root, "ct-seq-note-pill")
    check notePills.len == 1
    check textContent(notePills[0]) == "Local payload built"
    fireEvent(notePills[0], "click")
    check jumpedTicks == @[100'i64, 165'i64, 250'i64]

    # 4. Header quick-jump anomaly counter chips (`◀ ▶`) scroll, fetch with `cursorIndex`, and sync Event Log!
    let counterChips = findAllByClass(root, "ct-seq-counter-chip")
    check counterChips.len == 2
    let nextBtns = findAllByAttr(root, "data-role", "counter-next")
    check nextBtns.len == 1 # only non-zero counter has stepper
    let serialBefore = vm.syncScrollRequest.val.serial
    fireEvent(nextBtns[0], "click")
    drain()
    check vm.selectedEdgeIndex.val == some(1)
    check vm.syncScrollRequest.val.serial == serialBefore + 1
    check vm.syncScrollRequest.val.targetIndex == 1
    check 1 in syncedAnchors
    check mock.receivedCommands[^1].args{"cursorIndex"}.getInt(-1) == 1

    # Clicking counter label applies its structured query into `searchQuery`
    let filterBtns = findAllByAttr(root, "data-role", "counter-filter")
    fireEvent(filterBtns[0], "click")
    drain()
    check vm.searchQuery.val == "status:late"
    check mock.receivedCommands[^1].args{"search"}.getStr("") == "status:late"

    # 5. Mermaid export includes activate/deactivate for spans and Note for notes
    let mmd = vm.copyVisibleWindowAsMermaid()
    check "activate P0" in mmd
    check "deactivate P0" in mmd
    check "+640ms late" in mmd
    check "Note over P1: Local payload built" in mmd
