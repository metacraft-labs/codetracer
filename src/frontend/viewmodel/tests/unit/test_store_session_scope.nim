## test_store_session_scope.nim
##
## The store holds the debugger session as a value that names it
## (`ReplayDataStore.debugSession`), and `perSession` runs a reader's per-session
## work in a scope that ends when the next session begins
## (`resetForNewSession`) or with the reader's owner. What a ViewModel
## remembered of one session — the toolbar's jump history, the macro
## expansions opened — is forgotten in that scope's cleanup, with no counter
## and no remembered copy to compare.
##
## The backend is a `MockBackendService`: the property under test is the
## store's session bookkeeping and the readers' scopes, not a replay. No
## renderer.

import std/[json, unittest]

import isonim/core/[signals, computation, owner, async_compat]
import isonim/viewmodel

import backend/[backend_service, mock_backend]
import store/[replay_data_store, types]
import viewmodels/[debug_controls_vm, macro_expansion_vm]

proc newStore(): ReplayDataStore =
  createReplayDataStore(newMockBackendService().toBackendService())

suite "the store's session":

  test "each new session is a different one":
    let store = newStore()
    let first = store.debugSession.val
    store.resetForNewSession()
    let second = store.debugSession.val
    check second != first
    store.resetForNewSession()
    check store.debugSession.val != second
    check store.debugSession.val != first

  test "two stores never hold the same session":
    # One mirror follows several primaries of one host in turn: the session
    # of the one it leaves must not be taken for the next one's.
    check newStore().debugSession.val != newStore().debugSession.val

suite "perSession":

  test "it runs once for the session held now, and its scope stays open":
    let store = newStore()
    var runs, ended = 0
    createRoot proc(dispose: proc()) =
      store.perSession proc() =
        inc runs
        onCleanup(proc() = inc ended)
    check runs == 1
    check ended == 0

  test "a new session ends the scope of the one before, once, and runs again":
    let store = newStore()
    var runs, ended = 0
    createRoot proc(dispose: proc()) =
      store.perSession proc() =
        inc runs
        onCleanup(proc() = inc ended)
    store.resetForNewSession()
    check ended == 1
    check runs == 2
    store.resetForNewSession()
    check ended == 2
    check runs == 3

  test "the reader's owner ends the current scope, and later sessions run nothing":
    let store = newStore()
    var runs, ended = 0
    var stop: proc()
    createRoot proc(dispose: proc()) =
      stop = dispose
      store.perSession proc() =
        inc runs
        onCleanup(proc() = inc ended)
    stop()
    check ended == 1
    store.resetForNewSession()
    check runs == 1
    check ended == 1

  test "what the work reads does not start it again":
    let store = newStore()
    let other = createSignal(0)
    var runs = 0
    createRoot proc(dispose: proc()) =
      store.perSession proc() =
        discard other.val
        inc runs
    other.val = 1
    other.val = 2
    check runs == 1

  test "the debugger moving is not a new session":
    let store = newStore()
    var ended = 0
    createRoot proc(dispose: proc()) =
      store.perSession proc() =
        onCleanup(proc() = inc ended)
    store.updateDebuggerPosition(10, "/src/main.py", 3)
    store.updateDebuggerPosition(20, "/src/main.py", 4)
    check ended == 0

suite "what a ViewModel remembers of a session":

  test "a new trace behind the store closes the macro expansions opened":
    let mock = newMockBackendService()
    let store = createReplayDataStore(mock.toBackendService())
    let vm = createMacroExpansionVM(store)
    mock.expect("ct/update-expansion", %*{"success": true,
      "command": "ct/update-expansion", "body": {
        "path": "unknown", "line": -1, "highLevelPath": "/src/expanded.nim",
        "highLevelLine": 3, "expansionParents": [["/src/main.nim", 17, 1]],
        "expansionDepth": 1, "expansionId": 0, "expansionFirstLine": 1,
        "expansionLastLine": 4, "isExpanded": true}})
    vm.toggle("/src/main.nim", 17, proc(ok: bool; detail: string) = discard)
    drainPlatformCallbacks()   # the replay answers
    check vm.isOpen("/src/main.nim", 17)
    store.resetForNewSession()
    check not vm.isOpen("/src/main.nim", 17)
    vm.dispose()

  test "the toolbar's history ends with its session, and the next one records afresh":
    let store = newStore()
    let vm = createDebugControlsVM(store)
    store.updateDebuggerPosition(10, "/src/main.py", 1)
    store.updateDebuggerPosition(20, "/src/main.py", 2)
    check vm.history.val.len == 2
    store.resetForNewSession()
    check vm.history.val.len == 0
    store.updateDebuggerPosition(5, "/src/main.py", 1)
    check vm.history.val.len == 1
    vm.dispose()
