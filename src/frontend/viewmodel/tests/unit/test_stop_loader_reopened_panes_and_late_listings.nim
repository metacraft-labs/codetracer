## The stop loader (`sdk/stop_loader.nim`): a pane closed and opened again at
## the same stop is loaded again, and a generated-code listing painted while
## the stop's own listing is on its way is not replaced when that answer
## lands.
##
## Each case guards a behaviour that a mutation of the module once got past
## the suites written for it:
##
##   * closing a pane forgets what it loaded (`setPaneOpen`), so opening it
##     again at the stop the debugger never left asks for it again: a
##     host-driven loader at its next `loadStop`, a following loader at once.
##     Kept, the old load would read as this stop's, and the reopened pane
##     would show nothing new and never settle;
##   * a generated-code listing put in the Low Level Code pane while the stop's
##     `ct/load-asm-function` is still in flight stays there when that answer
##     lands (`LowLevelCodeVM.generatedAtStop`). The case drives a host-driven
##     loader — the terminal's and GPUI's shape — because there nothing runs
##     between painting the listing and the answer, so the answer itself must
##     be dropped. A control shows the same late answer IS shown when no
##     generated listing replaced it.
##
## `MockBackendService` stands in for the replay engine's transport, as in
## `test_stop_loader.nim`: what is under test is which requests the loader
## sends and what it does with the answers. `deferResponses` holds the listing's
## answer back the way a slow engine does.
##
## Compile and run, on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_stop_loader_reopened_panes_and_late_listings.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_stop_loader_reopened_panes_and_late_listings.nim

import std/[importutils, json, unittest]

import isonim/core/[signals, async_compat]

import backend/[backend_service, mock_backend]
import session_vm
import store/[replay_data_store, types]
import viewmodels/[low_level_code_vm, source_vm]
import sdk/[stop_loader, source_provider]

# ---------------------------------------------------------------------------
# Fixtures (builders only: no assertion lives in a proc)
# ---------------------------------------------------------------------------

proc localsAnswer(names: varargs[string]): JsonNode =
  ## A whole `ct/load-locals` response carrying an int local per name.
  var locals = newJArray()
  for n in names:
    locals.add %*{"expression": n,
                  "value": {"kind": 0, "i": "1", "typ": {"langType": "int"}}}
  %*{"success": true, "body": {"locals": locals}}

proc moveTo(store: ReplayDataStore; ticks: uint64; line: int) =
  store.updateDebuggerPosition(ticks, "/src/main.py", line)

proc sent(mock: MockBackendService; command: string): int =
  for c in mock.receivedCommands:
    if c.command == command:
      inc result

proc newLoaderSession(mock: MockBackendService): SessionViewModel =
  ## A session built the way `DebuggerSession.markReady` builds it: the
  ## locals claimed before the panels exist.
  result = createSessionVM(mock.toBackendService())
  result.store.claimLocalsLoading()
  result.initializePanelViewModels()

proc setSourceProvider(vm: LowLevelCodeVM; provider: SourceProvider) =
  ## Use `provider` for the listing's source text instead of the DAP default,
  ## written into the ViewModel's private field because no product host swaps
  ## the provider.
  privateAccess(LowLevelCodeVM)
  vm.sources = provider

proc noSourceText(): SourceProvider =
  ## A provider that serves no text: the DAP default would send `source`
  ## requests these cases do not answer.
  SourceProvider(
    kind: spkDapSource, name: "none",
    supportsProc: proc(): bool = false,
    fetchProc: proc(request: SourceLineRequest;
                    onResult: proc(fetch: SourceFetch)) =
      onResult(SourceFetch(status: sfsProviderUnavailable, request: request)))

proc move(store: ReplayDataStore; ticks: int; path, fn, key: string;
          line: int) =
  ## A `ct/complete-move` as the engine reports it.
  store.applyCompleteMove(%*{"location": {
    "path": path, "line": line, "rrTicks": ticks, "functionName": fn,
    "key": key}})

proc instr(name: string; offset: int; path: string; line: int): JsonNode =
  %*{"name": name, "args": "", "other": "", "offset": offset,
     "highLevelPath": path, "highLevelLine": line}

proc asmAnswer(rows: varargs[JsonNode]): JsonNode =
  ## A whole `ct/load-asm-function` response (`Instructions`).
  var list = newJArray()
  for r in rows: list.add r
  %*{"success": true, "body": {"address": 0, "instructions": list,
                               "error": ""}}

