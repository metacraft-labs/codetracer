## test_locals_store_decode.nim
##
## The store decodes the locals it asks for.
##
## When nothing else loads the locals (no stop loader claimed them, no host
## applies them itself), the State pane's ViewModel asks for them through
## `ReplayDataStore.requestLocals`. That request used to read nothing from the
## answer: it marked the locals loaded and left the rows as they were, so a
## front-end without a stop loader (StoryBook, a bare StateVM in a test) had
## to write the rows by hand. These cases hold the store to doing what the
## app's own loader does with the same answer:
##
##   * an answer carrying a `locals` list is decoded into the locals and the
##     watch rows, and each row's origin summary reaches the StateVM;
##   * an answer about a stop the debugger has since left is dropped and
##     counted, never written over the current stop;
##   * a refused or failed request marks the locals failed and leaves the
##     rows alone;
##   * an answer with no `locals` list leaves the rows alone and marks the
##     locals loaded, as before (the stand-in transport's empty auto-reply);
##   * a refusal, a failure, a dropped answer or an answer with no list to an
##     older request that lands after a newer one was sent does not mark the
##     locals idle or failed while the newer one loads; an older answer asked
##     at the stop still on screen is applied, and its rows mark the locals
##     loaded, as before.
##
## WHY A MOCK. `MockBackendService` is the ViewModel layer's declared test
## transport. What is under test is what the store does with an answer, and
## the only way to choose an answer, and when it arrives relative to a move,
## is to supply it; a real replay-server would answer with values this suite
## would then have to reproduce. `deferResponses` gives the asynchronous
## answers the moved-stop case needs. The real engine's side of the same
## decoder is covered by the terminal suites that drive the native host.
##
## Compile and run (the `vm-unit`, `vm-unit-js` and `vm-unit-wasm` lanes):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_locals_store_decode.nim

import std/[json, options, unittest]

import isonim/core/[signals, async_compat]

import backend/[backend_service, mock_backend]
import store/[replay_data_store, types, locals_answer]
import viewmodels/state_vm
import editor/reconcile
import ../../../../common/value_presentation/json_adapter
import ../../../test_support/mock_backend_hooks

proc wireInt(text: string): JsonNode =
  %*{"kind": tkInt, "i": text, "typ": {"langType": "int"}}

proc localsAnswer(names: openArray[string];
                  watches: openArray[string] = []): JsonNode =
  ## A whole `ct/load-locals` response: an int local per name, then one
  ## watch row (marked `value.isWatch`) per watch.
  var locals = newJArray()
  for n in names:
    locals.add %*{"expression": n, "value": wireInt("1")}
  for w in watches:
    var value = wireInt("2")
    value["isWatch"] = %true
    locals.add %*{"expression": w, "value": value}
  %*{"success": true, "body": {"locals": locals}}

proc moveTo(store: ReplayDataStore; ticks: uint64; line: int) =
  store.updateDebuggerPosition(ticks, "/src/main.py", line)

proc sent(mock: MockBackendService; command: string): int =
  for c in mock.receivedCommands:
    if c.command == command:
      inc result

proc names(rows: seq[Variable]): seq[string] =
  for r in rows:
    result.add r.name

proc droppedArrivals(store: ReplayDataStore): int =
  store.stops.report.count(pkInlineValues, roDropped)

type Fixture = object
  mock: MockBackendService
  store: ReplayDataStore
  vm: StateVM

proc newFixture(): Fixture =
  ## A store with a StateVM and no stop loader: the StateVM's own load is the
  ## one `ct/load-locals` sender. Its first request (at no stop yet) is
  ## answered by the auto-reply and drained here, so each case starts idle.
  result.mock = newMockBackendService(autoRespond = true)
  result.store = createReplayDataStore(result.mock.toBackendService())
  result.vm = createStateVM(result.store)
  drainPlatformCallbacks()
  result.mock.clearReceivedCommands()

