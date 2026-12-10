## The peer identity comes from the session, not from the message.
##
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_collab_bound_identity.nim
##
## Every collaboration message names a principal — a `ViewOpEnvelope`'s
## `principalId`, a join snapshot's session authority, a backend snapshot's
## `emittedByPrincipalId` — and the reducer authorizes by that name. These
## cases send, on one participant's connection, messages that name ANOTHER
## participant (the host, the driver), and hold the receiver to the identity
## the connection layer bound to the connection (`types.PeerIdentity`):
##
## * every such message is refused, and the refusal is logged — in the
##   receiver's `remoteRejections` and in the authority's audit log — under
##   the participant who actually sent it, with the name it used kept beside
##   it;
## * each participant's own messages, and what the session authority forwards
##   on its own connection, are still accepted (the controls).
##
## The connections are the in-memory room's (`transport/in_memory`), which
## stamps each delivered message with the identity it admitted the sending
## endpoint as, and the WebRTC frame codec with the DataChannel's remote
## identity passed as the glue passes it. No real network is involved.

import std/[algorithm, json, sequtils, strutils, unittest]

import ../../backend/mock_backend
import ../../collab/[authority, backend_snapshots, capabilities, codec, reducer,
  session_core, snapshot, types]
import ../../collab/transport/[in_memory, webrtc]

const
  Session = "bound-identity-session"
  Host: PrincipalId = "principal-host"
    ## The session authority and the backend owner.
  Driver: PrincipalId = "principal-driver"
    ## Holds `capControlDebugger` and the driver lease `lease-driver`.
  Guest: PrincipalId = "principal-guest"
    ## An invited participant: it may observe and select in the calltrace.

let
  fromHost = PeerIdentity(peerId: "host", principalId: Host)
  fromDriver = PeerIdentity(peerId: "driver", principalId: Driver)
  fromGuest = PeerIdentity(peerId: "guest", principalId: Guest)

var nextLamport = 100'u64

proc envelope(kind: ViewOpKind; principalId: PrincipalId; actorId: ActorId;
              targetPath: string; payload: JsonNode;
              capabilityIds: seq[CapabilityGrantId] = @[]): ViewOpEnvelope =
  inc nextLamport
  ViewOpEnvelope(
    protocolVersion: CurrentCollabProtocolVersion,
    sessionId: Session,
    principalId: principalId,
    actorId: actorId,
    replicaId: actorId & "-replica",
    actorSeq: nextLamport,
    opId: actorId & ":" & $nextLamport,
    lamport: nextLamport,
    capabilityIds: capabilityIds,
    targetPath: targetPath,
    kind: kind,
    payload: payload,
    unknownFields: newJObject())

proc capabilityGrant(issuer: PrincipalId; actorId: ActorId;
                     grantId: CapabilityGrantId; subject: PrincipalId;
                     capabilities: openArray[CapabilityKind];
                     targetPaths: openArray[string]): ViewOpEnvelope =
  envelope(vokGrantCapabilities, issuer, actorId, "capabilityGrants", %*{
    "grantId": grantId,
    "subject": subject,
    "capabilities": capabilities.mapIt($it),
    "targetPaths": targetPaths.toSeq,
  })

proc driverGrant(principalId: PrincipalId; actorId: ActorId;
                 holder: PrincipalId; leaseId: string): ViewOpEnvelope =
  envelope(vokGrantDriver, principalId, actorId, "activeDriver",
    %*{"principalId": holder, "leaseId": leaseId})

proc calltraceSelection(principalId: PrincipalId; actorId: ActorId;
                        entryId: string): ViewOpEnvelope =
  envelope(vokSetCalltraceSelection, principalId, actorId,
    "calltrace.selectedEntry", %*{"entryId": entryId})

proc debugCommand(principalId: PrincipalId; actorId: ActorId;
                  leaseId: string): ViewOpEnvelope =
  envelope(vokDebugCommand, principalId, actorId, "debugger.commands", %*{
    "command": "next",
    "leaseId": leaseId,
    "args": {"threadId": 1},
  }, capabilityIds = @["grant-driver"])

