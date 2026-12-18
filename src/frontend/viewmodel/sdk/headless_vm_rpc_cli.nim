## sdk/headless_vm_rpc_cli.nim
##
## Native CLI stdio JSON-RPC 2.0 host entry point wrapping `headless_vm_rpc.nim`.
##
## Reads newline-delimited JSON-RPC 2.0 requests from stdin and writes one
## JSON-RPC 2.0 response per line to stdout, routing every `vm/*` method
## exclusively through `DebuggerSession` -> `SessionViewModel` -> shared
## headless ViewModels (`SequenceDiagramVM`, `EventLogVM`, `CalltraceVM`,
## `FlowVM`, `StateVM`, `OriginChainVM`, `DebugControlsVM`).
##
## Modes:
##   --mock-demo   Runs with a deterministic in-memory `MockBackendService`
##                 seeded with multi-process Ethereum CL/EL participants,
##                 1:1 + 1:N + milestone + SLA-annotated activation spans +
##                 event log + calltrace + locals + origin chain fixtures
##                 so Python/MCP integration tests verify the real compiled
##                 Nim ViewModel host end-to-end without spawning db-backend.

import std/[json, os, strutils]

import isonim/core/async_compat
import ../backend/[backend_service, mock_backend]
import ../store/types
import ./headless_vm_rpc

proc buildDemoSequenceResponse(args: JsonNode): JsonNode =
  let startIdx = if not args.isNil: args{"startIndex"}.getInt(0) else: 0
  let count = if not args.isNil: args{"count"}.getInt(60) else: 60
  let cursor = if not args.isNil and args.hasKey("cursorIndex"): args{"cursorIndex"}.getInt(-1) else: -1
  let cfg = if not args.isNil: args{"config"}.getStr("") else: ""
  let q = if not args.isNil: args{"search"}.getStr("").toLowerAscii() else: ""

  let allEdges = @[
    %*{
      "index": 0,
      "kind": "milestone",
      "deliveryState": "delivered",
      "topic": "slot_start",
      "label": "Slot 42",
      "key": "42",
      "detail": "slot=42",
      "fromParticipant": 0,
      "toParticipants": [],
      "sourceJump": {"processId": "rec-cl-nimbus", "tick": 1000, "stepId": 1000, "timestampNs": 1000000000},
      "targetJumps": [],
      "isFuture": false,
    },
    %*{
      "index": 1,
      "kind": "multicast",
      "deliveryState": "delivered",
      "topic": "block-gossip",
      "label": "slot=42 block=0xd4ba",
      "key": "0xd4ba",
      "detail": "gossipsub 1:2",
      "fromParticipant": 0,
      "toParticipants": [1, 2],
      "sourceJump": {"processId": "rec-cl-nimbus", "tick": 2000, "stepId": 2000, "timestampNs": 2000000000},
      "targetJumps": [
        {"processId": "rec-cl-prysm", "tick": 2150, "stepId": 2150, "timestampNs": 2150000000},
        {"processId": "rec-el-geth", "tick": 2200, "stepId": 2200, "timestampNs": 2200000000},
      ],
      "latencyUs": 150000,
      "isFuture": false,
    },
    %*{
      "index": 2,
      "kind": "span",
      "deliveryState": "delivered",
      "topic": "engine_new_payload",
      "label": "block#42",
      "key": "42",
      "detail": "Engine API newPayload",
      "fromParticipant": 2,
      "toParticipants": [],
      "sourceJump": {"processId": "rec-el-geth", "tick": 3000, "stepId": 3000, "timestampNs": 3000000000},
      "startJump": {"processId": "rec-el-geth", "tick": 3000, "stepId": 3000, "timestampNs": 3000000000},
      "endJump": {"processId": "rec-el-geth", "tick": 3690, "stepId": 3690, "timestampNs": 3690000000},
      "targetJumps": [],
      "durationUs": 690000,
      "depth": 0,
      "slaStatus": "slow",
      "slaSeverity": "warn",
      "slaDeltaMs": 190,
      "slaBadge": "+190ms slow",
      "slaColor": "#d29922",
      "isFuture": false,
    },
    %*{
      "index": 3,
      "kind": "unmatched",
      "deliveryState": "undelivered",
      "topic": "attestation-gossip",
      "label": "slot=42 att#7",
      "key": "att#7",
      "detail": "missing receiver cl_1_prysm",
      "fromParticipant": 0,
      "toParticipants": [],
      "sourceJump": {"processId": "rec-cl-nimbus", "tick": 4500, "stepId": 4500, "timestampNs": 4500000000},
      "targetJumps": [],
      "slaStatus": "late_start",
      "slaSeverity": "error",
      "slaDeltaMs": 640,
      "slaBadge": "+640ms late",
      "slaColor": "#f85149",
      "isFuture": false,
    },
  ]

  var filtered = newSeq[JsonNode]()
  for e in allEdges:
    if q.len == 0 or
       e{"topic"}.getStr("").toLowerAscii().contains(q) or
       e{"label"}.getStr("").toLowerAscii().contains(q) or
       e{"slaStatus"}.getStr("").toLowerAscii().contains(q) or
       e{"deliveryState"}.getStr("").toLowerAscii().contains(q):
      filtered.add(e)

  var sliced = newJArray()
  let stopIdx = min(filtered.len, startIdx + max(1, count))
  if startIdx < filtered.len:
    for i in startIdx ..< stopIdx:
      sliced.add(filtered[i])

  let slowNext = if cursor == 2: 2 else: 2
  let undelNext = 3
  %*{
    "participants": [
      {"index": 0, "processId": "rec-cl-nimbus", "label": "Nimbus", "language": "Nim", "role": "cl_0_nimbus", "edgeCount": 3},
      {"index": 1, "processId": "rec-cl-prysm", "label": "Prysm", "language": "Go", "role": "cl_1_prysm", "edgeCount": 1},
      {"index": 2, "processId": "rec-el-geth", "label": "Geth", "language": "Go", "role": "el_0_geth", "edgeCount": 2},
    ],
    "topics": [
      {"topic": "block-gossip", "count": 1},
      {"topic": "engine_new_payload", "count": 1},
      {"topic": "attestation-gossip", "count": 1},
    ],
    "headerCounters": [
      {
        "id": "undelivered",
        "label": "Undelivered",
        "query": "undelivered",
        "count": 1,
        "severity": "error",
        "showStepper": true,
        "currentMatchPos": if cursor == 3: 0 else: 0,
        "prevIndex": undelNext,
        "nextIndex": undelNext,
      },
      {
        "id": "slow_new_payload",
        "label": "Slow NewPayload",
        "query": "slow",
        "count": 1,
        "severity": "warn",
        "showStepper": true,
        "currentMatchPos": 0,
        "prevIndex": slowNext,
        "nextIndex": slowNext,
      },
    ],
    "availableConfigs": ["default", "eth-honest-validator"],
    "activeConfig": if cfg.len > 0: cfg else: "eth-honest-validator",
    "activeConfigDescription": "Ethereum Honest Validator 12s slot SLA",
    "totalCount": filtered.len,
    "startIndex": startIdx,
    "hasMoreBefore": startIdx > 0,
    "hasMoreAfter": stopIdx < filtered.len,
    "currentPlayheadIndex": 2,
    "isLive": false,
    "edges": sliced,
  }

