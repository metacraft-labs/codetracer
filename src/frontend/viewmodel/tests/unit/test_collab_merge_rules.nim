## The reducer's merge rules, case by case: which envelopes it refuses before
## reading the payload, which payload spellings each operation reads, which
## side of a race each register keeps, what an observed remove takes away, how
## driver leases close, and how the text log and remote carets order
## themselves.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_merge_rules.nim
##
## Every case drives `applyViewOp` with whole envelopes and reads the shared
## state back. Where a rule is about concurrency, the case applies the same
## operations in more than one delivery order and asserts both the agreed
## value and that every order reaches it: a value that holds for one order
## only is not a merge rule.
##
## The text cases store change sets as opaque tokens. The reducer keeps the
## `changes` field verbatim and never decodes it; decoding and folding are
## `collab/text_ops.nim`'s and are covered by its own suite.

import std/[json, sequtils, strutils, unittest]

import ../../collab/[capabilities, reducer, types]
import collab_fixtures

proc acceptOp(opId: string; version: int; changes: string; lamport: uint64;
              documentId = "doc-1"): ViewOpEnvelope =
  ## One authority-assigned text log entry, as the session authority emits it.
  envelope(vokAcceptTextUpdate, opId, lamport,
    targetPath = "editor.documents",
    authorityVersion = version,
    payload = %*{"documentId": documentId, "baseLength": 0,
                 "changes": changes})

proc caretOp(opId, actorId: string; atVersion, pos: int;
             lamport: uint64): ViewOpEnvelope =
  ## One actor's caret on `doc-1`, expressed against `atVersion`.
  envelope(vokSetTextSelection, opId, lamport,
    actorId = actorId,
    targetPath = "editor.remoteSelections",
    authorityVersion = atVersion,
    payload = %*{"documentId": "doc-1",
                 "anchors": [{"pos": pos, "sideAfter": false}]})

suite "collaboration reducer: envelopes it refuses":

  test "an envelope without an opId, at another protocol version, or from another session changes nothing":
    var doc = fixtureDoc()
    let focus = %*{"panelId": "panel-state"}
    check doc.statusAfter(envelope(vokSetFocusedPanel, "", 1,
      payload = focus)) == asRejected
    var older = envelope(vokSetFocusedPanel, "op-older-protocol", 2,
      payload = focus)
    older.protocolVersion = CurrentCollabProtocolVersion - 1
    check doc.statusAfter(older) == asRejected
    var newer = envelope(vokSetFocusedPanel, "op-newer-protocol", 3,
      payload = focus)
    newer.protocolVersion = CurrentCollabProtocolVersion + 1
    check doc.statusAfter(newer) == asRejected
    check doc.statusAfter(envelope(vokSetFocusedPanel, "op-foreign", 4,
      payload = focus, sessionId = "session-other")) == asRejected

    check doc.state.focusedPanelId.value == ""
    check doc.appliedOpIds.len == 0
    check doc.state.revision == 0'u64

  test "a document with no session id adopts the first session it hears from":
    var doc = initSharedSessionDocument(authorityPrincipalId = FixtureAuthority)
    check doc.statusAfter(envelope(vokSetFocusedPanel, "op-first", 1,
      payload = %*{"panelId": "panel-first"},
      sessionId = "session-first")) == asApplied
    check doc.state.sessionId == "session-first"
    check doc.statusAfter(envelope(vokSetFocusedPanel, "op-second", 2,
      payload = %*{"panelId": "panel-second"},
      sessionId = "session-second")) == asRejected
    check doc.state.focusedPanelId.value == "panel-first"

  test "text is refused by name on the register path, never quietly ignored":
    var doc = fixtureDoc()
    for (opId, path) in [("reg-documents", "editor.documents"),
                         ("reg-document", "editor.documents[0]"),
                         ("reg-carets", "editor.remoteSelections")]:
      let res = doc.applyViewOp(envelope(vokSetRegister, opId, 1,
        targetPath = path, payload = %*{"value": "typed through a register"}))
      check res.status == asRejected
      check "not a register" in res.reason
    check doc.appliedOpIds.len == 0
    check doc.state.editor.documents.len == 0

