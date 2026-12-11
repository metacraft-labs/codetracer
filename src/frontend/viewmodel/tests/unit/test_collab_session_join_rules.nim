## The session core, invite and join rules, case by case: how a replica's
## clock follows what it has seen, what a local dispatch logs and publishes,
## what an invite URL carries, what a join installs, and what a compacted log
## keeps.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_session_join_rules.nim
##
## Each case drives the public entry points (`dispatchLocalViewOp`,
## `startCollabJoinSession`, `compactOperationLog`, ...) and reads back only
## what a caller can observe: the shared state, the activation record, the
## dispatch log and what reached the publisher.

import std/[json, options, sequtils, strutils, unittest]

import ../../collab/[codec, invite_bootstrap, join_session, reducer,
                     session_core, snapshot, types]
import collab_fixtures

const
  Room = "room-rules"
  Guest = "principal-guest"

proc localCore(actorId = "actor-local"): CollaborativeSessionCore =
  ## A replica whose local principal is also its session authority, so every
  ## local dispatch passes the capability check and a case is about the rule
  ## it names rather than about authorisation.
  createCollaborativeSessionCore(
    sessionId = FixtureSession,
    traceIdentity = "trace-fixture",
    localPrincipalId = FixtureAuthority,
    localActorId = actorId,
    localReplicaId = actorId & "-replica",
    backendOwnerId = FixtureAuthority)

proc joinBootstrap(grants: openArray[string];
                   snapshot: JsonNode = nil): JsonNode =
  ## The bootstrap document a guest receives, optionally carrying a snapshot.
  result = %*{
    "replayId": "replay-rules",
    "traceIdentity": "trace-rules",
    "roomId": Room,
    "principalId": Guest,
    "actorId": "actor-guest",
    "replicaId": "replica-guest",
    "initialGrants": @grants,
    "transportHints": ["control-plane-only", "viewops-not-accepted"],
  }
  if not snapshot.isNil:
    result["snapshot"] = snapshot

suite "collaboration session core: clock, log and publication":

  test "a local write made after joining a snapshot is newer than everything in it":
    var source = fixtureDoc()
    for i in 1 .. 3:
      discard source.applyViewOp(envelope(vokSetFocusedPanel,
        "remote-focus-" & $i, uint64(i), actorId = "actor-z",
        payload = %*{"panelId": "panel-remote-" & $i}))
    let core = localCore()
    core.loadJoinSnapshot(source.snapshot)
    check core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-local"}).status == asApplied
    check core.document.state.focusedPanelId.value == "panel-local"

  test "a local write made after a remote one is newer than it":
    let core = localCore()
    check core.applyRemoteViewOp(envelope(vokSetFocusedPanel, "remote-focus",
      41, actorId = "actor-z",
      payload = %*{"panelId": "panel-remote"})).status == asApplied
    check core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-local"}).status == asApplied
    check core.document.state.focusedPanelId.value == "panel-local"
    check core.lastLocalOperation.get.lamport > 41'u64

  test "two replicas' first operations never collide on opId":
    let alice = localCore("actor-alice")
    let bob = localCore("actor-bob")
    let fromAlice = alice.nextLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-a"})
    let fromBob = bob.nextLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-b"})
    check fromAlice.opId != fromBob.opId
    var observer = fixtureDoc()
    check observer.statusAfter(fromAlice) == asApplied
    check observer.statusAfter(fromBob) == asApplied

  test "a rejected local operation is neither logged nor published":
    var published: seq[ViewOpId]
    let core = localCore()
    core.collaborationEnabled = true
    core.publishLocalViewOp = proc(op: ViewOpEnvelope): bool =
      published.add op.opId
      true
    check core.dispatchLocalViewOp(vokSetRegister, "editor.documents",
      %*{"value": "typed through a register"}).status == asRejected
    check core.localOperationLog.len == 0
    check published.len == 0
    check core.lastLocalOperation.isNone

    check core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-a"}).status == asApplied
    check published == core.localOperationLog.mapIt(it.opId)
    check core.dispatchLog[^1].publishedToPeer
    check not core.dispatchLog[^1].localOnly

  test "with collaboration off nothing is published and every dispatch is local-only":
    var published: seq[ViewOpId]
    let core = localCore()
    core.publishLocalViewOp = proc(op: ViewOpEnvelope): bool =
      published.add op.opId
      true
    check core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-a"}).status == asApplied
    check published.len == 0
    check core.dispatchLog.len == 1
    check core.dispatchLog[0].localOnly
    check not core.dispatchLog[0].publishedToPeer
    check core.localOperationLog.len == 1

  test "the last local operation is the most recent one":
    let core = localCore()
    discard core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-a"})
    discard core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-b"})
    check core.lastLocalOperation.get.payload["panelId"].getStr == "panel-b"
    check core.lastLocalOperation.get.opId == core.localOperationLog[^1].opId

  test "any started peer service counts as peer services started":
    let core = localCore()
    check not core.peerServicesStarted
    core.remoteAwarenessStarted = true
    check core.peerServicesStarted
    core.remoteAwarenessStarted = false
    core.remoteGossipStarted = true
    check core.peerServicesStarted

  test "a projection callback sees the current state as soon as it is added":
    var seen: seq[string]
    let core = localCore()
    discard core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-a"})
    core.addProjectionCallback(proc(state: SharedSessionViewState) =
      seen.add state.focusedPanelId.value)
    check seen == @["panel-a"]
    discard core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-b"})
    check seen == @["panel-a", "panel-b"]

  test "live add tags and live watches leave out what a remove observed":
    let core = localCore()
    discard core.dispatchLocalViewOp(vokExpand, "calltrace.expandedNodes",
      %*{"id": "call-1"})
    let firstTag = core.lastLocalOperation.get.opId
    discard core.dispatchLocalViewOp(vokExpand, "calltrace.expandedNodes",
      %*{"id": "call-1"})
    let secondTag = core.lastLocalOperation.get.opId
    discard core.dispatchLocalViewOp(vokCollapse, "calltrace.expandedNodes",
      %*{"id": "call-1", "observedAddTags": [firstTag]})
    check core.liveAddTags(core.document.state.calltrace.expandedNodes,
      "call-1") == @[secondTag]

    discard core.dispatchLocalViewOp(vokAddWatch, "statePane.watchExpressions",
      %*{"watchId": "watch-1", "expression": "counter", "orderKey": "m"})
    let watchTag = core.lastLocalOperation.get.opId
    check core.liveWatchForExpression("counter").isSome
    discard core.dispatchLocalViewOp(vokRemoveWatch,
      "statePane.watchExpressions",
      %*{"watchId": "watch-1", "observedAddTags": [watchTag]})
    check core.liveWatchForExpression("counter").isNone

  test "a missing session core refuses a remote operation":
    let missing: CollaborativeSessionCore = nil
    check missing.applyRemoteViewOp(envelope(vokSetFocusedPanel, "orphan", 1,
      payload = %*{"panelId": "panel-a"})).status == asRejected

