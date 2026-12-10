## Deterministic same-process collaboration transport.
##
## This module intentionally has no sockets, timers, DOM, or renderer coupling.
## Tests enqueue protocol messages, then explicitly choose delivery order,
## duplication, disconnect, and reconnect behavior.

import std/[options, sequtils]

import ../types

type
  InMemoryPeerId* = string

  InMemoryMessageKind* = enum
    imkViewOp,
    imkJoinSnapshot,
    imkBackendSnapshot

  InMemoryRoomMessage* = object
    kind*: InMemoryMessageKind
    fromPeerId*: InMemoryPeerId
      ## The room endpoint the message was sent from — the in-process stand-in
      ## for "which socket did these bytes arrive on".
    toPeerId*: InMemoryPeerId
    sender*: PeerIdentity
      ## **STAMPED BY THE ROOM AT DELIVERY** from its registry entry for
      ## `fromPeerId` (`registerPeer`, `bindPeerIdentity`). Whatever an
      ## enqueuer put here is overwritten, so a receiver can attribute the
      ## message to it; nothing inside `op` or `snapshot` can.
    op*: ViewOpEnvelope
    snapshot*: SharedSessionSnapshot
    backendSnapshot*: BackendDataSnapshotEnvelope
    tail*: seq[ViewOpEnvelope]

  InMemoryDelivery* = object
    message*: InMemoryRoomMessage
    delivered*: bool
    reason*: string

  InMemoryPeer* = ref object
    id*: InMemoryPeerId
    principalId*: PrincipalId
      ## The principal the room admitted this endpoint as. Empty for an
      ## endpoint registered without one: the room then binds nobody to it
      ## and receivers refuse what it sends.
    connected*: bool
    onMessage*: proc(message: InMemoryRoomMessage)

  InMemoryRoomTransport* = ref object
    peers*: seq[InMemoryPeer]
    pending*: seq[InMemoryRoomMessage]
    delivered*: seq[InMemoryDelivery]

proc newInMemoryRoomTransport*(): InMemoryRoomTransport =
  InMemoryRoomTransport(peers: @[], pending: @[], delivered: @[])

proc findPeerIndex(room: InMemoryRoomTransport; peerId: InMemoryPeerId): int =
  if room.isNil:
    return -1
  for i, peer in room.peers:
    if peer.id == peerId:
      return i
  -1

proc admitAs(peer: InMemoryPeer; principalId: PrincipalId) =
  ## Bind `peer` to `principalId`. An endpoint keeps the principal it was
  ## first admitted with: binding it to another one raises, because silently
  ## rebinding a live endpoint would re-attribute everything it sends from
  ## then on.
  if peer.principalId.len > 0 and peer.principalId != principalId:
    raise newException(ValueError,
      "room endpoint " & peer.id & " is already bound to principal " &
      peer.principalId)
  peer.principalId = principalId

proc registerPeer*(room: InMemoryRoomTransport;
                   peerId: InMemoryPeerId;
                   principalId: PrincipalId;
                   onMessage: proc(message: InMemoryRoomMessage)) =
  ## Admit endpoint `peerId` as `principalId` and deliver its inbound
  ## messages to `onMessage`.
  ##
  ## Re-registering an endpoint replaces its callback but never its
  ## principal (see `admitAs`).
  if room.isNil:
    return
  let existing = room.findPeerIndex(peerId)
  if existing >= 0:
    room.peers[existing].admitAs(principalId)
    room.peers[existing].connected = true
    room.peers[existing].onMessage = onMessage
  else:
    room.peers.add InMemoryPeer(
      id: peerId,
      principalId: principalId,
      connected: true,
      onMessage: onMessage,
    )

proc bindPeerIdentity*(room: InMemoryRoomTransport;
                       peerId: InMemoryPeerId;
                       principalId: PrincipalId) =
  ## Admit a SEND-ONLY endpoint — an authority or backend that sends into the
  ## room without receiving from it — as `principalId`.
  ##
  ## For an endpoint already registered this only checks (or sets, if it was
  ## admitted as nobody) its principal; its callback and connection state are
  ## left alone.
  if room.isNil:
    return
  let existing = room.findPeerIndex(peerId)
  if existing >= 0:
    room.peers[existing].admitAs(principalId)
  else:
    room.peers.add InMemoryPeer(
      id: peerId,
      principalId: principalId,
      connected: false,
      onMessage: nil,
    )