suite "collaboration reducer: registers":

  test "each register path holds the value written to it, and an unknown path changes nothing":
    const paths = ["activeSessionId", "focusedPanelId",
                   "calltrace.selectedEntry", "calltrace.searchQuery",
                   "statePane.selectedPath", "editor.activeDocumentId"]
    var doc = fixtureDoc()
    for i, path in paths:
      check doc.statusAfter(envelope(vokSetRegister, "set-" & path,
        uint64(i + 1), targetPath = path,
        payload = %*{"value": "v-" & path})) == asApplied
    check doc.state.activeSessionId.value == "v-activeSessionId"
    check doc.state.focusedPanelId.value == "v-focusedPanelId"
    check doc.state.calltrace.selectedEntry.value == "v-calltrace.selectedEntry"
    check doc.state.calltrace.searchQuery.value == "v-calltrace.searchQuery"
    check doc.state.statePane.selectedPath.value == "v-statePane.selectedPath"
    check doc.state.editor.activeDocumentId.value == "v-editor.activeDocumentId"

    let before = doc.state.statePane
    check doc.statusAfter(envelope(vokSetRegister, "set-near-miss", 20,
      targetPath = "statePane.selected",
      payload = %*{"value": "nowhere"})) == asIgnored
    check doc.state.statePane == before

  test "the typed register operations read their own payload key and the generic one":
    var doc = fixtureDoc()
    check doc.statusAfter(envelope(vokSetFocusedPanel, "focus", 1,
      payload = %*{"panelId": "panel-state"})) == asApplied
    check doc.statusAfter(envelope(vokSetCalltraceSelection, "select", 2,
      payload = %*{"entryId": "call-7"})) == asApplied
    check doc.statusAfter(envelope(vokSetCalltraceSearch, "search", 3,
      payload = %*{"query": "main"})) == asApplied
    check doc.state.focusedPanelId.value == "panel-state"
    check doc.state.calltrace.selectedEntry.value == "call-7"
    check doc.state.calltrace.searchQuery.value == "main"

    check doc.statusAfter(envelope(vokSetCalltraceSearch, "search-value", 4,
      payload = %*{"value": "loop"})) == asApplied
    check doc.state.calltrace.searchQuery.value == "loop"

  test "a follow keeps each actor's newest choice, and an unfollow clears it":
    let followB = envelope(vokFollowParticipant, "follow-b", 2,
      actorId = "actor-a", payload = %*{"principalId": "principal-b"})
    let followC = envelope(vokFollowParticipant, "follow-c", 4,
      actorId = "actor-a", payload = %*{"followedPrincipalId": "principal-c"})
    for order in [@[followB, followC], @[followC, followB]]:
      let doc = applyAll(order)
      check doc.state.followState.mapIt(it.actorId) == @["actor-a"]
      check doc.state.followState[0].followedPrincipalId == "principal-c"

    var doc = applyAll([followB, followC])
    check doc.statusAfter(envelope(vokUnfollowParticipant, "unfollow-c", 5,
      actorId = "actor-a", payload = %*{"principalId": "principal-c"})) ==
      asApplied
    check doc.state.followState[0].followedPrincipalId == ""

  test "the follow registers of several actors are held in one order":
    let aFollows = envelope(vokFollowParticipant, "a-follows", 1,
      actorId = "actor-a", payload = %*{"principalId": "principal-x"})
    let bFollows = envelope(vokFollowParticipant, "b-follows", 1,
      actorId = "actor-b", payload = %*{"principalId": "principal-y"})
    let ab = applyAll([aFollows, bFollows])
    let ba = applyAll([bFollows, aFollows])
    check ab.state.followState.mapIt(it.actorId) == @["actor-a", "actor-b"]
    check ba.state.followState == ab.state.followState

  test "every recorded operation advances the revision once; a duplicate does not":
    var doc = fixtureDoc()
    check doc.state.revision == 0'u64
    check doc.statusAfter(envelope(vokSetFocusedPanel, "rev-1", 1,
      payload = %*{"panelId": "panel-a"})) == asApplied
    check doc.state.revision == 1'u64
    let second = envelope(vokSetFocusedPanel, "rev-2", 2,
      payload = %*{"panelId": "panel-b"})
    check doc.statusAfter(second) == asApplied
    check doc.state.revision == 2'u64
    check doc.statusAfter(second) == asDuplicate
    check doc.state.revision == 2'u64

