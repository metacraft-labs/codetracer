## Local collaborative ViewModel session runtime.
##
## M2 intentionally keeps this runtime transport-free. It owns the shared
## document, creates local ViewOps for migrated actions, applies them through
## the M1 reducer, and notifies projection adapters in-process.

import std/[json, options]

import ./[peer_binding, reducer, types]

export peer_binding

type
  ProjectionCallback* = proc(state: SharedSessionViewState)
  ViewOpPublisher* = proc(op: ViewOpEnvelope): bool {.closure.}

  LocalViewOpDispatch* = object
    op*: ViewOpEnvelope
    result*: ApplyResult
    localOnly*: bool
    publishedToPeer*: bool

  RemoteMessageKind* = enum
    rmkViewOp,
    rmkJoinSnapshot,
    rmkBackendSnapshot

  RemoteRejection* = object
    ## One message refused at the connection boundary or by the reducer.
    ##
    ## **ATTRIBUTED TO THE CONNECTION'S BOUND IDENTITY**, `sender` — the peer
    ## that actually sent it. What the message itself claimed is kept beside
    ## it in `claimedPrincipalId` for diagnosis, and never takes its place:
    ## a log that recorded the claim would let a peer write entries under
    ## another participant's name.
    kind*: RemoteMessageKind
    sender*: PeerIdentity
    claimedPrincipalId*: PrincipalId
    opId*: ViewOpId
    reason*: string

  CollaborativeSessionCore* = ref object
    document*: SharedSessionDocument
    localActorId*: ActorId
    localReplicaId*: SessionReplicaId
    localPrincipalId*: PrincipalId
    actorSeq*: uint64
    lamport*: uint64
    localOperationLog*: seq[ViewOpEnvelope]
    dispatchLog*: seq[LocalViewOpDispatch]
    remoteRejections*: seq[RemoteRejection]
      ## The local rejection log for remote input, each entry attributed to
      ## the connection it arrived on.
    projectionCallbacks*: seq[ProjectionCallback]
    collaborationEnabled*: bool
    peerTransportStarted*: bool
    remoteAwarenessStarted*: bool
    remoteGossipStarted*: bool
    publishLocalViewOp*: ViewOpPublisher
    transportSnapshotBase*: SharedSessionSnapshot
    hasTransportSnapshotBase*: bool

proc createCollaborativeSessionCore*(
    sessionId = "local-session";
    traceIdentity = "";
    localPrincipalId = "local-user";
    localActorId = "local-actor";
    localReplicaId = "local-replica";
    backendOwnerId = "local-user"): CollaborativeSessionCore =
  ## Create a local-only collaboration core. The local principal is the
  ## document authority by default, so normal single-user actions can be
  ## reduced without a separate capability grant.
  CollaborativeSessionCore(
    document: initSharedSessionDocument(
      sessionId = sessionId,
      traceIdentity = traceIdentity,
      authorityPrincipalId = localPrincipalId,
      backendOwnerId = backendOwnerId,
    ),
    localPrincipalId: localPrincipalId,
    localActorId: localActorId,
    localReplicaId: localReplicaId,
    localOperationLog: @[],
    dispatchLog: @[],
    projectionCallbacks: @[],
    collaborationEnabled: false,
    peerTransportStarted: false,
    remoteAwarenessStarted: false,
    remoteGossipStarted: false,
    hasTransportSnapshotBase: false,
  )

proc peerServicesStarted*(core: CollaborativeSessionCore): bool =
  not core.isNil and (
    core.peerTransportStarted or
    core.remoteAwarenessStarted or
    core.remoteGossipStarted)

proc addProjectionCallback*(core: CollaborativeSessionCore;
                            callback: ProjectionCallback) =
  if core.isNil or callback.isNil:
    return
  core.projectionCallbacks.add callback
  callback(core.document.state)

proc projectCurrentState*(core: CollaborativeSessionCore) =
  if core.isNil:
    return
  for callback in core.projectionCallbacks:
    if not callback.isNil:
      callback(core.document.state)