proc sessionDocument(authorityPrincipalId: PrincipalId): SharedSessionDocument =
  ## The session as its host set it up: the guest may select in the
  ## calltrace, the driver may drive and holds `lease-driver`.
  result = initSharedSessionDocument(
    sessionId = Session,
    traceIdentity = "bound-identity-trace",
    authorityPrincipalId = authorityPrincipalId,
    backendOwnerId = authorityPrincipalId)
  for op in [
      capabilityGrant(Host, "actor-host", "grant-guest", Guest,
        [capObserve, capMutateSharedViewState], ["calltrace"]),
      capabilityGrant(Host, "actor-host", "grant-driver", Driver,
        [capControlDebugger], ["activeDriver", "debugger.commands"]),
      driverGrant(Host, "actor-host", Driver, "lease-driver")]:
    doAssert result.applyViewOp(op).status == asApplied

proc hostReplica(): CollaborativeSessionCore =
  ## The host's replica of the session.
  result = createCollaborativeSessionCore(
    sessionId = Session,
    traceIdentity = "bound-identity-trace",
    localPrincipalId = Host,
    localActorId = "actor-host",
    localReplicaId = "replica-host",
    backendOwnerId = Host)
  result.loadJoinSnapshot(sessionDocument(Host).snapshot)

proc joinerReplica(): CollaborativeSessionCore =
  ## A participant that has not joined yet: its invite named the host as the
  ## session authority, and it holds an empty document for the session.
  result = createCollaborativeSessionCore(
    sessionId = Session,
    traceIdentity = "bound-identity-trace",
    localPrincipalId = Guest,
    localActorId = "actor-guest",
    localReplicaId = "replica-guest",
    backendOwnerId = Host)
  result.loadJoinSnapshot(initSharedSessionDocument(
    sessionId = Session,
    traceIdentity = "bound-identity-trace",
    authorityPrincipalId = Host,
    backendOwnerId = Host).snapshot)

proc receive(core: CollaborativeSessionCore;
             message: InMemoryRoomMessage): ApplyResult =
  ## What a replica does with a message the room delivers: every kind goes
  ## through the entry point that holds it to `message.sender`.
  case message.kind
  of imkViewOp:
    core.applyRemoteViewOp(message.sender, message.op)
  of imkJoinSnapshot:
    core.acceptJoinSnapshot(message.sender, message.snapshot, message.tail)
  of imkBackendSnapshot:
    core.acceptBackendSnapshot(message.sender, message.backendSnapshot)

type
  Room = ref object
    ## An in-memory room with one receiving replica, `receiver`, at endpoint
    ## `receiverPeerId`, and the other participants as sending endpoints.
    transport: InMemoryRoomTransport
    receiver: CollaborativeSessionCore
    receiverPeerId: string
    results: seq[ApplyResult]
    delivered: seq[InMemoryRoomMessage]

proc newRoom(receiver: CollaborativeSessionCore;
             receiverPeerId: string;
             receiverPrincipalId: PrincipalId): Room =
  let room = Room(transport: newInMemoryRoomTransport(), receiver: receiver,
    receiverPeerId: receiverPeerId)
  room.transport.registerPeer(receiverPeerId, receiverPrincipalId,
    proc(message: InMemoryRoomMessage) =
      room.delivered.add message
      room.results.add room.receiver.receive(message))
  for endpoint in [fromHost, fromDriver, fromGuest]:
    if endpoint.peerId != receiverPeerId:
      room.transport.bindPeerIdentity(endpoint.peerId, endpoint.principalId)
  room

proc deliver(room: Room): ApplyResult =
  let before = room.results.len
  room.transport.deliverAll()
  doAssert room.results.len == before + 1,
    "exactly one message reaches the receiver"
  room.results[^1]

proc sendOp(room: Room; fromPeerId: string; op: ViewOpEnvelope): ApplyResult =
  room.transport.enqueueViewOp(fromPeerId, room.receiverPeerId, op)
  room.deliver()

proc sendJoinSnapshot(room: Room; fromPeerId: string;
                      snapshot: SharedSessionSnapshot;
                      tail: seq[ViewOpEnvelope] = @[]): ApplyResult =
  room.transport.enqueueJoinSnapshot(fromPeerId, room.receiverPeerId,
    snapshot, tail)
  room.deliver()

proc sendBackendSnapshot(room: Room; fromPeerId: string;
                         snapshot: BackendDataSnapshotEnvelope): ApplyResult =
  room.transport.enqueueBackendSnapshot(fromPeerId, room.receiverPeerId,
    snapshot)
  room.deliver()

