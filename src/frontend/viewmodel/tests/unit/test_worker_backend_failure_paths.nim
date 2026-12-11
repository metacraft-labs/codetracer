## The worker backend when the worker dies, answers late, or never answers.
##
## LANE: `vm-unit` AND `vm-unit-js`, both by the directory glob.
##
## `backend/worker_backend.nim` promises that nothing is posted to a dead
## worker, nothing the worker says vanishes, and nothing a caller waits on is
## left hanging. Four of those promises, each of which a mutation of the module
## once got past:
##
## * a request made after the worker died resolves at once with
##   `success: false` naming the failure, and is not posted to the dead worker,
##   where nothing would ever answer it;
## * a response that matches no waiting request (never made, or already
##   settled by `expire` or by a teardown) reaches the `onControl` handlers
##   instead of vanishing;
## * the worker's own `worker-error` reaches the `onControl` handlers, so a
##   host driving the replay boot from the control channel can fail it rather
##   than leave it waiting in its phase;
## * `expire` settles the request it names with `success: false` carrying the
##   host's message, so the caller waiting on it is released.
##
## The cases drive the adapter against an in-process transport double that
## records what was posted.
##
## ## Why the last case is not `unittest`
##
## For the reason `test_worker_backend.nim` records: on JS a future this
## adapter resolves later is observed through a real `.then` microtask, which a
## synchronous `drainPlatformCallbacks()` cannot pump, and a `test` body cannot
## wait for one. That case lives in `asyncSuite` below, yields a turn, and
## reports in the same `[OK]` / `[FAILED]` shape the lanes count. A future that
## is already settled when `send` returns is drained synchronously on both
## backends, so those cases stay in `unittest`.

import std/[json, unittest]
import isonim/core/async_compat
import backend/[backend_service, worker_backend]

type
  Slot = ref object
    ## A mutable cell a callback can write into. `JsonNode` is itself a ref,
    ## so `new(JsonNode)` would not give an assignable slot.
    value: JsonNode

  Transport = ref object
    ## Records what crossed the boundary.
    sent: seq[JsonNode]
    terminated: int

proc newTransport(): Transport =
  Transport(sent: @[], terminated: 0)

proc attach(t: Transport): WorkerBackend =
  newWorkerBackend(
    postProc = proc(messageJson: string) =
      t.sent.add(parseJson(messageJson)),
    terminateProc = proc() =
      inc t.terminated)

proc newSlot(): Slot = Slot(value: nil)

proc capture(fut: BackendFuture[JsonNode]; slot: Slot) =
  onComplete(fut,
    onSuccess = proc(response: JsonNode) = slot.value = response,
    onError = proc(message: string) = slot.value = %*{"transportError": message})

proc drain() =
  ## Flush the reactive layer. On JS `onComplete` never runs inline, so every
  ## assertion that reads a callback's effect drains first.
  drainPlatformCallbacks()

const
  WorkerDied = "RuntimeError: unreachable"
  GaveUp = "the engine answered a newer request instead"

proc workerError(detail: string): string =
  ## The worker's own failure message, as it posts it.
  $(%*{"type": "worker-error", "error": detail})

proc responseTo(requestSeq: int; command: string): string =
  ## A DAP response as the worker posts it.
  $(%*{"type": "response", "request_seq": requestSeq, "command": command,
       "success": true, "body": {}})

suite "a dead worker is not sent to":

  test "a request after a worker-error resolves at once with that error and posts nothing":
    let t = newTransport()
    let w = t.attach()
    w.deliver(workerError(WorkerDied))
    check w.failure == wbfWorkerFailed
    let got = newSlot()
    capture(w.send("stepIn", newJObject()), got)
    drain()
    # Posted to a dead worker, the request would wait for good.
    check t.sent.len == 0
    check w.pendingCount == 0
    check not got.value.isNil
    check not got.value{"success"}.getBool(true)
    check got.value{"message"}.getStr == WorkerFailedMessagePrefix & WorkerDied

  test "a request after the host reported the worker dead resolves at once with that report":
    # `markWorkerFailed` is how a host reports a worker it saw die (its
    # `onerror`), and it closes the door the same way.
    let t = newTransport()
    let w = t.attach()
    w.markWorkerFailed("the worker raised onerror")
    let got = newSlot()
    capture(w.send("next", newJObject()), got)
    drain()
    check t.sent.len == 0
    check w.pendingCount == 0
    check not got.value.isNil
    check not got.value{"success"}.getBool(true)
    check got.value{"message"}.getStr ==
      WorkerFailedMessagePrefix & "the worker raised onerror"