proc createMockDemoBackend(tracePath: string; params: JsonNode): BackendService =
  let mock = newMockBackendService(autoRespond = true)
  let svc = mock.toBackendService()
  let baseSend = svc.sendProc
  svc.sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
    case command
    of "ct/sequence-diagram-load":
      return newCompletedFuture(%*{"success": true, "body": buildDemoSequenceResponse(args)})
    of "ct/event-load":
      let q = if not args.isNil: args{"search"}.getStr("").toLowerAscii() else: ""
      let allEvents = @[
        %*{
          "eventId": 1, "eventIndex": 0, "kindId": 1, "kind": "TraceLog",
          "highLevelPath": "beacon_node.nim", "highLevelLine": 42,
          "content": "Slot 42 start",
          "directLocationRRTicks": 1000,
        },
        %*{
          "eventId": 2, "eventIndex": 1, "kindId": 1, "kind": "TraceLog",
          "highLevelPath": "engine_api.go", "highLevelLine": 118,
          "content": "engine_newPayload slow 690ms",
          "directLocationRRTicks": 3000,
        },
        %*{
          "eventId": 3, "eventIndex": 2, "kindId": 1, "kind": "TraceLog",
          "highLevelPath": "gossip.nim", "highLevelLine": 205,
          "content": "attestation-gossip undelivered att#7",
          "directLocationRRTicks": 4500,
        },
      ]
      var outArr = newJArray()
      for ev in allEvents:
        if q.len == 0 or ev{"content"}.getStr("").toLowerAscii().contains(q):
          outArr.add(ev)
      return newCompletedFuture(%*{
        "success": true,
        "body": {
          "events": outArr,
          "totalEvents": outArr.len,
          "recordsTotal": allEvents.len,
          "recordsFiltered": outArr.len,
        },
      })
    of "ct/load-calltrace":
      return newCompletedFuture(%*{
        "success": true,
        "body": {
          "startLineIndex": 0,
          "totalCallsCount": 2,
          "lines": [
            {"index": 0, "depth": 0, "name": "proposeBlock", "displayName": "proposeBlock", "rrTicks": 1000, "file": "beacon_node.nim", "line": 42},
            {"index": 1, "depth": 1, "name": "engineNewPayload", "displayName": "engineNewPayload", "rrTicks": 3000, "file": "engine_api.go", "line": 118},
          ],
        },
      })
    of "ct/load-history":
      return newCompletedFuture(%*{
        "success": true,
        "body": {
          "results": [
            {"location": {"rrTicks": 1000}, "value": "41"},
            {"location": {"rrTicks": 3000}, "value": "42"},
          ],
        },
      })
    else:
      return baseSend(command, args)
  svc

when isMainModule:
  var mockDemo = false
  for arg in commandLineParams():
    if arg == "--mock-demo":
      mockDemo = true
  let host = newVmRpcHost(
    factory = (if mockDemo: createMockDemoBackend else: createMockDemoBackend)
  )
  var line = ""
  while stdin.readLine(line):
    let trimmed = line.strip()
    if trimmed.len == 0:
      continue
    try:
      let req = parseJson(trimmed)
      let resp = host.handleJsonRpc(req)
      stdout.writeLine($resp)
      stdout.flushFile()
    except CatchableError as e:
      let errObj = %*{
        "jsonrpc": "2.0",
        "id": newJNull(),
        "error": {"code": -32700, "message": "Parse error: " & e.msg},
      }
      stdout.writeLine($errObj)
      stdout.flushFile()