suite "collaboration invites":

  test "a grant preset name is read without regard to case or surrounding space":
    check parseGrantPreset("") == cgpViewer
    check parseGrantPreset("viewer") == cgpViewer
    check parseGrantPreset("  Driver ") == cgpDriver
    check parseGrantPreset("HOST") == cgpHost
    expect ValueError:
      discard parseGrantPreset("owner")

  test "only the host preset may grant capabilities and invite":
    check "grantCapabilities" in presetGrants(cgpHost)
    check "invite" in presetGrants(cgpHost)
    check "grantCapabilities" notin presetGrants(cgpDriver)
    check "invite" notin presetGrants(cgpDriver)

  test "an invite token survives the join URL whatever characters it holds":
    for token in ["plain-token", "team a/b", "x?y=z&w#frag", "100%"]:
      let url = buildCollabJoinUrl(token)
      check url.startsWith("https://ide.codetracer.com/collab/join/")
      check isCollabInviteUrl(url)
      check parseCollabInviteToken(url) == token

  test "a base URL with a trailing slash does not double the separator":
    check buildCollabJoinUrl("tok", "https://collab.example.test/") ==
      "https://collab.example.test/collab/join/tok"
    check buildCollabJoinUrl("tok", "https://collab.example.test") ==
      "https://collab.example.test/collab/join/tok"

  test "an invite needs a token":
    expect ValueError:
      discard createInviteDialogResult(cgpViewer, "")

  test "only a join URL with exactly one token segment is an invite":
    check not isCollabInviteUrl("https://ide.codetracer.com/collab/join/tok/extra")
    check not isCollabInviteUrl("https://ide.codetracer.com/collab/join")
    check not isCollabInviteUrl("https://ide.codetracer.com/traces/abc")
    expect ValueError:
      discard parseCollabInviteToken("https://ide.codetracer.com/traces/abc")