proc localIdentity*(core: CollaborativeSessionCore;
                    peerId = ""): PeerIdentity =
  ## This replica's own principal, for input that does not cross a connection
  ## to another participant: the session host submitting its own debug
  ## command, an attached mirror of this user's own session. `peerId` names
  ## the local endpoint in logs and defaults to this replica.
  if core.isNil:
    return PeerIdentity()
  PeerIdentity(
    peerId: if peerId.len > 0: peerId else: core.localReplicaId,
    principalId: core.localPrincipalId)

proc recordRemoteRejection*(core: CollaborativeSessionCore;
                            kind: RemoteMessageKind;
                            sender: PeerIdentity;
                            claimedPrincipalId: PrincipalId;
                            opId: ViewOpId;
                            reason: string) =
  ## Append to the local rejection log, attributed to `sender`.
  if core.isNil:
    return
  core.remoteRejections.add RemoteRejection(
    kind: kind,
    sender: sender,
    claimedPrincipalId: claimedPrincipalId,
    opId: opId,
    reason: reason)

proc loadJoinSnapshot*(core: CollaborativeSessionCore;
                       snapshot: SharedSessionSnapshot) =
  ## Replace the local document with `snapshot` and project it into the
  ## installed panel ViewModels.
  ##
  ## **FOR A SNAPSHOT WHOSE ORIGIN IS ALREADY ESTABLISHED, NEVER FOR ONE
  ## RECEIVED FROM ANOTHER USER.** It checks nothing: callers are the invite
  ## bootstrap (fetched from the control plane), a mirror following its own
  ## primary, a guest on the same-profile BroadcastChannel transport
  ## (`transport/browser_channel`, whose peers are all this local user), and
  ## test set-up. A snapshot that arrived on a connection to another
  ## participant goes through `acceptJoinSnapshot`, which checks the
  ## connection first.
  if core.isNil:
    return
  core.document = SharedSessionDocument(
    state: snapshot.state,
    appliedOpIds: snapshot.appliedOpIds,
  )
  core.lamport = max(core.lamport, snapshot.state.revision)
  core.projectCurrentState()

proc applyRemoteViewOp*(core: CollaborativeSessionCore;
                        sender: PeerIdentity;
                        op: ViewOpEnvelope): ApplyResult =
  ## Apply an operation received from another peer on the connection bound to
  ## `sender`, and project the reducer result.
  ##
  ## **THE OPERATION IS AUTHORIZED AS THE CONNECTION'S PRINCIPAL.** The
  ## reducer reads `op.principalId`, which the sender wrote, so it is held to
  ## `sender` first (`peer_binding.checkSenderBinding`): an operation naming
  ## another principal is refused unless the session authority forwarded it,
  ## and the refusal is logged against `sender`, not against the name the
  ## operation used. There is deliberately no overload without `sender`: an
  ## entry point for remote input that does not say who is on the other end
  ## of the connection is the defect this signature exists to prevent.
  if core.isNil:
    return rejected("missing collaborative session core")
  let binding = core.document.state.checkSenderBinding(sender, op.principalId)
  if binding.status == asRejected:
    # Refused before the reducer saw it, so it does not advance this
    # replica's clock either.
    core.recordRemoteRejection(rmkViewOp, sender, op.principalId, op.opId,
      binding.reason)
    return binding
  core.lamport = max(core.lamport, op.lamport)
  result = applyViewOp(core.document, op)
  if result.status == asRejected:
    core.recordRemoteRejection(rmkViewOp, sender, op.principalId, op.opId,
      result.reason)
  core.projectCurrentState()

