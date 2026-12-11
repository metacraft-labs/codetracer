## test_backend_envelopes_and_commands.nim
##
## Two promises the backend seam makes to every ViewModel, held at their edges.
##
## HOW AN ANSWER IS READ. The transports do not resolve `send` with the same
## shape: the stdio and worker transports and the mock resolve with the whole
## DAP response (`{"success": …, "body": …}`), the desktop's `DapApi` with the
## bare body. `isResponseEnvelope`, `responseSucceeded` and `responseBody`
## (`backend/backend_service.nim`) are the one place that tells the two apart,
## and every decoder leans on what they promise:
##
##   * only a BOOLEAN top-level `success` marks a whole response, because DAP
##     makes `success` a mandatory boolean. A body that carries a `success`
##     field of its own (a count, a word) is still a successful bare body, not
##     a refused response with nothing in it;
##   * `responseBody` is always an object, so a decoder can index it without
##     checking: a `body` that is an array, a string, a number or a boolean
##     reads as an empty object, never as itself.
##
## WHICH COMMANDS EXIST. `VALID_DAP_COMMANDS` (`backend/dap_commands.nim`) has
## to hold every command a ViewModel action sends: the mock refuses anything
## else, synchronously, and a real adapter cannot translate it
## (`backend/dap_dialect.md` §7). The flow pane's step click is pinned here
## because it is the only sender of its jump and no other suite clicks a step.
##
## Each case guards a behaviour that a mutation of these modules once got past
## the suites that exercise them.
##
## Compile and run, on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_backend_envelopes_and_commands.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_backend_envelopes_and_commands.nim

import std/[json, unittest]

import isonim/viewmodel

import ../../backend/[backend_service, dap_commands, mock_backend]
import ../../store/replay_data_store
import ../../viewmodels/flow_vm

suite "a whole DAP response is told from a bare body by a boolean success":

  test "a body whose own success field is not a boolean is read whole":
    # A `ct/*` answer may carry a field called `success` of its own: here a
    # count and a word. Taken for the envelope's flag, either would report a
    # good answer as refused and hand its decoder an empty body.
    for body in [%*{"success": 3, "failed": 1},
                 %*{"success": "partial", "rows": [1, 2]}]:
      check not isResponseEnvelope(body)
      check responseSucceeded(body)
      check responseBody(body) == body
    # The control: a boolean `success` still marks the whole response, so the
    # cases above are about the KIND of `success`, not a reader that has
    # stopped recognising envelopes.
    let refused = %*{"success": false, "message": "busy"}
    check isResponseEnvelope(refused)
    check not responseSucceeded(refused)

suite "responseBody is always an object a decoder can index":

  test "a whole response whose body is not an object reads as an empty one":
    # Decoders index the result directly (`hasKey`, `[]`, iterating its
    # pairs), and each of those requires an object: handed an array, a
    # string, a number or a boolean it fails instead of finding nothing. An
    # empty object makes such an answer read as one that carries nothing,
    # which is what a decoder already handles.
    for body in [%*[1, 2], %"text", %7, %true]:
      let read = responseBody(%*{"success": true, "body": body})
      check read == newJObject()
      check not read.hasKey("rows")

  test "a bare answer that is not an object reads as an empty one too":
    # The body-only transport resolves with the body itself, so the same
    # promise has to hold without an envelope around it.
    for answer in [%*[1, 2], %"text", %7]:
      check responseBody(answer) == newJObject()

suite "the flow pane's step click is a command the backend accepts":

  test "clicking a flow step sends a jump the validating backend accepts":
    # `MockBackendService` checks every command against `VALID_DAP_COMMANDS`
    # and raises `InvalidDapCommandDefect` for one that is not listed. The
    # click is the only sender of its command, so if the command ever leaves
    # the list, this is the case that says so.
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let flow = createFlowVM(store)
    mock.clearReceivedCommands()
    var refusal = ""
    try:
      flow.clickStep(4)
    except InvalidDapCommandDefect as err:
      refusal = err.msg
    check refusal == ""
    check mock.receivedCommands.len == 1
    if mock.receivedCommands.len == 1:
      let sent = mock.receivedCommands[0]
      check sent.command.isValidDapCommand
      check sent.args{"step"}.getInt(-1) == 4
    flow.dispose()
    store.dispose()
