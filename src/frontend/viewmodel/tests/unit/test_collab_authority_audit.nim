## The backend authority's command gate and audit trail, the authoritative
## backend-snapshot gate, and the telemetry events' redaction, case by case.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_authority_audit.nim
##
## The command cases run a real `BackendCommandAuthority` over the mock
## backend and read back what reached the backend, what was queued, and what
## the audit trail recorded. The telemetry cases read the event as it would be
## exported, because that is where a raw identifier would leak.

import std/[json, sequtils, strutils, unittest]

import isonim/core/[async_compat, signals]

import ../../backend/mock_backend
import ../../collab/[authority, backend_snapshots, reducer, telemetry, types]
import ../../store/replay_data_store
import collab_fixtures

const
  Driver = "principal-driver"
  DriverLease = "lease-driver"

proc driverDoc(): SharedSessionDocument =
  ## A session in which `Driver` may control the debugger and holds the lease.
  result = fixtureDoc()
  discard result.applyViewOp(grantEnvelope("grant-debug", Driver,
    "grant-debug-op", [capControlDebugger],
    ["activeDriver", "debugger.commands"], 1))
  discard result.applyViewOp(envelope(vokGrantDriver, "driver-grant-op", 2,
    targetPath = "activeDriver",
    payload = %*{"principalId": Driver, "leaseId": DriverLease}))

proc debugEnvelope(opId, command: string; lamport: uint64): ViewOpEnvelope =
  envelope(vokDebugCommand, opId, lamport,
    principalId = Driver,
    actorId = "actor-driver",
    targetPath = "debugger.commands",
    capabilityIds = @["grant-debug"],
    payload = %*{"command": command, "leaseId": DriverLease,
                 "args": {"threadId": 1}})

proc newAuthority(): (BackendCommandAuthority, MockBackendService) =
  let mock = newMockBackendService(autoRespond = true)
  (newBackendCommandAuthority(FixtureBackendOwner, mock.toBackendService()),
   mock)

proc settle() =
  ## Run the completions the mock backend has already resolved, so a queued
  ## command behind them is sent. The queue sends one command at a time.
  for _ in 0 ..< 8:
    drainPlatformCallbacks()

proc debuggerFacts(epoch: uint64; facts: JsonNode;
                   emittedBy = FixtureBackendOwner;
                   owner = FixtureBackendOwner;
                   family = "debugger";
                   sessionId = FixtureSession): BackendDataSnapshotEnvelope =
  backendSnapshot(sessionId = sessionId, backendOwnerId = owner,
    emittedByPrincipalId = emittedBy, family = family,
    backendEpoch = epoch, payload = facts)

