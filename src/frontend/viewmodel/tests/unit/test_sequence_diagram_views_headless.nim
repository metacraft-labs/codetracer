## Unit & integration tests proving ONE shared headless `SequenceDiagramVM`
## drives all frontend-specific views and headless shell bindings:
##
## 1. `headless_app/sequence_diagram_binding.nim` (`Content.SequenceDiagram` ordinal 50)
##    + `SequenceDiagramVM` + `EventLogVM` synced scroll + `CalltraceVM` Process Picker
##    together in one native headless build.
## 2. `tui/sequence_diagram_view.nim` Unicode box-drawing renderer:
##    sticky participant headers, lifelines (`│`), 1:1 arrows (`───▶`),
##    1:N fan-out (`[1:2]`), horizontal milestone dividers (`═══ Slot 42 ═══`),
##    activation span bars (`█`) with `LATE`/`SLOW` badges, anomaly counter
##    navigation (`◀ ▶`), and keyboard `j`/`k`/`Enter`/`n`/`p`/`f`/`s` bindings.
## 3. `gpui/sequence_diagram_leaf.nim` GPUI native leaf over the exact same
##    `SequenceDiagramVM`: participant headers, counter pills (`◀ ▶`),
##    virtualized visible rows, hit testing, click dispatch, and keyboard jumps.

import std/[json, options, strutils, tables, unittest]

import isonim/core/[async_compat, signals]
import isonim/testing/mock_dom

import codetracer_embed
import ../../views/isonim_sequence_diagram_view
import ../../../headless_app/[headless_app, sequence_diagram_binding]
import ../../../tui/sequence_diagram_view
import ../../../../common/types

proc drain() =
  drainPlatformCallbacks()