suite "collaboration reducer: add-wins sets":

  test "an expansion toggle expands unless it says otherwise, and collapse on the state pane collapses":
    var doc = fixtureDoc()
    check doc.statusAfter(envelope(vokToggleStatePath, "toggle-open", 1,
      targetPath = "statePane.expandedPaths",
      payload = %*{"path": "locals.a"})) == asApplied
    check visibleExpansionIds(doc.state.statePane.expandedPaths) == @["locals.a"]
    check doc.statusAfter(envelope(vokToggleStatePath, "toggle-close", 2,
      targetPath = "statePane.expandedPaths",
      payload = %*{"path": "locals.a", "expanded": false,
                   "observedAddTags": ["toggle-open"]})) == asApplied
    check visibleExpansionIds(doc.state.statePane.expandedPaths).len == 0

    check doc.statusAfter(envelope(vokExpand, "expand-b", 3,
      targetPath = "statePane.expandedPaths",
      payload = %*{"path": "locals.b"})) == asApplied
    check doc.statusAfter(envelope(vokCollapse, "collapse-b", 4,
      targetPath = "statePane.expandedPaths",
      payload = %*{"path": "locals.b", "observedAddTags": ["expand-b"]})) ==
      asApplied
    check visibleExpansionIds(doc.state.statePane.expandedPaths).len == 0
    check visibleExpansionIds(doc.state.calltrace.expandedNodes).len == 0

  test "a watch keeps its newest expression whichever edit arrives last":
    let add = envelope(vokAddWatch, "watch-add", 1,
      payload = %*{"watchId": "w", "expression": "x", "orderKey": "m"})
    let newEdit = envelope(vokEditWatch, "watch-edit-new", 5,
      payload = %*{"watchId": "w", "expression": "x + 2"})
    let staleEdit = envelope(vokEditWatch, "watch-edit-stale", 3,
      payload = %*{"watchId": "w", "expression": "x + 1"})
    for order in [@[add, newEdit, staleEdit], @[staleEdit, add, newEdit],
                  @[newEdit, staleEdit, add]]:
      let doc = applyAll(order)
      check doc.state.statePane.visibleWatches.mapIt(it.expression) == @["x + 2"]

  test "removing a watch takes away the adds it observed, not a concurrent one":
    let add = envelope(vokAddWatch, "watch-add", 1,
      payload = %*{"watchId": "w", "expression": "x", "orderKey": "m"})
    let remove = envelope(vokRemoveWatch, "watch-remove", 2,
      payload = %*{"watchId": "w", "observedAddTags": ["watch-add"]})
    let concurrentAdd = envelope(vokAddWatch, "watch-add-b", 2,
      actorId = "actor-b",
      payload = %*{"watchId": "w", "expression": "y", "orderKey": "m"})
    for order in [@[add, remove], @[remove, add]]:
      check applyAll(order).state.statePane.visibleWatches.len == 0
    for order in [@[add, remove, concurrentAdd], @[concurrentAdd, remove, add]]:
      let watches = applyAll(order).state.statePane.visibleWatches
      check watches.mapIt(it.id) == @["w"]
      check watches[0].expression == "y"

  test "a breakpoint is enabled unless the operation says otherwise":
    var doc = fixtureDoc()
    check doc.statusAfter(envelope(vokSetBreakpoint, "bp-add", 1,
      payload = %*{"breakpointId": "bp", "file": "main.nim", "line": 12})) ==
      asApplied
    let added = doc.state.visibleBreakpoints
    check added.len == 1
    check added[0].file == "main.nim"
    check added[0].line == 12
    check added[0].enabled
    check doc.statusAfter(envelope(vokSetBreakpoint, "bp-disable", 2,
      payload = %*{"breakpointId": "bp", "file": "main.nim", "line": 12,
                   "enabled": false})) == asApplied
    check not doc.state.visibleBreakpoints[0].enabled

  test "a panel is created visible, and visibility reads both payload spellings":
    var doc = fixtureDoc()
    check doc.statusAfter(envelope(vokCreatePanel, "panel-create", 1,
      payload = %*{"panelId": "p", "kind": $lpkState, "parentId": "root",
                   "orderKey": "m"})) == asApplied
    check doc.state.visiblePanels.mapIt(it.kind) == @[lpkState]
    check doc.state.visiblePanels.mapIt(it.isVisible) == @[true]
    check doc.statusAfter(envelope(vokSetPanelVisibility, "panel-hide", 2,
      payload = %*{"panelId": "p", "isVisible": false})) == asApplied
    check doc.state.visiblePanels.mapIt(it.isVisible) == @[false]
    check doc.statusAfter(envelope(vokSetPanelVisibility, "panel-show", 3,
      payload = %*{"panelId": "p", "visible": true})) == asApplied
    check doc.state.visiblePanels.mapIt(it.isVisible) == @[true]

  test "closing a panel takes away the creates it observed, not a concurrent one":
    let create = envelope(vokCreatePanel, "panel-create", 1,
      payload = %*{"panelId": "p", "kind": $lpkCalltrace})
    let close = envelope(vokClosePanel, "panel-close", 2,
      payload = %*{"panelId": "p", "observedAddTags": ["panel-create"]})
    let concurrentCreate = envelope(vokCreatePanel, "panel-create-b", 2,
      actorId = "actor-b",
      payload = %*{"panelId": "p", "kind": $lpkCalltrace})
    for order in [@[create, close], @[close, create]]:
      check applyAll(order).state.visiblePanels.len == 0
    for order in [@[create, close, concurrentCreate],
                  @[concurrentCreate, close, create]]:
      check applyAll(order).state.visiblePanels.mapIt(it.id) == @["p"]