proc boundIdentity*(room: InMemoryRoomTransport;
                    peerId: InMemoryPeerId): PeerIdentity =
  ## The identity the room admitted endpoint `peerId` as; an unbound
  ## identity (empty principal) for an endpoint it never admitted.
  let index = room.findPeerIndex(peerId)
  if index < 0:
    return PeerIdentity(peerId: peerId)
  PeerIdentity(peerId: peerId, principalId: room.peers[index].principalId)

proc disconnectPeer*(room: InMemoryRoomTransport; peerId: InMemoryPeerId) =
  let index = room.findPeerIndex(peerId)
  if index >= 0:
    room.peers[index].connected = false

proc reconnectPeer*(room: InMemoryRoomTransport; peerId: InMemoryPeerId) =
  let index = room.findPeerIndex(peerId)
  if index >= 0:
    room.peers[index].connected = true

proc isConnected*(room: InMemoryRoomTransport; peerId: InMemoryPeerId): bool =
  let index = room.findPeerIndex(peerId)
  index >= 0 and room.peers[index].connected

proc enqueue*(room: InMemoryRoomTransport; message: InMemoryRoomMessage) =
  if room.isNil:
    return
  room.pending.add message

proc enqueueViewOp*(room: InMemoryRoomTransport;
                    fromPeerId, toPeerId: InMemoryPeerId;
                    op: ViewOpEnvelope) =
  room.enqueue InMemoryRoomMessage(
    kind: imkViewOp,
    fromPeerId: fromPeerId,
    toPeerId: toPeerId,
    op: op,
  )

proc enqueueJoinSnapshot*(room: InMemoryRoomTransport;
                          fromPeerId, toPeerId: InMemoryPeerId;
                          snapshot: SharedSessionSnapshot;
                          tail: seq[ViewOpEnvelope]) =
  room.enqueue InMemoryRoomMessage(
    kind: imkJoinSnapshot,
    fromPeerId: fromPeerId,
    toPeerId: toPeerId,
    snapshot: snapshot,
    tail: tail,
  )

proc enqueueBackendSnapshot*(room: InMemoryRoomTransport;
                             fromPeerId, toPeerId: InMemoryPeerId;
                             snapshot: BackendDataSnapshotEnvelope) =
  room.enqueue InMemoryRoomMessage(
    kind: imkBackendSnapshot,
    fromPeerId: fromPeerId,
    toPeerId: toPeerId,
    backendSnapshot: snapshot,
  )

proc duplicatePending*(room: InMemoryRoomTransport; index: int) =
  if room.isNil or index < 0 or index >= room.pending.len:
    return
  room.pending.add room.pending[index]

proc duplicateAllPending*(room: InMemoryRoomTransport) =
  if room.isNil:
    return
  let original = room.pending
  for message in original:
    room.pending.add message

proc pendingCount*(room: InMemoryRoomTransport): int =
  if room.isNil: 0 else: room.pending.len

proc pendingKinds*(room: InMemoryRoomTransport): seq[InMemoryMessageKind] =
  if room.isNil:
    return @[]
  room.pending.mapIt(it.kind)

proc deliverPending*(room: InMemoryRoomTransport; index = 0): Option[InMemoryDelivery] =
  if room.isNil or index < 0 or index >= room.pending.len:
    return none(InMemoryDelivery)

  var message = room.pending[index]
  room.pending.delete(index)
  # The receiver learns who sent this from the room, not from the message.
  message.sender = room.boundIdentity(message.fromPeerId)
  let peerIndex = room.findPeerIndex(message.toPeerId)
  var delivery = InMemoryDelivery(message: message)
  if peerIndex < 0:
    delivery.reason = "unknown peer"
  elif not room.peers[peerIndex].connected:
    delivery.reason = "peer disconnected"
  else:
    delivery.delivered = true
    if not room.peers[peerIndex].onMessage.isNil:
      room.peers[peerIndex].onMessage(message)
  room.delivered.add delivery
  some(delivery)

proc deliverAll*(room: InMemoryRoomTransport) =
  if room.isNil:
    return
  while room.pending.len > 0:
    discard room.deliverPending(0)

proc deliverReverse*(room: InMemoryRoomTransport) =
  if room.isNil:
    return
  while room.pending.len > 0:
    discard room.deliverPending(room.pending.high)
