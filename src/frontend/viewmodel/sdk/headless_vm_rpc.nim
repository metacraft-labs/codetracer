## sdk/headless_vm_rpc.nim
##
## Transport-agnostic Headless ViewModel JSON-RPC host for CodeTracer's
## Agentic Python API and MCP server.
##
## Architectural invariant:
##   Every agentic query and navigation action hits **ONLY** the shared
##   headless ViewModels (`DebuggerSession` -> `SessionViewModel` ->
##   `ReplayDataStore` + `SequenceDiagramVM` / `EventLogVM` / `CalltraceVM` /
##   `FlowVM` / `StateVM` / `OriginChainVM` / `DebugControlsVM` / `TimelineVM`).
##   This host NEVER bypasses ViewModels to talk directly to raw `db-backend`
##   DAP or duplicate windowing, filtering, anomaly stepping, or synced-scroll
##   logic.
##
## Supported methods:
##   - `vm/open-session`
##   - `vm/select-process`
##   - `vm/sequence-diagram`
##   - `vm/sequence-jump-match`
##   - `vm/chronology`
##   - `vm/search-event-log`
##   - `vm/toggle-sync-scroll`
##   - `vm/calltrace`
##   - `vm/locals`
##   - `vm/flow`
##   - `vm/origin`
##   - `vm/navigate`
##   - `vm/close-session`
##
## Compiles natively on C (and JS) with zero DOM, zero `std/osproc`, and zero
## renderer dependencies.

import std/[json, options, strutils, tables]

import isonim/core/[signals, computation, async_compat]

import ../backend/backend_service
import ../session_vm
import ../viewport
import ../store/[replay_data_store, types]
import ../viewmodels/[
  sequence_diagram_vm,
  event_log_vm,
  calltrace_vm,
  flow_vm,
  state_vm,
  origin_chain_vm,
  origin_chain_types,
  debug_controls_vm,
  timeline_vm,
]
# This host answers for the desktop's Event Log, so it registers the same typed
# tables the desktop does.
import ../viewmodels/transactions_chronology
import ./debugger_session
import ./trace_source

const
  VmRpcDefaultPageCount* = 60
  VmRpcMaxPageCount* = 200

type
  VmRpcBackendFactory* = proc(tracePath: string; params: JsonNode): BackendService
    ## Injectable factory supplying a `BackendService` for `vm/open-session`.

  VmRpcSessionEntry* = ref object
    sessionId*: string
    tracePath*: string
    debugger*: DebuggerSession
    originVM*: OriginChainVM

  VmRpcHost* = ref object
    sessions*: Table[string, VmRpcSessionEntry]
    backendFactory*: VmRpcBackendFactory
    nextSessionSeq: int
    dispatchCount*: int
      ## Total RPC calls dispatched through this host.
    vmHits*: Table[string, int]
      ## Per-ViewModel hit counter proving calls execute strictly through VMs.

proc newVmRpcHost*(factory: VmRpcBackendFactory = nil): VmRpcHost =
  VmRpcHost(
    sessions: initTable[string, VmRpcSessionEntry](),
    backendFactory: factory,
    nextSessionSeq: 0,
    dispatchCount: 0,
    vmHits: initTable[string, int](),
  )

proc noteVmHit(host: VmRpcHost; vmName: string) =
  host.vmHits[vmName] = host.vmHits.getOrDefault(vmName, 0) + 1

proc okEnvelope(resultNode: JsonNode): JsonNode =
  %*{
    "ok": true,
    "result": resultNode,
  }

proc errEnvelope(code: int; message: string): JsonNode =
  %*{
    "ok": false,
    "error": {
      "code": code,
      "message": message,
    },
  }

proc serializeLocation(loc: Location): JsonNode =
  %*{
    "path": loc.file,
    "line": loc.line,
    "column": loc.column,
  }

proc serializeJumpTarget(t: SequenceJumpTargetItem): JsonNode =
  result = %*{
    "processId": t.processId,
    "tick": t.tick,
    "stepId": t.stepId,
    "sourcePath": t.sourcePath,
    "sourceLine": t.sourceLine,
  }
  if t.timestampNs.isSome:
    result["timestampNs"] = %t.timestampNs.get