suite "collaboration join and host activation":

  test "the host of a session may drive it":
    let core = localCore()
    let activation = core.startCollabHostSession(%*{
      "roomId": Room, "traceIdentity": "trace-rules",
      "initialGrants": presetGrants(cgpHost)})
    check activation.activated
    check activation.canDrive
    check core.document.state.authority.principalId == FixtureAuthority

  test "each invite grant name installs the capability it names, on every path":
    let core = localCore()
    discard core.startCollabJoinSession(joinBootstrap(["observe", "manageLayout"]))
    check core.dispatchLocalViewOp(vokCreatePanel, "layout",
      %*{"panelId": "panel-guest", "kind": $lpkState}).status == asApplied
    check core.dispatchLocalViewOp(vokAddWatch, "statePane.watchExpressions",
      %*{"watchId": "w", "expression": "x"}).status == asRejected

    let driver = localCore()
    discard driver.startCollabJoinSession(joinBootstrap(presetGrants(cgpDriver)))
    check driver.dispatchLocalViewOp(vokAddWatch, "statePane.watchExpressions",
      %*{"watchId": "w", "expression": "x"}).status == asApplied
    check driver.dispatchLocalViewOp(vokSetBreakpoint, "breakpoints",
      %*{"breakpointId": "bp", "file": "main.nim", "line": 3}).status == asApplied

  test "a bootstrap naming no known grant installs no grant":
    let core = localCore()
    let activation = core.startCollabJoinSession(
      joinBootstrap(["teleport", "rewriteHistory"]))
    check activation.activated
    check core.document.state.capabilityGrants.len == 0
    check core.dispatchLocalViewOp(vokSetFocusedPanel, "focusedPanelId",
      %*{"panelId": "panel-a"}).status == asRejected

  test "re-joining from a snapshot of an earlier join adds no second descriptor or grant":
    let first = localCore()
    discard first.startCollabJoinSession(joinBootstrap(["observe"]))
    let second = localCore()
    discard second.startCollabJoinSession(joinBootstrap(
      presetGrants(cgpDriver), snapshot = first.joinSnapshot.toJson))
    let state = second.document.state
    check state.principals.countIt(it.id == Guest) == 1
    check state.actors.countIt(it.id == "actor-guest") == 1
    check state.replicas.countIt(it.id == "replica-guest") == 1
    let bootstrapGrants = state.capabilityGrants.filterIt(it.subject == Guest)
    check bootstrapGrants.len == 1
    check capControlDebugger in bootstrapGrants[0].capabilities

  test "a snapshot without a backend owner gets its authority as the owner":
    let snap = initSharedSessionDocument(sessionId = Room,
      authorityPrincipalId = "principal-room-authority",
      backendOwnerId = "").snapshot
    let core = localCore()
    discard core.startCollabJoinSession(joinBootstrap(["observe"],
      snapshot = snap.toJson))
    check core.document.state.authority.principalId == "principal-room-authority"
    check core.document.state.authority.backendOwnerId ==
      "principal-room-authority"

suite "collaboration snapshot compaction":

  proc focusOps(count: int): seq[ViewOpEnvelope] =
    for i in 1 .. count:
      result.add envelope(vokSetFocusedPanel, "focus-" & $i, uint64(i),
        payload = %*{"panelId": "panel-" & $i})

  test "a log exactly at the threshold is compacted for the threshold, one short of it is not":
    let policy = SnapshotRetentionPolicy(compactAfterOps: 4, maxRetainedOps: 2)
    let atThreshold = compactOperationLog(fixtureDoc(), focusOps(4), policy)
    check atThreshold.retentionReason == "compactAfterOps"
    # The tail keeps the newest `maxRetainedOps` operations and counts the
    # rest as dropped: the two numbers always add up to the whole log.
    check atThreshold.retainedTail.mapIt(it.opId) == @["focus-3", "focus-4"]
    check atThreshold.droppedOperationCount == 2
    check compactOperationLog(fixtureDoc(), focusOps(3), policy).retentionReason ==
      "snapshotRequested"

  test "the default policy leaves a short log whole and below its threshold":
    let compacted = compactOperationLog(fixtureDoc(), focusOps(3))
    check compacted.retentionReason == "snapshotRequested"
    check compacted.droppedOperationCount == 0
    check compacted.retainedTail.mapIt(it.opId) ==
      @["focus-1", "focus-2", "focus-3"]

  test "a snapshot plus a tail it has not seen replays to the full log":
    let ops = focusOps(5)
    let base = applyAll(ops[0 .. 1])
    let replayed = replaySnapshotTail(base.snapshot, ops[2 .. ^1])
    let full = applyAll(ops)
    check replayed.state == full.state
    check replayed.appliedOpIds == full.appliedOpIds

  test "a snapshot remembers the operations it already holds":
    let ops = focusOps(3)
    let doc = documentFromSnapshot(applyAll(ops).snapshot)
    var again = doc
    check again.statusAfter(ops[1]) == asDuplicate
    check again.state.revision == doc.state.revision
