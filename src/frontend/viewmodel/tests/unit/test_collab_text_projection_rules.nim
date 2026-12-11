## The shared-text operations and the projections into the panel ViewModels,
## case by case: what the authority turns a submission into, how a remote
## caret is mapped, what folding needs, who may edit, and what a remote
## operation changes in the calltrace and state panels.
##
##   nim c -r --path:src/frontend/viewmodel src/frontend/viewmodel/tests/unit/test_collab_text_projection_rules.nim
##
## The text cases run real change sets through `acceptSubmission` and the
## reducer, and read the folded document back; the projection cases apply
## remote operations to a standalone session's collaboration core and read the
## ViewModel signals the panels draw.

import std/[asyncdispatch, json, options, sequtils, unittest]

import isonim/core/signals

import ../../backend/mock_backend
import ../../collab/[projection, reducer, runtime_role, session_core, text_ops,
                     types]
import ../../editing_core
import ../../editor/change_set
import ../../session_vm
import ../../viewmodels/[calltrace_vm, state_vm]
import collab_fixtures

const
  DocId = "doc-1"
  Base = "hello world"

proc update(cs: ChangeSet; updateId: string): TextUpdate =
  TextUpdate(changes: cs, producer: FixtureUser, updateId: updateId)

proc submission(opId: string; updates: openArray[TextUpdate];
                atVersion = 0; documentId = DocId;
                baseLength = Base.len): ViewOpEnvelope =
  submitTextUpdateOp(FixtureSession, FixtureUser, "actor-user", "replica-user",
    opId, 5, documentId, updates, atVersion, baseLength)