proc serializeSequenceEdge(e: SequenceEdgeItem): JsonNode =
  result = %*{
    "index": e.index,
    "kind": $e.kind,
    "deliveryState": $e.deliveryState,
    "topic": e.topic,
    "label": e.label,
    "key": e.key,
    "detail": e.detail,
    "fromParticipant": e.fromParticipant,
    "toParticipants": e.toParticipants,
    "sourceJump": serializeJumpTarget(e.sourceJump),
    "isFuture": e.isFuture,
    "depth": e.depth,
    "slaStatus": $e.slaStatus,
    "slaSeverity": e.slaSeverity,
    "slaBadge": e.slaBadge,
    "slaColor": e.slaColor,
  }
  var tjArr = newJArray()
  for tj in e.targetJumps:
    tjArr.add(serializeJumpTarget(tj))
  result["targetJumps"] = tjArr
  if e.latencyUs.isSome:
    result["latencyUs"] = %e.latencyUs.get
  if e.durationUs.isSome:
    result["durationUs"] = %e.durationUs.get
  if e.startJump.isSome:
    result["startJump"] = serializeJumpTarget(e.startJump.get)
  if e.endJump.isSome:
    result["endJump"] = serializeJumpTarget(e.endJump.get)
  if e.slaDeltaMs.isSome:
    result["slaDeltaMs"] = %e.slaDeltaMs.get

proc serializeHeaderCounters(counters: openArray[SequenceHeaderCounterItem]): JsonNode =
  result = newJArray()
  for c in counters:
    var obj = %*{
      "id": c.id,
      "label": c.label,
      "query": c.query,
      "count": c.count,
      "severity": c.severity,
      "showStepper": c.showStepper,
    }
    if c.currentMatchPos.isSome:
      obj["currentMatchPos"] = %c.currentMatchPos.get
    if c.prevIndex.isSome:
      obj["prevIndex"] = %c.prevIndex.get
    if c.nextIndex.isSome:
      obj["nextIndex"] = %c.nextIndex.get
    result.add(obj)

proc serializeProcesses(session: SessionViewModel): JsonNode =
  result = newJArray()
  if session.isNil or session.processTree.isNil:
    return
  let activeId = session.activeProcessRecordingId.val
  for e in session.processTree.entries.val:
    result.add(%*{
      "recordingId": e.recordingId,
      "processId": e.recordingId,
      "role": e.role,
      "displayName": e.displayName,
      "language": inferProcessLanguage(e.role, e.displayName),
      "threadCount": int(e.threadCount),
      "isActive": e.recordingId == activeId,
    })

proc serializeEventRow(row: EventLogRow): JsonNode =
  %*{
    "id": $row.eventId,
    "index": row.eventIndex,
    "kindId": row.kindId,
    "kind": row.kind,
    # The row's OWN category, importance and schema, under the names the wire
    # uses. Both enums carry those names as their values (`ccHttp = "http"`,
    # `eiHighLevel = "high_level"`), and the replay server's `EventCategory`
    # and `EventImportance` serialize to the same strings, so a client is
    # labelled the same whichever transport answered it. This used to repeat
    # `kind` as the category, which gave every row the name of its kind for a
    # category and sent no importance and no schema at all, leaving the Python
    # API to invent a label for every row.
    "category": $row.category,
    "importance": $row.importance,
    "schemaId": row.schemaId,
    "path": row.file,
    "line": row.line,
    "message": row.value,
    "value": row.value,
    "ticks": int64(row.rrTicks),
    "stepId": int64(row.rrTicks),
    "stdout": row.stdout,
    "noPosition": row.noPosition,
  }

proc serializeCallRow(row: CallRow): JsonNode =
  var argsArr = newJArray()
  for a in row.args:
    argsArr.add(%*{
      "name": a.name,
      "value": a.value,
    })
  %*{
    "index": row.index,
    "depth": row.depth,
    "callee": row.callee,
    "args": argsArr,
    "returnValue": row.returnValue,
    "hasReturn": row.hasReturn,
    "ticks": int64(row.rrTicks),
    "path": row.file,
    "line": row.line,
  }

proc wireSessionForRpc(entry: VmRpcSessionEntry) =
  let session = entry.debugger.session
  if session.isNil:
    return
  session.wireTimelineScrollSync()
  session.syncCalltraceProcessPicker()
  if not session.sequenceDiagramVM.isNil and session.sequenceDiagramVM.onSwitchProcessProc.isNil:
    let s = session
    session.sequenceDiagramVM.onSwitchProcessProc = proc(recordingId: string) =
      s.onSwitchProcess(recordingId, runToEntry = false)
  if entry.originVM.isNil:
    if not session.originChainVM.isNil:
      entry.originVM = session.originChainVM
    else:
      entry.originVM = createOriginChainVM(session.store)
      session.attachOriginChainVM(entry.originVM)