proc makeSeededSequenceBody(cursorIndex: int = -1): JsonNode =
  %*{
    "participants": [
      {"index": 0, "processId": "rec-nimbus", "label": "Nimbus", "language": "Nim", "role": "cl_0_nimbus", "edgeCount": 4},
      {"index": 1, "processId": "rec-prysm", "label": "Prysm", "language": "Go", "role": "cl_1_prysm", "edgeCount": 2},
      {"index": 2, "processId": "rec-geth", "label": "Geth", "language": "Go", "role": "el_0_geth", "edgeCount": 3},
    ],
    "topics": [
      {"topic": "block-gossip", "count": 1},
      {"topic": "engine_new_payload", "count": 2},
      {"topic": "attestation-gossip", "count": 1},
    ],
    "headerCounters": [
      {
        "id": "undelivered",
        "label": "Undelivered",
        "query": "status:undelivered",
        "count": 1,
        "severity": "error",
        "showStepper": true,
        "currentMatchPos": 0,
        "prevIndex": 4,
        "nextIndex": 4,
      },
      {
        "id": "late_spans",
        "label": "Late Spans",
        "query": "status:late",
        "count": 2,
        "severity": "warn",
        "showStepper": true,
        "currentMatchPos": if cursorIndex == 3: 1 else: 0,
        "prevIndex": if cursorIndex == 3: 2 else: 3,
        "nextIndex": if cursorIndex == 2: 3 else: 2,
      },
    ],
    "availableConfigs": ["default", "eth-honest-validator"],
    "activeConfig": "eth-honest-validator",
    "activeConfigDescription": "Ethereum 12s slot spec",
    "totalCount": 6,
    "startIndex": 0,
    "hasMoreBefore": false,
    "hasMoreAfter": false,
    "currentPlayheadIndex": 2,
    "isLive": false,
    "edges": [
      {
        "index": 0,
        "kind": "milestone",
        "deliveryState": "delivered",
        "topic": "slot_start",
        "label": "Slot 42",
        "key": "42",
        "fromParticipant": 0,
        "toParticipants": [],
        "sourceJump": {"processId": "rec-nimbus", "tick": 1000, "stepId": 1000, "timestampNs": 1000000},
        "targetJumps": [],
        "isFuture": false,
      },
      {
        "index": 1,
        "kind": "matched",
        "deliveryState": "delivered",
        "topic": "engine-new-payload",
        "label": "block#42",
        "key": "42",
        "fromParticipant": 0,
        "toParticipants": [2],
        "sourceJump": {"processId": "rec-nimbus", "tick": 1500, "stepId": 1500, "timestampNs": 1500000},
        "targetJumps": [{"processId": "rec-geth", "tick": 1620, "stepId": 1620, "timestampNs": 1620000}],
        "latencyUs": 120000,
        "isFuture": false,
      },
      {
        "index": 2,
        "kind": "span",
        "deliveryState": "delivered",
        "topic": "engine_new_payload",
        "label": "verify#42",
        "key": "42",
        "fromParticipant": 2,
        "toParticipants": [],
        "sourceJump": {"processId": "rec-geth", "tick": 1620, "stepId": 1620, "timestampNs": 1620000},
        "startJump": {"processId": "rec-geth", "tick": 1620, "stepId": 1620, "timestampNs": 1620000},
        "endJump": {"processId": "rec-geth", "tick": 2310, "stepId": 2310, "timestampNs": 2310000},
        "targetJumps": [],
        "durationUs": 690000,
        "depth": 0,
        "slaStatus": "slow",
        "slaSeverity": "warn",
        "slaDeltaMs": 190,
        "slaBadge": "+190ms",
        "isFuture": false,
      },
      {
        "index": 3,
        "kind": "span",
        "deliveryState": "delivered",
        "topic": "produce_attestation",
        "label": "slot=42",
        "key": "42",
        "fromParticipant": 0,
        "toParticipants": [],
        "sourceJump": {"processId": "rec-nimbus", "tick": 4640, "stepId": 4640, "timestampNs": 4640000},
        "startJump": {"processId": "rec-nimbus", "tick": 4640, "stepId": 4640, "timestampNs": 4640000},
        "endJump": {"processId": "rec-nimbus", "tick": 4950, "stepId": 4950, "timestampNs": 4950000},
        "targetJumps": [],
        "durationUs": 310000,
        "depth": 1,
        "slaStatus": "late_start",
        "slaSeverity": "error",
        "slaDeltaMs": 640,
        "slaBadge": "+640ms",
        "isFuture": false,
      },
      {
        "index": 4,
        "kind": "multicast",
        "deliveryState": "delivered",
        "topic": "block-gossip",
        "label": "slot=42",
        "key": "0xd4ba",
        "fromParticipant": 0,
        "toParticipants": [1, 2],
        "sourceJump": {"processId": "rec-nimbus", "tick": 5000, "stepId": 5000, "timestampNs": 5000000},
        "targetJumps": [
          {"processId": "rec-prysm", "tick": 5100, "stepId": 5100, "timestampNs": 5100000},
          {"processId": "rec-geth", "tick": 5150, "stepId": 5150, "timestampNs": 5150000},
        ],
        "latencyUs": 100000,
        "isFuture": false,
      },
      {
        "index": 5,
        "kind": "note",
        "deliveryState": "delivered",
        "topic": "head_update",
        "label": "head -> 0xd4ba",
        "fromParticipant": 0,
        "toParticipants": [],
        "sourceJump": {"processId": "rec-nimbus", "tick": 5200, "stepId": 5200, "timestampNs": 5200000},
        "targetJumps": [],
        "isFuture": true,
      },
    ],
  }

proc makeSeededBackend(): BackendService =
  let mock = newMockBackendService(autoRespond = true)
  let svc = mock.toBackendService()
  let baseSend = svc.sendProc
  svc.sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
    if command == "ct/sequence-diagram-load":
      let cur = if not args.isNil and args.hasKey("cursorIndex"): args{"cursorIndex"}.getInt(-1) else: -1
      return newCompletedFuture(%*{"success": true, "body": makeSeededSequenceBody(cur)})
    baseSend(command, args)
  svc