suite "the store decodes the locals its own request asks for":

  test "StateVM's own load shows the answer's rows and watches":
    let f = newFixture()
    f.mock.expect("ct/load-locals", localsAnswer(["x", "y"], ["total"]))
    f.store.moveTo(42, 3)
    drainPlatformCallbacks()
    check f.mock.sent("ct/load-locals") == 1
    check f.store.locals.locals.val.names == @["x", "y"]
    check f.store.locals.watches.val.names == @["total"]
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.loadedForRRTicks.val == 42'u64

  test "a body-only answer is decoded the same":
    let f = newFixture()
    f.mock.expect("ct/load-locals", localsAnswer(["a", "b", "c"])["body"])
    f.store.moveTo(9, 4)
    drainPlatformCallbacks()
    check f.store.locals.locals.val.names == @["a", "b", "c"]
    check f.store.locals.loadedForRRTicks.val == 9'u64

  test "StateVM's own load shows the answer's origin badges":
    let f = newFixture()
    var answer = localsAnswer(["x", "y"])
    answer["body"]["locals"][0]["originSummary"] = %*{
      "terminatorKind": "computational", "terminatorExpr": "a+b",
      "hopCount": 2, "confidence": 0.9, "isPlaceholder": false}
    f.mock.expect("ct/load-locals", answer)
    f.store.moveTo(42, 3)
    drainPlatformCallbacks()
    check f.vm.originSummaryFor("x").isSome
    check f.vm.originSummaryFor("x").get.terminatorExpr == "a+b"
    check f.vm.originSummaryFor("y").isNone

  test "an answer after a move is dropped by the store and counted":
    let f = newFixture()
    f.mock.deferResponses = true
    f.store.moveTo(10, 1)
    f.store.moveTo(11, 2)                     # moved before the answer
    check f.mock.pendingDeferredCount == 2
    let droppedBefore = f.store.droppedArrivals
    f.mock.settleDeferred(localsAnswer(["stale"]))
    check f.store.locals.locals.val.len == 0
    check f.store.droppedArrivals == droppedBefore + 1
    check f.store.locals.loadedForRRTicks.val != 10'u64
    # The current stop's own answer is still applied when it lands.
    f.mock.settleDeferred(localsAnswer(["fresh"]))
    check f.store.locals.locals.val.names == @["fresh"]
    check f.store.locals.loadedForRRTicks.val == 11'u64

  test "a refused request marks the locals failed and leaves the rows":
    let f = newFixture()
    f.store.updateLocals(@[Variable(name: "kept", value: "1")])
    f.mock.expect("ct/load-locals", %*{"success": false, "message": "busy"})
    f.store.moveTo(5, 1)
    drainPlatformCallbacks()
    check f.store.locals.loadingState.val == lsError
    check f.store.locals.locals.val.names == @["kept"]
    check f.store.locals.loadedForRRTicks.val != 5'u64

  test "a failed request marks the locals failed and leaves the rows":
    let mock = newMockBackendService(autoRespond = true)
    let svc = mock.toBackendService()
    var failLocals = false
    let mockSend = svc.sendProc
    svc.sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
      if failLocals and command == "ct/load-locals":
        mock.receivedCommands.add((command, args))
        return newFailedFuture[JsonNode]("backend down")
      mockSend(command, args)
    let store = createReplayDataStore(svc)
    discard createStateVM(store)
    drainPlatformCallbacks()
    store.updateLocals(@[Variable(name: "kept", value: "1")])
    failLocals = true
    store.moveTo(6, 1)
    drainPlatformCallbacks()
    check store.locals.loadingState.val == lsError
    check store.locals.locals.val.names == @["kept"]

  test "an answer with no list leaves the rows and marks the locals loaded (the auto-reply)":
    let f = newFixture()
    f.store.updateLocals(@[Variable(name: "kept", value: "1")])
    f.store.moveTo(7, 1)                      # answered `{}` by the auto-reply
    drainPlatformCallbacks()
    check f.mock.sent("ct/load-locals") == 1
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.loadedForRRTicks.val == 7'u64
    check f.store.locals.locals.val.names == @["kept"]
    f.mock.expect("ct/load-locals", %*{"success": true, "body": {}})
    f.store.moveTo(8, 2)
    drainPlatformCallbacks()
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.loadedForRRTicks.val == 8'u64
    check f.store.locals.locals.val.names == @["kept"]