proc registerSession*(host: VmRpcHost; debugger: DebuggerSession;
                      tracePath: string = "";
                      sessionId: string = ""): string =
  ## Adopt an existing `DebuggerSession` into the RPC host so callers can
  ## share one headless ViewModel graph across UI/tests and RPC clients.
  inc host.nextSessionSeq
  let sid =
    if sessionId.len > 0: sessionId
    else: "vm-session-" & $host.nextSessionSeq
  let entry = VmRpcSessionEntry(
    sessionId: sid,
    tracePath: tracePath,
    debugger: debugger,
  )
  wireSessionForRpc(entry)
  host.sessions[sid] = entry
  sid

proc getSessionEntry(host: VmRpcHost; params: JsonNode): tuple[ok: bool; entry: VmRpcSessionEntry; errMsg: string] =
  if params.isNil or params.kind != JObject:
    return (false, nil, "missing params object")
  let sid = params{"sessionId"}.getStr("")
  if sid.len == 0:
    if host.sessions.len == 1:
      for _, e in host.sessions:
        return (true, e, "")
    return (false, nil, "missing sessionId")
  if not host.sessions.hasKey(sid):
    return (false, nil, "unknown sessionId: " & sid)
  (true, host.sessions[sid], "")

proc parseProcessEntries(raw: JsonNode): seq[ProcessTreeEntry] =
  result = @[]
  if raw.isNil or raw.kind != JArray:
    return
  for item in raw:
    if item.kind != JObject:
      continue
    let recId =
      if item.hasKey("recordingId"): item{"recordingId"}.getStr("")
      else: item{"processId"}.getStr("")
    let role = item{"role"}.getStr(recId)
    let display = item{"displayName"}.getStr(role)
    var tids = newSeq[int]()
    let rawTids = item{"threadIds"}
    if not rawTids.isNil and rawTids.kind == JArray:
      for t in rawTids:
        if t.kind == JInt:
          tids.add(t.getInt(0))
    result.add(ProcessTreeEntry(
      recordingId: recId,
      role: role,
      displayName: display,
      defaultThreadPrefix: item{"defaultThreadPrefix"}.getStr(""),
      threadCount: uint32(item{"threadCount"}.getInt(max(1, tids.len))),
      threadIds: tids,
    ))

proc clampPage(params: JsonNode): tuple[startIdx, count: int] =
  let startIdx = max(0, params{"start"}.getInt(params{"startIndex"}.getInt(0)))
  let rawCount = params{"count"}.getInt(VmRpcDefaultPageCount)
  let count = clamp(
    if rawCount <= 0: VmRpcDefaultPageCount else: rawCount,
    1,
    VmRpcMaxPageCount,
  )
  (startIdx, count)

proc handleOpenSession(host: VmRpcHost; params: JsonNode): JsonNode =
  let p = if params.isNil or params.kind != JObject: newJObject() else: params
  let tracePath = p{"sessionPath"}.getStr(p{"tracePath"}.getStr(p{"path"}.getStr("")))
  if host.backendFactory.isNil:
    return errEnvelope(-32001, "VmRpcHost has no backendFactory configured")
  let backend = host.backendFactory(tracePath, p)
  if backend.isNil:
    return errEnvelope(-32002, "backendFactory returned nil BackendService")

  let dbg = newDebuggerSession(backend, stopLoading = slmHostDriven)
  let src =
    if tracePath.len > 0: localFolderTrace(tracePath)
    else: localFolderTrace("headless-session")
  if p{"attachOnly"}.getBool(false):
    dbg.attach(src)
  else:
    dbg.launch(src)
    drainPlatformCallbacks()

  if not dbg.isReady:
    let msg = if dbg.failureMessage.val.len > 0: dbg.failureMessage.val
              else: "DebuggerSession failed to open trace"
    dbg.dispose(disconnectBackend = true)
    return errEnvelope(-32003, msg)

  let requestedId = p{"sessionId"}.getStr("")
  let sid = host.registerSession(dbg, tracePath = tracePath, sessionId = requestedId)
  let entry = host.sessions[sid]
  let session = dbg.session
  host.noteVmHit("DebuggerSession")
  host.noteVmHit("SessionViewModel")

  let initialProcs = parseProcessEntries(p{"processes"})
  if initialProcs.len > 0:
    session.setProcessTree(initialProcs)
    let activeRec = p{"activeProcessId"}.getStr("")
    if activeRec.len > 0 and activeRec != session.activeProcessRecordingId.val:
      session.onSwitchProcess(activeRec, runToEntry = false)
    if not session.sequenceDiagramVM.isNil:
      session.sequenceDiagramVM.activeProcessId.val = session.activeProcessRecordingId.val
    host.noteVmHit("CalltraceVM")

  okEnvelope(%*{
    "sessionId": sid,
    "sessionPath": tracePath,
    "phase": $dbg.phase.val,
    "processes": serializeProcesses(session),
    "activeProcessId": session.activeProcessRecordingId.val,
    "syncScrollEnabled": session.syncScrollTimeline.val,
    "viewModels": [
      "SequenceDiagramVM",
      "EventLogVM",
      "CalltraceVM",
      "FlowVM",
      "StateVM",
      "OriginChainVM",
      "DebugControlsVM",
      "TimelineVM",
    ],
  })