proc hostRoom(): Room =
  newRoom(hostReplica(), "host", Host)

proc grantIds(state: SharedSessionViewState): seq[CapabilityGrantId] =
  state.capabilityGrants.mapIt(it.id)

proc checkLoggedAsSender(core: CollaborativeSessionCore;
                         kind: RemoteMessageKind;
                         sender: PeerIdentity;
                         claimed: PrincipalId;
                         opId: ViewOpId = "") =
  ## The last refusal is attributed to `sender` — the connection — with the
  ## name the message used, `claimed`, kept beside it and nowhere else.
  check core.remoteRejections.len > 0
  if core.remoteRejections.len == 0:
    return
  let entry = core.remoteRejections[^1]
  check entry.kind == kind
  check entry.sender == sender
  check entry.claimedPrincipalId == claimed
  check entry.reason.len > 0
  if opId.len > 0:
    check entry.opId == opId

suite "collaboration: the peer identity comes from the connection, not the message":

  test "a capability grant naming the host is refused on the guest's connection and logged as the guest's":
    let room = hostRoom()
    let grantsBefore = room.receiver.document.state.grantIds
    let named = capabilityGrant(Host, "actor-guest", "grant-self", Guest,
      [capGrantCapabilities, capControlDebugger, capHostBackend],
      [""])

    let result = room.sendOp("guest", named)

    check result.status == asRejected
    check "principal-host" in result.reason
    check room.receiver.document.state.grantIds == grantsBefore
    check not room.receiver.document.state.hasLiveCapability(
      Guest, capControlDebugger)
    room.receiver.checkLoggedAsSender(rmkViewOp, fromGuest, Host, named.opId)

  test "the driver lease is neither granted nor revoked in the host's name from the guest's connection":
    let room = hostRoom()

    let leaseGrant = room.sendOp("guest",
      driverGrant(Host, "actor-guest", Guest, "lease-guest"))
    check leaseGrant.status == asRejected
    room.receiver.checkLoggedAsSender(rmkViewOp, fromGuest, Host)

    let revoke = room.sendOp("guest", envelope(vokRevokeDriver, Host,
      "actor-guest", "activeDriver", %*{"leaseId": "lease-driver"}))
    check revoke.status == asRejected
    room.receiver.checkLoggedAsSender(rmkViewOp, fromGuest, Host)

    let driver = room.receiver.document.state.activeDriver
    check driver.principalId == Driver
    check driver.leaseId == "lease-driver"
    check "lease-driver" notin room.receiver.document.state.closedDriverLeases
    check room.receiver.remoteRejections.len == 2

  test "another participant's name is refused like the host's, and that participant's own message is not":
    let room = hostRoom()
    let release = envelope(vokReleaseDriver, Driver, "actor-driver",
      "activeDriver", %*{"principalId": Driver, "leaseId": "lease-driver"})

    let fromTheGuest = room.sendOp("guest", release)
    check fromTheGuest.status == asRejected
    check room.receiver.document.state.activeDriver.leaseId == "lease-driver"
    room.receiver.checkLoggedAsSender(rmkViewOp, fromGuest, Driver,
      release.opId)

    # Control: the same release, on the driver's own connection.
    let fromTheDriver = room.sendOp("driver", release)
    check fromTheDriver.status == asApplied
    check room.receiver.document.state.activeDriver.principalId.len == 0
    check room.receiver.remoteRejections.len == 1

  test "naming yourself as a lease's holder does not release a lease the session gave to another participant":
    let room = hostRoom()
    # The guest's own name on the guest's own connection, so the connection
    # check passes: what is wrong is the claim that the guest holds
    # `lease-driver`, which the session gave to the driver.
    let claim = envelope(vokReleaseDriver, Guest, "actor-guest",
      "activeDriver", %*{"principalId": Guest, "leaseId": "lease-driver"})

    let result = room.sendOp("guest", claim)

    check result.status == asRejected
    let state = room.receiver.document.state
    check state.activeDriver.principalId == Driver
    check state.activeDriver.leaseId == "lease-driver"
    check "lease-driver" notin state.closedDriverLeases
    room.receiver.checkLoggedAsSender(rmkViewOp, fromGuest, Guest, claim.opId)

    # Control: the driver releases the lease it was given.
    let own = room.sendOp("driver", envelope(vokReleaseDriver, Driver,
      "actor-driver", "activeDriver",
      %*{"principalId": Driver, "leaseId": "lease-driver"}))
    check own.status == asApplied
    check room.receiver.document.state.activeDriver.principalId.len == 0
    check "lease-driver" in room.receiver.document.state.closedDriverLeases
    check room.receiver.remoteRejections.len == 1

  test "a lease nobody has been given cannot be closed ahead of its grant":
    let room = hostRoom()
    let early = room.sendOp("guest", envelope(vokReleaseDriver, Guest,
      "actor-guest", "activeDriver",
      %*{"principalId": Guest, "leaseId": "lease-next"}))
    check early.status == asRejected
    check "lease-next" notin room.receiver.document.state.closedDriverLeases

    # The driver then takes that lease, and the grant takes effect.
    let taken = room.sendOp("driver",
      driverGrant(Driver, "actor-driver", Driver, "lease-next"))
    check taken.status == asApplied
    check room.receiver.document.state.activeDriver.principalId == Driver
    check room.receiver.document.state.activeDriver.leaseId == "lease-next"

  test "who holds each lease travels in the join snapshot, so a joiner agrees on a holder's release":
    # The host lets the guest drive, then takes over with a newer lease: the
    # guest's `lease-guest` is superseded but still the guest's to release.
    # The guest holds no capability to change the driver, so only the record
    # of its lease can let its release through.
    var hostDocument = sessionDocument(Host)
    check hostDocument.applyViewOp(
      driverGrant(Host, "actor-host", Guest, "lease-guest")).status == asApplied
    check hostDocument.applyViewOp(
      driverGrant(Host, "actor-host", Host, "lease-host")).status == asApplied
    check hostDocument.state.activeDriver.leaseId == "lease-host"
    check not hostDocument.state.hasLiveCapability(Guest, capControlDebugger,
      "activeDriver")

    # The snapshot crosses the wire as JSON, as a join snapshot does.
    var joinerDocument = parseSharedSessionSnapshot(
      parseJson($hostDocument.snapshot.toJson)).documentFromSnapshot
    check joinerDocument.state.driverLeaseHolders ==
      hostDocument.state.driverLeaseHolders
    check joinerDocument.state.driverLeaseGivenTo("lease-guest", Guest)
    check not joinerDocument.state.driverLeaseGivenTo("lease-guest", Driver)

    let release = envelope(vokReleaseDriver, Guest, "actor-guest",
      "activeDriver", %*{"principalId": Guest, "leaseId": "lease-guest"})
    check hostDocument.applyViewOp(release).status == asApplied
    check joinerDocument.applyViewOp(release).status == asApplied
    check $hostDocument.state.toJson == $joinerDocument.state.toJson
    check "lease-guest" in joinerDocument.state.closedDriverLeases
    check joinerDocument.state.activeDriver.leaseId == "lease-host"

  test "a snapshot without lease records still lets the active driver release its own lease":
    # A snapshot written before the records existed: the active driver
    # register is the only record, and it vouches for its own lease alone.
    # The guest drives here because it holds no capability to change the
    # driver, so nothing but that register can let its release through.
    var document = sessionDocument(Host)
    check document.applyViewOp(
      driverGrant(Host, "actor-host", Guest, "lease-guest")).status == asApplied
    let node = document.snapshot.toJson
    node["state"].delete("driverLeaseHolders")
    var older = parseSharedSessionSnapshot(node).documentFromSnapshot
    check older.state.driverLeaseHolders.len == 0
    check older.state.activeDriver.principalId == Guest

    check older.applyViewOp(envelope(vokReleaseDriver, "principal-viewer",
      "actor-viewer", "activeDriver",
      %*{"principalId": "principal-viewer", "leaseId": "lease-guest"})).status ==
        asRejected
    check older.applyViewOp(envelope(vokReleaseDriver, Guest, "actor-guest",
      "activeDriver", %*{"principalId": Guest, "leaseId": "lease-guest"})).status ==
        asApplied
    check older.state.activeDriver.principalId.len == 0
    check "lease-guest" in older.state.closedDriverLeases

  test "lease records converge: replicas that apply the same lease ops in any order agree":
    # Each holder's release follows the grant it releases, as it does in a
    # session (the holder learned its lease from that grant); everything else
    # may arrive in any order. The claim on `lease-b` names a holder the
    # session never recorded and is refused in every order.
    let base = initSharedSessionDocument(sessionId = Session,
      traceIdentity = "bound-identity-trace", authorityPrincipalId = Host,
      backendOwnerId = Host)
    let grantA = driverGrant(Host, "actor-host", Driver, "lease-a")
    let grantB = driverGrant(Host, "actor-host", Host, "lease-b")
    let releaseA = envelope(vokReleaseDriver, Driver, "actor-driver",
      "activeDriver", %*{"principalId": Driver, "leaseId": "lease-a"})
    let claimB = envelope(vokReleaseDriver, Guest, "actor-guest",
      "activeDriver", %*{"principalId": Guest, "leaseId": "lease-b"})
    let ops = [grantA, grantB, releaseA, claimB]

    var order = [0, 1, 2, 3]
    var canonical: seq[string]
    while true:
      if order.find(0) < order.find(2):
        var document = base
        for index in order:
          let outcome = document.applyViewOp(ops[index])
          if index == 3:
            check outcome.status == asRejected
          else:
            check outcome.status == asApplied
        check document.state.activeDriver.principalId == Host
        check document.state.activeDriver.leaseId == "lease-b"
        check document.state.closedDriverLeases == @["lease-a"]
        check document.state.driverLeaseHolders == @[
          DriverLeaseHolder(leaseId: "lease-a", principalId: Driver),
          DriverLeaseHolder(leaseId: "lease-b", principalId: Host)]
        canonical.add $document.state.toJson
      if not order.nextPermutation:
        break
    check canonical.len == 12
    check canonical.deduplicate.len == 1

  test "the guest's own operation is accepted on its own connection":
    let room = hostRoom()
    let named = calltraceSelection(Host, "actor-guest", "13")
    let own = calltraceSelection(Guest, "actor-guest", "12")

    check room.sendOp("guest", named).status == asRejected
    check room.sendOp("guest", own).status == asApplied
    check room.receiver.document.state.calltrace.selectedEntry.value == "12"
    check room.receiver.remoteRejections.len == 1
    room.receiver.checkLoggedAsSender(rmkViewOp, fromGuest, Host, named.opId)

  test "a join snapshot on the guest's connection does not replace the host's document":
    let room = hostRoom()
    let grantsBefore = room.receiver.document.state.grantIds

    # One that hands the session to the guest, and one that keeps the host
    # as its authority: neither came from the host.
    let handOver = initSharedSessionDocument(sessionId = Session,
      traceIdentity = "bound-identity-trace", authorityPrincipalId = Guest,
      backendOwnerId = Guest).snapshot
    let keepHost = initSharedSessionDocument(sessionId = Session,
      traceIdentity = "bound-identity-trace", authorityPrincipalId = Host,
      backendOwnerId = Host).snapshot

    check room.sendJoinSnapshot("guest", handOver).status == asRejected
    room.receiver.checkLoggedAsSender(rmkJoinSnapshot, fromGuest, Guest)
    check room.sendJoinSnapshot("guest", keepHost).status == asRejected
    room.receiver.checkLoggedAsSender(rmkJoinSnapshot, fromGuest, Host)

    let state = room.receiver.document.state
    check state.authority.principalId == Host
    check state.authority.backendOwnerId == Host
    check state.grantIds == grantsBefore
    check state.activeDriver.leaseId == "lease-driver"

  test "a backend snapshot naming the owner is refused on the guest's connection":
    let room = hostRoom()
    let named = backendSnapshot(sessionId = Session, backendOwnerId = Host,
      emittedByPrincipalId = Host, family = "debugger", backendEpoch = 99,
      payload = %*{"rrTicks": 123456, "file": "other.nim", "line": 7})

    check room.sendBackendSnapshot("guest", named).status == asRejected
    check room.receiver.document.state.backendSnapshots.len == 0
    room.receiver.checkLoggedAsSender(rmkBackendSnapshot, fromGuest, Host)

    # Control: the owner's backend, on the owner's connection.
    let backendRoom = newRoom(hostReplica(), "host", Host)
    backendRoom.transport.bindPeerIdentity("backend", Host)
    check backendRoom.sendBackendSnapshot("backend", named).status == asApplied
    check backendRoom.receiver.document.state.backendSnapshots.len == 1
    check backendRoom.receiver.remoteRejections.len == 0

  test "a joiner takes the host's snapshot and the tail it forwards, and nobody else's":
    # The host's document, a snapshot of it, and an operation the host
    # accepted after the snapshot: the tail a joiner is sent with it.
    var host = sessionDocument(Host)
    let joinSnapshot = host.snapshot
    let tailOp = calltraceSelection(Guest, "actor-guest", "21")
    check host.applyViewOp(tailOp).status == asApplied

    let fromOther = newRoom(joinerReplica(), "joiner", Guest)
    fromOther.transport.bindPeerIdentity("other", "principal-other")
    check fromOther.sendJoinSnapshot("other", joinSnapshot,
      @[tailOp]).status == asRejected
    check fromOther.receiver.document.state.grantIds.len == 0
    fromOther.receiver.checkLoggedAsSender(rmkJoinSnapshot,
      PeerIdentity(peerId: "other", principalId: "principal-other"), Host)

    # Control: the same snapshot and tail on the host's connection.
    let joiner = newRoom(joinerReplica(), "joiner", Guest)
    let joined = joiner.sendJoinSnapshot("host", joinSnapshot, @[tailOp])
    check joined.status == asApplied
    check "tail applied=1 rejected=0" in joined.reason
    let state = joiner.receiver.document.state
    check state.authority.principalId == Host
    check state.grantIds == host.state.grantIds
    check state.calltrace.selectedEntry.value == "21"
    check joiner.receiver.remoteRejections.len == 0

    # The host forwards another participant's accepted operation on its own
    # connection; the reducer still authorizes it as that participant.
    let forwarded = joiner.sendOp("host",
      envelope(vokReleaseDriver, Driver, "actor-driver", "activeDriver",
        %*{"principalId": Driver, "leaseId": "lease-driver"}))
    check forwarded.status == asApplied
    check joiner.receiver.document.state.activeDriver.principalId.len == 0

    # A participant that is not the authority cannot forward one.
    let relayed = joiner.sendOp("driver",
      calltraceSelection(Guest, "actor-guest", "22"))
    check relayed.status == asRejected
    joiner.receiver.checkLoggedAsSender(rmkViewOp, fromDriver, Guest)

  test "frames on a DataChannel are attributed to the channel's remote end":
    let core = hostReplica()
    let grantsBefore = core.document.state.grantIds

    let viewOp = parseWebRtcFrame(encodeViewOpFrame("host", "guest",
      capabilityGrant(Host, "actor-guest", "grant-self", Guest,
        [capControlDebugger], [""])))
    check core.applyWebRtcFrame(fromGuest, viewOp).status == asRejected
    core.checkLoggedAsSender(rmkViewOp, fromGuest, Host)

    let join = parseWebRtcFrame(encodeJoinSnapshotFrame("host", "guest",
      initSharedSessionDocument(sessionId = Session,
        traceIdentity = "bound-identity-trace", authorityPrincipalId = Guest,
        backendOwnerId = Guest).snapshot, @[]))
    check core.applyWebRtcFrame(fromGuest, join).status == asRejected
    core.checkLoggedAsSender(rmkJoinSnapshot, fromGuest, Guest)

    let backend = parseWebRtcFrame(encodeBackendSnapshotFrame("host", "guest",
      backendSnapshot(sessionId = Session, backendOwnerId = Host,
        emittedByPrincipalId = Host, family = "debugger", backendEpoch = 5,
        payload = %*{"rrTicks": 5})))
    check core.applyWebRtcFrame(fromGuest, backend).status == asRejected
    core.checkLoggedAsSender(rmkBackendSnapshot, fromGuest, Host)

    check core.document.state.authority.principalId == Host
    check core.document.state.grantIds == grantsBefore
    check core.document.state.backendSnapshots.len == 0
    check core.remoteRejections.len == 3

    # Control: the guest's own frame on its own channel.
    let own = parseWebRtcFrame(encodeViewOpFrame("guest", "host",
      calltraceSelection(Guest, "actor-guest", "31")))
    check core.applyWebRtcFrame(fromGuest, own).status == asApplied
    check core.document.state.calltrace.selectedEntry.value == "31"

  test "a debug command naming the driver is refused on the guest's connection and audited as the guest's":
    var doc = sessionDocument(Host)
    let mock = newMockBackendService(autoRespond = true)
    let authority = newBackendCommandAuthority(Host, mock.toBackendService())
    let named = debugCommand(Driver, "actor-guest", "lease-driver")

    let result = authority.submitViewOp(doc, fromGuest, named)

    check result.status == asRejected
    check authority.pending.len == 0
    check authority.acceptedCommands.len == 0
    check mock.receivedCommands.len == 0
    check authority.auditLog.len == 1
    let entry = authority.auditLog[^1]
    check entry.kind == aekDebugCommandRejected
    check entry.principalId == Guest
    check entry.senderPeerId == "guest"
    check entry.senderPrincipalId == Guest
    check entry.claimedPrincipalId == Driver
    check entry.opId == named.opId

    # Control: the driver's own command, on the driver's connection.
    let own = debugCommand(Driver, "actor-driver", "lease-driver")
    check authority.submitViewOp(doc, fromDriver, own).status != asRejected
    check authority.acceptedCommands.mapIt(it.principalId) == @[Driver]
    check mock.receivedCommands.mapIt(it.command) == @["next"]
    let accepted = authority.auditLog[^1]
    check accepted.kind == aekDebugCommandAccepted
    check accepted.principalId == Driver
    check accepted.senderPrincipalId == Driver
    check accepted.claimedPrincipalId == Driver

  test "a capability grant naming the host is audited as the guest's":
    var doc = sessionDocument(Host)
    let authority = newBackendCommandAuthority(Host, nil)
    let named = capabilityGrant(Host, "actor-guest", "grant-self", Guest,
      [capControlDebugger], [""])

    check authority.submitViewOp(doc, fromGuest, named).status == asRejected
    check "grant-self" notin doc.state.grantIds
    let entry = authority.auditLog[^1]
    check entry.kind == aekCapabilityDenied
    check entry.principalId == Guest
    check entry.senderPrincipalId == Guest
    check entry.claimedPrincipalId == Host

    # Control: the host's own grant, on the host's connection.
    let own = capabilityGrant(Host, "actor-host", "grant-guest-more", Guest,
      [capManageWatches], ["statePane"])
    check authority.submitViewOp(doc, fromHost, own).status == asApplied
    check "grant-guest-more" in doc.state.grantIds
    check authority.auditLog[^1].kind == aekCapabilityGranted
    check authority.auditLog[^1].principalId == Host

  test "the room stamps the identity it admitted, whatever the message carries":
    let room = hostRoom()
    var message = InMemoryRoomMessage(
      kind: imkViewOp,
      fromPeerId: "guest",
      toPeerId: "host",
      sender: fromHost,
      op: capabilityGrant(Host, "actor-guest", "grant-self", Guest,
        [capControlDebugger], [""]))
    room.transport.enqueue(message)
    check room.deliver().status == asRejected
    check room.delivered[^1].sender == fromGuest

    # An endpoint the room never admitted has no identity at all.
    let unadmitted = room.sendOp("unadmitted",
      calltraceSelection(Host, "actor-unadmitted", "41"))
    check unadmitted.status == asRejected
    check room.delivered[^1].sender.principalId.len == 0
    check room.receiver.remoteRejections[^1].sender.peerId == "unadmitted"
    check room.receiver.document.state.calltrace.selectedEntry.value != "41"

  test "a room endpoint keeps the principal it was admitted with":
    let transport = newInMemoryRoomTransport()
    transport.registerPeer("guest", Guest,
      proc(message: InMemoryRoomMessage) = discard)
    expect ValueError:
      transport.registerPeer("guest", Host,
        proc(message: InMemoryRoomMessage) = discard)
    expect ValueError:
      transport.bindPeerIdentity("guest", Host)
    check transport.boundIdentity("guest") == fromGuest
    # Registering again as the same principal only replaces the callback.
    transport.registerPeer("guest", Guest,
      proc(message: InMemoryRoomMessage) = discard)
    check transport.boundIdentity("guest") == fromGuest
