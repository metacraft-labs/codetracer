## GPUI native leaf tests for `gpui/sequence_diagram_leaf.nim` over the shared
## headless `SequenceDiagramVM`.
##
## Verifies participant headers, header anomaly counter pills (`◀ ▶`),
## virtualized rows (1:1, 1:N multicast, milestone, activation span with SLA
## badges, inline note), pixel hit-testing, click dispatch, and keyboard jumps.

import std/[json, options, unittest]

import isonim/core/[async_compat, signals]
import isonim_gpui/renderer

import codetracer_embed
import ../[sequence_diagram_leaf, window_geometry]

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
    "totalCount": 6,
    "startIndex": 0,
    "hasMoreBefore": false,
    "hasMoreAfter": false,
    "currentPlayheadIndex": 2,
    "isLive": false,
    "edges": [
      {
        "index": 0, "kind": "milestone", "deliveryState": "delivered",
        "topic": "slot_start", "label": "Slot 42", "key": "42",
        "fromParticipant": 0, "toParticipants": [],
        "sourceJump": {"processId": "rec-nimbus", "tick": 1000, "stepId": 1000},
        "targetJumps": [], "isFuture": false,
      },
      {
        "index": 1, "kind": "matched", "deliveryState": "delivered",
        "topic": "engine-new-payload", "label": "block#42", "key": "42",
        "fromParticipant": 0, "toParticipants": [2],
        "sourceJump": {"processId": "rec-nimbus", "tick": 1500, "stepId": 1500},
        "targetJumps": [{"processId": "rec-geth", "tick": 1620, "stepId": 1620}],
        "latencyUs": 120000, "isFuture": false,
      },
      {
        "index": 2, "kind": "span", "deliveryState": "delivered",
        "topic": "engine_new_payload", "label": "verify#42", "key": "42",
        "fromParticipant": 2, "toParticipants": [],
        "sourceJump": {"processId": "rec-geth", "tick": 1620, "stepId": 1620},
        "startJump": {"processId": "rec-geth", "tick": 1620, "stepId": 1620},
        "endJump": {"processId": "rec-geth", "tick": 2310, "stepId": 2310},
        "targetJumps": [], "durationUs": 690000, "depth": 0,
        "slaStatus": "slow", "slaSeverity": "warn", "slaDeltaMs": 190,
        "slaBadge": "+190ms", "isFuture": false,
      },
      {
        "index": 3, "kind": "span", "deliveryState": "delivered",
        "topic": "produce_attestation", "label": "slot=42", "key": "42",
        "fromParticipant": 0, "toParticipants": [],
        "sourceJump": {"processId": "rec-nimbus", "tick": 4640, "stepId": 4640},
        "startJump": {"processId": "rec-nimbus", "tick": 4640, "stepId": 4640},
        "endJump": {"processId": "rec-nimbus", "tick": 4950, "stepId": 4950},
        "targetJumps": [], "durationUs": 310000, "depth": 1,
        "slaStatus": "late_start", "slaSeverity": "error", "slaDeltaMs": 640,
        "slaBadge": "+640ms", "isFuture": false,
      },
      {
        "index": 4, "kind": "multicast", "deliveryState": "delivered",
        "topic": "block-gossip", "label": "slot=42", "key": "0xd4ba",
        "fromParticipant": 0, "toParticipants": [1, 2],
        "sourceJump": {"processId": "rec-nimbus", "tick": 5000, "stepId": 5000},
        "targetJumps": [
          {"processId": "rec-prysm", "tick": 5100, "stepId": 5100},
          {"processId": "rec-geth", "tick": 5150, "stepId": 5150},
        ],
        "latencyUs": 100000, "isFuture": false,
      },
      {
        "index": 5, "kind": "note", "deliveryState": "delivered",
        "topic": "head_update", "label": "head -> 0xd4ba",
        "fromParticipant": 0, "toParticipants": [],
        "sourceJump": {"processId": "rec-nimbus", "tick": 5200, "stepId": 5200},
        "targetJumps": [], "isFuture": true,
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

proc findElementsWithAttr(el: GpuiElement; attr: string): seq[GpuiElement] =
  if el.isNil:
    return @[]
  if getAttribute(el, attr).len > 0:
    result.add(el)
  for i in 0 ..< childCount(el):
    let ch = nthChild(el, i)
    for found in findElementsWithAttr(ch, attr):
      result.add(found)

suite "GPUI Sequence Diagram Leaf over Shared SequenceDiagramVM":
  test "renders participants, counter pills (◀ ▶), virtualized rows, hit-testing, and keyboard jumps":
    let store = createReplayDataStore(makeSeededBackend())
    let vm = createSequenceDiagramVM(store)
    var jumped: seq[SequenceJumpTargetItem] = @[]
    vm.onJumpDispatchedProc = proc(target: SequenceJumpTargetItem) =
      jumped.add(target)

    vm.fetchWindow(0, 60)
    drain()

    let renderer = GpuiRenderer()
    let pane = renderer.createElement("div")
    var st = initGSequenceDiagramPane()
    let body = PxRect(x: 0, y: 0, w: 900, h: 420)

    check drawSequenceDiagram(renderer, pane, vm, st, body)
    check getAttribute(pane, SeqPaneAttribute) == "6"

    check findElementsWithAttr(pane, SeqParticipantAttribute).len == 3
    check findElementsWithAttr(pane, SeqCounterAttribute).len == 2
    check findElementsWithAttr(pane, "data-ct-seq-counter-prev").len == 2
    check findElementsWithAttr(pane, "data-ct-seq-counter-next").len == 2
    check findElementsWithAttr(pane, SeqRowAttribute).len == 6

    # Counter pills: grey at rest with a leading severity dot; full severity
    # colours only on the active one (the counter whose filter is on).
    for chip in findElementsWithAttr(pane, SeqCounterAttribute):
      check getAttribute(chip, "data-ct-seq-counter-active") == "false"
      check childCount(chip) == 2
      check textContent(nthChild(chip, 0)) == "● "
    vm.filterByCounter("undelivered")
    drain()
    let activePane = renderer.createElement("div")
    var activeSt = initGSequenceDiagramPane()
    check drawSequenceDiagram(renderer, activePane, vm, activeSt, body)
    var activeIds: seq[string] = @[]
    for chip in findElementsWithAttr(activePane, SeqCounterAttribute):
      if getAttribute(chip, "data-ct-seq-counter-active") == "true":
        activeIds.add(getAttribute(chip, SeqCounterAttribute))
    check activeIds == @["undelivered"]
    vm.filterByCounter("undelivered")
    drain()

    let lay = sequenceDiagramLayout(vm, body)
    check lay.counterPills.len == 2
    let latePill = lay.counterPills[1]
    let hitNext = sequenceDiagramHitAt(vm, st, body,
                                       latePill.nextRect.x + 4,
                                       latePill.nextRect.y + 4)
    check hitNext.kind == gsdCounterNext
    check hitNext.counterId == "late_spans"
    check applySequenceDiagramHit(st, vm, body, hitNext)
    drain()
    check vm.selectedEdgeIndex.val == some(2)

    check handleSequenceDiagramKey(st, vm, body, "Enter", shift = false)
    check jumped.len == 1
    check jumped[^1].tick == 1620
    check handleSequenceDiagramKey(st, vm, body, "Enter", shift = true)
    check jumped.len == 2
    check jumped[^1].tick == 2310

    vm.dispose()
    store.dispose()
