## Unit tests for M1 collaborative ViewModel operation envelopes and reducers.
##
## Compile and run:
##   nim c -r src/frontend/viewmodel/tests/unit/test_collab_reducer.nim

import std/[algorithm, json, sequtils, unittest]

import ../../collab/types
import ../../collab/codec
import ../../collab/reducer

const
  TestSession = "session-m1"
  AdminPrincipal = "principal-admin"
  BackendOwner = "principal-backend"

proc op(
    kind: ViewOpKind;
    opId: string;
    lamport: uint64;
    actorId = "actor-a";
    principalId = AdminPrincipal;
    targetPath = "";
    payload = newJObject()): ViewOpEnvelope =
  ViewOpEnvelope(
    protocolVersion: CurrentCollabProtocolVersion,
    sessionId: TestSession,
    principalId: principalId,
    actorId: actorId,
    replicaId: actorId & "-replica",
    actorSeq: lamport,
    opId: opId,
    lamport: lamport,
    capabilityIds: @["grant-root"],
    targetPath: targetPath,
    kind: kind,
    kindName: "",
    payload: payload,
    unknownFields: newJObject(),
  )

proc grantCapabilitiesOp(
    grantId, subject, opId: string;
    capabilities: seq[CapabilityKind];
    targetPaths: seq[string];
    lamport: uint64): ViewOpEnvelope =
  op(vokGrantCapabilities, opId, lamport,
    actorId = "actor-admin",
    principalId = AdminPrincipal,
    targetPath = "capabilityGrants",
    payload = %*{
      "grantId": grantId,
      "subject": subject,
      "capabilities": capabilities.mapIt($it),
      "targetPaths": targetPaths,
    })

proc newDoc(): SharedSessionDocument =
  initSharedSessionDocument(
    sessionId = TestSession,
    traceIdentity = "trace-1",
    authorityPrincipalId = AdminPrincipal,
    backendOwnerId = BackendOwner,
  )

proc applyAll(ops: openArray[ViewOpEnvelope]): SharedSessionDocument =
  result = newDoc()
  for item in ops:
    discard result.applyViewOp(item)

proc canonicalState(doc: SharedSessionDocument): string =
  $(doc.state.toJson)

proc addWatchOp(id, expression, orderKey, opId: string;
                lamport: uint64; actorId = "actor-a"): ViewOpEnvelope =
  op(vokAddWatch, opId, lamport, actorId = actorId,
    targetPath = "statePane.watchExpressions",
    payload = %*{
      "watchId": id,
      "expression": expression,
      "orderKey": orderKey,
    })

proc moveWatchOp(id, orderKey, opId: string;
                 lamport: uint64; actorId = "actor-a"): ViewOpEnvelope =
  op(vokMoveWatch, opId, lamport, actorId = actorId,
    targetPath = "statePane.watchExpressions",
    payload = %*{"watchId": id, "orderKey": orderKey})

proc breakpointOp(id, opId: string; lamport: uint64;
                  actorId = "actor-a"; line = 10): ViewOpEnvelope =
  op(vokSetBreakpoint, opId, lamport, actorId = actorId,
    targetPath = "breakpoints",
    payload = %*{
      "breakpointId": id,
      "file": "src/main.nim",
      "line": line,
      "condition": "x > 0",
      "enabled": true,
    })

proc removeBreakpointOp(id, opId: string; lamport: uint64;
                        observed: seq[string];
                        actorId = "actor-b"): ViewOpEnvelope =
  op(vokRemoveBreakpoint, opId, lamport, actorId = actorId,
    targetPath = "breakpoints",
    payload = %*{"breakpointId": id, "observedAddTags": observed})

proc createPanelOp(id, orderKey, opId: string; lamport: uint64;
                   kind = lpkEditor; actorId = "actor-a"): ViewOpEnvelope =
  op(vokCreatePanel, opId, lamport, actorId = actorId,
    targetPath = "layout.panels",
    payload = %*{
      "panelId": id,
      "kind": $kind,
      "parentId": "root",
      "orderKey": orderKey,
      "isVisible": true,
    })

proc movePanelOp(id, parentId, orderKey, opId: string; lamport: uint64;
                 actorId = "actor-a"): ViewOpEnvelope =
  op(vokMovePanel, opId, lamport, actorId = actorId,
    targetPath = "layout.panels",
    payload = %*{
      "panelId": id,
      "parentId": parentId,
      "orderKey": orderKey,
    })