proc handleSelectProcess(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let wanted = params{"recordingId"}.getStr(
    params{"processId"}.getStr(params{"role"}.getStr("")))
  if wanted.len == 0:
    return errEnvelope(-32602, "vm/select-process requires recordingId, processId, or role")

  var resolvedId = wanted
  var resolvedRole = wanted
  for e in session.processTree.entries.val:
    if e.recordingId == wanted or e.role == wanted:
      resolvedId = e.recordingId
      resolvedRole = e.role
      break

  let runToEntry = params{"runToEntry"}.getBool(true)
  if not session.calltraceVM.isNil and runToEntry:
    session.calltraceVM.selectProcess(resolvedId)
    host.noteVmHit("CalltraceVM")
  else:
    session.onSwitchProcess(resolvedId, runToEntry = runToEntry)
  host.noteVmHit("SessionViewModel")

  if not session.sequenceDiagramVM.isNil:
    session.sequenceDiagramVM.activeProcessId.val = session.activeProcessRecordingId.val
    host.noteVmHit("SequenceDiagramVM")
  drainPlatformCallbacks()

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "activeProcessId": session.activeProcessRecordingId.val,
    "activeRole": resolvedRole,
    "calltraceActiveProcessId":
      if session.calltraceVM.isNil: "" else: session.calltraceVM.activeProcessRecordingId.val,
    "sequenceActiveProcessId":
      if session.sequenceDiagramVM.isNil: "" else: session.sequenceDiagramVM.activeProcessId.val,
    "processes": serializeProcesses(session),
  })

