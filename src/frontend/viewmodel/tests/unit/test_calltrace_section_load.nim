## test_calltrace_section_load.nim
##
## The store's call-trace section load is one async value whose question is
## the section asked (`CalltraceStore.asked`, `.load`), and the pane's
## loading state (`.loadingState`) is derived from it and how its load ended
## (`.settled`). What that owns, which the request serial, its guard and the
## hand-written loading writes used to: an answer is applied only while its request is still the
## question; nothing is applied after the store has ended; the same section
## is sent once while it loads and again once it has answered; withdrawing
## the question (a superseded window, a new session) lets the next request
## through; a forced ask of the section in flight (the engine changed it)
## is sent, and the earlier request's answer is dropped; and rows that
## arrive from elsewhere do not end the wait for the window asked.
##
## And a transport whose `send` RAISES, rather than failing the future it
## returns (the terminal hosts' stdio backend does, on a stall or an
## interrupt): the load fails, so the pane shows the error rather than
## loading for good; the error comes out of `requestCalltraceSection`, as it
## is, once; and the same section asked again is sent.
##
## WHY A MOCK BACKEND: the property is the ORDER and TIMING of answers
## relative to requests, which a real engine cannot hold on demand.
## `MockBackendService.deferResponses` holds each answer until the test
## settles it. For the raising transport, the mock's `send` is wrapped so
## that the section request raises, as the stdio backend's `send` does; a
## real replay server cannot be made to stall on cue. The stall and
## interrupt errors are the stdio backend's own types, which exist on the
## native backend only; the case with a plain `CatchableError` runs on both.

import std/[json, unittest]

import isonim/core/[signals, computation, owner, async_compat, batch]
import isonim/viewmodel

import backend/[backend_service, mock_backend]
when not defined(js):
  import backend/stdio_backend
import store/[replay_data_store, types]

const Total = 1000

proc section(start, count: int; name = "f"): JsonNode =
  var lines = newJArray()
  for i in start ..< min(start + count, Total):
    lines.add %*{"depth": 0, "content": {"kind": 0, "count": 0,
      "call": {"rawName": name & $i, "key": $i,
               "location": {"path": "/src/main.py", "line": i + 1,
                            "rrTicks": i + 1}}}}
  %*{"success": true, "body": {"callLines": lines,
     "startCallLineIndex": start, "totalCallsCount": Total}}

proc sectionRequests(mock: MockBackendService): int =
  for c in mock.receivedCommands:
    if c.command == "ct/load-calltrace-section":
      inc result

proc newDeferred(): (ReplayDataStore, MockBackendService) =
  let mock = newMockBackendService(autoRespond = true)
  mock.deferResponses = true
  (createReplayDataStore(mock.toBackendService()), mock)

