## test_stdio_deferred_moves.nim — a move left in flight on the stdio
## transport (`DapStdioBackend.deferMoves`), and the read bound's `onWait`.
##
## The terminal's loop sends a step or a seek and goes back to its wait; the
## transport keeps the move's future pending until its answer is read
## (`pollMove`, `takeLandedMove`). These cases pin the transport's half of that
## contract: `send` returns before the engine answers, the answer is found
## whichever read meets it first, a second move waits for the first, a refused
## move is a failed response with no events, and a teardown does not wait for a
## move in flight.
##
## THE ONE STAND-IN, AND WHY IT IS NOT A MOCK: the peer is this same
## executable, launched through the real `startReplayServer` (as
## `test_stdio_diagnostics.nim` does), because the property under test is
## TIMING — a move that answers only after a known delay — which a real engine
## cannot be told to produce. It answers in the engine's own order (the move's
## `stopped` and `ct/complete-move`, then the response:
## `Handler::goto_ticks` / `Handler::step` in `src/db-backend`). Process
## creation, pipes, framing and decoding are production code.

import std/[asyncdispatch, json, monotimes, os, strutils, times, unittest]
import ../../../common/assertion_tally
import ../../viewmodel/backend/stdio_backend
import ../../viewmodel/backend/backend_service
from ../../viewmodel/headless_session import beginOpening, advanceOpening,
  abortOpening, reachedFirstStop

const MoveDelayMs = 1500

proc readPeerRequest(): JsonNode =
  var length = -1
  while true:
    let line = stdin.readLine().strip()
    if line.len == 0: break
    if line.startsWith("Content-Length:"):
      length = parseInt(line["Content-Length:".len .. ^1].strip())
  var body = newString(length)
  var received = 0
  while received < length:
    let count = stdin.readBuffer(addr body[received], length - received)
    if count <= 0: raise newException(EOFError, "incomplete peer request")
    received += count
  parseJson(body)

proc movePeer() =
  ## `next` / `ct/goto-ticks`: wait, then stopped + complete-move + response.
  ## `stepBack`: refused at once, no events. Everything else: answered at once.
  var sequence = 0
  var tick = 0
  proc write(message: JsonNode) =
    inc sequence
    message["seq"] = %sequence
    let body = $message
    stdout.write("Content-Length: " & $body.len & "\r\n\r\n" & body)
    stdout.flushFile()
  while true:
    var request: JsonNode
    try: request = readPeerRequest()
    except EOFError, IOError: return
    let command = request["command"].getStr()
    case command
    of "next", "ct/goto-ticks":
      sleep(MoveDelayMs)
      inc tick
      write(%*{"type": "event", "event": "stopped", "body": {"reason": "step"}})
      write(%*{"type": "event", "event": "ct/complete-move",
               "body": {"location": {"path": "/p/main.c", "line": tick,
                                     "rrTicks": tick}}})
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true, "body": {}})
    of "ct/load-flow":
      sleep(MoveDelayMs)
      write(%*{"type": "event", "event": "ct/updated-flow",
               "body": {"viewUpdates": []}})
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true, "body": {}})
    of "stackTrace":
      sleep(MoveDelayMs)
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true,
               "body": {"stackFrames": [{"name": "main", "tick": tick}]}})
    of "initialize":
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true, "body": {}})
      write(%*{"type": "event", "event": "initialized", "body": {}})
    of "launch":
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true})
      case getEnv("CT_TEST_PEER_LAUNCH")
      of "refuse":
        write(%*{"type": "event", "event": "ct/launch-failed",
                 "body": {"message": "this recording cannot be read"}})
      of "silent":
        discard
      else:
        sleep(MoveDelayMs)
        write(%*{"type": "event", "event": "stopped", "body": {"reason": "entry"}})
        write(%*{"type": "event", "event": "ct/complete-move",
                 "body": {"location": {"path": "/p/main.c", "line": 1,
                                       "rrTicks": 1}}})
    of "stepBack":
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": false,
               "message": "cannot step back from the first step"})
    of "disconnect":
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true})
      return
    else:
      write(%*{"type": "response", "request_seq": request["seq"],
               "command": command, "success": true, "body": {"tick": tick}})

if paramCount() >= 1 and paramStr(1) == "dap-server":
  movePeer()
  quit(0)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling.