suite "an answer to a request a newer one superseded":
  # A refusal, a failure, a dropped answer or an answer with no list writes
  # the locals' loading state only for the NEWEST request the store sent: one
  # to an older request that lands after a newer one left must not mark the
  # locals idle or failed while the newer one is still loading. An older
  # answer asked at the stop still on screen is applied, and its rows mark the
  # locals loaded, as before.

  test "an older answer about a stop since left leaves the newer request loading":
    let f = newFixture()
    f.mock.deferResponses = true
    f.store.moveTo(10, 1)
    f.store.moveTo(11, 2)                     # a newer request is sent
    check f.mock.pendingDeferredCount == 2
    check f.store.locals.loadingState.val == lsLoading
    f.mock.settleDeferred(localsAnswer(["stale"]))
    check f.store.locals.loadingState.val == lsLoading
    check f.store.locals.locals.val.len == 0
    f.mock.settleDeferred(localsAnswer(["fresh"]))
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.locals.val.names == @["fresh"]
    check f.store.locals.loadedForRRTicks.val == 11'u64

  test "an older request whose future fails leaves the newer request loading":
    # A failure (the request's future fails: no answer at all) to an older
    # request writes no `lsError` while a newer one loads; the newest
    # request's own failure still fails the locals.
    let f = newFixture()
    f.mock.deferResponses = true
    f.store.moveTo(20, 1)
    f.store.moveTo(21, 2)                     # a newer request is sent
    check f.mock.pendingDeferredCount == 2
    f.mock.failDeferred("transport lost")
    check f.store.locals.loadingState.val == lsLoading
    f.mock.settleDeferred(localsAnswer(["fresh"]))
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.locals.val.names == @["fresh"]
    check f.store.locals.loadedForRRTicks.val == 21'u64
    f.store.moveTo(22, 3)
    check f.mock.pendingDeferredCount == 1
    f.mock.failDeferred("transport lost")
    check f.store.locals.loadingState.val == lsError

  test "an older answer at the same stop is still applied":
    # Same stop, a different watch list: the older answer is still about
    # the stop on screen, so its rows are written, as the stop loader writes
    # them. Writing rows marks them loaded (`updateLocals`, the store's one
    # row writer), so here the loading state is the row writer's, not the
    # answer's.
    let f = newFixture()
    f.mock.deferResponses = true
    f.store.moveTo(12, 1)
    f.store.requestLocals(12, watchExpressions = @["n"])
    check f.mock.pendingDeferredCount == 2
    f.mock.settleDeferred(localsAnswer(["older"]))
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.locals.val.names == @["older"]
    check f.store.locals.loadedForRRTicks.val == 12'u64
    f.mock.settleDeferred(localsAnswer(["newer"], ["n"]))
    check f.store.locals.loadingState.val == lsIdle
    check f.store.locals.locals.val.names == @["newer"]
    check f.store.locals.watches.val.names == @["n"]

  test "an older refused or list-less answer leaves the newer request loading":
    let f = newFixture()
    f.mock.deferResponses = true
    f.store.moveTo(13, 1)
    f.store.moveTo(14, 2)
    f.store.moveTo(15, 3)
    check f.mock.pendingDeferredCount == 3
    f.mock.settleDeferred(%*{"success": false, "message": "busy"})
    check f.store.locals.loadingState.val == lsLoading
    f.mock.settleDeferred(%*{"success": true, "body": {}})
    check f.store.locals.loadingState.val == lsLoading
    check f.store.locals.loadedForRRTicks.val != 14'u64
    # The newest request's own refusal still fails the locals.
    f.mock.settleDeferred(%*{"success": false, "message": "busy"})
    check f.store.locals.loadingState.val == lsError

  test "adoptLocalsAnswer for an older request leaves the loading state alone":
    let f = newFixture()
    f.store.moveTo(16, 1)
    drainPlatformCallbacks()
    f.store.locals.loadingState.val = lsLoading   # a newer request is out
    # A refused older answer writes no status.
    check f.store.adoptLocalsAnswer(LocalsAnswer(), 16, isCurrent = false) ==
      lvRefused
    check f.store.locals.loadingState.val == lsLoading
    # A dropped older answer: asked at a stop since left.
    var stale = localsAnswerOf(localsAnswer(["stale"])["body"])
    stale.requestedAt = f.store.stopStamp()
    f.store.moveTo(17, 2)
    drainPlatformCallbacks()
    f.store.locals.loadingState.val = lsLoading
    check f.store.adoptLocalsAnswer(stale, 16, isCurrent = false) == lvDropped
    check f.store.locals.loadingState.val == lsLoading
    check f.store.locals.locals.val.len == 0
    # A refusal for the newest request still marks the locals failed.
    check f.store.adoptLocalsAnswer(LocalsAnswer(), 17) == lvRefused
    check f.store.locals.loadingState.val == lsError
    # An older answer asked at the stop still on screen is applied: its rows
    # are this stop's, and rows on screen are rows loaded.
    var fresh = localsAnswerOf(localsAnswer(["fresh"])["body"])
    fresh.requestedAt = f.store.stopStamp()
    check f.store.adoptLocalsAnswer(fresh, 17, isCurrent = false) == lvApplied
    check f.store.locals.locals.val.names == @["fresh"]
    check f.store.locals.loadedForRRTicks.val == 17'u64
    check f.store.locals.loadingState.val == lsIdle

  test "the store's rule leaves the rows on a refusal, whichever tick they are from":
    # Clearing rows loaded at another tick when a request is refused is the
    # stop loader's rule (test_stop_loader), not this one, the rule the loader
    # adopts its answers through: here, rows loaded at tick 18 stay after a
    # refused answer asked at tick 19.
    let f = newFixture()
    f.store.updateLocals(@[Variable(name: "kept", value: "1")])
    f.store.moveTo(18, 1)                     # answered `{}` by the auto-reply
    drainPlatformCallbacks()
    check f.store.locals.loadedForRRTicks.val == 18'u64
    check f.store.adoptLocalsAnswer(LocalsAnswer(), 19) == lvRefused
    check f.store.locals.loadingState.val == lsError
    check f.store.locals.locals.val.names == @["kept"]
    check f.store.locals.loadedForRRTicks.val == 18'u64