proc authorityAccepts(state: SharedSessionViewState; sub: ViewOpEnvelope;
                      lamport = 20'u64): AcceptedOps =
  state.acceptSubmission(sub, FixtureAuthority, "actor-authority",
    "replica-authority", lamport)

proc commitAll(doc: var SharedSessionDocument; accepted: AcceptedOps): bool =
  ## Apply every accept the authority emitted; true when each one applied.
  result = accepted.refused.len == 0
  for op in accepted.ops:
    if doc.applyViewOp(op).status != asApplied:
      result = false

proc drain() =
  try:
    poll(0)
  except ValueError:
    discard

proc standaloneSession(): SessionViewModel =
  let mock = newMockBackendService(autoRespond = true)
  result = createSessionVM(mock.toBackendService(), vrrStandalone)
  result.initializePanelViewModels()
  drain()

proc remote(core: CollaborativeSessionCore; kind: ViewOpKind; opId: string;
            lamport: uint64; targetPath: string; payload: JsonNode): ApplyStatus =
  ## A peer's operation, as the session authority of this core's room.
  core.applyRemoteViewOp(envelope(kind, opId, lamport,
    principalId = core.document.state.authority.principalId,
    actorId = "actor-remote",
    targetPath = targetPath,
    payload = payload,
    sessionId = core.document.state.sessionId)).status

suite "collaboration shared text":

  test "a submission's updates take consecutive versions and clocks, and distinct ids":
    var doc = fixtureDoc()
    let accepted = doc.state.authorityAccepts(submission("sub-1", [
      update(changeSet(Base.len, 0, 0, "A"), "u-1"),
      update(changeSet(Base.len + 1, 1, 1, "B"), "u-2")]), lamport = 20)
    check accepted.refused == ""
    check accepted.version == 2
    check accepted.ops.mapIt(it.authorityVersion) == @[0, 1]
    check accepted.ops.mapIt(it.lamport) == @[20'u64, 21'u64]
    check accepted.ops.mapIt(it.opId).deduplicate.len == 2
    check doc.commitAll(accepted)
    check doc.state.foldDocument(DocId, Base) == "ABhello world"

  test "a submission with no updates, or naming no document, is refused":
    let state = fixtureDoc().state
    let empty = state.authorityAccepts(submission("sub-empty",
      newSeq[TextUpdate]()))
    check empty.refused.len > 0
    check empty.ops.len == 0
    let anonymous = state.authorityAccepts(submission("sub-anonymous",
      [update(changeSet(Base.len, 0, 0, "A"), "u-1")], documentId = ""))
    check anonymous.refused.len > 0
    check anonymous.ops.len == 0

  test "a document first seen in a submission takes the length that submission names":
    var doc = fixtureDoc()
    let accepted = doc.state.authorityAccepts(submission("sub-1",
      [update(changeSet(Base.len, Base.len, Base.len, "!"), "u-1")]))
    check accepted.refused == ""
    check doc.commitAll(accepted)
    check doc.state.textDocument(DocId).baseLength == Base.len
    check doc.state.foldDocument(DocId, Base) == "hello world!"

  test "a remote caret is carried through later edits by its side":
    var doc = fixtureDoc()
    check doc.commitAll(doc.state.authorityAccepts(submission("sub-1",
      [update(changeSet(Base.len, 4, 4, "XY"), "u-1")])))
    check doc.statusAfter(setTextSelectionOp(FixtureSession, FixtureAuthority,
      "actor-peer", "replica-peer", "caret-1", 30, DocId,
      [SharedCaretAnchor(pos: 4, sideAfter: false),
       SharedCaretAnchor(pos: 4, sideAfter: true)], atVersion = 0)) == asApplied
    check doc.state.mappedAnchors("actor-peer", DocId).mapIt(it.pos) == @[4, 6]

  test "a caret published against a version not folded here has no position yet":
    var doc = fixtureDoc()
    check doc.commitAll(doc.state.authorityAccepts(submission("sub-1",
      [update(changeSet(Base.len, 0, 0, "A"), "u-1")])))
    check doc.statusAfter(setTextSelectionOp(FixtureSession, FixtureAuthority,
      "actor-peer", "replica-peer", "caret-ahead", 30, DocId,
      [SharedCaretAnchor(pos: 1, sideAfter: false)], atVersion = 3)) == asApplied
    check doc.state.mappedAnchors("actor-peer", DocId).len == 0

  test "folding needs the base the document was opened on":
    var doc = fixtureDoc()
    check doc.commitAll(doc.state.authorityAccepts(submission("sub-1",
      [update(changeSet(Base.len, 0, 0, "A"), "u-1")])))
    expect TextOpsError:
      discard doc.state.foldDocument(DocId, "hello")

  test "editing shared text needs capEditSharedText; the right to arrange the view is not it":
    var doc = fixtureDoc()
    discard doc.applyViewOp(grantEnvelope("grant-text", "principal-typist",
      "grant-text-op", [capEditSharedText], [TextDocumentsPath], 1))
    discard doc.applyViewOp(grantEnvelope("grant-view", "principal-arranger",
      "grant-view-op", [capMutateSharedViewState], [], 2))
    check doc.state.canEditSharedText("principal-typist")
    check not doc.state.canEditSharedText("principal-arranger")
    check doc.state.canEditSharedText(FixtureAuthority)

suite "collaboration projections":

  test "a change that changes nothing is not committed":
    let p = newEditorProjection(DocId, initEditingDocument(DocId, Base),
      "peer-local")
    check not p.commitLocalChange(identityChangeSet(Base.len), "u-identity", 0)
    check p.doc.text == Base
    check p.commitLocalChange(changeSet(Base.len, 0, 0, ">"), "u-real", 0)
    check p.doc.text == ">" & Base

  test "a remote calltrace search and state-pane selection reach the panel ViewModels":
    let session = standaloneSession()
    defer: session.dispose()
    let core = session.collabCore
    check core.remote(vokSetCalltraceSearch, "remote-search", 50,
      "calltrace.searchQuery", %*{"query": "main"}) == asApplied
    check session.calltraceVM.searchQuery.val == "main"
    check core.remote(vokSetRegister, "remote-path", 51,
      "statePane.selectedPath", %*{"value": "frame.locals.counter"}) == asApplied
    check session.stateVM.selectedPath.val == "frame.locals.counter"

  test "a calltrace selection that is not a whole number selects nothing":
    let session = standaloneSession()
    defer: session.dispose()
    let core = session.collabCore
    check core.remote(vokSetCalltraceSelection, "remote-select", 50,
      "calltrace.selectedEntry", %*{"entryId": "42"}) == asApplied
    check session.calltraceVM.selectedEntry.val == some(42'i64)
    check core.remote(vokSetCalltraceSelection, "remote-select-partial", 51,
      "calltrace.selectedEntry", %*{"entryId": "42abc"}) == asApplied
    check session.calltraceVM.selectedEntry.val == none(int64)
