## Authoritative backend data snapshots for collaborative sessions.

import std/[json, strutils]

import isonim/core/signals

import ./[capabilities, peer_binding, reducer, session_core, types]
import ../store/replay_data_store
import ../store/types as store_types
import ../sync/signal_serializer

proc backendSnapshot*(sessionId: string;
                      backendOwnerId: PrincipalId;
                      emittedByPrincipalId: PrincipalId;
                      family: string;
                      backendEpoch: uint64;
                      payload: JsonNode): BackendDataSnapshotEnvelope =
  BackendDataSnapshotEnvelope(
    sessionId: sessionId,
    backendOwnerId: backendOwnerId,
    emittedByPrincipalId: emittedByPrincipalId,
    family: family,
    backendEpoch: backendEpoch,
    payload: if payload.isNil: newJObject() else: payload,
  )

proc applyAuthoritativeBackendSnapshot*(
    document: var SharedSessionDocument;
    snapshot: BackendDataSnapshotEnvelope): ApplyResult =
  ## The backend-fact rule: owner lock, emitter capability, epoch order.
  ##
  ## `emittedByPrincipalId` is taken as given here, which is right for the
  ## backend owner applying the snapshot its own backend just produced. A
  ## snapshot that arrived on a peer connection goes through
  ## `applyRemoteBackendSnapshot`, which first holds that field to the
  ## connection's bound identity.
  if document.state.sessionId.len > 0 and snapshot.sessionId != document.state.sessionId:
    return rejected("sessionId mismatch")
  if snapshot.backendOwnerId.len == 0 or
      snapshot.backendOwnerId != document.state.authority.backendOwnerId:
    return rejected("backend owner mismatch")
  if snapshot.emittedByPrincipalId != snapshot.backendOwnerId and
      not document.state.hasLiveCapability(
        snapshot.emittedByPrincipalId, capHostBackend, "backend"):
    return rejected("principal cannot emit backend snapshot")
  if snapshot.family.len == 0:
    return rejected("missing backend snapshot family")
  if document.state.applyBackendSnapshot(
      snapshot.family,
      snapshot.backendOwnerId,
      snapshot.backendEpoch,
      snapshot.payload):
    document.state.revision.inc
    return applied("backend snapshot accepted")
  rejected("stale or cross-owner backend snapshot")

proc applyRemoteBackendSnapshot*(
    document: var SharedSessionDocument;
    sender: PeerIdentity;
    snapshot: BackendDataSnapshotEnvelope): ApplyResult =
  ## Apply a backend snapshot received on the connection bound to `sender`.
  ##
  ## The emitter the snapshot names must be the connection's principal, or
  ## the session authority must be forwarding it
  ## (`peer_binding.checkSenderBinding`); only then is the owner and epoch
  ## rule applied. A snapshot is credited to the peer that sent it, so one
  ## that names the backend owner as its emitter is not taken as the owner's.
  let binding = document.state.checkSenderBinding(
    sender, snapshot.emittedByPrincipalId)
  if binding.status == asRejected:
    return binding
  document.applyAuthoritativeBackendSnapshot(snapshot)

proc acceptBackendSnapshot*(core: CollaborativeSessionCore;
                            sender: PeerIdentity;
                            snapshot: BackendDataSnapshotEnvelope): ApplyResult =
  ## Apply a backend snapshot received on the connection bound to `sender` to
  ## the core's document (`applyRemoteBackendSnapshot`), log a refusal
  ## against `sender` beside the core's other remote rejections, and project
  ## the document.
  if core.isNil:
    return rejected("missing collaborative session core")
  result = core.document.applyRemoteBackendSnapshot(sender, snapshot)
  if result.status == asRejected:
    core.recordRemoteRejection(rmkBackendSnapshot, sender,
      snapshot.emittedByPrincipalId, "", result.reason)
  core.projectCurrentState()

proc readUint64(payload: JsonNode; key: string; fallback = 0'u64): uint64 =
  let value = payload{key}
  if value.isNil:
    return fallback
  case value.kind
  of JInt:
    let raw = value.getBiggestInt
    if raw < 0: 0'u64 else: raw.uint64
  of JString:
    try:
      parseUInt(value.getStr).uint64
    except ValueError:
      fallback
  else:
    fallback

proc readInt(payload: JsonNode; key: string; fallback = 0): int =
  let value = payload{key}
  if value.isNil: fallback else: value.getInt(fallback)

proc parseDebuggerStatus(value: string): store_types.DebuggerStatus =
  for status in store_types.DebuggerStatus:
    if $status == value:
      return status
  store_types.dsIdle

proc projectDebuggerSnapshot(store: ReplayDataStore; payload: JsonNode) =
  let rrTicks = payload.readUint64("rrTicks", store.debugger.val.rrTicks)
  let file = payload{"file"}.getStr(store.debugger.val.location.file)
  let line = payload.readInt("line", store.debugger.val.location.line)
  let status = parseDebuggerStatus(payload{"status"}.getStr($store_types.dsIdle))
  store.updateDebuggerPosition(rrTicks, file = file, line = line)
  var debugger = store.debugger.val
  debugger.status = status
  debugger.threadId = payload.readUint64("threadId", debugger.threadId.uint64).uint32
  store.debugger.val = debugger

proc projectBackendSnapshotToStore*(store: ReplayDataStore;
                                    snapshot: BackendDataSnapshotEnvelope) =
  if store.isNil:
    return
  case snapshot.family
  of "debugger":
    store.projectDebuggerSnapshot(snapshot.payload)
  of "calltrace":
    let lines = parseCallLineSeq(snapshot.payload{"lines"})
    let startIndex = snapshot.payload{"startLineIndex"}.getBiggestInt(0).int64
    let totalCallsCount =
      snapshot.payload{"totalCallsCount"}.getBiggestInt(lines.len).uint64
    store.updateCalltraceSection(lines, startIndex, totalCallsCount)
  of "locals":
    let locals = parseVariableSeq(snapshot.payload{"locals"})
    store.updateLocals(locals)
    store.locals.loadedForRRTicks.val =
      snapshot.payload{"rrTicks"}.getBiggestInt(0).uint64
  else:
    discard

proc applyAndProjectBackendSnapshot*(
    document: var SharedSessionDocument;
    store: ReplayDataStore;
    sender: PeerIdentity;
    snapshot: BackendDataSnapshotEnvelope): ApplyResult =
  ## Apply a backend snapshot received on the connection bound to `sender`
  ## (`applyRemoteBackendSnapshot`) and, when it is accepted, project it into
  ## `store`.
  result = document.applyRemoteBackendSnapshot(sender, snapshot)
  if result.status == asApplied:
    store.projectBackendSnapshotToStore(snapshot)