suite "collaboration backend authority: commands and audit":

  test "the step-over spellings reach the backend under their canonical names":
    var doc = driverDoc()
    let (authority, mock) = newAuthority()
    check authority.submitDebugCommand(doc,
      debugEnvelope("debug-over", "stepOver", 3)).status != asRejected
    check authority.submitDebugCommand(doc,
      debugEnvelope("debug-back-over", "reverseStepOver", 4)).status != asRejected
    settle()
    check mock.receivedCommands.mapIt(it.command) == @["next", "stepBack"]
    check authority.acceptedCommands.mapIt(it.command) == @["next", "stepBack"]

  test "the driver may seek to an event id like any other move":
    var doc = driverDoc()
    let (authority, mock) = newAuthority()
    check isDriverOnlyDebugCommand("ct/seek-to-geid")
    check authority.submitDebugCommand(doc,
      debugEnvelope("debug-seek", "ct/seek-to-geid", 3)).status != asRejected
    settle()
    check mock.receivedCommands.mapIt(it.command) == @["ct/seek-to-geid"]

  test "a request that is not a move is refused before the reducer and never queued":
    var doc = driverDoc()
    let (authority, mock) = newAuthority()
    let revision = doc.state.revision
    check authority.submitDebugCommand(doc,
      debugEnvelope("debug-threads", "threads", 3)).status == asRejected
    settle()
    check mock.receivedCommands.len == 0
    check authority.acceptedCommands.len == 0
    check authority.pending.len == 0
    check doc.state.revision == revision
    check authority.auditLog.mapIt(it.kind) == @[aekDebugCommandRejected]

  test "a debug command delivered twice reaches the backend once":
    var doc = driverDoc()
    let (authority, mock) = newAuthority()
    let step = debugEnvelope("debug-step", "stepIn", 3)
    check authority.submitDebugCommand(doc, step).status != asRejected
    check authority.submitDebugCommand(doc, step).status == asDuplicate
    settle()
    check mock.receivedCommands.mapIt(it.command) == @["stepIn"]
    check authority.acceptedCommands.len == 1
    check authority.pending.len == 0

  test "the audit trail numbers every entry and records a refused grant or revoke as denied":
    var doc = fixtureDoc()
    let (authority, _) = newAuthority()
    let ops = [
      grantEnvelope("grant-w", FixtureUser, "grant-op", [capManageWatches], [], 1),
      grantEnvelope("grant-x", FixtureUser, "grant-by-user", [capManageWatches],
        [], 2, issuer = FixtureUser),
      revokeEnvelope("grant-w", "revoke-by-user", 3, issuer = FixtureUser),
      envelope(vokRevokeCapabilities, "revoke-by-id", 4,
        targetPath = "capabilityGrants", payload = %*{"id": "grant-w"}),
    ]
    for op in ops:
      authority.auditViewOp(op, doc.applyViewOp(op))
    check authority.auditLog.mapIt(it.kind) == @[aekCapabilityGranted,
      aekCapabilityDenied, aekCapabilityDenied, aekCapabilityRevoked]
    check authority.auditLog.mapIt(it.status) ==
      @[asApplied, asRejected, asRejected, asApplied]
    check authority.auditLog.mapIt(it.grantId) ==
      @["grant-w", "grant-x", "grant-w", "grant-w"]
    check authority.auditLog.mapIt(it.sequence) == @[1'u64, 2, 3, 4]

suite "collaboration backend authority: authoritative backend snapshots":

  test "only the session's backend owner, or a principal it lets host the backend, publishes backend facts":
    var doc = fixtureDoc()
    discard doc.applyViewOp(grantEnvelope("grant-observe", "principal-observer",
      "grant-observe-op", [capObserve], [], 1))
    discard doc.applyViewOp(grantEnvelope("grant-host", "principal-host",
      "grant-host-op", [capHostBackend], ["backend"], 2))
    let facts = %*{"rrTicks": 10, "status": "dsIdle"}

    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(1, facts,
      emittedBy = "principal-elsewhere",
      owner = "principal-elsewhere")).status == asRejected
    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(1, facts,
      emittedBy = "principal-stranger")).status == asRejected
    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(1, facts,
      emittedBy = "principal-observer")).status == asRejected
    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(1, facts,
      sessionId = "session-other")).status == asRejected
    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(1, facts,
      family = "")).status == asRejected
    check doc.state.backendSnapshots.len == 0

    let revision = doc.state.revision
    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(1, facts,
      emittedBy = "principal-host")).status == asApplied
    check doc.state.revision == revision + 1
    check doc.applyAuthoritativeBackendSnapshot(debuggerFacts(2, facts)).status ==
      asApplied
    check doc.state.revision == revision + 2
    check doc.state.backendSnapshots.mapIt(it.backendEpoch) == @[2'u64]

  test "a refused snapshot is not projected, and a negative counter projects as zero":
    var doc = fixtureDoc()
    let store = createReplayDataStore(
      newMockBackendService(autoRespond = true).toBackendService())
    check doc.applyAndProjectBackendSnapshot(store, debuggerFacts(2,
      %*{"rrTicks": 20, "status": "dsIdle", "file": "main.nim",
         "line": 4})).status == asApplied
    check store.debugger.val.rrTicks == 20'u64
    check doc.applyAndProjectBackendSnapshot(store, debuggerFacts(1,
      %*{"rrTicks": 10, "status": "dsIdle", "file": "main.nim",
         "line": 4})).status == asRejected
    check store.debugger.val.rrTicks == 20'u64
    check doc.applyAndProjectBackendSnapshot(store, debuggerFacts(3,
      %*{"rrTicks": -5, "threadId": -1, "status": "dsIdle"})).status ==
      asApplied
    check store.debugger.val.rrTicks == 0'u64
    check store.debugger.val.threadId == 0'u32

suite "collaboration telemetry":

  test "an identifier is redacted by FNV-1a's xor-then-multiply step, and the empty one stays empty":
    # FNV-1a folds every byte in as `hash = (hash xor byte) * prime`
    # (http://www.isthe.com/chongo/tech/comp/fnv/). The 64-bit prime is odd,
    # so multiplying a digest by the prime's inverse modulo 2^64 undoes the
    # last multiply, and the digests of two one-byte ids then differ by
    # exactly the xor of their bytes, whatever offset basis the hash starts
    # from. The case therefore pins the algorithm, not one constant of it.
    const FnvPrime = 1099511628211'u64
    var inverse = FnvPrime
    for _ in 0 ..< 6:
      # Newton's iteration: each step doubles the bits of the inverse that
      # are right, from the three an odd number is its own inverse to.
      inverse = inverse * (2'u64 - FnvPrime * inverse)
    check FnvPrime * inverse == 1'u64

    proc unfolded(id: string): uint64 =
      let digest = redactedId(id)
      doAssert digest.startsWith("h:"), digest
      fromHex[uint64](digest[2 .. ^1]) * inverse

    check (unfolded("a") xor unfolded("b")) == uint64(ord('a') xor ord('b'))
    check (unfolded("q") xor unfolded("z")) == uint64(ord('q') xor ord('z'))
    check redactedId("") == ""
    check redactedId("principal-a") == redactedId("principal-a")
    check redactedId("principal-a") != redactedId("principal-b")

  test "a rejected command event carries digests and the canonical command, never raw ids":
    let op = envelope(vokDebugCommand, "debug-op", 3,
      principalId = FixtureUser, actorId = "actor-user",
      payload = %*{"command": "stepOver", "leaseId": "lease-x"})
    let event = rejectedCommandEvent(FixtureSession, op,
      rejected("principal is not active driver"))
    let exported = $event.toJson
    check event.payload["principalIdHash"].getStr == redactedId(FixtureUser)
    check event.payload["actorIdHash"].getStr == redactedId("actor-user")
    check event.payload["sessionIdHash"].getStr == redactedId(FixtureSession)
    check event.payload["command"].getStr == "next"
    check event.payload["reasonCode"].getStr == "driver"
    check FixtureUser notin exported
    check "actor-user" notin exported
    check FixtureSession notin exported

  test "a rejected operation that is not a debug command reports no command":
    let op = envelope(vokSetRegister, "register-op", 4,
      principalId = FixtureUser, targetPath = "calltrace.searchQuery",
      payload = %*{"value": "private search", "command": "private search"})
    let event = rejectedCommandEvent(FixtureSession, op,
      rejected("principal lacks capability for scalar register mutation"))
    check event.payload["command"].getStr == ""
    check event.payload["reasonCode"].getStr == "capability"
    check "private search" notin $event.toJson

  test "a rejection reason is reported as a coarse code":
    let op = envelope(vokDebugCommand, "debug-op", 5, principalId = FixtureUser,
      payload = %*{"command": "next"})
    for (reason, code) in [
        ("principal lacks capability for debug command", "capability"),
        ("driver lease mismatch", "driver"),
        ("lease expired", "driver"),
        ("unsupported protocolVersion", "protocol"),
        ("sessionId mismatch", "session"),
        ("missing debug command", "command"),
        ("stale or cross-owner backend snapshot", "other")]:
      check rejectedCommandEvent(FixtureSession, op,
        rejected(reason)).payload["reasonCode"].getStr == code