proc handleSequenceDiagram(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let vm = session.sequenceDiagramVM
  if vm.isNil:
    return errEnvelope(-32005, "SequenceDiagramVM is not initialized")
  host.noteVmHit("SequenceDiagramVM")

  let (startIdx, count) = clampPage(params)
  let anchor = params{"anchorToCurrentStep"}.getBool(params{"anchor_current"}.getBool(false))

  if params.hasKey("config") and params{"config"}.kind == JString:
    let cfg = params{"config"}.getStr("")
    if cfg != vm.activeConfig.val:
      vm.activeConfig.val = if cfg.toLowerAscii() == "default": "" else: cfg

  if params.hasKey("topics") and params{"topics"}.kind == JArray:
    var topics = newSeq[string]()
    for t in params{"topics"}:
      if t.kind == JString and t.getStr("").len > 0:
        topics.add(t.getStr(""))
    vm.activeTopics.val = topics

  if params.hasKey("participants") and params{"participants"}.kind == JArray:
    var parts = newSeq[string]()
    for p in params{"participants"}:
      if p.kind == JString and p.getStr("").len > 0:
        parts.add(p.getStr(""))
    vm.activeParticipants.val = parts

  let queryStr = params{"query"}.getStr(params{"search"}.getStr(""))
  if params.hasKey("query") or params.hasKey("search"):
    vm.searchQuery.val = queryStr

  let sendCfg = params.hasKey("config")
  vm.fetchWindow(
    startIndex = startIdx,
    count = count,
    anchorToCurrentStep = anchor,
    sendConfig = sendCfg,
  )
  drainPlatformCallbacks()

  var partsJson = newJArray()
  for p in vm.participants.val:
    partsJson.add(%*{
      "index": p.index,
      "processId": p.processId,
      "label": p.label,
      "language": p.language,
      "role": p.role,
      "edgeCount": p.edgeCount,
    })
  var topicsJson = newJArray()
  for t in vm.topics.val:
    topicsJson.add(%*{
      "topic": t.topic,
      "count": t.count,
    })
  var edgesJson = newJArray()
  for e in vm.windowEdges.val:
    edgesJson.add(serializeSequenceEdge(e))

  var res = %*{
    "sessionId": entry.sessionId,
    "participants": partsJson,
    "topics": topicsJson,
    "headerCounters": serializeHeaderCounters(vm.headerCounters.val),
    "availableConfigs": vm.availableConfigs.val,
    "activeConfig": vm.activeConfig.val,
    "activeConfigDescription": vm.activeConfigDescription.val,
    "startIndex": vm.windowStart.val,
    "count": count,
    "totalCount": vm.totalCount.val,
    "hasMoreBefore": vm.hasMoreBefore.val,
    "hasMoreAfter": vm.hasMoreAfter.val,
    "isLive": vm.isLive.val,
    "syncScrollEnabled": vm.syncScrollEnabled.val,
    "fetchCount": vm.fetchCount.val,
    "edges": edgesJson,
  }
  if vm.playheadIndex.val.isSome:
    res["currentPlayheadIndex"] = %vm.playheadIndex.val.get
  if vm.selectedEdgeIndex.val.isSome:
    res["selectedEdgeIndex"] = %vm.selectedEdgeIndex.val.get
  if params{"includeMermaid"}.getBool(false):
    res["mermaid"] = %vm.copyVisibleWindowAsMermaid()
  okEnvelope(res)

proc handleSequenceJumpMatch(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let vm = session.sequenceDiagramVM
  if vm.isNil:
    return errEnvelope(-32005, "SequenceDiagramVM is not initialized")
  host.noteVmHit("SequenceDiagramVM")

  let action = params{"action"}.getStr("counter")
  let counterId = params{"counterId"}.getStr(params{"counter_id"}.getStr(""))
  let direction = params{"direction"}.getStr("next").toLowerAscii()
  let edgeIdx = params{"edgeIndex"}.getInt(-1)
  let receiverPos = params{"receiverPos"}.getInt(0)

  case action
  of "sender":
    if edgeIdx < 0:
      return errEnvelope(-32602, "action='sender' requires edgeIndex")
    vm.jumpToEdgeSender(edgeIdx)
  of "receiver":
    if edgeIdx < 0:
      return errEnvelope(-32602, "action='receiver' requires edgeIndex")
    vm.jumpToEdgeReceiver(edgeIdx, receiverPos)
  of "span_start":
    if edgeIdx < 0:
      return errEnvelope(-32602, "action='span_start' requires edgeIndex")
    vm.jumpToSpanStart(edgeIdx)
  of "span_end":
    if edgeIdx < 0:
      return errEnvelope(-32602, "action='span_end' requires edgeIndex")
    vm.jumpToSpanEnd(edgeIdx)
  else:
    if counterId.len == 0:
      return errEnvelope(-32602, "vm/sequence-jump-match requires counterId")
    let forward = direction != "prev" and direction != "previous"
    vm.stepCounter(counterId, forward = forward)
  drainPlatformCallbacks()

  var matchedEdgeJson = newJNull()
  if vm.selectedEdgeIndex.val.isSome:
    let sel = vm.selectedEdgeIndex.val.get
    for e in vm.windowEdges.val:
      if e.index == sel:
        matchedEdgeJson = serializeSequenceEdge(e)
        break

  var res = %*{
    "sessionId": entry.sessionId,
    "action": action,
    "counterId": counterId,
    "direction": direction,
    "headerCounters": serializeHeaderCounters(vm.headerCounters.val),
    "syncScrollEnabled": vm.syncScrollEnabled.val,
    "syncScrollRequest": {
      "serial": vm.syncScrollRequest.val.serial,
      "targetIndex": vm.syncScrollRequest.val.targetIndex,
      "scrollTopPx": vm.syncScrollRequest.val.scrollTopPx,
    },
    "matchedEdge": matchedEdgeJson,
  }
  if vm.selectedEdgeIndex.val.isSome:
    res["selectedEdgeIndex"] = %vm.selectedEdgeIndex.val.get
  if not session.eventLogVM.isNil:
    let evReq = session.eventLogVM.syncScrollRequest.val
    res["eventLogSyncScroll"] = %*{
      "serial": evReq.serial,
      "targetRow": evReq.targetRow,
      "targetTick": int64(evReq.targetTick),
    }
    if evReq.serial > 0:
      host.noteVmHit("EventLogVM")
  okEnvelope(res)

proc pickEventLogVm(session: SessionViewModel; preset: string): EventLogVM =
  let name = preset.toLowerAscii()
  if name == "http" and not session.httpChronologyVM.isNil:
    session.httpChronologyVM
  else:
    session.typedChronologyVMs.getOrDefault(name, session.eventLogVM)

proc handleChronology(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let preset = params{"preset"}.getStr("high_level")
  let evVm = pickEventLogVm(session, preset)
  if evVm.isNil:
    return errEnvelope(-32005, "EventLogVM is not initialized")
  host.noteVmHit("EventLogVM")

  let (startIdx, count) = clampPage(params)
  if evVm.viewport.val.rows <= 0:
    evVm.setViewport(Viewport(rows: count, cols: 120, firstRow: startIdx))
    drainPlatformCallbacks()

  if params.hasKey("search") and params{"search"}.kind == JString:
    evVm.setSearchQuery(params{"search"}.getStr(""))
    drainPlatformCallbacks()
  elif params{"reload"}.getBool(false) or evVm.eventRows.val.len == 0:
    evVm.reload()
    drainPlatformCallbacks()

  let rows = evVm.eventRows.val
  let total = max(evVm.listTotal(), rows.len)
  var items = newJArray()
  if startIdx < rows.len:
    let stopIdx = min(rows.len, startIdx + count)
    for i in startIdx ..< stopIdx:
      items.add(serializeEventRow(rows[i]))

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "preset": preset,
    "searchQuery": evVm.searchQuery.val,
    "start": startIdx,
    "count": count,
    "total": total,
    "hasMore": (startIdx + items.len) < total,
    "syncScrollEnabled": session.syncScrollTimeline.val,
    "items": items,
    "events": items,
  })

proc handleSearchEventLog(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let evVm = session.eventLogVM
  if evVm.isNil:
    return errEnvelope(-32005, "EventLogVM is not initialized")
  host.noteVmHit("EventLogVM")

  let (startIdx, count) = clampPage(params)
  if evVm.viewport.val.rows <= 0:
    evVm.setViewport(Viewport(rows: count, cols: 120, firstRow: startIdx))
    drainPlatformCallbacks()

  let query = params{"query"}.getStr(params{"search"}.getStr(""))
  if query.len == 0 and params{"clear"}.getBool(true):
    evVm.clearSearchQuery()
  else:
    evVm.setSearchQuery(query)
  drainPlatformCallbacks()

  if params.hasKey("emitAnchorRow") and params{"emitAnchorRow"}.kind == JInt:
    evVm.emitVisibleAnchorForRow(params{"emitAnchorRow"}.getInt(0))
    drainPlatformCallbacks()
    if not session.sequenceDiagramVM.isNil:
      host.noteVmHit("SequenceDiagramVM")

  let rows = evVm.eventRows.val
  let total = max(evVm.listTotal(), rows.len)
  var items = newJArray()
  if startIdx < rows.len:
    let stopIdx = min(rows.len, startIdx + count)
    for i in startIdx ..< stopIdx:
      items.add(serializeEventRow(rows[i]))

  var res = %*{
    "sessionId": entry.sessionId,
    "searchQuery": evVm.searchQuery.val,
    "countLabel": evVm.filteredRowCountLabel(),
    "start": startIdx,
    "count": count,
    "total": total,
    "hasMore": (startIdx + items.len) < total,
    "syncScrollEnabled": session.syncScrollTimeline.val,
    "items": items,
    "events": items,
  }
  if not session.sequenceDiagramVM.isNil:
    let seqReq = session.sequenceDiagramVM.syncScrollRequest.val
    res["sequenceSyncScroll"] = %*{
      "serial": seqReq.serial,
      "targetIndex": seqReq.targetIndex,
      "scrollTopPx": seqReq.scrollTopPx,
    }
  okEnvelope(res)

proc handleToggleSyncScroll(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  host.noteVmHit("SessionViewModel")
  if params.hasKey("enabled") and params{"enabled"}.kind == JBool:
    session.setSyncScrollTimeline(params{"enabled"}.getBool(true))
  else:
    session.toggleSyncScrollTimeline()

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "syncScrollEnabled": session.syncScrollTimeline.val,
    "sequenceDiagramSyncEnabled":
      if session.sequenceDiagramVM.isNil: false
      else: session.sequenceDiagramVM.syncScrollEnabled.val,
    "eventLogSyncEnabled":
      if session.eventLogVM.isNil: false
      else: session.eventLogVM.syncScrollEnabled.val,
  })

proc handleCalltrace(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let ctVm = session.calltraceVM
  if ctVm.isNil:
    return errEnvelope(-32005, "CalltraceVM is not initialized")
  host.noteVmHit("CalltraceVM")

  if params.hasKey("search") and params{"search"}.kind == JString:
    ctVm.setSearchQuery(params{"search"}.getStr(""))
    drainPlatformCallbacks()
  elif params{"reload"}.getBool(false):
    ctVm.reloadWindow()
    drainPlatformCallbacks()

  let (startIdx, count) = clampPage(params)
  let rows = ctVm.callRows()
  var items = newJArray()
  if startIdx < rows.len:
    let stopIdx = min(rows.len, startIdx + count)
    for i in startIdx ..< stopIdx:
      items.add(serializeCallRow(rows[i]))

  var pickerJson = newJArray()
  for p in ctVm.processEntries.val:
    pickerJson.add(%*{
      "recordingId": p.recordingId,
      "role": p.role,
      "displayName": p.displayName,
      "language": p.language,
      "threadCount": p.threadCount,
    })

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "searchQuery": ctVm.searchQuery.val,
    "activeProcessId": ctVm.activeProcessRecordingId.val,
    "processes": pickerJson,
    "start": startIdx,
    "count": count,
    "total": rows.len,
    "hasMore": (startIdx + items.len) < rows.len,
    "items": items,
  })