suite "nothing the worker says vanishes":

  test "a response for a request never made reaches the control handlers":
    let t = newTransport()
    let w = t.attach()
    var control: seq[JsonNode] = @[]
    var events = 0
    w.onControl(proc(m: JsonNode) = control.add m)
    w.onEvent(proc(e: JsonNode) = inc events)
    w.deliver(responseTo(99, "threads"))
    require control.len == 1
    check control[0]{"type"}.getStr == "response"
    check control[0]{"request_seq"}.getInt == 99
    # It is not a DAP event either.
    check events == 0

  test "a late response for a request expire already settled reaches the control handlers":
    # The engine may still answer a request the host gave up on; that answer
    # stays visible rather than disappearing.
    let t = newTransport()
    let w = t.attach()
    var control: seq[JsonNode] = @[]
    w.onControl(proc(m: JsonNode) = control.add m)
    discard w.send("ct/load-locals", newJObject())
    check w.expire(1, GaveUp)
    w.deliver(responseTo(1, "ct/load-locals"))
    require control.len == 1
    check control[0]{"request_seq"}.getInt == 1
    check w.pendingCount == 0

  test "a late response for a request a disconnect settled reaches the control handlers":
    let t = newTransport()
    let w = t.attach()
    var control: seq[JsonNode] = @[]
    w.onControl(proc(m: JsonNode) = control.add m)
    discard w.send("ct/load-flow", newJObject())
    w.disconnect()
    check w.pendingCount == 0
    w.deliver(responseTo(1, "ct/load-flow"))
    require control.len == 1
    check control[0]{"request_seq"}.getInt == 1

  test "the worker's error reaches the control handlers with its reason":
    # The replay boot is driven from this channel: an error that never reached
    # it would leave the boot waiting in its phase over a dead worker.
    let t = newTransport()
    let w = t.attach()
    var control: seq[JsonNode] = @[]
    var events = 0
    w.onControl(proc(m: JsonNode) = control.add m)
    w.onEvent(proc(e: JsonNode) = inc events)
    w.deliver(workerError(WorkerDied))
    require control.len == 1
    check control[0]{"type"}.getStr == "worker-error"
    check control[0]{"error"}.getStr == WorkerDied
    check events == 0
    # And the backend recorded the same failure, so the two cannot disagree.
    check w.failure == wbfWorkerFailed
    check w.lastError == WorkerDied

# ---------------------------------------------------------------------------
# Settled futures, over a transport that answers later. Async for the reason
# in the header.
# ---------------------------------------------------------------------------

when defined(js):
  proc microtask(): Future[void] {.importjs: "Promise.resolve()".}
else:
  proc microtask(): Future[void] =
    result = newFuture[void]("microtask")
    result.complete()

proc settleTurn(): Future[void] {.async.} =
  ## Yield long enough for a resolved promise to deliver, then flush.
  await microtask()
  drain()

proc describe(slot: Slot): string =
  if slot.value.isNil: "nil" else: $slot.value

var asyncOk = 0
var asyncFailed = 0

proc report(name: string; ok: bool; detail = "") =
  if ok:
    inc asyncOk
    echo "  [OK] " & name
  else:
    inc asyncFailed
    echo "  [FAILED] " & name & (if detail.len > 0: " — " & detail else: "")

proc asyncSuite() {.async.} =
  echo ""
  echo "[Suite] expire releases the caller waiting on the request it names"

  block:
    const name = "expire settles the named request with a failure carrying the message"
    # Two overlapping requests, as an engine that answers only the newest one
    # leaves them. Expiring the older must release ITS caller, and only it.
    let w = newTransport().attach()
    let older = newSlot()
    let newer = newSlot()
    capture(w.send("ct/load-locals", newJObject()), older)
    capture(w.send("ct/load-locals", newJObject()), newer)
    let expired = w.expire(1, GaveUp)
    await settleTurn()
    let olderReleased =
      (not older.value.isNil) and
      (not older.value{"success"}.getBool(true)) and
      older.value{"message"}.getStr == GaveUp
    let newerStillWaiting = newer.value.isNil and w.pendingCount == 1
    # Asked again, expire has nothing left to settle for that request, and the
    # caller keeps the answer it was first given.
    let expiredTwice = w.expire(1, "again")
    await settleTurn()
    let keptFirstAnswer =
      (not older.value.isNil) and older.value{"message"}.getStr == GaveUp
    report(name,
      expired and olderReleased and newerStillWaiting and
      (not expiredTwice) and keptFirstAnswer,
      "expired=" & $expired & " again=" & $expiredTwice & " pending=" &
      $w.pendingCount & " older=" & describe(older) & " newer=" & describe(newer))

  echo ""
  echo "async checks: " & $asyncOk & " passed, " & $asyncFailed & " failed"

  # THE COUNT ITSELF. A block that raised before its `report`, or one lost in
  # a merge, leaves the tally short while every printed line says `[OK]`.
  const expectedAsyncChecks = 1
  if asyncOk + asyncFailed != expectedAsyncChecks:
    echo "  [FAILED] " & $(asyncOk + asyncFailed) & " async check(s) ran, " &
      $expectedAsyncChecks & " were written"
    quit(1)

  if asyncFailed > 0:
    quit(1)

when defined(js):
  discard asyncSuite()
else:
  waitFor asyncSuite()
