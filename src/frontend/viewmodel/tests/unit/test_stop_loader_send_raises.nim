## test_stop_loader_send_raises.nim
##
## A transport whose `send` RAISES, rather than failing the future it
## returns, has the stop loader's attention (`sdk/stop_loader.nim`). The
## terminal hosts' stdio backend does exactly that: it is synchronous, and it
## raises `DapStalledError` when the replay server stops answering and
## `DapInterruptedError` when the user interrupts the wait. The host must see
## both, so it can leave a stalled session or stop the interrupted one.
##
## Properties, for the locals, the flow window and the low-level code:
##   * the pane whose request raised runs its own error path (the pane shows
##     the failure; nothing is left loading);
##   * the error comes out of `loadStop`, as it is;
##   * no pane after it is asked at that stop;
##   * a later `loadStop` at the same stop asks the failed pane again;
##   * while the loader follows the debugger, the error comes out of the
##     write that moved it (isonim rethrows an effect's error there);
##   * `reload` of a pane already answered at the stop behaves as `loadStop`.
##
## And for the flow ViewModel's diff request (`FlowVM.requestDiffFlow`): the
## diff panel fails, `onDone` is told, the error comes out, and no reply is
## left owed (`flowEventsOwed`).
##
## WHY A MOCK. `MockBackendService` is the SDK's declared test transport
## (CodeTracer-Embed-SDK.md §3.1); here its `send` is wrapped so that one
## command raises, which is what the stdio backend's `send` does on a stall
## or an interrupt. A real replay server cannot be made to stall on cue.
## The stall and interrupt errors are the stdio backend's own types, kept in
## `backend/dap_errors` so that every case runs on every backend.
##
## Compile and run, on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_stop_loader_send_raises.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_stop_loader_send_raises.nim

import std/[importutils, json, strutils, unittest]

import isonim/core/[signals, async_compat]

import backend/[backend_service, dap_errors, mock_backend]
import session_vm
import store/[replay_data_store, types]
import viewmodels/[flow_vm, low_level_code_vm, source_vm]
import sdk/[stop_loader, source_provider]

type TransportGone = object of CatchableError
  ## A transport's own synchronous failure, on either backend.

proc sent(mock: MockBackendService; command: string): int =
  for c in mock.receivedCommands:
    if c.command == command:
      inc result

proc raisingOn(mock: MockBackendService; command: string;
               raiser: proc()): BackendService =
  ## The mock's transport, except that `send(command, …)` calls `raiser`
  ## (which raises) instead of sending.
  result = mock.toBackendService()
  let inner = result.sendProc
  result.sendProc = proc(c: string; args: JsonNode): BackendFuture[JsonNode] =
    if c == command:
      raiser()
    inner(c, args)

proc setSourceProvider(vm: LowLevelCodeVM; provider: SourceProvider) =
  ## The stub source provider, written into the ViewModel's private field
  ## (as `test_low_level_code_loading` does): no product host swaps it.
  privateAccess(LowLevelCodeVM)
  vm.sources = provider

proc newSession(backend: BackendService): SessionViewModel =
  result = createSessionVM(backend)
  result.store.claimLocalsLoading()
  result.initializePanelViewModels()
  # No source text: the DAP default would send `source` requests.
  result.lowLevelCodeVM.setSourceProvider(SourceProvider(
    kind: spkDapSource, name: "none",
    supportsProc: proc(): bool = false,
    fetchProc: proc(request: SourceLineRequest;
                    onResult: proc(fetch: SourceFetch)) =
      onResult(SourceFetch(status: sfsProviderUnavailable, request: request))))

proc stopAt(store: ReplayDataStore; ticks: int) =
  ## A `ct/complete-move` naming a function, so every pane has a question.
  store.applyCompleteMove(%*{"location": {"path": "/src/main.py", "line": 3,
    "rrTicks": ticks, "functionName": "main", "key": "4"}})

proc flowWindow(): JsonNode =
  %*{"success": true, "body": {"viewUpdates": [{"loops": [],
     "location": {"rrTicks": 10, "path": "/src/main.py"}}]}}

proc localsAnswer(): JsonNode =
  %*{"success": true, "body": {"locals": [{"expression": "x",
     "value": {"kind": 0, "i": "1", "typ": {"langType": "int"}}}]}}

proc stalled() = raise newException(TransportGone, "the transport is gone")