proc handleLocals(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let stateVm = session.stateVM
  if stateVm.isNil:
    return errEnvelope(-32005, "StateVM is not initialized")
  host.noteVmHit("StateVM")

  if params.hasKey("addWatch") and params{"addWatch"}.kind == JString:
    let expr = params{"addWatch"}.getStr("")
    if expr.len > 0:
      stateVm.addWatch(expr)

  let historyVar = params{"historyVar"}.getStr("")
  if historyVar.len > 0:
    stateVm.loadValueHistory(historyVar)
    drainPlatformCallbacks()

  var localsJson = newJArray()
  for v in session.store.locals.locals.val:
    localsJson.add(%*{
      "name": v.name,
      "value": v.value,
      "tooltip": v.tooltip,
    })

  var historyJson = newJArray()
  if historyVar.len > 0 and stateVm.valueHistory.val.hasKey(historyVar):
    for h in stateVm.valueHistory.val[historyVar]:
      historyJson.add(%*{
        "ticks": int64(h.locationTicks),
        "value": h.valueText,
      })

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "activeProcessId": session.activeProcessRecordingId.val,
    "locals": localsJson,
    "watches": stateVm.watchExpressions.val,
    "historyVar": historyVar,
    "history": historyJson,
  })

proc handleFlow(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let flowVm = session.flowVM
  if flowVm.isNil:
    return errEnvelope(-32005, "FlowVM is not initialized")
  host.noteVmHit("FlowVM")

  if params.hasKey("iteration") and params{"iteration"}.kind == JInt:
    flowVm.selectIteration(params{"iteration"}.getInt(0))
  if params{"refresh"}.getBool(false):
    flowVm.requestWindow()
    drainPlatformCallbacks()

  var stepsJson = newJArray()
  for s in flowVm.steps.val:
    stepsJson.add(%*{
      "step": s.step,
      "location": s.location,
      "line": s.line,
      "expression": s.expression,
      "beforeValue": s.beforeText(),
      "afterValue": s.afterText(),
    })

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "mode": engineFlowModeWireName(flowVm.flowMode.val),
    "selectedIteration": flowVm.selectedIteration.val,
    "iterationCount": flowVm.iterationCount.val,
    "steps": stepsJson,
  })

