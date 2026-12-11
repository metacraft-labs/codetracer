## The collaboration layer's authorisation rules, case by case: which grant
## path covers which target path, which grants an operation may draw on, who
## counts as the authority, which capability each kind of operation needs,
## and how principals, actors and replicas are registered.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_capability_rules.nim
##
## Each case states one rule of `collab/capabilities.nim` or of the reducer's
## capability table, and asserts both directions of it: what the rule lets
## through and what it keeps out. A rule asserted only in the direction that
## grants access cannot tell a correct check from a missing one.

import std/[json, sequtils, strutils, unittest]

import ../../collab/[capabilities, reducer, types]
import collab_fixtures

suite "collaboration capability rules":

  test "a grant path covers itself, its dotted and indexed children, and nothing else":
    check pathCovers("", "breakpoints")
    check pathCovers("*", "statePane.selectedPath")
    check pathCovers("statePane", "statePane")
    check pathCovers("statePane", "statePane.selectedPath")
    check pathCovers("breakpoints", "breakpoints[3]")
    # A shared string prefix is not a parent path.
    check not pathCovers("breakpoints", "breakpointsArchive")
    check not pathCovers("statePane.watch", "statePane.watchExpressions")
    # Coverage runs from parent to child, never back up.
    check not pathCovers("statePane.selectedPath", "statePane")
    check not pathCovers("layout", "breakpoints")

  test "an unscoped grant covers every path, a scoped one only its own":
    check targetPathsCover([], "layout.panels")
    check targetPathsCover([], "")
    check targetPathsCover(["layout"], "layout.panels")
    check targetPathsCover(["breakpoints", "layout"], "layout")
    check not targetPathsCover(["layout"], "breakpoints")

  test "an operation that cites grant ids is authorised by those grants only":
    var doc = fixtureDoc()
    check doc.statusAfter(grantEnvelope("grant-watches", FixtureUser, "g1",
      [capManageWatches], [], 1)) == asApplied
    check doc.statusAfter(grantEnvelope("grant-layout", FixtureUser, "g2",
      [capManageLayout], [], 2)) == asApplied

    proc addWatch(opId: string; lamport: uint64;
                  cited: seq[CapabilityGrantId]): ViewOpEnvelope =
      envelope(vokAddWatch, opId, lamport,
        principalId = FixtureUser,
        targetPath = "statePane.watchExpressions",
        capabilityIds = cited,
        payload = %*{"watchId": opId, "expression": "x", "orderKey": "m"})

    # Citing only a grant that lacks the capability is refused even though
    # another, uncited grant of the same subject would have allowed it.
    check doc.statusAfter(addWatch("w-wrong-grant", 3, @["grant-layout"])) ==
      asRejected
    check doc.statusAfter(addWatch("w-right-grant", 4, @["grant-watches"])) ==
      asApplied
    check doc.statusAfter(addWatch("w-no-citation", 5, @[])) == asApplied
    check visibleWatches(doc.state.statePane).mapIt(it.id) ==
      @["w-no-citation", "w-right-grant"]

    check doc.state.liveCapabilityGrant(FixtureUser, capManageWatches,
      capabilityIds = ["grant-layout"]) == ""
    check doc.state.liveCapabilityGrant(FixtureUser, capManageWatches,
      capabilityIds = ["grant-watches"]) == "grant-watches"

  test "a revoked grant confers nothing":
    var doc = fixtureDoc()
    check doc.statusAfter(grantEnvelope("grant-bp", FixtureUser, "g1",
      [capManageBreakpoints], ["breakpoints"], 1)) == asApplied
    check doc.state.hasLiveCapability(FixtureUser, capManageBreakpoints,
      "breakpoints")
    check doc.statusAfter(revokeEnvelope("grant-bp", "r1", 2)) == asApplied
    check doc.state.liveCapabilityGrant(FixtureUser, capManageBreakpoints,
      "breakpoints") == ""
    check not doc.state.hasLiveCapability(FixtureUser, capManageBreakpoints,
      "breakpoints")

  test "the empty principal is never the authority, even of a session that names none":
    let state = initSharedSessionViewState(sessionId = "session-anonymous")
    check state.authority.principalId == ""
    check state.authority.backendOwnerId == ""
    check not state.isSessionAuthority("")
    check not state.isBackendOwner("")
    check not state.isAuthority("")
    check not state.hasLiveCapability("", capControlDebugger)

    var doc = initSharedSessionDocument(sessionId = "session-anonymous")
    let select = envelope(vokSetCalltraceSelection, "anonymous-select", 1,
      principalId = "",
      sessionId = "session-anonymous",
      targetPath = "calltrace.selectedEntry",
      payload = %*{"entryId": "7"})
    check doc.statusAfter(select) == asRejected
    check doc.state.calltrace.selectedEntry.value == ""

  test "the session authority and the backend owner need no grant":
    let state = fixtureDoc().state
    for principal in [FixtureAuthority, FixtureBackendOwner]:
      check state.isAuthority(principal)
      check state.hasLiveCapability(principal, capManageLayout, "layout")
      check state.canGrantCapabilities(principal)
    check state.isSessionAuthority(FixtureAuthority)
    check not state.isSessionAuthority(FixtureBackendOwner)
    check state.isBackendOwner(FixtureBackendOwner)
    check not state.isBackendOwner(FixtureAuthority)
    check not state.hasLiveCapability(FixtureUser, capManageLayout, "layout")

  test "granting needs capGrantCapabilities, and capInvite is not it":
    var doc = fixtureDoc()
    let inviter = "principal-inviter"
    let delegate = "principal-delegate"
    check doc.statusAfter(grantEnvelope("grant-inviter", inviter, "g1",
      [capInvite, capObserve], [], 1)) == asApplied
    check doc.statusAfter(grantEnvelope("grant-delegate", delegate, "g2",
      [capGrantCapabilities, capObserve], [], 2)) == asApplied

    check not doc.state.canGrantCapabilities(inviter)
    check doc.state.canGrantCapabilities(delegate)
    check doc.statusAfter(grantEnvelope("grant-from-inviter", "principal-third",
      "g3", [capObserve], [], 3, issuer = inviter)) == asRejected
    check doc.statusAfter(grantEnvelope("grant-from-delegate", "principal-third",
      "g4", [capObserve], [], 4, issuer = delegate)) == asApplied
    check doc.state.grantFor("grant-from-delegate").issuer == delegate

  test "a delegate hands on only what it holds, and only where it holds it":
    var doc = fixtureDoc()
    let delegate = "principal-delegate"
    check doc.statusAfter(grantEnvelope("grant-delegate", delegate, "g1",
      [capGrantCapabilities, capManageWatches],
      ["capabilityGrants", "statePane.watchExpressions"], 1)) == asApplied

    # Unscoped requests are checked against an unscoped holding.
    check not doc.state.canDelegateCapabilities(delegate, [capManageWatches], [])
    check doc.statusAfter(grantEnvelope("grant-unscoped", FixtureUser, "g2",
      [capManageWatches], [], 2, issuer = delegate)) == asRejected
    # Scoped requests are checked path by path.
    check doc.state.canDelegateCapabilities(delegate, [capManageWatches],
      ["statePane.watchExpressions.locals"])
    check not doc.state.canDelegateCapabilities(delegate, [capManageWatches],
      ["statePane.watchExpressions", "layout"])
    check doc.statusAfter(grantEnvelope("grant-two-paths", FixtureUser, "g3",
      [capManageWatches], ["statePane.watchExpressions", "layout"], 3,
      issuer = delegate)) == asRejected
    check doc.statusAfter(grantEnvelope("grant-narrow", FixtureUser, "g4",
      [capManageWatches], ["statePane.watchExpressions.locals"], 4,
      issuer = delegate)) == asApplied
    # The authority delegates anything, scoped or not.
    check doc.state.canDelegateCapabilities(FixtureAuthority,
      [capHostBackend], [])

  test "explainCapability says yes to a holder and names the gap to everyone else":
    let state = fixtureDoc().state
    let yes = state.explainCapability(FixtureAuthority, capManageLayout, "layout")
    check yes.allowed
    let no = state.explainCapability(FixtureUser, capManageLayout, "layout")
    check not no.allowed
    check $capManageLayout in no.reason
    check "layout" in no.reason

  test "registering principals, actors and replicas is independent of arrival order":
    proc registered(order: openArray[int]): SharedSessionViewState =
      let principals = [
        PrincipalDescriptor(id: "p-b", kind: pkUser, displayName: "B"),
        PrincipalDescriptor(id: "p-a", kind: pkUser, displayName: "A"),
        PrincipalDescriptor(id: "p-c", kind: pkService, displayName: "C"),
      ]
      let bindings = [("p-a", "actor-z", "replica-z"),
                      ("p-b", "actor-x", "replica-x"),
                      ("p-c", "actor-y", "replica-y")]
      result = initSharedSessionViewState(sessionId = "s")
      for i in order:
        result.registerPrincipal principals[i]
        result.bindActorReplica(bindings[i][0], bindings[i][1], bindings[i][2])

    let one = registered([0, 1, 2])
    let other = registered([2, 0, 1])
    check one.principals == other.principals
    check one.actors == other.actors
    check one.replicas == other.replicas
    check one.principals.mapIt(it.id) == @["p-a", "p-b", "p-c"]
    check one.actors.mapIt(it.id) == @["actor-x", "actor-y", "actor-z"]
    check one.replicas.mapIt(it.id) == @["replica-x", "replica-y", "replica-z"]
    check one.replicas.mapIt(it.actorId) == @["actor-x", "actor-y", "actor-z"]
    check one.actors.mapIt(it.principalId) == @["p-b", "p-c", "p-a"]

  test "re-registering replaces the descriptor; an empty id registers nothing":
    var state = initSharedSessionViewState(sessionId = "s")
    state.registerPrincipal PrincipalDescriptor(id: "", displayName: "nobody")
    state.registerActor ActorDescriptor(id: "", principalId: "p-a")
    state.registerReplica ReplicaDescriptor(id: "", actorId: "actor-a")
    check state.principals.len == 0
    check state.actors.len == 0
    check state.replicas.len == 0

    state.registerPrincipal PrincipalDescriptor(id: "p-a", kind: pkUser,
      displayName: "first")
    state.registerPrincipal PrincipalDescriptor(id: "p-a", kind: pkService,
      displayName: "second")
    check state.principals.len == 1
    check state.principals[0].kind == pkService
    check state.principals[0].displayName == "second"

    state.bindActorReplica("p-a", "actor-a", "replica-a")
    state.bindActorReplica("p-b", "actor-a", "replica-a")
    check state.actors == @[ActorDescriptor(id: "actor-a", principalId: "p-b")]
    check state.replicas == @[ReplicaDescriptor(id: "replica-a", actorId: "actor-a")]