suite "collaboration reducer: grants and driver leases":

  test "a revoked grant stays revoked whichever order the grants and the revoke arrive in":
    let grant = grantEnvelope("grant-w", FixtureUser, "grant-op",
      [capManageWatches], [], 1)
    let regrant = grantEnvelope("grant-w", FixtureUser, "grant-op-again",
      [capManageWatches], [], 2)
    let revoke = revokeEnvelope("grant-w", "revoke-op", 3)
    let orders = [@[grant, revoke], @[revoke, grant],
                  @[grant, revoke, regrant], @[regrant, revoke, grant],
                  @[revoke, regrant, grant]]
    let first = applyAll(orders[0]).state.grantFor("grant-w")
    for order in orders:
      let state = applyAll(order).state
      check state.grantFor("grant-w").revokedByOpId == "revoke-op"
      check state.grantFor("grant-w").subject == FixtureUser
      check not state.hasLiveCapability(FixtureUser, capManageWatches,
        "statePane.watchExpressions")
      check state.grantFor("grant-w").revokedByOpId == first.revokedByOpId

  test "capability grants are held in id order whatever order they were made in":
    let grantB = grantEnvelope("grant-b", FixtureUser, "op-grant-b",
      [capManageWatches], [], 1)
    let grantA = grantEnvelope("grant-a", FixtureUser, "op-grant-a",
      [capManageLayout], [], 2)
    check applyAll([grantB, grantA]).state.capabilityGrants.mapIt(it.id) ==
      @["grant-a", "grant-b"]
    check applyAll([grantA, grantB]).state.capabilityGrants.mapIt(it.id) ==
      @["grant-a", "grant-b"]

  test "a closed driver lease never comes back, whichever order its grant and release arrive in":
    let grant = envelope(vokGrantDriver, "driver-grant", 1,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-1", "principalId": FixtureUser})
    let release = envelope(vokReleaseDriver, "driver-release", 2,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-1", "principalId": FixtureUser})
    let regrant = envelope(vokGrantDriver, "driver-regrant", 3,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-1", "principalId": FixtureUser})
    for order in [@[grant, release], @[release, grant],
                  @[grant, release, regrant]]:
      let state = applyAll(order).state
      check state.activeDriver.leaseId == ""
      check state.activeDriver.principalId == ""
      check state.closedDriverLeases == @["lease-1"]

  test "an older driver grant never displaces a newer one, and releasing another lease keeps the driver":
    let newer = envelope(vokGrantDriver, "driver-grant-newer", 5,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-new", "principalId": "principal-b"})
    let older = envelope(vokGrantDriver, "driver-grant-older", 3,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-old", "principalId": "principal-a"})
    for order in [@[newer, older], @[older, newer]]:
      let state = applyAll(order).state
      check state.activeDriver.leaseId == "lease-new"
      check state.activeDriver.principalId == "principal-b"

    var doc = applyAll([newer])
    check doc.statusAfter(envelope(vokReleaseDriver, "release-other", 6,
      targetPath = "activeDriver",
      payload = %*{"leaseId": "lease-other"})) == asApplied
    check doc.state.activeDriver.leaseId == "lease-new"
    check doc.state.activeDriver.principalId == "principal-b"
    check doc.state.closedDriverLeases == @["lease-other"]

suite "collaboration reducer: the text log and remote carets":

  test "the merge-family table names four families and puts text in the fourth":
    check mergeFamilyOf(vokAcceptTextUpdate) == mfTextRebase
    check mergeFamilyOf(vokSetTextSelection) == mfTextRebase
    check mergeFamilyOf(vokSubmitTextUpdate) == mfNone
    check mergeFamilyOf(vokSetRegister) == mfLww
    check mergeFamilyOf(vokAddWatch) == mfAddWins
    check mergeFamilyOf(vokGrantDriver) == mfOwnerEpoch
    var families: set[MergeFamily]
    for kind in ViewOpKind:
      families.incl mergeFamilyOf(kind)
    check families == {mfNone, mfLww, mfAddWins, mfOwnerEpoch, mfTextRebase}
    check card(families - {mfNone}) == PublishedMergeFamilyCount
    check MergeFamilyIds[mfTextRebase] == "MF-TextRebase"

  test "a log entry needs a non-negative version, and the first claim on a version keeps it":
    var doc = fixtureDoc()
    check doc.statusAfter(acceptOp("accept-negative", -1, "cs-neg", 1)) ==
      asIgnored
    check doc.state.editor.documents.len == 0

    check doc.statusAfter(acceptOp("accept-0", 0, "cs-first", 2)) == asApplied
    check doc.statusAfter(acceptOp("accept-0-again", 0, "cs-second", 3)) ==
      asIgnored
    check doc.state.editor.documents.len == 1
    check doc.state.editor.documents[0].log.mapIt(it.changes) == @["cs-first"]

  test "an entry beyond a gap is held until the gap fills, in every delivery order":
    let v0 = acceptOp("accept-v0", 0, "cs-0", 1)
    let v1 = acceptOp("accept-v1", 1, "cs-1", 2)
    let v2 = acceptOp("accept-v2", 2, "cs-2", 3)
    var doc = applyAll([v0, v2])
    check doc.state.editor.documents[0].committedVersion == 1
    check doc.state.editor.documents[0].committedLog.mapIt(it.changes) ==
      @["cs-0"]
    check doc.statusAfter(v1) == asApplied
    check doc.state.editor.documents[0].committedLog.mapIt(it.changes) ==
      @["cs-0", "cs-1", "cs-2"]
    for order in [@[v2, v1, v0], @[v1, v0, v2], @[v2, v0, v1]]:
      check applyAll(order).state.editor.documents == doc.state.editor.documents

  test "a caret only moves forward, belongs to one actor, and needs an actor":
    var doc = fixtureDoc()
    check doc.statusAfter(caretOp("caret-a-v3", "actor-a", 3, 7, 1)) == asApplied
    check doc.statusAfter(caretOp("caret-a-v1", "actor-a", 1, 2, 2)) == asIgnored
    check doc.state.editor.remoteSelections.len == 1
    check doc.state.editor.remoteSelections[0].atVersion == 3
    check doc.state.editor.remoteSelections[0].anchors.mapIt(it.pos) == @[7]

    check doc.statusAfter(caretOp("caret-b-v0", "actor-b", 0, 1, 3)) == asApplied
    check doc.state.editor.remoteSelections.mapIt(it.actorId) ==
      @["actor-a", "actor-b"]

    check doc.statusAfter(caretOp("caret-anonymous", "", 5, 0, 4)) == asIgnored
    check doc.state.editor.remoteSelections.len == 2

  test "a text submission must name its document, and is recorded once":
    var doc = fixtureDoc()
    check doc.statusAfter(envelope(vokSubmitTextUpdate, "submit-unnamed", 1,
      targetPath = "editor.documents",
      payload = %*{"updates": [{"changes": "cs"}]})) == asRejected
    let named = envelope(vokSubmitTextUpdate, "submit-named", 2,
      targetPath = "editor.documents",
      payload = %*{"documentId": "doc-1", "updates": [{"changes": "cs"}]})
    check doc.statusAfter(named) == asIgnored
    check doc.statusAfter(named) == asDuplicate
    check doc.appliedOpIds == @["submit-named"]
    check doc.state.editor.documents.len == 0