proc handleOrigin(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  if entry.originVM.isNil:
    wireSessionForRpc(entry)
  let originVm = entry.originVM
  host.noteVmHit("OriginChainVM")

  let expr = params{"expression"}.getStr(params{"expr"}.getStr(""))
  if expr.len == 0:
    return errEnvelope(-32602, "vm/origin requires expression")

  let loc = Location(
    file: params{"path"}.getStr(entry.debugger.position.file),
    line: params{"line"}.getInt(entry.debugger.position.line),
    column: params{"column"}.getInt(entry.debugger.position.column),
  )
  originVm.onShowOrigin(expr, loc)
  drainPlatformCallbacks()

  var hopsJson = newJArray()
  var spansJson = newJArray()
  var truncated = false
  if originVm.activeChain.val.isSome:
    let chain = originVm.activeChain.val.get
    truncated = chain.truncated
    for h in chain.hops:
      hopsJson.add(%*{
        "kind": $h.kind,
        "targetExpr": h.targetExpr,
        "sourceExpr": h.sourceExpr,
        "stepId": h.stepId,
        "sourceText": h.sourceText,
        "path": h.location.path,
        "line": h.location.line,
        "ticks": h.location.rrTicks,
        "confidence": h.confidence,
      })
  for sp in session.crossProcessSpans.val:
    spansJson.add(%*{
      "recordingId": sp.recordingId,
      "role": sp.role,
      "firstHopIndex": int(sp.firstHopIndex),
      "lastHopIndex": int(sp.lastHopIndex),
    })

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "expression": expr,
    "hops": hopsJson,
    "crossProcessSpans": spansJson,
    "truncated": truncated,
    "refusal": originVm.refusalText(),
  })