proc acceptJoinSnapshot*(core: CollaborativeSessionCore;
                         sender: PeerIdentity;
                         snapshot: SharedSessionSnapshot;
                         tail: openArray[ViewOpEnvelope] = []): ApplyResult =
  ## Install a join snapshot and its operation tail received on the
  ## connection bound to `sender`.
  ##
  ## The snapshot replaces the whole document, so it is accepted only from
  ## the session authority this replica recognises
  ## (`peer_binding.checkJoinSnapshotSender`). The tail is the authority's
  ## accepted log after the snapshot; each operation in it is applied through
  ## `applyRemoteViewOp` as forwarded by that authority, and the reducer
  ## still authorizes each one as the principal it names.
  if core.isNil:
    return rejected("missing collaborative session core")
  let decision = core.document.state.checkJoinSnapshotSender(sender, snapshot)
  if decision.status == asRejected:
    core.recordRemoteRejection(rmkJoinSnapshot, sender,
      snapshot.state.authority.principalId, "", decision.reason)
    return decision
  core.loadJoinSnapshot(snapshot)
  var tailApplied = 0
  var tailRejected = 0
  for op in tail:
    if core.applyRemoteViewOp(sender, op).status == asRejected:
      inc tailRejected
    else:
      inc tailApplied
  applied("snapshot loaded; tail applied=" & $tailApplied &
    " rejected=" & $tailRejected)

proc nextLocalViewOp*(core: CollaborativeSessionCore;
                      kind: ViewOpKind;
                      targetPath: string;
                      payload: JsonNode): ViewOpEnvelope =
  ## Build a local operation envelope and advance the actor clock.
  assert not core.isNil, "CollaborativeSessionCore is nil"
  core.actorSeq.inc
  core.lamport.inc
  let opId = core.localActorId & ":" & $core.actorSeq
  ViewOpEnvelope(
    protocolVersion: CurrentCollabProtocolVersion,
    sessionId: core.document.state.sessionId,
    principalId: core.localPrincipalId,
    actorId: core.localActorId,
    replicaId: core.localReplicaId,
    actorSeq: core.actorSeq,
    opId: opId,
    lamport: core.lamport,
    capabilityIds: @[],
    targetPath: targetPath,
    kind: kind,
    payload: if payload.isNil: newJObject() else: payload,
    unknownFields: newJObject(),
  )

proc dispatchLocalViewOp*(core: CollaborativeSessionCore;
                          kind: ViewOpKind;
                          targetPath: string;
                          payload: JsonNode): ApplyResult =
  ## Apply a local ViewOp and project the reducer output. No peer publish or
  ## gossip is performed in M2 local mode.
  if core.isNil:
    return rejected("missing collaborative session core")

  let op = core.nextLocalViewOp(kind, targetPath, payload)
  result = applyViewOp(core.document, op)
  var published = false
  if result.status != asRejected:
    core.localOperationLog.add op
    if core.collaborationEnabled and not core.publishLocalViewOp.isNil:
      published = core.publishLocalViewOp(op)
  core.dispatchLog.add LocalViewOpDispatch(
    op: op,
    result: result,
    localOnly: not published,
    publishedToPeer: published,
  )
  core.projectCurrentState()

proc joinSnapshot*(core: CollaborativeSessionCore): SharedSessionSnapshot =
  if core.isNil:
    return initSharedSessionDocument().snapshot
  core.document.snapshot

proc lastLocalOperation*(core: CollaborativeSessionCore): Option[ViewOpEnvelope] =
  if core.isNil or core.localOperationLog.len == 0:
    return none(ViewOpEnvelope)
  some(core.localOperationLog[^1])

proc liveAddTags*(core: CollaborativeSessionCore;
                  entries: openArray[AddWinsSetEntry];
                  id: string): seq[string] =
  ## Return live add tags for an observed-remove collapse/removal payload.
  for entry in entries:
    if entry.id == id:
      for tag in entry.addTags:
        if tag notin entry.removedAddTags:
          result.add tag
      return

proc liveWatchForExpression*(core: CollaborativeSessionCore;
                             expression: string): Option[SharedWatch] =
  if core.isNil:
    return none(SharedWatch)
  for watch in core.document.state.statePane.visibleWatches:
    if watch.expression == expression:
      return some(watch)
  none(SharedWatch)