proc asmInFlight(mock: MockBackendService): int =
  ## How many `ct/load-asm-function` requests wait for their (held) answer.
  privateAccess(MockBackendService)
  for d in mock.deferred:
    if d.command == "ct/load-asm-function":
      inc result

proc settleAsm(mock: MockBackendService; response: JsonNode) =
  ## Answer the oldest held `ct/load-asm-function`; the session's other held
  ## requests stay unanswered.
  privateAccess(MockBackendService)
  for i, d in mock.deferred:
    if d.command == "ct/load-asm-function":
      mock.settleDeferredAt(i, response)
      return
  doAssert false, "no ct/load-asm-function is waiting for an answer"

proc listingNames(vm: LowLevelCodeVM): seq[string] =
  for i in vm.instructions.val:
    result.add i.name

proc newListingSession(mock: MockBackendService):
    (SessionViewModel, StopLoader) =
  ## A session whose Low Level Code pane is shown, at a Noir stop, with a
  ## HOST-DRIVEN loader of that pane alone (no `follow`), and with every
  ## request from here on held until a case answers it.
  let session = newLoaderSession(mock)
  session.lowLevelCodeVM.setSourceProvider(noSourceText())
  session.lowLevelCodeVM.setShown(true)
  session.store.move(10, "/src/main.nr", "main", "2", 5)
  mock.deferResponses = true
  (session, createStopLoader(session, {spLowLevelCode}))

# ---------------------------------------------------------------------------

suite "a pane closed and opened again at the same stop is loaded again":

  test "a host-driven loader asks again at its next loadStop":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(5, 1)
    mock.clearReceivedCommands()
    mock.expect("ct/load-locals", localsAnswer("x"))
    let loader = createStopLoader(session, {spLocals})
    loader.loadStop()
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    check loader.status[spLocals].val == plsApplied
    # Closed: nothing is held for it, and a closed pane never waits.
    loader.setPaneOpen(spLocals, false)
    check loader.status[spLocals].val == plsNone
    check loader.paneSettled(spLocals)
    # Opened again at the stop the debugger never left: what was loaded
    # before it closed is not taken as this opening's answer.
    loader.setPaneOpen(spLocals, true)
    check not loader.paneSettled(spLocals)
    mock.expect("ct/load-locals", localsAnswer("x", "y"))
    loader.loadStop()
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 2
    check loader.status[spLocals].val == plsApplied
    check loader.paneSettled(spLocals)
    check session.store.locals.locals.val.len == 2

  test "a following loader asks again as soon as the pane is reopened":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(5, 1)
    mock.clearReceivedCommands()
    mock.expect("ct/load-locals", localsAnswer("x"))
    let loader = createStopLoader(session, {spLocals})
    loader.follow()
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    loader.setPaneOpen(spLocals, false)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1      # closed: nothing is asked
    mock.expect("ct/load-locals", localsAnswer("x", "y"))
    loader.setPaneOpen(spLocals, true)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 2
    check loader.status[spLocals].val == plsApplied
    check session.store.locals.locals.val.len == 2

suite "a generated listing is not replaced by the answer it overtook":

  test "the stop's listing that lands after a generated listing is dropped":
    let mock = newMockBackendService(autoRespond = true)
    let (session, loader) = newListingSession(mock)
    let vm = session.lowLevelCodeVM
    loader.loadStop()
    check mock.asmInFlight == 1
    # The host paints the compiler's listing for this stop while the machine
    # code is still on its way. The listing follows the stop itself, so the
    # machine code must not replace it when its answer lands.
    vm.showGeneratedListing(@[LowLevelInstruction(name: "acir op", offset: 0)],
                            @[], ArtefactSupport(), "/src/main.nr", 5,
                            "build output")
    mock.settleAsm(asmAnswer(instr("BRILLIG CALL", 12, "/src/main.nr", 5)))
    check mock.asmInFlight == 0
    check vm.listingNames == @["acir op"]
    check vm.generatedAtStop.val.len > 0
    check vm.errorMessage.val == "build output"

  test "the control: with no generated listing, the same late answer is shown":
    let mock = newMockBackendService(autoRespond = true)
    let (session, loader) = newListingSession(mock)
    let vm = session.lowLevelCodeVM
    loader.loadStop()
    check mock.asmInFlight == 1
    mock.settleAsm(asmAnswer(instr("BRILLIG CALL", 12, "/src/main.nr", 5)))
    check vm.listingNames == @["BRILLIG CALL"]
    check vm.generatedAtStop.val.len == 0
    check loader.status[spLowLevelCode].val == plsApplied