proc handleNavigate(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let session = entry.debugger.session
  let controls = session.debugControlsVM
  let action = params{"action"}.getStr("")
  if action.len == 0:
    return errEnvelope(-32602, "vm/navigate requires action")

  host.noteVmHit("DebuggerSession")
  case action.toLowerAscii()
  of "step_over", "step_forward":
    if not controls.isNil:
      controls.stepForward()
      host.noteVmHit("DebugControlsVM")
  of "step_back", "step_backward":
    if not controls.isNil:
      controls.stepBackward()
      host.noteVmHit("DebugControlsVM")
  of "step_in":
    if not controls.isNil:
      controls.stepIn()
      host.noteVmHit("DebugControlsVM")
  of "step_out":
    if not controls.isNil:
      controls.stepOut()
      host.noteVmHit("DebugControlsVM")
  of "reverse_step_in":
    if not controls.isNil:
      controls.reverseStepIn()
      host.noteVmHit("DebugControlsVM")
  of "reverse_step_out":
    if not controls.isNil:
      controls.reverseStepOut()
      host.noteVmHit("DebugControlsVM")
  of "continue", "continue_forward":
    if not controls.isNil:
      controls.continueExecution()
      host.noteVmHit("DebugControlsVM")
  of "reverse_continue", "continue_reverse":
    if not controls.isNil:
      controls.reverseContinue()
      host.noteVmHit("DebugControlsVM")
  of "goto_ticks", "goto_step":
    let ticks = uint64(max(0'i64, int64(params{"ticks"}.getBiggestInt(params{"step"}.getBiggestInt(0)))))
    if not controls.isNil:
      controls.restoreAt(ticks)
      host.noteVmHit("DebugControlsVM")
    elif not session.timelineVM.isNil:
      session.timelineVM.seek(ticks)
      host.noteVmHit("TimelineVM")
  else:
    return errEnvelope(-32602, "unknown vm/navigate action: " & action)

  drainPlatformCallbacks()
  entry.debugger.recordPosition(action)

  okEnvelope(%*{
    "sessionId": entry.sessionId,
    "action": action,
    "rrTicks": int64(entry.debugger.rrTicks),
    "location": serializeLocation(entry.debugger.position),
    "historyLen": entry.debugger.history.val.len,
  })

proc handleCloseSession(host: VmRpcHost; params: JsonNode): JsonNode =
  let (ok, entry, errMsg) = host.getSessionEntry(params)
  if not ok:
    return errEnvelope(-32004, errMsg)
  let sid = entry.sessionId
  host.noteVmHit("DebuggerSession")
  entry.debugger.dispose(disconnectBackend = true)
  host.sessions.del(sid)
  okEnvelope(%*{
    "sessionId": sid,
    "closed": true,
  })

proc dispatch*(host: VmRpcHost; methodName: string;
               params: JsonNode = nil): JsonNode =
  ## Dispatch one canonical `vm/*` RPC method strictly through the shared
  ## headless ViewModel graph.
  if host.isNil:
    return errEnvelope(-32603, "VmRpcHost is nil")
  inc host.dispatchCount
  let p = if params.isNil: newJObject() else: params
  case methodName
  of "vm/open-session": handleOpenSession(host, p)
  of "vm/select-process": handleSelectProcess(host, p)
  of "vm/sequence-diagram": handleSequenceDiagram(host, p)
  of "vm/sequence-jump-match": handleSequenceJumpMatch(host, p)
  of "vm/chronology": handleChronology(host, p)
  of "vm/search-event-log": handleSearchEventLog(host, p)
  of "vm/toggle-sync-scroll": handleToggleSyncScroll(host, p)
  of "vm/calltrace": handleCalltrace(host, p)
  of "vm/locals": handleLocals(host, p)
  of "vm/flow": handleFlow(host, p)
  of "vm/origin": handleOrigin(host, p)
  of "vm/navigate": handleNavigate(host, p)
  of "vm/close-session": handleCloseSession(host, p)
  else:
    errEnvelope(-32601, "Method not found: " & methodName)

proc handleJsonRpc*(host: VmRpcHost; request: JsonNode): JsonNode =
  ## Process a standard JSON-RPC 2.0 request object (`{"jsonrpc":"2.0","id":...,"method":"vm/...","params":{...}}`)
  ## and return a JSON-RPC 2.0 response object.
  if request.isNil or request.kind != JObject:
    return %*{
      "jsonrpc": "2.0",
      "id": newJNull(),
      "error": {"code": -32600, "message": "Invalid JSON-RPC request"},
    }
  let idNode = if request.hasKey("id"): request["id"] else: newJNull()
  let methodName = request{"method"}.getStr("")
  if methodName.len == 0:
    return %*{
      "jsonrpc": "2.0",
      "id": idNode,
      "error": {"code": -32600, "message": "Missing method"},
    }
  let paramsNode = if request.hasKey("params"): request["params"] else: newJObject()
  let dispatched = host.dispatch(methodName, paramsNode)
  if dispatched{"ok"}.getBool(false):
    %*{
      "jsonrpc": "2.0",
      "id": idNode,
      "result": dispatched["result"],
    }
  else:
    %*{
      "jsonrpc": "2.0",
      "id": idNode,
      "error": dispatched["error"],
    }
