## The main process's content-id wire: a request crosses whole, an operation
## the worker does not know is refused, and an answer that cannot be read
## settles its caller as a transport failure.
##
## `host/main_process_wire.nim` is the one spelling of what the Electron
## renderer, the main process and the content-id worker send each other for
## the certificate facts. Every end uses it, so a field it loses is lost at
## every end alike. The suites under `src/frontend/tests/` drive it through a
## real worker thread and git, and compare what a caller ends up seeing; they
## never look at what crossed. This file holds the three promises of the
## module's header that only a direct round trip shows:
##
##   1. **A request crosses with everything it names**, the temporary root
##      `ct host`'s endpoint gives the worker included. A root that does not
##      cross puts the recipe's index copies under the worker's `os.tmpdir()`.
##   2. **An operation the worker does not know is refused.** Read through
##      the worker's other arm instead, it would be answered with declared
##      scopes nobody asked for.
##   3. **An answer that cannot be read is a `pkTransport` failure**: the hop
##      failed. Never a raise, and never a failure the computation itself
##      could have reported, which a caller would show as git's own.
##
## Pure: no files, processes or clock. Runs in `vm-unit` (C), `vm-unit-js`
## (node) and `vm-unit-wasm`.

import std/[json, unittest]
import ../../../../common/assertion_tally

import ../../platform/vcs
import ../../platform/endpoint_codec
import ../../host/main_process_wire

const ExpectedAssertions = 27
var counted = 0
template ck(cond: untyped) =
  inc counted
  check cond

template raisesProtocolError(body: untyped) =
  inc counted
  var raised = false
  try:
    body
  except ProtocolError:
    raised = true
  except CatchableError:
    raised = false
  check raised

suite "a request to the content-id worker":
  test "crosses with everything it names, its temporary root included":
    # Through the text a message carries (`requestText`), as the renderer and
    # the main process send it and the worker reads it.
    let sent = ContentIdRequest(op: OpContentId,
      repository: "/work/a \"quoted\" repo", state: vbsIndex,
      algorithm: "git-tree-sha256", scope: @["src", "docs/a.md"],
      tempRoot: "/scratch/ct host/tmp")
    let got = decodeRequest(parseJson(requestText(sent)))
    ck got.op == OpContentId
    ck got.repository == "/work/a \"quoted\" repo"
    ck got.state == vbsIndex
    ck got.algorithm == "git-tree-sha256"
    ck got.scope == @["src", "docs/a.md"]
    ck got.tempRoot == "/scratch/ct host/tmp"
    # A declared-scopes read carries its temporary root too.
    let scopes = decodeRequest(parseJson(requestText(ContentIdRequest(
      op: OpDeclaredScopes, repository: "/work/repo",
      tempRoot: "/scratch/t"))))
    ck scopes.op == OpDeclaredScopes
    ck scopes.repository == "/work/repo"
    ck scopes.tempRoot == "/scratch/t"
    # No root named: the worker's own, which the empty root means.
    ck decodeRequest(parseJson(requestText(ContentIdRequest(
      op: OpContentId, repository: "/work/repo", state: vbsHead,
      algorithm: "git-tree-sha1")))).tempRoot == ""

  test "for an operation the worker does not know is refused, not guessed":
    # `decodeRequest` raises for a malformed request, and the worker answers
    # that as a failure for the request's id.
    raisesProtocolError: discard decodeRequest(%*{"op": "content-ids",
                                                  "repository": "/work/repo"})
    raisesProtocolError: discard decodeRequest(%*{"repository": "/work/repo"})
    # The operation's own spelling is read.
    ck decodeRequest(%*{"op": OpDeclaredScopes,
                        "repository": "/work/repo"}).op == OpDeclaredScopes

suite "an answer from the content-id worker":
  test "that cannot be read is a pkTransport failure, never a raise":
    # Each row is an answer the worker never writes: a success with no value,
    # a computed id with no id, a kind this build does not know, not an
    # object at all, and not JSON.
    for text in ["{\"ok\": true}",
                 "{\"ok\": true, \"value\": {\"kind\": \"vcikComputed\", \"id\": \"\"}}",
                 "{\"ok\": true, \"value\": {\"kind\": \"vcikHaunted\"}}",
                 "[1, 2]", "null", "{not json"]:
      checkpoint("answer: " & text)
      let got = decodeContentIdOutcome(text)
      ck not got.ok
      ck got.error.kind == pkTransport
    # A declared scope with no path would read as a whole-repository claim.
    let scopes = decodeDeclaredScopesOutcome(
      "{\"ok\": true, \"value\": {\"scopes\": [[]]}}")
    ck not scopes.ok
    ck scopes.error.kind == pkTransport

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $counted
  check counted == ExpectedAssertions