suite "collaboration capability table of the reducer":

  test "a caret needs only awareness, not the right to edit":
    var doc = fixtureDoc()
    check doc.statusAfter(grantEnvelope("grant-aware", FixtureUser, "g1",
      [capPublishAwareness], [], 1)) == asApplied
    let caret = envelope(vokSetTextSelection, "caret-1", 2,
      principalId = FixtureUser,
      actorId = "actor-user",
      targetPath = "editor.remoteSelections",
      authorityVersion = 0,
      payload = %*{"documentId": "doc-1",
                   "anchors": [{"pos": 3, "sideAfter": true}]})
    check doc.statusAfter(caret) == asApplied
    check doc.state.editor.remoteSelections.len == 1

  test "text submission needs capEditSharedText; awareness does not stand in for it":
    var doc = fixtureDoc()
    check doc.statusAfter(grantEnvelope("grant-aware", FixtureUser, "g1",
      [capPublishAwareness, capMutateSharedViewState], [], 1)) == asApplied
    let submission = envelope(vokSubmitTextUpdate, "submit-1", 2,
      principalId = FixtureUser,
      targetPath = "editor.documents",
      payload = %*{"documentId": "doc-1", "updates": []})
    let refused = doc.applyViewOp(submission)
    check refused.status == asRejected
    check "capability" in refused.reason
    check doc.appliedOpIds.len == 1

    check doc.statusAfter(grantEnvelope("grant-edit", FixtureUser, "g2",
      [capEditSharedText], [], 3)) == asApplied
    var again = submission
    again.opId = "submit-2"
    check doc.statusAfter(again) == asIgnored

  test "only the session authority appends to the text log, not the backend owner":
    var doc = fixtureDoc()
    proc accept(principal, opId: string; version: int): ViewOpEnvelope =
      envelope(vokAcceptTextUpdate, opId, uint64(version + 1),
        principalId = principal,
        targetPath = "editor.documents",
        authorityVersion = version,
        payload = %*{"documentId": "doc-1", "baseLength": 0,
                     "changes": "opaque-change-set"})
    let byOwner = doc.applyViewOp(accept(FixtureBackendOwner, "owner-accept", 0))
    check byOwner.status == asRejected
    check "authority" in byOwner.reason
    check doc.state.editor.documents.len == 0
    check doc.statusAfter(accept(FixtureAuthority, "authority-accept", 0)) == asApplied
    check doc.state.editor.documents.len == 1
    check doc.state.editor.documents[0].log.len == 1

  test "watch operations need capManageWatches, breakpoints need capManageBreakpoints":
    var doc = fixtureDoc()
    check doc.statusAfter(grantEnvelope("grant-watches", FixtureUser, "g1",
      [capManageWatches], [], 1)) == asApplied
    let watch = envelope(vokAddWatch, "watch-1", 2,
      principalId = FixtureUser,
      targetPath = "statePane.watchExpressions",
      payload = %*{"watchId": "w1", "expression": "x", "orderKey": "m"})
    let breakpoint = envelope(vokSetBreakpoint, "bp-1", 3,
      principalId = FixtureUser,
      targetPath = "breakpoints",
      payload = %*{"breakpointId": "b1", "file": "a.nim", "line": 3})
    check doc.statusAfter(watch) == asApplied
    check doc.statusAfter(breakpoint) == asRejected
    check visibleBreakpoints(doc.state).len == 0

  test "a driver may release its own lease after losing the capability to drive":
    var doc = fixtureDoc()
    let driver = "principal-driver"
    check doc.statusAfter(grantEnvelope("grant-drive", driver, "g1",
      [capControlDebugger], ["activeDriver"], 1)) == asApplied
    let request = envelope(vokRequestDriver, "request-1", 2,
      principalId = driver,
      actorId = "actor-driver",
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-1"})
    check doc.statusAfter(request) == asApplied
    check doc.statusAfter(revokeEnvelope("grant-drive", "r1", 3)) == asApplied

    let release = envelope(vokReleaseDriver, "release-1", 4,
      principalId = driver,
      actorId = "actor-driver",
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-1"})
    check doc.statusAfter(release) == asApplied
    check doc.state.activeDriver.principalId == ""
    check "lease-1" in doc.state.closedDriverLeases

    # Releasing somebody else's lease still needs the capability.
    check doc.statusAfter(envelope(vokGrantDriver, "grant-lease-2", 5,
      targetPath = "activeDriver",
      payload = %*{"principalId": "principal-other", "leaseId": "lease-2"})) ==
      asApplied
    let foreignRelease = envelope(vokReleaseDriver, "release-2", 6,
      principalId = driver,
      actorId = "actor-driver",
      targetPath = "activeDriver",
      payload = %*{"principalId": "principal-other", "leaseId": "lease-2"})
    check doc.statusAfter(foreignRelease) == asRejected
    check doc.state.activeDriver.leaseId == "lease-2"

  test "a debug command must come from the active driver, under the active lease":
    var doc = fixtureDoc()
    let driver = "principal-driver"
    check doc.statusAfter(grantEnvelope("grant-drive", driver, "g1",
      [capControlDebugger], [], 1)) == asApplied
    check doc.statusAfter(envelope(vokGrantDriver, "grant-lease", 2,
      targetPath = "activeDriver",
      payload = %*{"principalId": driver, "leaseId": "lease-live"})) == asApplied

    proc command(principal, opId, leaseId: string; lamport: uint64): ViewOpEnvelope =
      envelope(vokDebugCommand, opId, lamport,
        principalId = principal,
        targetPath = "debugger.commands",
        payload = %*{"command": "next", "leaseId": leaseId})

    let wrongLease = doc.applyViewOp(command(driver, "cmd-1", "lease-stale", 3))
    check wrongLease.status == asRejected
    check "lease" in wrongLease.reason
    let notDriver = doc.applyViewOp(command(FixtureAuthority, "cmd-2",
      "lease-live", 4))
    check notDriver.status == asRejected
    check "driver" in notDriver.reason
    check doc.statusAfter(command(driver, "cmd-3", "lease-live", 5)) == asIgnored