suite "the call-trace section load":

  test "nothing asked is not loading":
    let (store, _) = newDeferred()
    check store.calltrace.loadingState.val == lsIdle

  test "a section loads until its answer, which is applied":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40))
    check store.calltrace.loadingState.val == lsIdle
    check store.calltrace.lines.val.len == 40

  test "the same section asked while it loads is sent once":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 1

  test "the same section forced while it loads is sent again, and the earlier answer is not applied":
    # The engine changed the section under the same arguments (an
    # expansion, a reload): the request in flight may answer the old tree.
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5,
                                  force = true)
    check mock.sectionRequests == 2
    mock.settleDeferredAt(0, section(0, 40, name = "old"))   # sent first
    check store.calltrace.lines.val.len == 0
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40, name = "g"))
    check store.calltrace.loadingState.val == lsIdle
    check store.calltrace.lines.val[0].name == "g0"

  test "the same section asked after its answer is sent again, and shows the wait":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    mock.settleDeferredAt(0, section(0, 40))
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 2
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40, name = "g"))
    check store.calltrace.loadingState.val == lsIdle
    check store.calltrace.lines.val[0].name == "g0"

  test "a refusal fails the load, and the same section is asked again":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    mock.settleDeferredAt(0, %*{"success": false, "message": "no"})
    check store.calltrace.loadingState.val == lsError
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 2
    check store.calltrace.loadingState.val == lsLoading

  test "a section asked again after another one waits for its new answer":
    # Its earlier outcome belongs to the earlier request.
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    mock.settleDeferredAt(0, section(0, 40))
    store.requestCalltraceSection(startIndex = 500, height = 40, depth = 5)
    check store.calltrace.loadingState.val == lsLoading
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 3
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(500, 40))   # replaced: dropped
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40, name = "g"))
    check store.calltrace.loadingState.val == lsIdle
    check store.calltrace.lines.val[0].name == "g0"

  test "withdrawn or replaced and asked again in one batch, it is sent":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    mock.settleDeferredAt(0, section(0, 40))
    batch(proc() =
      store.supersedeCalltraceRequests()
      store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5))
    check mock.sectionRequests == 2
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40))
    check store.calltrace.loadingState.val == lsIdle
    batch(proc() =
      store.requestCalltraceSection(startIndex = 500, height = 40, depth = 5)
      store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5))
    check mock.sectionRequests == 3
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40))
    check store.calltrace.loadingState.val == lsIdle

  test "asked again by a reader that sees the wait begin, it is sent once":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    mock.settleDeferredAt(0, section(0, 40))
    createRoot proc(dispose: proc()) =
      createEffect proc() =
        if store.calltrace.loadingState.val == lsLoading:
          store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
      store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
      check mock.sectionRequests == 2
      check store.calltrace.loadingState.val == lsLoading
      mock.settleDeferredAt(0, section(0, 40))
      check store.calltrace.loadingState.val == lsIdle
      dispose()

  test "a superseded request's answer is not applied, and the next is sent":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    store.supersedeCalltraceRequests()
    check store.calltrace.loadingState.val == lsIdle
    mock.settleDeferredAt(0, section(0, 40))
    check store.calltrace.lines.val.len == 0
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 2

  test "after a new session, the section a dead request asked is asked again":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    store.resetForNewSession()
    check store.calltrace.loadingState.val == lsIdle
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 2
    check store.calltrace.loadingState.val == lsLoading

  test "rows from elsewhere do not end the wait for the window asked":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 500, height = 40, depth = 5)
    store.updateCalltraceSection(@[], 0, 0)
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(500, 40))
    check store.calltrace.loadingState.val == lsIdle
    check store.calltrace.startLineIndex.val == 500

  test "an answer after the store has ended changes nothing":
    let (store, mock) = newDeferred()
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    store.dispose()
    mock.settleDeferredAt(0, section(0, 40))
    check store.calltrace.lines.val.len == 0

type TransportGone = object of CatchableError
  ## A transport's own synchronous failure, on either backend.

proc raisingStore(mock: MockBackendService;
                  raiser: proc()): ReplayDataStore =
  ## A store over the mock's transport, except that a section request calls
  ## `raiser` (which raises, or returns to send as usual) instead of sending.
  var backend = mock.toBackendService()
  let inner = backend.sendProc
  backend.sendProc = proc(c: string; args: JsonNode): BackendFuture[JsonNode] =
    if c == "ct/load-calltrace-section":
      raiser()
    inner(c, args)
  createReplayDataStore(backend)

suite "a send that raises comes out of requestCalltraceSection":

  test "the load fails, and the error comes out":
    let mock = newMockBackendService(autoRespond = true)
    mock.deferResponses = true
    let store = mock.raisingStore(proc() =
      raise newException(TransportGone, "the transport is gone"))
    expect TransportGone:
      store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check store.calltrace.loadingState.val == lsError
    check mock.sectionRequests == 0

  test "the same section asked again is sent, and the error came out once":
    let mock = newMockBackendService(autoRespond = true)
    mock.deferResponses = true
    var raises = true
    let store = mock.raisingStore(proc() =
      if raises: raise newException(TransportGone, "the transport is gone"))
    expect TransportGone:
      store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    raises = false
    store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
    check mock.sectionRequests == 1
    check store.calltrace.loadingState.val == lsLoading
    mock.settleDeferredAt(0, section(0, 40))
    check store.calltrace.loadingState.val == lsIdle
    check store.calltrace.lines.val.len == 40

  when not defined(js):
    test "a stall comes out as DapStalledError":
      let mock = newMockBackendService(autoRespond = true)
      mock.deferResponses = true
      let store = mock.raisingStore(proc() =
        raise newException(DapStalledError, "no answer within the deadline"))
      expect DapStalledError:
        store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
      check store.calltrace.loadingState.val == lsError

    test "an interrupt comes out as DapInterruptedError":
      let mock = newMockBackendService(autoRespond = true)
      mock.deferResponses = true
      let store = mock.raisingStore(proc() =
        raise newException(DapInterruptedError, "interrupted"))
      expect DapInterruptedError:
        store.requestCalltraceSection(startIndex = 0, height = 40, depth = 5)
      check store.calltrace.loadingState.val == lsError
