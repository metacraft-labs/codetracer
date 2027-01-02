## Unit & integration tests for `sdk/headless_vm_rpc.nim`.
##
## Proves that all 13 canonical `vm/*` JSON-RPC methods route strictly through
## the shared headless ViewModels (`DebuggerSession`, `SessionViewModel`,
## `SequenceDiagramVM`, `EventLogVM`, `CalltraceVM`, `StateVM`, `FlowVM`,
## `OriginChainVM`, `DebugControlsVM`) with ZERO bypassed ViewModel logic.

import std/[json, options, strutils, tables, unittest]

import isonim/core/[async_compat, signals]

import ../../backend/[backend_service, mock_backend]
import ../../store/types
import ../../sdk/[debugger_session, headless_vm_rpc]
import ../../viewmodels/[flow_vm, origin_chain_types]

proc drain() =
  drainPlatformCallbacks()

proc makeTestBackend(tracePath: string; params: JsonNode): BackendService =
  let mock = newMockBackendService(autoRespond = true)
  let svc = mock.toBackendService()
  let baseSend = svc.sendProc
  svc.sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
    case command
    of "ct/sequence-diagram-load":
      let startIdx = if not args.isNil: args{"startIndex"}.getInt(0) else: 0
      return newCompletedFuture(%*{
        "success": true,
        "body": {
          "participants": [
            {"index": 0, "processId": "rec-api", "label": "API", "language": "Python", "role": "api", "edgeCount": 2},
            {"index": 1, "processId": "rec-worker", "label": "Worker", "language": "Rust", "role": "worker", "edgeCount": 2},
          ],
          "topics": [{"topic": "job-queue", "count": 2}],
          "headerCounters": [
            {
              "id": "undelivered",
              "label": "Undelivered",
              "query": "status:undelivered",
              "count": 1,
              "severity": "error",
              "showStepper": true,
              "currentMatchPos": 0,
              "prevIndex": 1,
              "nextIndex": 1,
            },
          ],
          "availableConfigs": ["default", "jobs"],
          "activeConfig": "jobs",
          "totalCount": 2,
          "startIndex": startIdx,
          "hasMoreBefore": false,
          "hasMoreAfter": false,
          "currentPlayheadIndex": 0,
          "isLive": false,
          "edges": [
            {
              "index": 0,
              "kind": "matched",
              "deliveryState": "delivered",
              "topic": "job-queue",
              "label": "job#1",
              "key": "1",
              "fromParticipant": 0,
              "toParticipants": [1],
              "sourceJump": {"processId": "rec-api", "tick": 100, "stepId": 100, "timestampNs": 100000},
              "targetJumps": [{"processId": "rec-worker", "tick": 140, "stepId": 140, "timestampNs": 140000}],
              "latencyUs": 40000,
              "isFuture": false,
            },
            {
              "index": 1,
              "kind": "unmatched",
              "deliveryState": "undelivered",
              "topic": "job-queue",
              "label": "job#2",
              "key": "2",
              "fromParticipant": 0,
              "toParticipants": [],
              "sourceJump": {"processId": "rec-api", "tick": 250, "stepId": 250, "timestampNs": 250000},
              "targetJumps": [],
              "slaStatus": "late_start",
              "slaSeverity": "error",
              "slaBadge": "+500ms late",
              "isFuture": false,
            },
          ],
        },
      })
    of "ct/event-load":
      let q = if not args.isNil: args{"search"}.getStr("").toLowerAscii() else: ""
      let rows = @[
        %*{
          "eventId": 10, "eventIndex": 0, "kindId": 1, "kind": "TraceLog",
          # `kind` is read as the numeric EventLogKind; the word a pane shows
          # comes from `semanticKind`. The three chronology fields are the
          # row's own, and are what `vm/chronology` has to pass on.
          "semanticKind": "TraceLog",
          "category": "http", "importance": "high_level", "schemaId": "http",
          "file": "api.py", "line": 12, "value": "enqueued job#1",
          "directLocationRRTicks": 100,
        },
        %*{
          "eventId": 11, "eventIndex": 1, "kindId": 1, "kind": "TraceLog",
          "file": "api.py", "line": 28, "value": "dropped job#2 timeout",
          "directLocationRRTicks": 250,
        },
      ]
      var matched = newJArray()
      for r in rows:
        if q.len == 0 or r{"value"}.getStr("").toLowerAscii().contains(q):
          matched.add(r)
      return newCompletedFuture(%*{
        "success": true,
        "body": {
          "events": matched,
          "totalEvents": matched.len,
          "recordsTotal": rows.len,
          "recordsFiltered": matched.len,
        },
      })
    of "ct/load-history":
      return newCompletedFuture(%*{
        "success": true,
        "body": {
          "results": [
            {"location": {"rrTicks": 100}, "value": "1"},
            {"location": {"rrTicks": 250}, "value": "2"},
          ],
        },
      })
    else:
      return baseSend(command, args)
  svc

