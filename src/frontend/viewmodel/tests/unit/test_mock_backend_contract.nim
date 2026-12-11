## test_mock_backend_contract.nim
##
## What `MockBackendService` (`backend/mock_backend.nim`) promises the suites
## that drive ViewModels through it, held to its own documentation.
##
## Nearly every ViewModel suite reads its answers through this mock, so a mock
## that answers differently from what it documents makes those suites test
## something other than what they say. These are the promises no other suite
## reaches:
##
##   * expectations are matched FIFO: two queued for one command answer in
##     the order they were queued;
##   * `strict` overrides `autoRespond`: a strict mock fails a command nobody
##     told it to expect, even when it would otherwise answer `{}`;
##   * `emitEvent` calls the handlers registered when the event is emitted. A
##     handler may register another one (a session that attaches on a stop
##     builds ViewModels that subscribe); the event still reaches every
##     handler, and the new one hears the next event;
##   * `settleAllDeferred` answers every outstanding deferred send, not only
##     the oldest.
##
## Each case guards a behaviour that a mutation of the module once got past
## the suites that exercise it.
##
## The strict refusal is the one place the two backends differ, as the module
## itself does: on JS `send` raises the `AssertionDefect` synchronously, on C
## it returns a failed future. The case accepts either and requires one.
##
## Compile and run, on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_mock_backend_contract.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_mock_backend_contract.nim

import std/[json, strutils, unittest]

import isonim/core/async_compat

import ../../backend/[backend_service, mock_backend]

suite "MockBackendService answers queued expectations in order":

  test "two expectations for one command answer first-queued first":
    # Another command's expectation sits between the two, so the order is
    # shown to be kept per command and not merely at the head of the queue.
    let mock = newMockBackendService()
    let backend = mock.toBackendService()
    mock.expect("ct/load-locals", %*{"answer": "first"})
    mock.expect("ct/event-load", %*{"answer": "events"})
    mock.expect("ct/load-locals", %*{"answer": "second"})
    var first, second = ""
    backend.send("ct/load-locals", %*{}).onComplete(
      (proc(value: JsonNode) = first = value{"answer"}.getStr),
      (proc(message: string) = first = "failed: " & message))
    backend.send("ct/load-locals", %*{}).onComplete(
      (proc(value: JsonNode) = second = value{"answer"}.getStr),
      (proc(message: string) = second = "failed: " & message))
    drainPlatformCallbacks()
    check first == "first"
    check second == "second"
    # The other command's expectation is still queued, untouched.
    check mock.expectations.len == 1
    if mock.expectations.len == 1:
      check mock.expectations[0].command == "ct/event-load"

suite "MockBackendService in strict mode":

  test "strict fails an unexpected command even when it auto-responds":
    # The documented precedence: `strict` overrides `autoRespond`. A strict
    # suite relies on an unexpected command failing it; an auto-responded
    # `{}` would let that command through as answered.
    let mock = newMockBackendService(strict = true, autoRespond = true)
    let backend = mock.toBackendService()
    var answered = false
    var failure = ""
    try:
      backend.send("ct/load-locals", %*{}).onComplete(
        (proc(value: JsonNode) = answered = true),
        (proc(message: string) = failure = message))
      drainPlatformCallbacks()
    except AssertionDefect as err:
      failure = err.msg               # JS refuses synchronously
    check not answered
    check "unexpected command" in failure
    check "ct/load-locals" in failure
    # The control: strict refuses only the unexpected. A queued expectation
    # is still answered by the same mock.
    mock.expect("ct/load-locals", %*{"answer": "queued"})
    var queued = ""
    backend.send("ct/load-locals", %*{}).onComplete(
      (proc(value: JsonNode) = queued = value{"answer"}.getStr),
      (proc(message: string) = queued = "failed: " & message))
    drainPlatformCallbacks()
    check queued == "queued"

suite "MockBackendService delivers an event to the handlers it had":

  test "a handler that subscribes another mid-event: all hear it, the new one next":
    # The first handler subscribes a third while the first event is being
    # delivered, as a session that attaches on a stop does. That event must
    # still reach the second handler, and only the next one the third.
    let mock = newMockBackendService()
    let backend = mock.toBackendService()
    var heard: seq[string]
    var subscribed = false
    backend.onEvent(proc(event: JsonNode) =
      heard.add "first " & event{"n"}.getStr
      if not subscribed:
        subscribed = true
        backend.onEvent(proc(later: JsonNode) =
          heard.add "late " & later{"n"}.getStr))
    backend.onEvent(proc(event: JsonNode) =
      heard.add "second " & event{"n"}.getStr)
    mock.emitEvent(%*{"n": "1"})
    check heard == @["first 1", "second 1"]
    mock.emitEvent(%*{"n": "2"})
    check heard == @["first 1", "second 1", "first 2", "second 2", "late 2"]

suite "MockBackendService settles every deferred answer at once":

  test "settleAllDeferred answers every outstanding send, oldest first":
    # A handshake's three sends are all in flight before any answer lands;
    # settling "all" has to answer each of them, with the same response.
    let mock = newMockBackendService()
    mock.deferResponses = true
    let backend = mock.toBackendService()
    var answers: seq[string]
    backend.send("initialize", %*{}).onComplete(
      (proc(value: JsonNode) = answers.add "initialize " & $value),
      (proc(message: string) = answers.add "initialize failed"))
    backend.send("configurationDone", %*{}).onComplete(
      (proc(value: JsonNode) = answers.add "configurationDone " & $value),
      (proc(message: string) = answers.add "configurationDone failed"))
    backend.send("launch", %*{}).onComplete(
      (proc(value: JsonNode) = answers.add "launch " & $value),
      (proc(message: string) = answers.add "launch failed"))
    check mock.pendingDeferredCount == 3
    check answers.len == 0            # nothing is answered before it is settled
    mock.settleAllDeferred(%*{"success": true})
    check mock.pendingDeferredCount == 0
    check answers == @["initialize {\"success\":true}",
                       "configurationDone {\"success\":true}",
                       "launch {\"success\":true}"]