suite "a send that raises comes out of loadStop":

  test "locals: the pane fails, the error comes out, the flow is not asked":
    let mock = newMockBackendService(autoRespond = true)
    let session = newSession(mock.raisingOn("ct/load-locals", stalled))
    session.store.stopAt(10)
    let loader = createStopLoader(session, {spLocals, spFlow})
    expect TransportGone:
      loader.loadStop()
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed
    check mock.sent("ct/load-flow") == 0

  test "a later loadStop at the same stop asks the failed pane again":
    let mock = newMockBackendService(autoRespond = true)
    var raises = true
    let session = newSession(mock.raisingOn("ct/load-locals", proc() =
      if raises: stalled()))
    session.store.stopAt(10)
    mock.expect("ct/load-locals", localsAnswer())
    let loader = createStopLoader(session, {spLocals})
    expect TransportGone:
      loader.loadStop()
    raises = false
    loader.loadStop()
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    check loader.status[spLocals].val == plsApplied

  test "while following, the error comes out of the move":
    let mock = newMockBackendService(autoRespond = true)
    var raises = false
    let session = newSession(mock.raisingOn("ct/load-locals", proc() =
      if raises: stalled()))
    let loader = createStopLoader(session, {spLocals, spFlow})
    loader.follow()          # loads at once, at no stop yet: answered
    drainPlatformCallbacks()
    mock.clearReceivedCommands()
    raises = true
    expect TransportGone:
      session.store.stopAt(10)
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed
    check mock.sent("ct/load-flow") == 0

  test "reload: a pane already answered at this stop fails, the error comes out":
    # `reload` asks again a pane that was answered at this stop (its own
    # branch, not `loadStop`'s); the raise must come out of it as from
    # `loadStop`, with the pane's error path run.
    let mock = newMockBackendService(autoRespond = true)
    var raises = false
    let session = newSession(mock.raisingOn("ct/load-locals", proc() =
      if raises: stalled()))
    session.store.stopAt(10)
    mock.expect("ct/load-locals", localsAnswer())
    let loader = createStopLoader(session, {spLocals})
    loader.loadStop()
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsApplied
    raises = true
    expect TransportGone:
      loader.reload(spLocals)
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed
    # The error was raised once: the next call starts clean.
    raises = false
    mock.expect("ct/load-locals", localsAnswer())
    loader.reload(spLocals)
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsApplied

  test "locals: a stall comes out as DapStalledError":
    let mock = newMockBackendService(autoRespond = true)
    let session = newSession(mock.raisingOn("ct/load-locals", proc() =
      raise newException(DapStalledError, "no answer within the deadline")))
    session.store.stopAt(10)
    let loader = createStopLoader(session, {spLocals, spFlow})
    expect DapStalledError:
      loader.loadStop()
    check session.store.locals.loadingState.val == lsError
    check mock.sent("ct/load-flow") == 0

  test "locals: an interrupt comes out as DapInterruptedError":
    let mock = newMockBackendService(autoRespond = true)
    let session = newSession(mock.raisingOn("ct/load-locals", proc() =
      raise newException(DapInterruptedError, "interrupted")))
    session.store.stopAt(10)
    let loader = createStopLoader(session, {spLocals, spFlow})
    expect DapInterruptedError:
      loader.loadStop()
    check session.store.locals.loadingState.val == lsError
    check mock.sent("ct/load-flow") == 0

  test "flow: the window fails, the error comes out, the next pane is not asked":
    let mock = newMockBackendService(autoRespond = true)
    let session = newSession(mock.raisingOn("ct/load-flow", proc() =
      raise newException(DapStalledError, "no answer within the deadline")))
    session.store.stopAt(10)
    mock.expect("ct/load-locals", localsAnswer())
    let loader = createStopLoader(session,
      {spLocals, spFlow, spCallStackFallback})
    expect DapStalledError:
      loader.loadStop()
    check session.flowVM.loadingState.val == lsError
    check not session.flowVM.flowEventsOwed()
    check loader.status[spFlow].val == plsFailed
    check mock.sent("stackTrace") == 0

  test "low-level code: the pane shows the failure, the error comes out":
    let mock = newMockBackendService(autoRespond = true)
    let session = newSession(mock.raisingOn("ct/load-asm-function", proc() =
      raise newException(DapInterruptedError, "interrupted")))
    session.lowLevelCodeVM.setShown(true)
    session.store.stopAt(10)
    mock.expect("ct/load-locals", localsAnswer())
    mock.expect("ct/load-flow", flowWindow())
    let loader = createStopLoader(session, {spLocals, spLowLevelCode})
    expect DapInterruptedError:
      loader.loadStop()
    check loader.status[spLowLevelCode].val == plsFailed
    check session.lowLevelCodeVM.errorMessage.val.contains("interrupted")

suite "a send that raises comes out of requestDiffFlow":

  test "the diff panel fails, onDone is told, and no reply stays owed":
    let mock = newMockBackendService(autoRespond = true)
    let session = newSession(mock.raisingOn("ct/load-flow", stalled))
    var told: seq[bool]
    expect TransportGone:
      session.flowVM.requestDiffFlow(proc(applied: bool) = told.add applied)
    check session.flowVM.diffLoadingState.val == lsError
    check told == @[false]
    # A reply that will never come is not owed: a host filtering events by
    # `flowEventsOwed` would otherwise hold `ct/updated-flow` for it.
    check not session.flowVM.flowEventsOwed()
