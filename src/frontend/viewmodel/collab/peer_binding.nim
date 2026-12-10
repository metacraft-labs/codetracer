## Attributing what arrives on a connection: the peer identity comes from the
## session, not from the message.
##
## Every collaboration message names a principal: a `ViewOpEnvelope` carries
## `principalId`, a join snapshot names its session authority, a backend
## snapshot carries `emittedByPrincipalId`. All three are written by the
## SENDER. The reducer authorizes an operation by the principal it names
## (`reducer.applyViewOp` asks `capabilities.hasLiveCapability` about
## `op.principalId`), so a peer that could name any principal it liked could
## act with that principal's grants — its own capability grants, the driver
## lease, a replacement for the whole session document.
##
## What a receiver can rely on is the identity the CONNECTION LAYER bound to
## the connection when it set it up (`types.PeerIdentity`): the in-memory
## room's registry, the local-socket room's admitted peers, the rendezvous
## service's record of a DataChannel's remote end. The routines here compare
## what a message claims with that binding, so that every entry point for
## remote input — `session_core.applyRemoteViewOp`,
## `session_core.acceptJoinSnapshot`,
## `backend_snapshots.applyRemoteBackendSnapshot` and
## `authority.submitDebugCommand` — applies the same rule from one place
## rather than a copy each.
##
## A claim is accepted when it names the connection's own principal, or when
## the connection belongs to the SESSION AUTHORITY, which forwards operations
## it has already accepted: the tail of a join snapshot, the hub's
## re-broadcast to the other peers. No other connection may carry another
## principal's message. Gossip through a peer that is not the authority would
## need operations that carry their own proof of origin (a signature), which
## this protocol does not have.

import ./[capabilities, reducer, types]

proc isBound*(peer: PeerIdentity): bool =
  ## Whether the connection layer bound a principal to the connection at all.
  peer.principalId.len > 0

proc describe*(peer: PeerIdentity): string =
  ## `principal (peer)`, for rejection reasons and logs.
  if peer.peerId.len > 0:
    "'" & peer.principalId & "' (peer '" & peer.peerId & "')"
  else:
    "'" & peer.principalId & "'"

proc checkSenderBinding*(state: SharedSessionViewState;
                         sender: PeerIdentity;
                         claimedPrincipalId: PrincipalId): ApplyResult =
  ## May a message that names `claimedPrincipalId` be attributed to it, given
  ## that it arrived on the connection bound to `sender`?
  ##
  ## `asApplied` when it may, `asRejected` with the reason when it may not.
  ## `state` is the receiver's document: its session authority is the only
  ## principal whose connection may forward another principal's message.
  if not sender.isBound:
    return rejected("the connection has no bound identity, so nothing it " &
      "carries is attributed to anyone")
  if claimedPrincipalId == sender.principalId:
    return applied("the named principal is the connection's own")
  if state.isSessionAuthority(sender.principalId):
    return applied("forwarded by the session authority")
  rejected("the message names principal '" & claimedPrincipalId &
    "' but arrived on the connection bound to " & sender.describe)

proc checkJoinSnapshotSender*(state: SharedSessionViewState;
                              sender: PeerIdentity;
                              snapshot: SharedSessionSnapshot): ApplyResult =
  ## May `snapshot`, received on the connection bound to `sender`, replace the
  ## receiver's document `state`?
  ##
  ## A join snapshot replaces everything — the grants, the driver lease, the
  ## authority itself — so it is taken only from the session authority the
  ## receiver already recognises (the one its invite bootstrap or its own
  ## hosting named), and only when it names that same authority: a snapshot
  ## can hand a session over, never hand it to somebody else. A host's own
  ## document names the host, so no other peer's snapshot can replace it.
  if not sender.isBound:
    return rejected("the connection has no bound identity, so a snapshot " &
      "on it cannot replace the session")
  let recognised = state.authority.principalId
  if recognised.len == 0 or sender.principalId != recognised:
    return rejected("a join snapshot is accepted only from this replica's " &
      "session authority '" & recognised & "', and this one arrived on the " &
      "connection bound to " & sender.describe)
  let named = snapshot.state.authority.principalId
  if named != recognised:
    return rejected("the join snapshot names '" & named & "' as its session " &
      "authority; a snapshot cannot move the session to another authority")
  if state.sessionId.len > 0 and snapshot.state.sessionId != state.sessionId:
    return rejected("the join snapshot is for session '" &
      snapshot.state.sessionId & "', not '" & state.sessionId & "'")
  applied("join snapshot from the session authority")