suite "Headless ViewModel RPC Host (headless_vm_rpc)":
  test "executes all 13 canonical vm/* methods exclusively through shared headless ViewModels":
    let host = newVmRpcHost(factory = makeTestBackend)

    # 1. vm/open-session
    let openResp = host.handleJsonRpc(%*{
      "jsonrpc": "2.0",
      "id": 1,
      "method": "vm/open-session",
      "params": {
        "sessionPath": "/tmp/demo-session",
        "processes": [
          {"recordingId": "rec-api", "role": "api", "displayName": "API Server", "threadCount": 1},
          {"recordingId": "rec-worker", "role": "worker", "displayName": "Worker", "threadCount": 2},
        ],
      },
    })
    check openResp.hasKey("result")
    let sid = openResp["result"]{"sessionId"}.getStr("")
    check sid.len > 0
    check openResp["result"]{"processes"}.len == 2
    check openResp["result"]{"activeProcessId"}.getStr("") == "rec-api"
    check openResp["result"]{"syncScrollEnabled"}.getBool(false) == true

    # Seed store locals/flow/origin/events for deterministic ViewModel assertions
    let entry = host.sessions[sid]
    let session = entry.debugger.session
    session.store.locals.locals.val = @[
      Variable(name: "job_id", value: "2", tooltip: "int"),
    ]
    session.flowVM.setSteps(@[
      FlowStepEntry(step: 1, location: "api.py:12", line: 12, expression: "job_id",
                    beforeValue: "1", afterValue: "2"),
    ])
    session.eventLogVM.eventRows.val = @[
      # The same three labels as the mock's first row: `ct/event-load` is sent
      # while these panes are driven, and its answer replaces this list, so the
      # expectation below must hold for either.
      EventLogRow(eventId: 10, eventIndex: 0, kind: "TraceLog", file: "api.py", line: 12,
                  value: "enqueued job#1", rrTicks: 100,
                  category: ccHttp, importance: eiHighLevel, schemaId: "http"),
      EventLogRow(eventId: 11, eventIndex: 1, kind: "TraceLog", file: "api.py", line: 28,
                  value: "dropped job#2 timeout", rrTicks: 250),
    ]

    # 2. vm/select-process
    let selResp = host.dispatch("vm/select-process", %{
      "sessionId": %sid,
      "role": %"worker",
    })
    check selResp{"ok"}.getBool(false)
    check selResp["result"]{"activeProcessId"}.getStr("") == "rec-worker"
    check selResp["result"]{"calltraceActiveProcessId"}.getStr("") == "rec-worker"
    check selResp["result"]{"sequenceActiveProcessId"}.getStr("") == "rec-worker"

    # 3. vm/sequence-diagram
    let seqResp = host.dispatch("vm/sequence-diagram", %{
      "sessionId": %sid,
      "start": %0,
      "count": %20,
      "includeMermaid": %true,
    })
    check seqResp{"ok"}.getBool(false)
    check seqResp["result"]{"totalCount"}.getInt(0) == 2
    check seqResp["result"]{"edges"}.len == 2
    check seqResp["result"]{"headerCounters"}.len == 1
    check seqResp["result"]{"mermaid"}.getStr("").contains("sequenceDiagram")

    # 4. vm/sequence-jump-match (counter quick-jump + EventLog synced scroll!)
    let jumpResp = host.dispatch("vm/sequence-jump-match", %{
      "sessionId": %sid,
      "counterId": %"undelivered",
      "direction": %"next",
    })
    check jumpResp{"ok"}.getBool(false)
    check jumpResp["result"]{"selectedEdgeIndex"}.getInt(-1) == 1
    check jumpResp["result"]{"matchedEdge"}{"label"}.getStr("") == "job#2"
    check jumpResp["result"]{"eventLogSyncScroll"}{"targetTick"}.getInt(0) == 250

    # 5. vm/chronology
    let chronResp = host.dispatch("vm/chronology", %{
      "sessionId": %sid,
      "preset": %"high_level",
      "start": %0,
      "count": %10,
    })
    check chronResp{"ok"}.getBool(false)
    check chronResp["result"]{"items"}.len == 2

    # A row is labelled by its OWN category, importance and schema, under the
    # names the replay server uses for them, so the Python API reads the same
    # labels on this transport as on the daemon one instead of inventing them.
    let firstRow = chronResp["result"]{"items"}[0]
    check firstRow{"category"}.getStr("") == "http"
    check firstRow{"importance"}.getStr("") == "high_level"
    check firstRow{"schemaId"}.getStr("") == "http"
    # And the kind is still its own field beside them.
    check firstRow{"kind"}.getStr("") == "TraceLog"

    # A lean preset answers from its own ViewModel: a search in the
    # transactions preset leaves the full Event Log's alone. That preset comes
    # from a table the host registers, so a host that forgot to would answer
    # from the Event Log and fail here.
    let txResp = host.dispatch("vm/chronology", %{
      "sessionId": %sid,
      "preset": %"transactions",
      "search": %"executeBatch",
    })
    check txResp{"ok"}.getBool(false)
    check txResp["result"]{"searchQuery"}.getStr("") == "executeBatch"
    let fullResp = host.dispatch("vm/chronology", %{
      "sessionId": %sid,
      "preset": %"high_level",
    })
    check fullResp["result"]{"searchQuery"}.getStr("") == ""

    # 6. vm/search-event-log
    let searchResp = host.dispatch("vm/search-event-log", %{
      "sessionId": %sid,
      "query": %"dropped",
      "emitAnchorRow": %0,
    })
    check searchResp{"ok"}.getBool(false)
    check searchResp["result"]{"searchQuery"}.getStr("") == "dropped"

    # 7. vm/toggle-sync-scroll
    let syncOff = host.dispatch("vm/toggle-sync-scroll", %{
      "sessionId": %sid,
      "enabled": %false,
    })
    check syncOff{"ok"}.getBool(false)
    check syncOff["result"]{"syncScrollEnabled"}.getBool(true) == false
    check syncOff["result"]{"sequenceDiagramSyncEnabled"}.getBool(true) == false
    check syncOff["result"]{"eventLogSyncEnabled"}.getBool(true) == false

    let syncToggle = host.dispatch("vm/toggle-sync-scroll", %{"sessionId": %sid})
    check syncToggle["result"]{"syncScrollEnabled"}.getBool(false) == true

    # 8. vm/calltrace
    let ctResp = host.dispatch("vm/calltrace", %{"sessionId": %sid})
    check ctResp{"ok"}.getBool(false)
    check ctResp["result"]{"activeProcessId"}.getStr("") == "rec-worker"
    check ctResp["result"]{"processes"}.len == 2

    # 9. vm/locals (with watch & value history via StateVM)
    let localsResp = host.dispatch("vm/locals", %{
      "sessionId": %sid,
      "addWatch": %"job_id",
      "historyVar": %"job_id",
    })
    check localsResp{"ok"}.getBool(false)
    check localsResp["result"]{"locals"}.len == 1
    check localsResp["result"]{"watches"}.len == 1
    check localsResp["result"]{"history"}.len == 2

    # 10. vm/flow
    let flowResp = host.dispatch("vm/flow", %{"sessionId": %sid})
    check flowResp{"ok"}.getBool(false)
    check flowResp["result"]{"steps"}.len == 1
    check flowResp["result"]{"steps"}[0]{"afterValue"}.getStr("") == "2"

    # 11. vm/origin
    let originResp = host.dispatch("vm/origin", %{
      "sessionId": %sid,
      "expression": %"job_id",
    })
    check originResp{"ok"}.getBool(false)
    check originResp["result"]{"expression"}.getStr("") == "job_id"

    # 12. vm/navigate
    let navResp = host.dispatch("vm/navigate", %{
      "sessionId": %sid,
      "action": %"step_over",
    })
    check navResp{"ok"}.getBool(false)
    check navResp["result"]{"action"}.getStr("") == "step_over"

    # 13. vm/close-session
    let closeResp = host.dispatch("vm/close-session", %{"sessionId": %sid})
    check closeResp{"ok"}.getBool(false)
    check closeResp["result"]{"closed"}.getBool(false) == true
    check host.sessions.len == 0

    # Verify every single panel ViewModel was actually exercised (zero bypass!)
    check host.vmHits.getOrDefault("DebuggerSession", 0) >= 2
    check host.vmHits.getOrDefault("SessionViewModel", 0) >= 3
    check host.vmHits.getOrDefault("SequenceDiagramVM", 0) >= 3
    check host.vmHits.getOrDefault("EventLogVM", 0) >= 2
    check host.vmHits.getOrDefault("CalltraceVM", 0) >= 3
    check host.vmHits.getOrDefault("StateVM", 0) >= 1
    check host.vmHits.getOrDefault("FlowVM", 0) >= 1
    check host.vmHits.getOrDefault("OriginChainVM", 0) >= 1
    check host.vmHits.getOrDefault("DebugControlsVM", 0) >= 1

  test "returns JSON-RPC error for unknown method or unknown sessionId":
    let host = newVmRpcHost(factory = makeTestBackend)
    let unknownMethod = host.handleJsonRpc(%*{
      "jsonrpc": "2.0",
      "id": 99,
      "method": "vm/does-not-exist",
      "params": {},
    })
    check unknownMethod.hasKey("error")
    check unknownMethod["error"]{"code"}.getInt(0) == -32601

    let unknownSid = host.dispatch("vm/sequence-diagram", %{"sessionId": %"missing-id"})
    check not unknownSid{"ok"}.getBool(true)
    check unknownSid["error"]{"code"}.getInt(0) == -32004