suite "collaborative ViewModel M1 reducers and codec":

  test "test_collab_viewop_json_roundtrip_all_kinds":
    for kind in ViewOpKind:
      var original = op(kind, "op-" & $kind, 42'u64,
        actorId = "actor-json",
        principalId = "principal-json",
        targetPath = "statePane.watchExpressions",
        payload = %*{
          "kindName": $kind,
          "watchId": "watch-json",
          "orderKey": "m",
          "futurePayloadField": {"nested": true},
        })
      original.replicaId = "replica-json"
      original.actorSeq = 99'u64
      original.capabilityIds = @["cap-a", "cap-b"]
      original.unknownFields = %*{
        "futureEnvelopeField": {"preserve": true},
        "futureScalar": "kept",
      }

      let encoded = original.toJson
      check encoded["protocolVersion"].getInt == CurrentCollabProtocolVersion
      check encoded["futureEnvelopeField"]["preserve"].getBool
      let parsed = parseViewOpEnvelope(encoded)

      check parsed.protocolVersion == original.protocolVersion
      check parsed.sessionId == original.sessionId
      check parsed.principalId == original.principalId
      check parsed.actorId == original.actorId
      check parsed.replicaId == original.replicaId
      check parsed.actorSeq == original.actorSeq
      check parsed.opId == original.opId
      check parsed.lamport == original.lamport
      check parsed.capabilityIds == original.capabilityIds
      check parsed.targetPath == original.targetPath
      check parsed.kind == kind
      check parsed.payload["kindName"].getStr == $kind
      check parsed.payload["futurePayloadField"]["nested"].getBool
      check parsed.unknownFields["futureScalar"].getStr == "kept"
      check parsed.toJson["futureEnvelopeField"]["preserve"].getBool

    var doc = newDoc()
    let select = op(vokSetCalltraceSelection, "snapshot-op", 1,
      targetPath = "calltrace.selectedEntry",
      payload = %*{"entryId": "call-1"})
    discard doc.applyViewOp(select)
    let snap = doc.snapshot
    let snapJson = snap.toJson
    check snapJson["schemaVersion"].getInt == CurrentCollabSchemaVersion
    check snapJson["documentRevision"].getBiggestInt == 1
    check snapJson["appliedOpIds"][0].getStr == "snapshot-op"
    let parsedSnap = parseSharedSessionSnapshot(snapJson)
    check parsedSnap.documentRevision == 1'u64
    check parsedSnap.appliedOpIds == @["snapshot-op"]
    check parsedSnap.state.calltrace.selectedEntry.value == "call-1"

  test "test_collab_reducer_idempotent_duplicate_ops":
    var doc = newDoc()
    let select = op(vokSetCalltraceSelection, "select-1", 10,
      actorId = "actor-a",
      targetPath = "calltrace.selectedEntry",
      payload = %*{"entryId": "call-42"})

    let first = doc.applyViewOp(select)
    let afterFirst = canonicalState(doc)
    let revision = doc.state.revision
    let second = doc.applyViewOp(select)

    check first.status == asApplied
    check second.status == asDuplicate
    check doc.state.revision == revision
    check doc.appliedOpIds == @["select-1"]
    check canonicalState(doc) == afterFirst
    check doc.state.calltrace.selectedEntry.value == "call-42"

  test "test_collab_reducer_converges_under_reordered_ops":
    let ops = @[
      op(vokSetCalltraceSelection, "select-old", 3, actorId = "actor-a",
        targetPath = "calltrace.selectedEntry",
        payload = %*{"entryId": "call-old"}),
      op(vokSetCalltraceSelection, "select-new", 3, actorId = "actor-b",
        targetPath = "calltrace.selectedEntry",
        payload = %*{"entryId": "call-new"}),
      op(vokExpand, "expand-a", 4, actorId = "actor-a",
        targetPath = "calltrace.expandedNodes",
        payload = %*{"nodeId": "node-1"}),
      op(vokCollapse, "collapse-observed-a", 5, actorId = "actor-b",
        targetPath = "calltrace.expandedNodes",
        payload = %*{"nodeId": "node-1", "observedAddTags": ["expand-a"]}),
      op(vokExpand, "expand-concurrent", 5, actorId = "actor-c",
        targetPath = "calltrace.expandedNodes",
        payload = %*{"nodeId": "node-1"}),
      addWatchOp("watch-a", "a", "m", "watch-a-add", 6, actorId = "actor-a"),
      moveWatchOp("watch-a", "z", "watch-a-move", 7, actorId = "actor-b"),
      breakpointOp("bp-1", "bp-add", 8, actorId = "actor-a", line = 10),
      removeBreakpointOp("bp-1", "bp-remove", 9, @["bp-add"], actorId = "actor-b"),
      breakpointOp("bp-1", "bp-update", 9, actorId = "actor-c", line = 20),
      createPanelOp("panel-calltrace", "m", "panel-create", 10,
        kind = lpkCalltrace, actorId = "actor-a"),
      movePanelOp("panel-calltrace", "right", "b", "panel-move", 11,
        actorId = "actor-b"),
      op(vokGrantCapabilities, "grant-watches", 12, actorId = "actor-admin",
        principalId = AdminPrincipal,
        targetPath = "capabilityGrants",
        payload = %*{
          "grantId": "grant-watches",
          "subject": "principal-user",
          "capabilities": [$capManageWatches],
          "targetPaths": ["statePane.watchExpressions"],
        }),
      op(vokRevokeCapabilities, "revoke-watches", 13, actorId = "actor-admin",
        principalId = AdminPrincipal,
        targetPath = "capabilityGrants",
        payload = %*{"grantId": "grant-watches"}),
      op(vokGrantDriver, "driver-a", 14, actorId = "actor-a",
        principalId = AdminPrincipal,
        targetPath = "activeDriver",
        payload = %*{"principalId": "principal-driver-a", "leaseId": "lease-a"}),
      op(vokGrantDriver, "driver-b", 14, actorId = "actor-b",
        principalId = AdminPrincipal,
        targetPath = "activeDriver",
        payload = %*{"principalId": "principal-driver-b", "leaseId": "lease-b"}),
    ]

    let forward = applyAll(ops)
    let reverse = applyAll(ops.reversed)

    check canonicalState(forward) == canonicalState(reverse)
    check forward.state.calltrace.selectedEntry.value == "call-new"
    check visibleExpansionIds(forward.state.calltrace.expandedNodes) == @["node-1"]
    check visibleWatches(forward.state.statePane)[0].orderKey == "z"
    check visibleBreakpoints(forward.state)[0].line == 20
    check visiblePanels(forward.state)[0].parentId == "right"
    check forward.state.capabilityGrants[0].revokedByOpId == "revoke-watches"
    check forward.state.activeDriver.principalId == "principal-driver-b"

  test "test_collab_reducer_rejects_unauthorized_shared_mutations":
    var doc = newDoc()
    let user = "principal-user"
    let unauthorized = @[
      op(vokSetCalltraceSelection, "unauth-select", 1,
        principalId = user,
        targetPath = "calltrace.selectedEntry",
        payload = %*{"entryId": "call-unauthorized"}),
      op(vokExpand, "unauth-expand", 2,
        principalId = user,
        targetPath = "calltrace.expandedNodes",
        payload = %*{"nodeId": "call-node"}),
      op(vokAddWatch, "unauth-watch", 3,
        principalId = user,
        targetPath = "statePane.watchExpressions",
        payload = %*{"watchId": "watch-unauth", "expression": "x"}),
      op(vokSetBreakpoint, "unauth-breakpoint", 4,
        principalId = user,
        targetPath = "breakpoints",
        payload = %*{"breakpointId": "bp-unauth", "file": "a.nim", "line": 1}),
      op(vokCreatePanel, "unauth-panel", 5,
        principalId = user,
        targetPath = "layout.panels",
        payload = %*{"panelId": "panel-unauth", "kind": $lpkState}),
      op(vokFollowParticipant, "unauth-follow", 6,
        principalId = user,
        targetPath = "followState",
        payload = %*{"principalId": AdminPrincipal}),
    ]

    for item in unauthorized:
      let before = canonicalState(doc)
      let result = doc.applyViewOp(item)
      check result.status == asRejected
      check canonicalState(doc) == before

    check doc.state.revision == 0'u64
    check doc.appliedOpIds.len == 0
    check visibleExpansionIds(doc.state.calltrace.expandedNodes).len == 0
    check visibleWatches(doc.state.statePane).len == 0
    check visibleBreakpoints(doc.state).len == 0
    check visiblePanels(doc.state).len == 0
    check doc.state.followState.len == 0

  test "test_collab_reducer_enforces_capability_target_paths":
    var doc = newDoc()
    let user = "principal-user"
    let grant = grantCapabilitiesOp(
      "grant-calltrace-mutator", user, "grant-calltrace-mutator-op",
      @[capMutateSharedViewState], @["calltrace"], 1)
    check doc.applyViewOp(grant).status == asApplied

    var allowed = op(vokSetCalltraceSelection, "allowed-select", 2,
      principalId = user,
      targetPath = "calltrace.selectedEntry",
      payload = %*{"entryId": "call-allowed"})
    allowed.capabilityIds = @["grant-calltrace-mutator"]
    check doc.applyViewOp(allowed).status == asApplied
    check doc.state.calltrace.selectedEntry.value == "call-allowed"

    var wrongKind = op(vokAddWatch, "wrong-kind-watch", 3,
      principalId = user,
      targetPath = "statePane.watchExpressions",
      payload = %*{"watchId": "watch-wrong-kind", "expression": "x"})
    wrongKind.capabilityIds = @["grant-calltrace-mutator"]
    check doc.applyViewOp(wrongKind).status == asRejected
    check visibleWatches(doc.state.statePane).len == 0

    var wrongPath = op(vokSetRegister, "wrong-path-register", 4,
      principalId = user,
      targetPath = "statePane.selectedPath",
      payload = %*{"value": "locals.x"})
    wrongPath.capabilityIds = @["grant-calltrace-mutator"]
    check doc.applyViewOp(wrongPath).status == asRejected
    check doc.state.statePane.selectedPath.value == ""

  test "test_collab_debug_command_requires_capability_and_active_driver_lease":
    var doc = newDoc()
    let user = "principal-driver"
    var unauthorized = op(vokDebugCommand, "debug-unauthorized", 1,
      principalId = user,
      targetPath = "debugger.commands",
      payload = %*{"command": "stepOver", "leaseId": "lease-missing"})
    unauthorized.capabilityIds = @[]
    check doc.applyViewOp(unauthorized).status == asRejected
    check doc.state.revision == 0'u64
    check doc.state.backendSnapshots.len == 0

    let grant = grantCapabilitiesOp(
      "grant-debug-driver", user, "grant-debug-driver-op",
      @[capControlDebugger], @["activeDriver", "debugger.commands"], 2)
    check doc.applyViewOp(grant).status == asApplied

    let driver = op(vokGrantDriver, "driver-grant-user", 3,
      principalId = AdminPrincipal,
      targetPath = "activeDriver",
      payload = %*{"principalId": user, "leaseId": "lease-user"})
    check doc.applyViewOp(driver).status == asApplied

    var wrongLease = op(vokDebugCommand, "debug-wrong-lease", 4,
      principalId = user,
      targetPath = "debugger.commands",
      payload = %*{"command": "stepOver", "leaseId": "lease-other"})
    wrongLease.capabilityIds = @["grant-debug-driver"]
    check doc.applyViewOp(wrongLease).status == asRejected

    var accepted = op(vokDebugCommand, "debug-accepted", 5,
      principalId = user,
      targetPath = "debugger.commands",
      payload = %*{"command": "stepOver", "leaseId": "lease-user"})
    accepted.capabilityIds = @["grant-debug-driver"]
    let acceptedResult = doc.applyViewOp(accepted)
    check acceptedResult.status == asIgnored
    check doc.appliedOpIds.contains("debug-accepted")
    check doc.state.backendSnapshots.len == 0

  test "test_collab_driver_release_admin_grant_reorders_deterministically":
    let oldDriver = "principal-old-driver"
    let newDriver = "principal-new-driver"
    let initialGrant = op(vokGrantDriver, "driver-old", 1,
      principalId = AdminPrincipal,
      targetPath = "activeDriver",
      payload = %*{"principalId": oldDriver, "leaseId": "lease-old"})
    let adminGrant = op(vokGrantDriver, "driver-new", 2,
      principalId = AdminPrincipal,
      targetPath = "activeDriver",
      payload = %*{"principalId": newDriver, "leaseId": "lease-new"})
    let oldRelease = op(vokReleaseDriver, "driver-old-release", 3,
      principalId = oldDriver,
      targetPath = "activeDriver",
      payload = %*{"principalId": oldDriver, "leaseId": "lease-old"})

    var releaseThenGrant = newDoc()
    check releaseThenGrant.applyViewOp(initialGrant).status == asApplied
    check releaseThenGrant.applyViewOp(oldRelease).status == asApplied
    check releaseThenGrant.applyViewOp(adminGrant).status == asApplied

    var grantThenRelease = newDoc()
    check grantThenRelease.applyViewOp(initialGrant).status == asApplied
    check grantThenRelease.applyViewOp(adminGrant).status == asApplied
    check grantThenRelease.applyViewOp(oldRelease).status == asApplied

    check canonicalState(releaseThenGrant) == canonicalState(grantThenRelease)
    check releaseThenGrant.appliedOpIds == grantThenRelease.appliedOpIds
    check releaseThenGrant.state.revision == grantThenRelease.state.revision
    check releaseThenGrant.state.activeDriver.principalId == newDriver
    check releaseThenGrant.state.activeDriver.leaseId == "lease-new"
    check releaseThenGrant.state.closedDriverLeases == @["lease-old"]

  # -------------------------------------------------------------------------
  # A driver lease is released by the principal it was issued to, or by a
  # principal holding `capControlDebugger`. The sender is the envelope's
  # `principalId`; a `principalId` in the payload decides nothing, and one
  # naming anybody but the sender is refused. A lease id is issued to one
  # principal only.
  # -------------------------------------------------------------------------

  test "test_collab_driver_release_by_another_participant_is_refused":
    let driver = "principal-driver"
    let other = "principal-other"
    var doc = newDoc()
    check doc.applyViewOp(grantCapabilitiesOp(
      "grant-driver-debug", driver, "grant-driver-debug-op",
      @[capControlDebugger], @["activeDriver", "debugger.commands"], 1)).status ==
        asApplied
    check doc.applyViewOp(op(vokGrantDriver, "driver-grant", 2,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})).status ==
        asApplied
    let before = canonicalState(doc)
    let appliedBefore = doc.appliedOpIds

    # The other participant names itself, names nobody, and names a lease that
    # has not been issued yet. Each release is refused and changes nothing:
    # not the active driver, not the closed leases, not the applied ops.
    let releases = [
      ("other-release-self", %*{"principalId": other, "leaseId": "lease-driver"}),
      ("other-release-bare", %*{"leaseId": "lease-driver"}),
      ("other-release-unissued", %*{"principalId": other, "leaseId": "lease-next"}),
    ]
    for (opId, payload) in releases:
      var release = op(vokReleaseDriver, opId, 3,
        actorId = "actor-other",
        principalId = other,
        targetPath = "activeDriver",
        payload = payload)
      release.capabilityIds = @[]
      let result = doc.applyViewOp(release)
      check result.status == asRejected
      check result.reason ==
        "principal cannot release a driver lease it does not hold"
      check canonicalState(doc) == before
      check doc.appliedOpIds == appliedBefore

    check doc.state.activeDriver.principalId == driver
    check doc.state.activeDriver.leaseId == "lease-driver"
    check doc.state.closedDriverLeases.len == 0

    # The lease is still the driver's to step with.
    var step = op(vokDebugCommand, "driver-step", 4,
      actorId = "actor-driver",
      principalId = driver,
      targetPath = "debugger.commands",
      payload = %*{"command": "stepOver", "leaseId": "lease-driver"})
    step.capabilityIds = @["grant-driver-debug"]
    check doc.applyViewOp(step).status == asIgnored

    # And the refused release did not consume the lease id it named.
    check doc.applyViewOp(op(vokGrantDriver, "driver-grant-next", 5,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-next"})).status ==
        asApplied
    check doc.state.activeDriver.leaseId == "lease-next"
    check doc.state.closedDriverLeases.len == 0

  test "test_collab_driver_releases_its_own_lease":
    # The driver holds no capability here, so the release is accepted
    # because the lease was issued to its sender and for no other reason.
    let driver = "principal-driver"
    var doc = newDoc()
    check doc.applyViewOp(op(vokGrantDriver, "driver-grant", 1,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})).status ==
        asApplied
    check doc.state.holdsDriverLease(driver, "lease-driver")
    check not doc.state.holdsDriverLease("principal-other", "lease-driver")

    var release = op(vokReleaseDriver, "driver-release", 2,
      actorId = "actor-driver",
      principalId = driver,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})
    release.capabilityIds = @[]
    check doc.applyViewOp(release).status == asApplied
    check doc.state.activeDriver.principalId == ""
    check doc.state.closedDriverLeases == @["lease-driver"]
    check doc.appliedOpIds.contains("driver-release")

    # A release that names no principal in its payload is the sender's own.
    check doc.applyViewOp(op(vokGrantDriver, "driver-grant-again", 3,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-again"})).status ==
        asApplied
    var bare = op(vokReleaseDriver, "driver-release-bare", 4,
      actorId = "actor-driver",
      principalId = driver,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-again"})
    bare.capabilityIds = @[]
    check doc.applyViewOp(bare).status == asApplied
    check doc.state.activeDriver.principalId == ""
    check doc.state.closedDriverLeases == @["lease-again", "lease-driver"]

  test "test_collab_driver_release_with_a_forged_payload_principal_is_refused":
    let driver = "principal-driver"
    let other = "principal-other"
    var doc = newDoc()
    check doc.applyViewOp(op(vokGrantDriver, "driver-grant", 1,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})).status ==
        asApplied
    let before = canonicalState(doc)
    let appliedBefore = doc.appliedOpIds

    # Another participant claims, in the payload, to be the driver.
    var forged = op(vokReleaseDriver, "forged-release", 2,
      actorId = "actor-other",
      principalId = other,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})
    forged.capabilityIds = @[]
    let forgedResult = doc.applyViewOp(forged)
    check forgedResult.status == asRejected
    check forgedResult.reason ==
      "driver release names a principalId other than its sender"

    # A principalId that is not a string is a mismatch, not an absence.
    var malformed = forged
    malformed.opId = "malformed-release"
    malformed.payload = %*{"principalId": 7, "leaseId": "lease-driver"}
    check doc.applyViewOp(malformed).status == asRejected

    # The rule binds senders who would otherwise be allowed: the session
    # authority, which holds every capability, and the holder itself.
    let adminNamingDriver = op(vokReleaseDriver, "admin-release-for-driver", 3,
      principalId = AdminPrincipal,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})
    check doc.applyViewOp(adminNamingDriver).status == asRejected
    var driverNamingOther = op(vokReleaseDriver, "driver-release-for-other", 4,
      actorId = "actor-driver",
      principalId = driver,
      targetPath = "activeDriver",
      payload = %*{"principalId": other, "leaseId": "lease-driver"})
    driverNamingOther.capabilityIds = @[]
    check doc.applyViewOp(driverNamingOther).status == asRejected

    check canonicalState(doc) == before
    check doc.appliedOpIds == appliedBefore
    check doc.state.activeDriver.principalId == driver
    check doc.state.activeDriver.leaseId == "lease-driver"
    check doc.state.closedDriverLeases.len == 0

  test "test_collab_driver_request_is_for_its_sender_only":
    let requester = "principal-requester"
    let other = "principal-other"
    var doc = newDoc()
    check doc.applyViewOp(grantCapabilitiesOp(
      "grant-requester-debug", requester, "grant-requester-debug-op",
      @[capControlDebugger], @["activeDriver"], 1)).status == asApplied

    var forOther = op(vokRequestDriver, "request-for-other", 2,
      actorId = "actor-requester",
      principalId = requester,
      targetPath = "activeDriver",
      payload = %*{"principalId": other, "leaseId": "lease-other"})
    forOther.capabilityIds = @["grant-requester-debug"]
    let refused = doc.applyViewOp(forOther)
    check refused.status == asRejected
    check refused.reason ==
      "driver request names a principalId other than its sender"
    check doc.state.activeDriver.principalId == ""
    check doc.state.driverLeaseHolders.len == 0

    var bare = op(vokRequestDriver, "request-bare", 3,
      actorId = "actor-requester",
      principalId = requester,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-requester"})
    bare.capabilityIds = @["grant-requester-debug"]
    check doc.applyViewOp(bare).status == asApplied
    check doc.state.activeDriver.principalId == requester
    check doc.state.activeDriver.leaseId == "lease-requester"
    check doc.state.holdsDriverLease(requester, "lease-requester")

  test "test_collab_superseded_driver_lease_release_converges_in_causal_orders":
    # The former driver releases a lease that a newer grant superseded. Its
    # own grant precedes the release in every order (the release cites the
    # lease that grant issued); the newer grant may land anywhere, including
    # before the older grant it beats. Every such order accepts the release
    # and ends in the same state.
    let oldDriver = "principal-old-driver"
    let newDriver = "principal-new-driver"
    let initialGrant = op(vokGrantDriver, "driver-old", 1,
      targetPath = "activeDriver",
      payload = %*{"principalId": oldDriver, "leaseId": "lease-old"})
    let adminGrant = op(vokGrantDriver, "driver-new", 2,
      targetPath = "activeDriver",
      payload = %*{"principalId": newDriver, "leaseId": "lease-new"})
    var oldRelease = op(vokReleaseDriver, "driver-old-release", 3,
      actorId = "actor-old",
      principalId = oldDriver,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-old"})
    oldRelease.capabilityIds = @[]

    var states: seq[string] = @[]
    for order in [
        @[initialGrant, adminGrant, oldRelease],
        @[initialGrant, oldRelease, adminGrant],
        @[adminGrant, initialGrant, oldRelease]]:
      var doc = newDoc()
      for item in order:
        check doc.applyViewOp(item).status == asApplied
      check doc.state.activeDriver.principalId == newDriver
      check doc.state.activeDriver.leaseId == "lease-new"
      check doc.state.closedDriverLeases == @["lease-old"]
      check doc.appliedOpIds == @["driver-new", "driver-old", "driver-old-release"]
      states.add canonicalState(doc)
    check states.len == 3
    check states.allIt(it == states[0])

  test "test_collab_driver_lease_holders_survive_a_snapshot_round_trip":
    let oldDriver = "principal-old-driver"
    let newDriver = "principal-new-driver"
    var doc = newDoc()
    check doc.applyViewOp(op(vokGrantDriver, "driver-old", 1,
      targetPath = "activeDriver",
      payload = %*{"principalId": oldDriver, "leaseId": "lease-old"})).status ==
        asApplied
    check doc.applyViewOp(op(vokGrantDriver, "driver-new", 2,
      targetPath = "activeDriver",
      payload = %*{"principalId": newDriver, "leaseId": "lease-new"})).status ==
        asApplied
    proc holderPairs(holders: seq[DriverLeaseHolder]): seq[string] =
      holders.mapIt(it.leaseId & "=" & it.principalId)
    check doc.state.driverLeaseHolders.holderPairs ==
      @["lease-new=" & newDriver, "lease-old=" & oldDriver]

    # A peer that joins from the snapshot accepts the former driver's release
    # of the superseded lease, and still refuses anyone else's.
    let parsed = parseSharedSessionSnapshot(doc.snapshot.toJson)
    check parsed.state.driverLeaseHolders.holderPairs ==
      doc.state.driverLeaseHolders.holderPairs
    var joined = SharedSessionDocument(
      state: parsed.state, appliedOpIds: parsed.appliedOpIds)
    var otherRelease = op(vokReleaseDriver, "other-release-old", 3,
      actorId = "actor-other",
      principalId = "principal-other",
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-old"})
    otherRelease.capabilityIds = @[]
    check joined.applyViewOp(otherRelease).status == asRejected
    var oldRelease = op(vokReleaseDriver, "driver-old-release", 4,
      actorId = "actor-old",
      principalId = oldDriver,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-old"})
    oldRelease.capabilityIds = @[]
    check joined.applyViewOp(oldRelease).status == asApplied
    check joined.state.closedDriverLeases == @["lease-old"]
    check joined.state.activeDriver.principalId == newDriver

    # A record with an empty lease or principal authorises nothing and is
    # dropped when decoded, and so is a repeated one.
    var blank = doc.state.toJson
    blank["driverLeaseHolders"].add %*{"leaseId": "", "principalId": "principal-x"}
    blank["driverLeaseHolders"].add %*{"leaseId": "lease-x"}
    blank["driverLeaseHolders"].add %*{"leaseId": "lease-old", "principalId": oldDriver}
    check parseSharedSessionViewState(blank).driverLeaseHolders.holderPairs ==
      doc.state.driverLeaseHolders.holderPairs

    # A snapshot written before the record existed: the decoder restores the
    # active lease, the one pair such a snapshot still implies. A superseded
    # lease is not in it, so nobody holds a lease the state cannot name.
    var legacy = doc.state.toJson
    legacy.delete("driverLeaseHolders")
    let legacyState = parseSharedSessionViewState(legacy)
    check legacyState.driverLeaseHolders.holderPairs == @["lease-new=" & newDriver]
    check legacyState.holdsDriverLease(newDriver, "lease-new")
    check not legacyState.holdsDriverLease(oldDriver, "lease-old")

    # From that snapshot, the active driver's release is accepted whether or
    # not a newer grant has replaced it first, and both orders end in the
    # same state.
    let thirdGrant = op(vokGrantDriver, "driver-third", 5,
      targetPath = "activeDriver",
      payload = %*{"principalId": "principal-third", "leaseId": "lease-third"})
    var newRelease = op(vokReleaseDriver, "driver-new-release", 6,
      actorId = "actor-new",
      principalId = newDriver,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-new"})
    newRelease.capabilityIds = @[]
    var legacyStates: seq[string] = @[]
    for order in [@[thirdGrant, newRelease], @[newRelease, thirdGrant]]:
      var replica = SharedSessionDocument(
        state: parseSharedSessionViewState(legacy),
        appliedOpIds: doc.appliedOpIds)
      for item in order:
        check replica.applyViewOp(item).status == asApplied
      check replica.state.activeDriver.principalId == "principal-third"
      check replica.state.closedDriverLeases == @["lease-new"]
      legacyStates.add canonicalState(replica)
    check legacyStates.len == 2
    check legacyStates[0] == legacyStates[1]

  test "test_collab_driver_lease_id_is_issued_to_one_principal":
    # A lease id names one principal. Handing the same id to somebody else,
    # by grant or by request, is refused, so a release by the lease's holder
    # can only ever end the holder's own lease.
    let holder = "principal-holder"
    let other = "principal-other"
    var doc = newDoc()
    check doc.applyViewOp(grantCapabilitiesOp(
      "grant-other-debug", other, "grant-other-debug-op",
      @[capControlDebugger], @["activeDriver"], 1)).status == asApplied
    check doc.applyViewOp(op(vokGrantDriver, "grant-holder", 2,
      targetPath = "activeDriver",
      payload = %*{"principalId": holder, "leaseId": "lease-shared"})).status ==
        asApplied
    let before = canonicalState(doc)
    let appliedBefore = doc.appliedOpIds

    let regrant = doc.applyViewOp(op(vokGrantDriver, "grant-other", 3,
      targetPath = "activeDriver",
      payload = %*{"principalId": other, "leaseId": "lease-shared"}))
    check regrant.status == asRejected
    check regrant.reason == "driver lease is already issued to another principal"
    var request = op(vokRequestDriver, "request-other", 4,
      actorId = "actor-other",
      principalId = other,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-shared"})
    request.capabilityIds = @["grant-other-debug"]
    let requested = doc.applyViewOp(request)
    check requested.status == asRejected
    check requested.reason == "driver lease is already issued to another principal"
    check canonicalState(doc) == before
    check doc.appliedOpIds == appliedBefore
    check not doc.state.holdsDriverLease(other, "lease-shared")

    # The holder itself may be granted its lease id again.
    check doc.applyViewOp(op(vokGrantDriver, "grant-holder-again", 5,
      targetPath = "activeDriver",
      payload = %*{"principalId": holder, "leaseId": "lease-shared"})).status ==
        asApplied
    check doc.state.activeDriver.principalId == holder
    check doc.state.activeDriver.stamp.lamport == 5

    # And its release ends its own lease, which nobody else holds.
    var release = op(vokReleaseDriver, "release-holder", 6,
      actorId = "actor-holder",
      principalId = holder,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-shared"})
    release.capabilityIds = @[]
    check doc.applyViewOp(release).status == asApplied
    check doc.state.activeDriver.principalId == ""
    check doc.state.closedDriverLeases == @["lease-shared"]

  test "test_collab_revoked_debugger_control_keeps_only_its_own_leases":
    # A principal holding `capControlDebugger` cannot use it to put its name
    # on another principal's lease, so once the capability is revoked it can
    # release the leases issued to it and nothing else.
    let former = "principal-former"
    let driver = "principal-driver"
    var doc = newDoc()
    check doc.applyViewOp(grantCapabilitiesOp(
      "grant-former-debug", former, "grant-former-debug-op",
      @[capControlDebugger], @["activeDriver"], 1)).status == asApplied
    check doc.applyViewOp(op(vokGrantDriver, "grant-driver", 5,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-driver"})).status ==
        asApplied

    # A request naming the driver's lease with an older stamp could not win
    # the register; it is refused rather than recorded.
    var claim = op(vokRequestDriver, "former-claims-driver-lease", 2,
      actorId = "actor-former",
      principalId = former,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-driver"})
    claim.capabilityIds = @["grant-former-debug"]
    let claimed = doc.applyViewOp(claim)
    check claimed.status == asRejected
    check claimed.reason == "driver lease is already issued to another principal"
    check not doc.state.holdsDriverLease(former, "lease-driver")

    # A lease of its own, requested while it held the capability, loses the
    # register to the newer grant and is still recorded as its own.
    var own = op(vokRequestDriver, "former-requests-own-lease", 3,
      actorId = "actor-former",
      principalId = former,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-former"})
    own.capabilityIds = @["grant-former-debug"]
    check doc.applyViewOp(own).status == asApplied
    check doc.state.activeDriver.principalId == driver
    check doc.state.holdsDriverLease(former, "lease-former")

    check doc.applyViewOp(op(vokRevokeCapabilities, "revoke-former-debug", 6,
      actorId = "actor-admin",
      targetPath = "capabilityGrants",
      payload = %*{"grantId": "grant-former-debug"})).status == asApplied

    var releaseDriverLease = op(vokReleaseDriver, "former-releases-driver-lease", 7,
      actorId = "actor-former",
      principalId = former,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-driver"})
    releaseDriverLease.capabilityIds = @["grant-former-debug"]
    let refused = doc.applyViewOp(releaseDriverLease)
    check refused.status == asRejected
    check refused.reason ==
      "principal cannot release a driver lease it does not hold"
    check doc.state.activeDriver.principalId == driver
    check doc.state.activeDriver.leaseId == "lease-driver"
    check doc.state.closedDriverLeases.len == 0

    var releaseOwn = op(vokReleaseDriver, "former-releases-own-lease", 8,
      actorId = "actor-former",
      principalId = former,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-former"})
    releaseOwn.capabilityIds = @[]
    check doc.applyViewOp(releaseOwn).status == asApplied
    check doc.state.closedDriverLeases == @["lease-former"]
    check doc.state.activeDriver.principalId == driver

  test "test_collab_driver_grant_names_its_grantee":
    # A grant's payload `principalId` is its grantee. One that is not a
    # non-empty string names nobody: the grant is refused, instead of
    # issuing the lease to its sender or to an empty principal.
    var doc = newDoc()
    let before = canonicalState(doc)
    for (opId, grantee) in [
        ("grant-empty", %""),
        ("grant-null", newJNull()),
        ("grant-number", %7)]:
      let result = doc.applyViewOp(op(vokGrantDriver, opId, 1,
        targetPath = "activeDriver",
        payload = %*{"principalId": grantee, "leaseId": "lease-" & opId}))
      check result.status == asRejected
      check result.reason == "driver grant names no principal"
    check canonicalState(doc) == before
    check doc.appliedOpIds.len == 0
    check doc.state.driverLeaseHolders.len == 0

    # A grant that names nobody at all is for its sender.
    check doc.applyViewOp(op(vokGrantDriver, "grant-self", 2,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-self"})).status == asApplied
    check doc.state.activeDriver.principalId == AdminPrincipal
    check doc.state.holdsDriverLease(AdminPrincipal, "lease-self")

  test "test_collab_unknown_operation_kind_is_preserved_and_ignored":
    let parsed = parseViewOpEnvelope(%*{
      "protocolVersion": CurrentCollabProtocolVersion,
      "sessionId": TestSession,
      "principalId": AdminPrincipal,
      "actorId": "actor-future",
      "replicaId": "actor-future-replica",
      "actorSeq": 1,
      "opId": "future-op",
      "lamport": 1,
      "capabilityIds": ["grant-root"],
      "targetPath": "calltrace.selectedEntry",
      "kind": "vokFutureSetSelection",
      "payload": {"value": "must-not-apply"},
      "futureEnvelopeField": true,
    })

    check parsed.kind == vokUnknown
    check parsed.kindName == "vokFutureSetSelection"
    check parsed.toJson["kind"].getStr == "vokFutureSetSelection"
    check parsed.toJson["futureEnvelopeField"].getBool

    var doc = newDoc()
    let result = doc.applyViewOp(parsed)
    check result.status == asIgnored
    check doc.state.calltrace.selectedEntry.value == ""
    check doc.appliedOpIds == @["future-op"]

  test "test_collab_lww_register_tie_breaker_is_deterministic":
    let a = op(vokSetRegister, "lww-a", 100, actorId = "actor-a",
      targetPath = "editor.activeDocumentId",
      payload = %*{"value": "doc-a"})
    let b = op(vokSetRegister, "lww-b", 100, actorId = "actor-b",
      targetPath = "editor.activeDocumentId",
      payload = %*{"value": "doc-b"})

    let ab = applyAll([a, b])
    let ba = applyAll([b, a])

    check canonicalState(ab) == canonicalState(ba)
    check ab.state.editor.activeDocumentId.value == "doc-b"
    check ab.state.editor.activeDocumentId.stamp.actorId == "actor-b"

  test "test_collab_expansion_set_is_add_wins_or_set":
    let expand = op(vokExpand, "expand-node", 1, actorId = "actor-a",
      targetPath = "calltrace.expandedNodes",
      payload = %*{"nodeId": "call-node"})
    let concurrentCollapse = op(vokCollapse, "collapse-unobserved", 1,
      actorId = "actor-b",
      targetPath = "calltrace.expandedNodes",
      payload = %*{"nodeId": "call-node", "observedAddTags": []})

    let concurrent = applyAll([concurrentCollapse, expand])
    check visibleExpansionIds(concurrent.state.calltrace.expandedNodes) ==
      @["call-node"]

    let observedCollapse = op(vokCollapse, "collapse-observed", 2,
      actorId = "actor-b",
      targetPath = "calltrace.expandedNodes",
      payload = %*{"nodeId": "call-node", "observedAddTags": ["expand-node"]})
    var observed = applyAll([observedCollapse, expand])
    check visibleExpansionIds(observed.state.calltrace.expandedNodes).len == 0

    let stateExpand = op(vokExpand, "expand-state", 3,
      targetPath = "statePane.expandedPaths",
      payload = %*{"path": "locals.user"})
    discard observed.applyViewOp(stateExpand)
    check visibleExpansionIds(observed.state.statePane.expandedPaths) ==
      @["locals.user"]

  test "test_collab_watch_list_fractional_ordering":
    let addB = addWatchOp("watch-b", "b", "m", "watch-b-add", 1,
      actorId = "actor-b")
    let addA = addWatchOp("watch-a", "a", "m", "watch-a-add", 1,
      actorId = "actor-a")
    let moveA = moveWatchOp("watch-a", "z", "watch-a-move-a", 2,
      actorId = "actor-a")
    let moveAConcurrent = moveWatchOp("watch-a", "a", "watch-a-move-b", 2,
      actorId = "actor-b")

    let doc = applyAll([moveA, addB, moveAConcurrent, addA])
    let watches = visibleWatches(doc.state.statePane)

    check watches.mapIt(it.id) == @["watch-a", "watch-b"]
    check watches[0].orderKey == "a"
    check watches[0].expression == "a"
    check watches[1].orderKey == "m"

  test "test_collab_breakpoint_observed_remove_set":
    let add1 = breakpointOp("bp-1", "bp-add-1", 1, actorId = "actor-a", line = 10)
    let removeObserved = removeBreakpointOp("bp-1", "bp-remove-1", 2,
      @["bp-add-1"], actorId = "actor-b")
    let add2 = breakpointOp("bp-1", "bp-add-2", 2, actorId = "actor-c", line = 20)

    let forward = applyAll([add1, removeObserved, add2])
    let reverse = applyAll([add2, removeObserved, add1])

    check canonicalState(forward) == canonicalState(reverse)
    let live = visibleBreakpoints(forward.state)
    check live.len == 1
    check live[0].id == "bp-1"
    check live[0].line == 20
    check live[0].addTags.sorted(cmp[string]) == @["bp-add-1", "bp-add-2"]
    check live[0].removedAddTags == @["bp-add-1"]

  test "test_collab_layout_panel_move_uses_stable_ids":
    let createA = createPanelOp("panel-a", "m", "panel-a-create", 1,
      kind = lpkCalltrace, actorId = "actor-a")
    let createB = createPanelOp("panel-b", "m", "panel-b-create", 1,
      kind = lpkState, actorId = "actor-b")
    let moveA = movePanelOp("panel-a", "left", "a", "panel-a-move", 2,
      actorId = "actor-a")
    let moveB = movePanelOp("panel-b", "left", "a", "panel-b-move", 2,
      actorId = "actor-b")
    let moveAConcurrent = movePanelOp("panel-a", "right", "z",
      "panel-a-move-b", 2, actorId = "actor-b")

    let doc = applyAll([moveA, createB, moveB, moveAConcurrent, createA])
    let panels = visiblePanels(doc.state)

    check panels.mapIt(it.id) == @["panel-b", "panel-a"]
    check panels[0].parentId == "left"
    check panels[0].orderKey == "a"
    check panels[1].parentId == "right"
    check panels[1].orderKey == "z"
    check doc.state.layout.anyIt(it.id == "panel-a" and it.kind == lpkCalltrace)
    check doc.state.layout.anyIt(it.id == "panel-b" and it.kind == lpkState)

  test "test_collab_backend_snapshots_reject_cross_owner_merge":
    var state = initSharedSessionViewState(
      sessionId = TestSession,
      traceIdentity = "trace-1",
      authorityPrincipalId = AdminPrincipal,
      backendOwnerId = "owner-a",
    )

    check state.applyBackendSnapshot("locals", "owner-a", 1, %*{"value": "a1"})
    check not state.applyBackendSnapshot("locals", "owner-b", 2, %*{"value": "b2"})
    check not state.applyBackendSnapshot("locals", "owner-a", 1, %*{"value": "stale"})
    check state.applyBackendSnapshot("locals", "owner-a", 2, %*{"value": "a2"})

    check state.backendSnapshots.len == 1
    check state.backendSnapshots[0].family == "locals"
    check state.backendSnapshots[0].ownerId == "owner-a"
    check state.backendSnapshots[0].backendEpoch == 2'u64
    check state.backendSnapshots[0].payload["value"].getStr == "a2"
