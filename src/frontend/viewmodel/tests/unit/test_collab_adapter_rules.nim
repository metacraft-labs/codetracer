## The front-end adapters' projection of the shared state, case by case: who
## may ask for the driver role and who may issue debug commands, what follow
## mode shows, which panels are drawn and which is focused, which shell panels
## the web front end gets, and what an adapter refuses to publish.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_adapter_rules.nim
##
## Each case builds a shared document from whole operations, projects it into
## an adapter and reads the adapter's projection back, which is what each
## front end draws.

import std/[json, sequtils, unittest]

import ../../collab/[front_end_adapter, types]
import collab_fixtures

proc driverGrant(principalId, leaseId: string; lamport: uint64): ViewOpEnvelope =
  envelope(vokGrantDriver, "driver-grant-" & leaseId, lamport,
    targetPath = "activeDriver",
    payload = %*{"principalId": principalId, "leaseId": leaseId})

proc createPanel(id, orderKey: string; lamport: uint64): ViewOpEnvelope =
  envelope(vokCreatePanel, "create-" & id, lamport,
    targetPath = "layout",
    payload = %*{"panelId": id, "kind": $lpkCalltrace, "parentId": "root",
                 "orderKey": orderKey})

proc projected(adapter: FrontEndAdapter;
               ops: openArray[ViewOpEnvelope]): FrontEndAdapter =
  adapter.projectSharedState(applyAll(ops).state)
  adapter

suite "collaboration front-end adapters":

  test "the driver may ask for the role it holds, and only the driver issues debug commands":
    let ops = [driverGrant(FixtureUser, "lease-user", 1)]
    let driver = initWebUiCollabAdapter(FixtureUser, "actor-webui").projected(ops)
    check driver.projection.driverControls.localPrincipalCanRequestDriver
    check driver.projection.driverControls.localPrincipalCanIssueDebugCommand

    let other = initIsoNimTuiCollabAdapter("principal-other", "actor-tui").projected(ops)
    check not other.projection.driverControls.localPrincipalCanRequestDriver
    check not other.projection.driverControls.localPrincipalCanIssueDebugCommand

    let idle = initGpuiCollabAdapter("principal-other", "actor-gpui").projected([])
    check idle.projection.driverControls.localPrincipalCanRequestDriver
    check not idle.projection.driverControls.localPrincipalCanIssueDebugCommand

  test "an actor that stops following is shown as not following":
    let follow = envelope(vokFollowParticipant, "follow", 1,
      actorId = "actor-webui", targetPath = "followState",
      payload = %*{"principalId": FixtureUser})
    let unfollow = envelope(vokUnfollowParticipant, "unfollow", 2,
      actorId = "actor-webui", targetPath = "followState",
      payload = %*{"principalId": FixtureUser})
    let following = initWebUiCollabAdapter(FixtureAuthority, "actor-webui").projected([follow])
    check following.projection.followMode.isFollowing
    let stopped = initWebUiCollabAdapter(FixtureAuthority, "actor-webui").projected(
      [follow, unfollow])
    check not stopped.projection.followMode.isFollowing
    check stopped.projection.followMode.followedPrincipalId == ""

  test "a closed panel is not drawn, and exactly the focused panel is focused":
    let ops = [
      createPanel("panel-a", "a", 1),
      createPanel("panel-b", "b", 2),
      createPanel("panel-c", "c", 3),
      envelope(vokClosePanel, "close-panel-c", 4, targetPath = "layout",
        payload = %*{"panelId": "panel-c", "observedAddTags": ["create-panel-c"]}),
      envelope(vokSetFocusedPanel, "focus-panel-b", 5,
        targetPath = "focusedPanelId", payload = %*{"panelId": "panel-b"}),
    ]
    let adapter = initGpuiCollabAdapter(FixtureAuthority, "actor-gpui").projected(ops)
    check adapter.projection.panels.mapIt(it.id) == @["panel-a", "panel-b"]
    check adapter.projection.panels.mapIt(it.isFocused) == @[false, true]

  test "only the web front end gets shell panels, listed by logical panel id":
    let ops = [createPanel("panel-z", "a", 1), createPanel("panel-a", "z", 2)]
    let web = initWebUiCollabAdapter(FixtureAuthority, "actor-webui").projected(ops)
    check web.projection.panels.mapIt(it.id) == @["panel-z", "panel-a"]
    check web.webUiShellPanels.mapIt(it.logicalPanelId) == @["panel-a", "panel-z"]
    let tui = initIsoNimTuiCollabAdapter(FixtureAuthority, "actor-tui").projected(ops)
    check tui.projection.panels.len == 2
    check tui.webUiShellPanels.len == 0

  test "an operation naming a leaf's local state in a key or a value is not published":
    let adapter = initWebUiCollabAdapter(FixtureAuthority, "actor-webui")
    let inValue = envelope(vokSetRegister, "leak-in-value", 1,
      targetPath = "calltrace.searchQuery",
      payload = %*{"value": "restore the monaco editorViewState"})
    let xtermKey = envelope(vokSetRegister, "leak-xterm-key", 2,
      targetPath = "focusedPanelId",
      payload = %*{"value": "panel-shell", "xtermBuffer": "$ ls"})
    let clean = envelope(vokSetRegister, "clean", 3,
      targetPath = "calltrace.searchQuery", payload = %*{"value": "main"})
    check inValue.operationMentionsLocalLeafInternals
    check xtermKey.operationMentionsLocalLeafInternals
    check not clean.operationMentionsLocalLeafInternals
    check not adapter.publishSharedOperation(inValue)
    check not adapter.publishSharedOperation(xtermKey)
    check adapter.publishSharedOperation(clean)
    check adapter.rejectedLocalLeakCount == 2
    check adapter.publishedOperationsJson.len == 1

  test "replaying an empty log still projects the document it starts from":
    let start = applyAll([envelope(vokSetFocusedPanel, "focus-start", 1,
      targetPath = "focusedPanelId", payload = %*{"panelId": "panel-start"})])
    let adapter = initGpuiCollabAdapter(FixtureAuthority, "actor-gpui")
    discard adapter.replayOperationLog(start, newSeq[ViewOpEnvelope]())
    check adapter.projection.focusedPanelId == "panel-start"