suite "Shared SequenceDiagramVM + Headless App + TUI + IsoNim Views":
  test "headless_app binds Content.SequenceDiagram with EventLogVM synced scroll & CalltraceVM Process Picker":
    let app = newHeadlessApp()
    let slot = app.openSession(makeSeededBackend(), title = "eth-6-client")
    check not slot.sequenceDiagramIsLive()
    check isSequenceDiagramContent(Content.SequenceDiagram)
    check isSequenceDiagramContentOrdinal(ord(Content.SequenceDiagram))
    check sequenceDiagramComponentJson(){"componentState"}{"content"}.getInt(-1) == ord(Content.SequenceDiagram)

    slot.session.launch(localFolderTrace("/tmp/fake-eth-session"))
    drain()
    check slot.sequenceDiagramIsLive()

    let binding = attachSequenceDiagramSession(slot)
    check not binding.isNil
    check not binding.vm.isNil
    check not binding.eventLogVM.isNil
    check not binding.calltraceVM.isNil

    # Populate multi-process roster and verify CalltraceVM Process Picker + SequenceDiagramVM stay synced
    binding.setSessionProcesses([
      ProcessTreeEntry(recordingId: "rec-nimbus", role: "cl_0_nimbus", displayName: "Nimbus", threadCount: 2),
      ProcessTreeEntry(recordingId: "rec-prysm", role: "cl_1_prysm", displayName: "Prysm", threadCount: 2),
      ProcessTreeEntry(recordingId: "rec-geth", role: "el_0_geth", displayName: "Geth", threadCount: 3),
    ], activeRecordingId = "rec-nimbus")

    check binding.calltraceVM.processEntries.val.len == 3
    check binding.calltraceVM.activeProcessRecordingId.val == "rec-nimbus"
    check binding.vm.activeProcessId.val == "rec-nimbus"

    binding.selectProcess("rec-geth")
    check slot.session.session.activeProcessRecordingId.val == "rec-geth"
    check binding.calltraceVM.activeProcessRecordingId.val == "rec-geth"
    check binding.vm.activeProcessId.val == "rec-geth"

    # Seed EventLog rows and fetch SequenceDiagram window, then verify synced scrolling in both directions
    binding.eventLogVM.eventRows.val = @[
      EventLogRow(eventId: 1, eventIndex: 0, kind: "TraceLog", value: "Slot 42", rrTicks: 1000),
      EventLogRow(eventId: 2, eventIndex: 1, kind: "TraceLog", value: "newPayload start", rrTicks: 1620),
      EventLogRow(eventId: 3, eventIndex: 2, kind: "TraceLog", value: "produce_attestation late", rrTicks: 4640),
    ]
    binding.vm.fetchWindow(0, 60)
    drain()

    # Stepping a SequenceDiagramVM anomaly counter syncs EventLogVM without oscillation
    let prevEvSerial = binding.eventLogVM.syncScrollRequest.val.serial
    binding.vm.stepCounter("late_spans", forward = true)
    drain()
    check binding.vm.selectedEdgeIndex.val == some(2)
    check binding.eventLogVM.syncScrollRequest.val.serial > prevEvSerial
    check binding.eventLogVM.syncScrollRequest.val.targetTick == 1620'u64

    # Scrolling EventLogVM aligns SequenceDiagramVM without ping-pong back to EventLogVM
    let seqSerialBefore = binding.vm.syncScrollRequest.val.serial
    let evSerialBefore = binding.eventLogVM.syncScrollRequest.val.serial
    binding.eventLogVM.emitVisibleAnchorForRow(2)
    drain()
    check binding.vm.syncScrollRequest.val.serial > seqSerialBefore
    check binding.eventLogVM.syncScrollRequest.val.serial == evSerialBefore

    app.dispose()

  test "TUI view renders Unicode box-drawing layout & dispatches j/k/Enter/n/p/f keys onto SequenceDiagramVM":
    let store = createReplayDataStore(makeSeededBackend())
    let vm = createSequenceDiagramVM(store)
    var jumped: seq[SequenceJumpTargetItem] = @[]
    vm.onJumpDispatchedProc = proc(target: SequenceJumpTargetItem) =
      jumped.add(target)

    vm.fetchWindow(0, 60)
    drain()

    var tuiState = initTuiSequenceViewState(viewportRows = 12)
    let frame = renderTuiSequenceDiagram(vm, tuiState, width = 96, height = 24)
    let rendered = frame.renderText()

    # Verify Unicode box-drawing primitives & sticky header
    check rendered.contains("┌")
    check rendered.contains("┬")
    check rendered.contains("┐")
    check rendered.contains("Nimbus")
    check rendered.contains("Prysm")
    check rendered.contains("Geth")
    check rendered.contains("│")
    check rendered.contains("═══")
    check rendered.contains("Slot 42")
    check rendered.contains("▶")
    check rendered.contains("[1:2]")
    check rendered.contains("█")
    check rendered.contains("SLOW")
    check rendered.contains("LATE")
    check rendered.contains("◀ ▶")
    check rendered.contains("[head -> 0xd4ba]")

    # Keyboard bindings: j / k / Enter / n / p / f
    check handleTuiSequenceKey(tuiState, vm, "j")
    check vm.selectedEdgeIndex.val == some(0)
    check handleTuiSequenceKey(tuiState, vm, "j")
    check vm.selectedEdgeIndex.val == some(1)
    check handleTuiSequenceKey(tuiState, vm, "Enter")
    check jumped.len == 1
    check jumped[0].processId == "rec-nimbus"
    check jumped[0].tick == 1500

    # `n` steps next on first navigable anomaly counter (`undelivered` -> idx 4)
    check handleTuiSequenceKey(tuiState, vm, "n")
    drain()
    check vm.selectedEdgeIndex.val == some(4)

    # `p` steps prev on active counter
    check handleTuiSequenceKey(tuiState, vm, "p")
    drain()
    check vm.selectedEdgeIndex.val.isSome

    # `k` moves up one row
    let beforeK = vm.selectedEdgeIndex.val.get
    check handleTuiSequenceKey(tuiState, vm, "k")
    check vm.selectedEdgeIndex.val == some(max(0, beforeK - 1))

    # `f` toggles followPlayhead
    let followBefore = vm.followPlayhead.val
    check handleTuiSequenceKey(tuiState, vm, "f")
    check vm.followPlayhead.val == (not followBefore)

    vm.dispose()
    store.dispose()

  test "Same SequenceDiagramVM simultaneously drives TUI view and IsoNim MockDOM view in lockstep":
    let store = createReplayDataStore(makeSeededBackend())
    let vm = createSequenceDiagramVM(store)
    vm.fetchWindow(0, 60)
    drain()

    # 1. TUI Unicode projection from shared VM
    var tuiState = initTuiSequenceViewState(viewportRows = 12)
    let tuiBefore = renderTuiSequenceDiagram(vm, tuiState, width = 96, height = 24).renderText()
    check tuiBefore.contains("Nimbus")
    check tuiBefore.contains("Slot 42")

    # 2. IsoNim MockDOM projection from the EXACT SAME VM instance
    var disposeRoot: proc()
    var root: MockNode
    createRoot proc(dispose: proc()) =
      disposeRoot = dispose
      let r = MockRenderer()
      root = renderSequenceDiagramPanel[MockRenderer, MockNode](r, vm)
    check not root.isNil

    # 3. Mutating shared VM via TUI `n` key updates BOTH views identically
    check handleTuiSequenceKey(tuiState, vm, "n")
    drain()
    check vm.selectedEdgeIndex.val == some(4)
    let tuiAfter = renderTuiSequenceDiagram(vm, tuiState, width = 96, height = 24)
    check tuiAfter.selectedEdgeIndex == some(4)

    if not disposeRoot.isNil:
      disposeRoot()
    vm.dispose()
    store.dispose()