const ExpectedAssertions = 50

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc elapsedMs(since: MonoTime): int64 = (getMonoTime() - since).inMilliseconds

proc peer(): DapStdioBackend =
  startReplayServer(getAppFilename())

proc untilLanded(b: DapStdioBackend; ceilingMs = 30_000): bool =
  let start = getMonoTime()
  while start.elapsedMs < ceilingMs:
    if b.pollMove(): return true
    sleep(10)
  false

suite "a move left in flight on the stdio transport":

  test "without deferMoves, a move's send waits for the engine (the control)":
    let b = peer()
    let service = b.toBackendService()
    let start = getMonoTime()
    let fut = service.send("next", %*{"threadId": 1})
    ck fut.finished
    ck start.elapsedMs >= MoveDelayMs - 100
    ck not b.moveInFlight
    b.close()

  test "with deferMoves, send returns at once and the answer is polled":
    let b = peer()
    b.deferMoves = true
    let service = b.toBackendService()
    let start = getMonoTime()
    let fut = service.send("next", %*{"threadId": 1})
    ck start.elapsedMs < MoveDelayMs div 2
    ck not fut.finished
    ck b.moveInFlight and b.moveCommand == "next"
    ck not b.pollMove()          # nothing yet, and the poll did not wait
    ck b.untilLanded()
    ck b.hasQueuedEvent("stopped") and b.hasQueuedEvent("ct/complete-move")
    let response = b.takeLandedMove()
    ck responseSucceeded(response)
    ck fut.finished and responseSucceeded(fut.read)
    ck not b.moveInFlight
    b.close()

  test "a request sent while a move is in flight finds the move's answer":
    let b = peer()
    b.deferMoves = true
    let service = b.toBackendService()
    discard service.send("ct/goto-ticks", %*{"ticks": 5})
    b.deferMoves = false
    # The engine answers in order: this reply comes after the move's.
    let reply = b.sendDapRequest("threads")
    ck reply{"body", "tick"}.getInt(-1) == 1
    ck b.moveLanded
    ck b.hasQueuedEvent("ct/complete-move")
    discard b.takeLandedMove()
    b.close()

  test "a second move waits for the first to land, then is left in flight":
    let b = peer()
    b.deferMoves = true
    let service = b.toBackendService()
    let first = service.send("next", %*{"threadId": 1})
    let second = service.send("next", %*{"threadId": 1})
    ck first.finished
    ck not second.finished and b.moveInFlight
    ck b.untilLanded()
    discard b.takeLandedMove()
    ck second.finished
    b.close()

  test "a refused move lands as a failed response, with no stop":
    let b = peer()
    b.deferMoves = true
    let service = b.toBackendService()
    discard service.send("stepBack", %*{"threadId": 1})
    ck b.untilLanded()
    let response = b.takeLandedMove()
    ck not responseSucceeded(response)
    ck not b.hasQueuedEvent("stopped")
    b.close()

  test "a teardown does not wait for a move in flight":
    let b = peer()
    b.deferMoves = true
    let service = b.toBackendService()
    discard service.send("next", %*{"threadId": 1})
    let start = getMonoTime()
    service.disconnect()
    ck start.elapsedMs < MoveDelayMs
    ck b.isClosed

  test "a deferred request is left in flight, and drawn when answered":
    let b = peer()
    b.deferredRequests = @["ct/load-flow"]
    let service = b.toBackendService()
    var events = 0
    service.onEvent(proc(event: JsonNode) =
      if event{"kind"}.getStr == "ct/updated-flow": inc events)
    let start = getMonoTime()
    let fut = service.send("ct/load-flow", %*{"flowMode": "call"})
    ck start.elapsedMs < MoveDelayMs div 2
    ck not fut.finished and b.deferredInFlight == 1
    ck not b.moveInFlight
    # Polled until answered: the poll never waits for a message to start.
    let deadline = getMonoTime() + initDuration(seconds = 30)
    while b.deferredInFlight > 0 and getMonoTime() < deadline:
      discard b.pollMove()
      sleep(10)
    ck fut.finished and responseSucceeded(fut.read)
    ck b.takeAnsweredDeferred() == 1 and events == 1
    ck b.takeAnsweredDeferred() == 0
    b.close()

  test "a deferred request's answer is kept by a synchronous read":
    let b = peer()
    b.deferredRequests = @["ct/load-flow"]
    let service = b.toBackendService()
    let fut = service.send("ct/load-flow", %*{"flowMode": "call"})
    let reply = b.sendDapRequest("threads")
    ck responseSucceeded(reply)
    ck fut.finished and b.deferredInFlight == 0
    b.close()

  test "prefetching: every request is left in flight and its answer kept for the stop":
    let b = peer()
    let service = b.toBackendService()
    b.prefetching = true
    let start = getMonoTime()
    # A synchronous caller is answered at once, and told the answer comes later.
    let raw = b.sendDapRequest("stackTrace", %*{"threadId": 1})
    ck raw{"prefetched"}.getBool(false) and not responseSucceeded(raw)
    # A ViewModel's request is a pending future.
    let fut = service.send("ct/load-locals", %*{"count": 10})
    ck not fut.finished
    # The flow is asked for with the stop but not waited for by it.
    discard service.send("ct/load-flow", %*{"flowMode": "call"})
    b.prefetching = false
    ck start.elapsedMs < MoveDelayMs div 2
    ck b.stopAnswersOwed == 2 and b.deferredInFlight == 3
    let deadline = getMonoTime() + initDuration(seconds = 60)
    while b.stopAnswersOwed > 0 and getMonoTime() < deadline:
      discard b.pollMove()
      sleep(10)
    ck b.stopAnswersOwed == 0 and fut.finished
    # Asked again with the very same arguments: answered from what was kept,
    # with no round trip.
    let again = getMonoTime()
    let kept = b.sendDapRequest("stackTrace", %*{"threadId": 1})
    ck responseSucceeded(kept) and again.elapsedMs < MoveDelayMs div 2
    ck service.send("ct/load-locals", %*{"count": 10}).finished
    # Other arguments are another request.
    ck b.keptAnswer("stackTrace", %*{"threadId": 2}).isNil
    b.dropStopAnswers()
    ck b.keptAnswer("stackTrace", %*{"threadId": 1}).isNil
    b.close()

  test "the open driven from a loop: never waits, reaches the first stop":
    putEnv("CT_TEST_PEER_LAUNCH", "")
    let o = beginOpening("/p", getAppFilename(),
                         DapReadBound(timeoutMs: 30_000, interruptFd: -1))
    var turns = 0
    var longest = 0'i64
    let deadline = getMonoTime() + initDuration(seconds = 60)
    var done = false
    while not done and getMonoTime() < deadline:
      let t = getMonoTime()
      done = o.advanceOpening()
      longest = max(longest, t.elapsedMs)
      inc turns
      sleep(10)
    checkpoint("turns " & $turns & ", longest turn " & $longest & " ms")
    ck done and o.reachedFirstStop
    ck longest < MoveDelayMs div 2   # no turn waited for the slow launch
    ck turns > 5
    o.abortOpening()

  test "the open driven from a loop: a refusal and a stall raise as the blocking open's":
    putEnv("CT_TEST_PEER_LAUNCH", "refuse")
    let refused = beginOpening("/p", getAppFilename(),
                               DapReadBound(timeoutMs: 30_000, interruptFd: -1))
    var why = ""
    try:
      while not refused.advanceOpening(): sleep(10)
    except DapLaunchRefusedError as e:
      why = e.msg
    ck why == "this recording cannot be read"
    ck refused.backend.isClosed
    putEnv("CT_TEST_PEER_LAUNCH", "silent")
    let silent = beginOpening("/p", getAppFilename(),
                              DapReadBound(timeoutMs: 600, interruptFd: -1))
    var stalled = ""
    let start = getMonoTime()
    try:
      while not silent.advanceOpening(): sleep(10)
    except DapStalledError as e:
      stalled = e.msg
    checkpoint("stalled after " & $start.elapsedMs & " ms: " & stalled.splitLines()[0])
    ck stalled.startsWith("DapStdioBackend: the debug adapter sent nothing for 600 ms")
    ck silent.backend.isClosed
    putEnv("CT_TEST_PEER_LAUNCH", "")

  test "a bounded read calls onWait while the engine is silent":
    let b = peer()
    var waits = 0
    b.bound = DapReadBound(timeoutMs: 30_000, interruptFd: -1,
                           onWait: proc() = inc waits)
    let reply = b.sendDapRequest("next", %*{"threadId": 1})
    ck responseSucceeded(reply)
    ck waits >= 5   # about one per 50 ms of a 1.5 s silence
    b.close()

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
