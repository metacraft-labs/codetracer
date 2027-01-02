## test_stop_loader.nim
##
## HSF-S1 Tier-1: the SDK's stop loader (`sdk/stop_loader.nim`) — what is
## loaded when the debugger stops, decided once, for every front-end.
##
## Properties:
##   * one stop issues each OPEN pane's load once, and a closed pane's never;
##   * the answer is decoded and applied by the shared decoder, on both the
##     whole-response (stdio, worker, mock) and the body-only (`DapApi`)
##     envelope;
##   * an answer that lands after the debugger moved is dropped (PLAT-29);
##   * a refusal or a dropped answer to an older locals request, landing
##     after a newer one with another key was sent, does not mark the locals
##     idle or failed while the newer request is loading; an older answer
##     asked at the stop still on screen is applied, and its rows mark the
##     locals loaded, as before;
##   * when a locals load whose key the loader holds at a stop is refused or
##     fails, the rows loaded at another tick are cleared, and rows loaded at
##     that stop kept;
##   * a failed load is retried at the same stop, a successful one is not;
##   * a `DebuggerSession` in `slmFollow` loads by itself, one in
##     `slmHostDriven` only when asked, and in both `StateVM`'s own
##     `ct/load-locals` stands down, so a stop sends exactly one.
##
## WHY A MOCK. `MockBackendService` is the SDK's declared test transport
## (CodeTracer-Embed-SDK.md §3.1); what is under test is which requests the
## loader sends and what it does with the answers, which a real replay-server
## would answer with data this suite would then have to reproduce. The real
## backend's side is covered by the terminal suites that drive
## `native_host.loadStopPanes` against `replay-server`
## (`tui/tests/test_plat29_inline_values.nim`, `test_plat47_call_trace.nim`).
## `deferResponses` gives the worker-shaped asynchronous answers the PLAT-29
## case needs.
##
## Compile and run, on BOTH backends:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_stop_loader.nim
##   nim js -d:nodejs -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_stop_loader.nim

import std/[json, options, sets, strutils, unittest]

import isonim/core/[signals, async_compat]
import isonim/viewmodel

import backend/[backend_service, mock_backend]
import session_vm
import store/[replay_data_store, types]
import viewmodels/[state_vm, calltrace_vm, flow_vm]
import sdk/[debugger_session, stop_loader, trace_source]
from isonim/viewmodel import dispose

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

proc findLast(mock: MockBackendService; command: string): JsonNode =
  ## The arguments of the most recent `command` sent; nil when none was.
  for i in countdown(mock.receivedCommands.high, 0):
    if mock.receivedCommands[i].command == command:
      return mock.receivedCommands[i].args

proc newLoaderSession(mock: MockBackendService): SessionViewModel =
  ## A session built the way `DebuggerSession.markReady` builds it: the
  ## locals claimed before the panels exist.
  result = createSessionVM(mock.toBackendService())
  result.store.claimLocalsLoading()
  result.initializePanelViewModels()

suite "HSF-S1: the stop loader issues each open pane's load once per stop":

  test "one stop issues the locals once; a closed pane's load is not issued":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(100, 3)
    mock.clearReceivedCommands()
    mock.expect("ct/load-locals", localsAnswer("x", "y"))
    let loader = createStopLoader(session)       # the default panes
    loader.loadStop()
    loader.loadStop()                            # same stop: nothing more
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    check mock.sent("stackTrace") == 0           # closed pane
    check loader.status[spLocals].val == plsApplied
    check session.store.locals.locals.val.len == 2
    check session.store.locals.loadedForRRTicks.val == 100

  test "the request carries the GUI's budgets and the state pane's watches":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.stateVM.watchExpressions.val = @["total"]
    session.store.moveTo(7, 1)
    mock.clearReceivedCommands()
    let loader = createStopLoader(session)
    loader.loadStop()
    let args = mock.findCommand("ct/load-locals").get.args
    check args["countBudget"].getInt == LocalsCountBudget
    check args["minCountLimit"].getInt == LocalsMinCountLimit
    check args["depthLimit"].getInt == LocalsDepthLimit
    check args["rrTicks"].getInt == 7
    check args["watchExpressions"] == %*["total"]

  test "a new stop, and a new watch list at the same stop, load again":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(1, 1)
    let loader = createStopLoader(session)
    loader.loadStop()
    session.store.moveTo(2, 2)
    loader.loadStop()
    session.stateVM.watchExpressions.val = @["n"]
    loader.loadStop()
    check mock.sent("ct/load-locals") == 3

  test "a failed load is retried at the same stop":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(5, 1)
    mock.expect("ct/load-locals", %*{"success": false, "message": "busy"})
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsFailed
    mock.expect("ct/load-locals", localsAnswer("x"))
    loader.loadStop()
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsApplied
    check mock.sent("ct/load-locals") == 2

  test "a body-only answer (the DapApi transport) is decoded the same":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(9, 4)
    mock.expect("ct/load-locals", localsAnswer("a", "b", "c")["body"])
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.locals.locals.val.len == 3

proc flowWindowAnswer(ticks: int; line: int): JsonNode =
  ## A `ct/load-flow` answer: one view with one step that ran `line`.
  %*{"viewUpdates": [{
       "location": {"rrTicks": ticks, "line": line, "path": "/src/main.py",
                    "highLevelPath": "/src/main.py", "key": "k1",
                    "functionFirst": 1, "functionLast": 9},
       "positionStepCounts": {$line: [0]},
       "steps": [{"position": line, "loop": 0, "iteration": 0,
                  "stepCount": 0, "rrTicks": ticks, "exprOrder": ["x"],
                  "beforeValues": {"x": {"kind": 0, "i": "1",
                                         "typ": {"langType": "int"}}},
                  "afterValues": {}, "events": []}],
       "loops": [], "branchesTaken": [], "loopIterationSteps": [],
       "relevantStepCount": [line], "commentLines": []}],
     "location": {"rrTicks": ticks, "line": line, "path": "/src/main.py"},
     "error": false, "finished": true}

suite "HSF-D5: the stop loader loads the flow window":

  test "one stop asks for its flow window once, and the window is adopted":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.clearReceivedCommands()
    mock.expect("ct/load-flow", flowWindowAnswer(40, 3))
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    loader.loadStop()                            # same stop: nothing more
    drainPlatformCallbacks()
    check mock.sent("ct/load-flow") == 1
    let args = mock.findLast("ct/load-flow")
    check args["location"]["rrTicks"].getInt == 40
    check args["location"]["line"].getInt == 3
    check loader.status[spFlow].val == plsApplied
    let windows = session.flowVM.layoutWindows.val
    check windows.len == 1
    check windows[0].rrTicks == 40
    check windows[0].steps[0].beforeValues[0].expression == "x"

  test "the flow pane is settled only once this stop's window is applied":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.expect("ct/load-flow", flowWindowAnswer(40, 3))
    let loader = createStopLoader(session, {spFlow})
    check not loader.paneSettled(spFlow)        # not issued for this stop
    loader.loadStop()
    check not loader.paneSettled(spFlow)        # issued, not answered
    drainPlatformCallbacks()
    check loader.paneSettled(spFlow)            # applied at this stop
    session.store.moveTo(41, 4)
    check not loader.paneSettled(spFlow)        # a new stop: not issued yet
    check loader.paneSettled(spLocals)          # a closed pane never waits

  test "a new stop and a new view granularity ask again":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    mock.clearReceivedCommands()
    session.store.moveTo(41, 4)
    loader.loadStop()
    check mock.sent("ct/load-flow") == 1
    session.flowVM.setMode(fmLine)
    loader.loadStop()
    check mock.sent("ct/load-flow") == 2

  test "nothing is asked before the debugger has a tick":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    mock.clearReceivedCommands()
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    check mock.sent("ct/load-flow") == 0

  test "a following loader asks on every stop by itself":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let loader = createStopLoader(session, {spFlow})
    loader.follow()
    mock.clearReceivedCommands()
    session.store.moveTo(5, 1)
    session.store.moveTo(6, 2)
    check mock.sent("ct/load-flow") == 2

  test "the flow window is a default pane":
    check spFlow in DefaultStopPanes

proc flowEvent(update: JsonNode): JsonNode =
  ## A `ct/updated-flow` event as the transports hand it to the handlers.
  %*{"kind": UpdatedFlowCommandName, "data": update}

proc flowAcknowledgement(): JsonNode =
  ## The `ct/load-flow` reply: an acknowledgement, naming the event, sent
  ## after the `ct/updated-flow` event that carries the flow
  ## (CodeTracer-DAP-Extensions.md, `ct/load-flow`).
  %*{"success": true, "body": {"event": UpdatedFlowCommandName}}

proc answeringFlowOnTheEvent(mock: MockBackendService): BackendService =
  ## The mock's transport, except that a `ct/load-flow` is answered the way
  ## the engine answers it on a synchronous transport: the `ct/updated-flow`
  ## event first, then the acknowledgement.
  result = mock.toBackendService()
  let inner = result.sendProc
  result.sendProc = proc(command: string;
                         args: JsonNode): BackendFuture[JsonNode] =
    let viaMock = inner(command, args)
    if command != "ct/load-flow":
      return viaMock
    let ticks = args{"location"}{"rrTicks"}.getInt(0)
    let line = args{"location"}{"line"}.getInt(0)
    mock.emitEvent(flowEvent(flowWindowAnswer(ticks, line)))
    newCompletedFuture[JsonNode](flowAcknowledgement())

suite "2026-11-04: the flow window is delivered once, on the event":
  # codetracer-pm issue
  # `2026-11-04-python-first-stop-load-flow-returns-14-mb-twice-and-stalls-the-vscode-extension-host`:
  # the engine sent the flow on the event AND in the reply. It now sends it
  # on the event only, and the reply is an acknowledgement — which, adopted
  # as a window, flipped the pane to an error.

  test "the acknowledgement first, then the event: the window is adopted":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true                   # an asynchronous transport
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    check mock.pendingDeferredCount == 1
    mock.settleDeferred(flowAcknowledgement())
    check session.flowVM.loadingState.val == lsLoading
    check loader.status[spFlow].val == plsInFlight
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check loader.status[spFlow].val == plsApplied
    check session.flowVM.loadingState.val == lsIdle
    let windows = session.flowVM.layoutWindows.val
    check windows.len == 1
    check windows[0].rrTicks == 40

  test "the event first, then the acknowledgement: the window is kept":
    let mock = newMockBackendService(autoRespond = true)
    let session = createSessionVM(mock.answeringFlowOnTheEvent())
    session.store.claimLocalsLoading()
    session.initializePanelViewModels()
    session.store.moveTo(40, 3)
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    drainPlatformCallbacks()
    check loader.status[spFlow].val == plsApplied
    check session.flowVM.loadingState.val == lsIdle
    check session.flowVM.layoutWindows.val.len == 1

  test "an error update on the event after the acknowledgement fails the pane":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    mock.settleDeferred(flowAcknowledgement())
    mock.emitEvent(flowEvent(%*{"viewUpdates": [], "error": true,
                                "errorMessage": "no flow here",
                                "finished": true}))
    check loader.status[spFlow].val == plsFailed
    check session.flowVM.loadingState.val == lsError

  test "a flow that failed at a stop is asked again on a move to that stop":
    # codetracer-pm issue
    # `2026-11-26-pascal-sudoku-flow-of-main-makes-the-renderer-unresponsive-on-both-renderers`:
    # the replay could not reach main's first step on a loaded host, and the
    # flow failed. The scenario then clicked main in the call trace, a move to
    # the stop the debugger was already at, which leaves `debugger` as it
    # was: the failed flow was never asked for again, and its chips never
    # appeared. A move reported at the same stop now retries what failed
    # there (`ReplayDataStore.stopReported`), and nothing else.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(481, 97)
    mock.clearReceivedCommands()
    mock.deferResponses = true
    let loader = createStopLoader(session, {spFlow})
    loader.follow()
    check mock.sent("ct/load-flow") == 1
    mock.settleDeferred(flowAcknowledgement())
    mock.emitEvent(flowEvent(%*{"viewUpdates": [], "error": true,
                                "errorMessage": "the flow could not reach its first step",
                                "finished": true}))
    check loader.status[spFlow].val == plsFailed

    session.store.moveTo(481, 97)              # the same stop, moved to again
    check mock.sent("ct/load-flow") == 2
    check loader.status[spFlow].val == plsInFlight
    mock.settleDeferred(flowAcknowledgement())
    mock.emitEvent(flowEvent(flowWindowAnswer(481, 97)))
    check loader.status[spFlow].val == plsApplied
    check session.flowVM.layoutWindows.val.len == 1

    # A flow that loaded is not asked for again at the same stop.
    session.store.moveTo(481, 97)
    check mock.sent("ct/load-flow") == 2
    check loader.status[spFlow].val == plsApplied

  test "a flow that keeps failing at a stop is retried once there, not on every report":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(481, 97)
    mock.clearReceivedCommands()
    mock.deferResponses = true
    let loader = createStopLoader(session, {spFlow})
    loader.follow()
    let failure = %*{"viewUpdates": [], "error": true,
                     "errorMessage": "the flow could not reach its first step",
                     "finished": true}
    mock.settleDeferred(flowAcknowledgement())
    mock.emitEvent(flowEvent(failure))
    session.store.moveTo(481, 97)              # retried once
    check mock.sent("ct/load-flow") == 2
    mock.settleDeferred(flowAcknowledgement())
    mock.emitEvent(flowEvent(failure))
    check loader.status[spFlow].val == plsFailed
    for _ in 1 .. 5:                           # the same stop, reported again
      session.store.moveTo(481, 97)
    check mock.sent("ct/load-flow") == 2
    # Somewhere else and back: an ordinary load of each stop.
    session.store.moveTo(500, 99)
    check mock.sent("ct/load-flow") == 3
    session.store.moveTo(481, 97)
    check mock.sent("ct/load-flow") == 4

  test "a flow the transport timed out is not retried at the same stop":
    # The desktop's DAP transport gives up on a reply after 30 s, but a flow
    # walk on a loaded host takes minutes and is still running: a retry would
    # supersede it and start the walk again. The window it delivers later, on
    # the event, is adopted.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(481, 97)
    mock.clearReceivedCommands()
    mock.deferResponses = true
    let loader = createStopLoader(session, {spFlow})
    loader.follow()
    mock.settleDeferred(%*{"timedOut": true})  # `dap_backend`'s timeout
    check loader.status[spFlow].val == plsFailed
    session.store.moveTo(481, 97)              # the same stop, moved to again
    check mock.sent("ct/load-flow") == 1
    mock.emitEvent(flowEvent(flowWindowAnswer(481, 97)))
    check session.flowVM.layoutWindows.val.len == 1
    # A new stop loads as ever.
    session.store.moveTo(500, 99)
    check mock.sent("ct/load-flow") == 2

  test "the diff flow: the acknowledgement first, then the event":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.flowVM.diffSession.val = true
    session.store.moveTo(1, 1)
    mock.deferResponses = true
    let loader = createStopLoader(session, {spDiffFlow})
    loader.loadStop()
    check mock.pendingDeferredCount == 1
    mock.settleDeferred(flowAcknowledgement())
    check session.flowVM.diffLoadingState.val == lsLoading
    check loader.status[spDiffFlow].val == plsInFlight
    let diff = flowWindowAnswer(1, 4)
    diff["mode"] = %"diff"
    mock.emitEvent(flowEvent(diff))
    check loader.status[spDiffFlow].val == plsApplied
    check session.flowVM.diffLoadingState.val == lsIdle
    check session.flowVM.diffSteps.val.len == 1
    check session.flowVM.layoutWindows.val.len == 0   # not the call window

  test "the acknowledgement as a bare body (the VS Code host), then the event":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    mock.settleDeferred(flowAcknowledgement()["body"])
    check loader.status[spFlow].val == plsInFlight
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check loader.status[spFlow].val == plsApplied
    check session.flowVM.loadingState.val == lsIdle

  test "a refusal on the body-only transport fails the pane":
    # The desktop's `DapApi` resolves a refused or timed-out request with an
    # empty body (`dap.asyncSendCtRequest`), so an empty body is not the
    # acknowledgement: no event will follow it.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    let loader = createStopLoader(session, {spFlow})
    loader.loadStop()
    mock.settleDeferred(newJObject())
    check loader.status[spFlow].val == plsFailed
    check session.flowVM.loadingState.val == lsError

  test "a refusal of the diff flow on the body-only transport fails the pane":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.flowVM.diffSession.val = true
    session.store.moveTo(1, 1)
    mock.deferResponses = true
    let loader = createStopLoader(session, {spDiffFlow})
    loader.loadStop()
    mock.settleDeferred(newJObject())
    check loader.status[spDiffFlow].val == plsFailed
    check session.flowVM.diffLoadingState.val == lsError

suite "a flow request a newer one superseded":
  # The engine answers a `ct/load-flow` that a newer one of the same mode
  # overtook before it started with a refusal, and computes only the newer
  # one (`success: false`, a `message` that starts with `superseded`). The
  # panel shows the newer request's state, so that refusal
  # must not flip it to an error while the flow of the stop on screen loads.

  test "the older request's refusal leaves the panel loading the newer one":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    var outcomes: seq[bool] = @[]
    session.flowVM.requestWindow(proc(applied: bool) = outcomes.add applied)
    session.flowVM.requestWindow(proc(applied: bool) = outcomes.add applied)
    check mock.pendingDeferredCount == 2
    mock.settleDeferred(%*{"success": false, "message":
      "superseded: a newer ct/load-flow (request 2) for the same flow mode " &
      "arrived before this one started"})
    check outcomes == @[false]
    check session.flowVM.loadingState.val == lsLoading
    mock.settleDeferred(flowAcknowledgement())
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check outcomes == @[false, true]
    check session.flowVM.loadingState.val == lsIdle
    check session.flowVM.layoutWindows.val.len == 1

  test "the newest request's own refusal still fails the panel":
    # The control: the same refusal of the request the panel is waiting for.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    session.flowVM.requestWindow()
    mock.settleDeferred(%*{"success": false, "message": "no flow here"})
    check session.flowVM.loadingState.val == lsError

  test "the same for the diff flow":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.flowVM.diffSession.val = true
    mock.deferResponses = true
    session.flowVM.requestDiffFlow()
    session.flowVM.requestDiffFlow()
    mock.settleDeferred(newJObject())          # the older one, refused
    check session.flowVM.diffLoadingState.val == lsLoading
    mock.settleDeferred(newJObject())          # the newer one, refused
    check session.flowVM.diffLoadingState.val == lsError

suite "two flow requests out: each is told its own answer":
  # The event names no request. The engine answers its flow requests in
  # order, the event ahead of the acknowledgement, and sends no event for a
  # request it refuses. A transport may bring an event ahead of the reply to
  # an OLDER request (VS Code's debug-adapter tracker does).

  const Superseded = "superseded: a newer ct/load-flow (request 2) for the " &
    "same flow mode arrived while this one was running"

  proc twoOut(mock: MockBackendService; session: SessionViewModel;
              outcomes: ref seq[string]) =
    ## Two call flows asked for, neither answered.
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    session.flowVM.requestWindow(proc(applied: bool) =
      outcomes[].add "first " & $applied)
    session.flowVM.requestWindow(proc(applied: bool) =
      outcomes[].add "second " & $applied)
    check mock.pendingDeferredCount == 2

  proc shownTick(session: SessionViewModel): int =
    ## The tick of the window shown; -1 when there is none.
    let windows = session.flowVM.layoutWindows.val
    if windows.len == 0: -1 else: windows[0].rrTicks

  test "the first one's window changes nothing; the second one's is shown":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check outcomes[] == @["first false"]
    check session.shownTick == -1
    check session.flowVM.loadingState.val == lsLoading
    mock.settleDeferred(flowAcknowledgement())
    check session.flowVM.loadingState.val == lsLoading
    check session.flowVM.flowEventsOwed()
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    check outcomes[] == @["first false", "second true"]
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    check session.flowVM.flowEventsOwed()      # the second reply
    mock.settleDeferred(flowAcknowledgement())
    check not session.flowVM.flowEventsOwed()
    check outcomes[] == @["first false", "second true"]

  test "both acknowledgements ahead of both events":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.settleAllDeferred(flowAcknowledgement())
    check outcomes[].len == 0
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check outcomes[] == @["first false"]
    check session.shownTick == -1
    check session.flowVM.loadingState.val == lsLoading
    check session.flowVM.flowEventsOwed()
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    check outcomes[] == @["first false", "second true"]
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    check not session.flowVM.flowEventsOwed()

  test "the second one refused after the first one's window: an error":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    mock.settleDeferred(flowAcknowledgement())
    mock.settleDeferred(%*{"success": false, "message": "no flow here"})
    check outcomes[] == @["first false", "second false"]
    check session.flowVM.loadingState.val == lsError
    check not session.flowVM.flowEventsOwed()

  test "the second one's window ahead of the first one's refusal is shown":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    mock.settleDeferred(%*{"success": false, "message": Superseded})
    check outcomes[] == @["first false", "second true"]
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    mock.settleDeferred(flowAcknowledgement())
    check outcomes[] == @["first false", "second true"]
    check session.flowVM.loadingState.val == lsIdle
    check not session.flowVM.flowEventsOwed()

  test "three out, two events ahead of the first one's refusal":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    session.flowVM.requestWindow(proc(applied: bool) =
      outcomes[].add "third " & $applied)
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    mock.emitEvent(flowEvent(flowWindowAnswer(42, 5)))
    check session.shownTick == -1
    mock.settleDeferred(%*{"success": false, "message": Superseded})
    check outcomes[] == @["first false", "second false", "third true"]
    check session.shownTick == 42
    mock.settleAllDeferred(flowAcknowledgement())
    check session.flowVM.loadingState.val == lsIdle
    check not session.flowVM.flowEventsOwed()

  test "the second one's window is shown when the first reply never comes":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    mock.settleDeferredAt(1, flowAcknowledgement())
    check outcomes[] == @["first false", "second true"]
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    check session.flowVM.flowEventsOwed()      # the first reply
    mock.settleDeferred(%*{"timedOut": true})
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    check not session.flowVM.flowEventsOwed()

  test "a call flow and a diff flow: each event settles its own":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    var outcomes: seq[string] = @[]
    session.flowVM.requestWindow(proc(applied: bool) =
      outcomes.add "call " & $applied)
    session.flowVM.requestDiffFlow(proc(applied: bool) =
      outcomes.add "diff " & $applied)
    let diff = flowWindowAnswer(1, 4)
    diff["mode"] = %"diff"
    mock.emitEvent(flowEvent(diff))
    check outcomes == @["diff true"]
    check session.flowVM.diffLoadingState.val == lsIdle
    check session.flowVM.loadingState.val == lsLoading
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check outcomes == @["diff true", "call true"]
    check session.shownTick == 40
    check session.flowVM.loadingState.val == lsIdle
    mock.settleDeferred(flowAcknowledgement())
    check session.flowVM.flowEventsOwed()      # the diff's reply
    mock.settleDeferred(flowAcknowledgement())
    check not session.flowVM.flowEventsOwed()
    check outcomes == @["diff true", "call true"]

  test "a timeout is the first one's, not the second one's":
    # The stop loader reads `lastCallFlowTimedOut` when a request reports a
    # failure, and does not ask again after a timeout.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    let flow = session.flowVM
    var timedOut: seq[bool] = @[]
    let report = proc(applied: bool) =
      timedOut.add(not applied and flow.lastCallFlowTimedOut)
    flow.requestWindow(report)
    flow.requestWindow(report)
    mock.settleDeferred(%*{"timedOut": true})
    check timedOut == @[true]
    check flow.loadingState.val == lsLoading
    check flow.flowEventsOwed()
    mock.emitEvent(flowEvent(%*{"viewUpdates": [], "error": true,
                                "errorMessage": "no flow here",
                                "finished": true}))
    # It could still be the first one's, late: the reply behind it decides.
    check timedOut == @[true]
    mock.settleDeferred(flowAcknowledgement())
    check timedOut == @[true, false]
    check flow.loadingState.val == lsError
    check not flow.flowEventsOwed()

  test "a window that comes after its request timed out is not the next one's":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.settleDeferred(%*{"timedOut": true})
    check outcomes[] == @["first false"]
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check outcomes[] == @["first false"]
    check session.shownTick == -1
    check session.flowVM.loadingState.val == lsLoading
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    check outcomes[] == @["first false", "second true"]
    check session.shownTick == 41
    mock.settleDeferred(flowAcknowledgement())
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    check not session.flowVM.flowEventsOwed()

  test "a window held when the last reply is lost too is shown":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    mock.settleDeferred(%*{"timedOut": true})
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    check session.shownTick == -1
    mock.settleDeferred(%*{"timedOut": true})
    check outcomes[] == @["first false", "second true"]
    check session.shownTick == 41
    check session.flowVM.loadingState.val == lsIdle
    check not session.flowVM.flowEventsOwed()

  test "a late window is shown when no other request is out":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    session.flowVM.requestWindow()
    mock.settleDeferred(%*{"timedOut": true})
    check session.flowVM.loadingState.val == lsError
    check not session.flowVM.flowEventsOwed()
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check session.shownTick == 40
    check session.flowVM.loadingState.val == lsIdle

  test "a lost reply does not leave an older window in place of the newest":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let outcomes = new(seq[string])
    twoOut(mock, session, outcomes)
    session.flowVM.requestWindow(proc(applied: bool) =
      outcomes[].add "third " & $applied)
    # The first request is lost whole: both events are the later ones'.
    mock.emitEvent(flowEvent(flowWindowAnswer(41, 4)))
    mock.emitEvent(flowEvent(flowWindowAnswer(42, 5)))
    check session.shownTick == -1
    mock.settleDeferredAt(1, flowAcknowledgement())
    check outcomes[] == @["first false", "second false", "third true"]
    check session.shownTick == 42
    mock.settleDeferredAt(1, flowAcknowledgement())
    check session.shownTick == 42
    check session.flowVM.loadingState.val == lsIdle

  test "an answer after dispose writes nothing":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(40, 3)
    mock.deferResponses = true
    let flow = session.flowVM
    var outcomes: seq[bool] = @[]
    flow.requestWindow(proc(applied: bool) = outcomes.add applied)
    flow.dispose()
    mock.emitEvent(flowEvent(flowWindowAnswer(40, 3)))
    check flow.layoutWindows.val.len == 0
    mock.settleDeferred(flowAcknowledgement())
    check outcomes == @[false]
    check flow.layoutWindows.val.len == 0
    check flow.appliedWindows == 0
    check not flow.flowEventsOwed()

suite "HSF-S1: an answer is applied to the stop it was asked at":

  test "an answer that lands after the debugger moved is dropped":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(10, 1)
    # Deferred from here on, so the oldest outstanding request is the
    # loader's (the other panels' effects answered the move above).
    mock.deferResponses = true
    # The locals alone: the flow window's load is the next case's.
    let loader = createStopLoader(session, {spLocals})
    loader.loadStop()
    check mock.pendingDeferredCount == 1
    session.store.moveTo(11, 2)                  # moved before the answer
    mock.settleDeferred(localsAnswer("stale"))
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsDropped
    check session.store.locals.locals.val.len == 0

suite "a locals request a newer one superseded":
  # A newer request replaces the pane's load, and the answer, refusal or
  # failure of the request it replaced is not applied at all: it must not
  # mark the locals idle or failed while the newer one loads, nor write rows
  # the newer request's question (a new stop, or a new watch list at the
  # same stop) has made stale.

  proc twoRequests(mock: MockBackendService; session: SessionViewModel;
                   loader: StopLoader; moveFirst: bool) =
    ## Send one locals request at the current stop, then a newer one: at a
    ## new stop (`moveFirst`) or at the same stop with a new watch list.
    ## Only the two locals requests are deferred; the other panels' effects
    ## answer the move at once.
    mock.deferResponses = true
    loader.loadStop()
    mock.deferResponses = false
    if moveFirst:
      session.store.moveTo(21, 2)
    else:
      session.stateVM.watchExpressions.val = @["n"]
    mock.deferResponses = true
    loader.loadStop()
    doAssert mock.pendingDeferredCount == 2

  test "an older answer about a stop since left leaves the newer request loading":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spLocals})
    twoRequests(mock, session, loader, moveFirst = true)
    check session.store.locals.loadingState.val == lsLoading
    mock.settleDeferred(localsAnswer("stale"))
    check session.store.locals.loadingState.val == lsLoading
    check session.store.locals.locals.val.len == 0
    check loader.status[spLocals].val == plsInFlight
    mock.settleDeferred(localsAnswer("fresh"))
    check session.store.locals.loadingState.val == lsIdle
    check session.store.locals.loadedForRRTicks.val == 21
    check loader.status[spLocals].val == plsApplied

  test "an older answer at the same stop is not applied: the newer request replaced it":
    # The older request asked without the watch expression the newer one
    # names, so its rows would show the stop without it.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spLocals})
    twoRequests(mock, session, loader, moveFirst = false)
    mock.settleDeferred(localsAnswer("older"))
    check session.store.locals.loadingState.val == lsLoading
    check session.store.locals.locals.val.len == 0
    check loader.status[spLocals].val == plsInFlight
    mock.settleDeferred(localsAnswer("x", "y"))
    check session.store.locals.loadingState.val == lsIdle
    check session.store.locals.locals.val.len == 2
    check session.store.locals.loadedForRRTicks.val == 20
    check loader.status[spLocals].val == plsApplied

  test "an older refusal leaves the newer request loading; the newest one's fails it":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spLocals})
    twoRequests(mock, session, loader, moveFirst = true)
    mock.settleDeferred(%*{"success": false, "message": "busy"})
    check session.store.locals.loadingState.val == lsLoading
    check loader.status[spLocals].val == plsInFlight
    mock.settleDeferred(%*{"success": false, "message": "busy"})
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed

  test "an older refusal keeps the rows on screen; the newest one's clears them":
    # The rows on screen belong to no stop the loader has loaded, so the
    # newest request's refusal clears them (the next suite). An older
    # refusal is no answer about the stop on screen and leaves them.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    session.store.updateLocals(@[Variable(name: "kept", value: "1")])
    let loader = createStopLoader(session, {spLocals})
    twoRequests(mock, session, loader, moveFirst = true)
    mock.settleDeferred(%*{"success": false, "message": "busy"})
    check session.store.locals.locals.val.len == 1
    check session.store.locals.loadingState.val == lsLoading
    mock.settleDeferred(%*{"success": false, "message": "busy"})
    check session.store.locals.locals.val.len == 0
    check session.store.locals.loadingState.val == lsError

proc failingLocalsSession(mock: MockBackendService;
                          failLocals: ref bool): SessionViewModel =
  ## `newLoaderSession`, over a transport whose `ct/load-locals` fails (the
  ## future itself, not a refusal in the answer) while `failLocals[]` is set.
  let svc = mock.toBackendService()
  let mockSend = svc.sendProc
  svc.sendProc = proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
    if failLocals[] and command == "ct/load-locals":
      mock.receivedCommands.add((command, args))
      return newFailedFuture[JsonNode]("backend down")
    mockSend(command, args)
  result = createSessionVM(svc)
  result.store.claimLocalsLoading()
  result.initializePanelViewModels()

suite "a locals load that fails at a stop not yet loaded":
  # When a request whose key the loader still holds at a stop is refused or
  # fails, and the rows on screen were loaded at another tick, it clears them,
  # so the pane does not show the last stop's values as this stop's. This is the
  # stop loader's rule, not the store's: the answer rule the loader adopts
  # through (`adoptLocalsAnswer`) and the store's own `requestLocals` both leave
  # the rows as they are on a refusal (test_locals_store_decode).

  test "a refused answer at a new stop clears the last stop's rows":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(30, 1)
    let loader = createStopLoader(session, {spLocals})
    mock.expect("ct/load-locals", localsAnswer("x", "y"))
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.locals.locals.val.len == 2
    check session.store.locals.loadedForRRTicks.val == 30
    session.store.moveTo(31, 2)
    mock.expect("ct/load-locals", %*{"success": false, "message": "busy"})
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.locals.locals.val.len == 0
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed

  test "a failed request at a new stop clears the last stop's rows":
    let mock = newMockBackendService(autoRespond = true)
    let failLocals = new bool
    let session = failingLocalsSession(mock, failLocals)
    session.store.moveTo(32, 1)
    let loader = createStopLoader(session, {spLocals})
    mock.expect("ct/load-locals", localsAnswer("x", "y"))
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.locals.locals.val.len == 2
    failLocals[] = true
    session.store.moveTo(33, 2)
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.locals.locals.val.len == 0
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed

  test "a refused reload at the stop already loaded keeps its rows":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(34, 1)
    let loader = createStopLoader(session, {spLocals})
    mock.expect("ct/load-locals", localsAnswer("x", "y"))
    loader.loadStop()
    drainPlatformCallbacks()
    mock.expect("ct/load-locals", %*{"success": false, "message": "busy"})
    loader.reload(spLocals)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 2
    check session.store.locals.locals.val.len == 2
    check session.store.locals.loadingState.val == lsError
    check loader.status[spLocals].val == plsFailed

proc stackAnswer(names: varargs[string]): JsonNode =
  ## A whole `stackTrace` response naming one frame per name.
  var frames = newJArray()
  for n in names:
    frames.add %*{"name": n}
  %*{"success": true, "body": {"stackFrames": frames}}

proc returnVisit(mock: MockBackendService; session: SessionViewModel;
                 loader: StopLoader) =
  ## Stop A (tick 20), then B (tick 21), then A again, each loaded before any
  ## answer arrives: three loads of every open pane left unanswered, in that
  ## order (0 = A's first visit, 1 = B, 2 = the return to A). The two visits
  ## to A ask the same question; only the loader's own sends are held, the
  ## other panels' effects answer each move at once.
  mock.deferResponses = true
  loader.loadStop()
  mock.deferResponses = false
  session.store.moveTo(21, 2)
  mock.deferResponses = true
  loader.loadStop()
  mock.deferResponses = false
  session.store.moveTo(20, 1)
  mock.deferResponses = true
  loader.loadStop()
  doAssert mock.pendingDeferredCount == 3

suite "a return to a stop before the first visit's answer lands":
  # The first visit and the return ask the same question, but only the
  # return's load is the pane's current one: the first visit's answer
  # arrives for a load that was replaced (by B's) and must neither end the
  # return's load nor replace what the return's own answer put on screen.

  test "locals: the first visit's late answer leaves the return's load loading":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spLocals})
    returnVisit(mock, session, loader)
    mock.settleDeferredAt(0, localsAnswer("first-visit"))
    check session.store.locals.loadingState.val == lsLoading
    check loader.status[spLocals].val == plsInFlight
    check not loader.paneSettled(spLocals)
    mock.settleDeferredAt(1, localsAnswer("return"))     # the return's answer
    check session.store.locals.loadingState.val == lsIdle
    check loader.status[spLocals].val == plsApplied
    check session.store.locals.locals.val.len == 1
    check loader.paneSettled(spLocals)

  test "locals: the first visit's late answer leaves the return's rows applied":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spLocals})
    returnVisit(mock, session, loader)
    mock.settleDeferredAt(2, localsAnswer("return"))
    check loader.status[spLocals].val == plsApplied
    mock.settleDeferredAt(0, localsAnswer("first", "visit"))
    check loader.status[spLocals].val == plsApplied
    check session.store.locals.locals.val.len == 1
    check session.store.locals.loadingState.val == lsIdle

  test "locals: the first visit's late refusal leaves the return's load and the rows":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    session.store.updateLocals(@[Variable(name: "kept", value: "1")])
    let loader = createStopLoader(session, {spLocals})
    returnVisit(mock, session, loader)
    mock.settleDeferredAt(0, %*{"success": false, "message": "busy"})
    check session.store.locals.loadingState.val == lsLoading
    check loader.status[spLocals].val == plsInFlight
    check session.store.locals.locals.val.len == 1
    # Not forgotten as failed: the next load at this stop sends nothing.
    loader.loadStop()
    check mock.sent("ct/load-locals") == 3

  test "locals: the first visit's failed request leaves the return's load loading":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spLocals})
    returnVisit(mock, session, loader)
    mock.failDeferredAt(0, "connection lost")
    check session.store.locals.loadingState.val == lsLoading
    check loader.status[spLocals].val == plsInFlight
    loader.loadStop()
    check mock.sent("ct/load-locals") == 3

  test "flow: the first visit's refusal leaves the return's window in flight":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spFlow})
    returnVisit(mock, session, loader)
    mock.settleDeferredAt(0, %*{"success": false, "message":
      "superseded: a newer ct/load-flow for the same flow mode arrived " &
      "before this one started"})
    check loader.status[spFlow].val == plsInFlight
    check not loader.paneSettled(spFlow)
    # Not forgotten as failed: the next load at this stop sends nothing.
    loader.loadStop()
    check mock.sent("ct/load-flow") == 3

  test "call stack: an answer about a stop since left is not shown at the return":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(20, 1)
    let loader = createStopLoader(session, {spCallStackFallback})
    returnVisit(mock, session, loader)
    mock.settleDeferredAt(1, stackAnswer("atB"))          # B's answer
    check session.calltraceVM.fallbackStack.val.len == 0
    check loader.status[spCallStackFallback].val == plsInFlight
    mock.settleDeferredAt(0, stackAnswer("first"))        # A's first visit
    check session.calltraceVM.fallbackStack.val.len == 0
    check loader.status[spCallStackFallback].val == plsInFlight
    mock.settleDeferredAt(0, stackAnswer("evaluate", "main"))  # the return
    check session.calltraceVM.fallbackStack.val == @["evaluate", "main"]
    check loader.status[spCallStackFallback].val == plsApplied

proc watchRows(store: ReplayDataStore): seq[string] =
  ## The watch answers the Variables pane lists after the variables
  ## (`StateVM.currentVariables` reads them from this signal by name): each
  ## watch row as `name=value`.
  for row in store.locals.watches.val:
    result.add row.name & "=" & row.value

proc answeringFromTheRequest(mock: MockBackendService): BackendService =
  ## The mock's transport, except that a `ct/load-locals` is answered FROM ITS
  ## OWN ARGUMENTS, the way the engine answers it
  ## (`db-backend/src/watch_expression.rs`): the stop's one local `x`, plus one
  ## row marked `value.isWatch` for each expression the request named in
  ## `watchExpressions` — and none for an expression it did not name.
  ##
  ## WHY NOT A CANNED ANSWER. Issue #855 is a request that drops the watch
  ## list after a move. A canned answer carrying a watch row would put the
  ## watch back on screen whatever the request asked, which is exactly the
  ## defect such a test could not see. Answering from the request is what
  ## makes "the watch is still shown" mean "the watch was still asked for".
  ## The value is the request's tick, so each answer is also tied to its stop.
  ##
  ## Every request still goes through the mock first, so it is validated
  ## against `VALID_DAP_COMMANDS` and recorded in `receivedCommands`.
  result = mock.toBackendService()
  let inner = result.sendProc
  result.sendProc = proc(command: string;
                         args: JsonNode): BackendFuture[JsonNode] =
    let viaMock = inner(command, args)
    if command != "ct/load-locals":
      return viaMock
    let ticks = $args{"rrTicks"}.getBiggestInt(0)
    var rows = newJArray()
    rows.add %*{"expression": "x", "value": {
      "kind": 7, "i": ticks, "typ": {"kind": 7, "langType": "int"}}}
    for w in args{"watchExpressions"}.getElems:
      rows.add %*{"expression": w.getStr, "value": {
        "kind": 7, "i": ticks, "isWatch": true,
        "typ": {"kind": 7, "langType": "int"}}}
    newCompletedFuture[JsonNode](%*{"success": true, "body": {"locals": rows}})

suite "#855: a watch's result survives a move":
  # Reported (GitHub #855): add a watch, step, and the Watches tab is empty
  # until another watch is added, which brings every watch back. The answer
  # to a move must still carry the user's watches, because the store writes
  # `store.locals.watches` from every answer (`writeLocalsResponse`).

  test "host-driven loader: a watch added and answered is still shown after a move":
    # The terminal's and GPUI's shape: `native_host.loadStopPanes` calls
    # `loadStop` once the stop has settled.
    let mock = newMockBackendService(autoRespond = true)
    let session = createSessionVM(mock.answeringFromTheRequest())
    session.store.claimLocalsLoading()
    session.initializePanelViewModels()
    let loader = createStopLoader(session)
    session.store.moveTo(10, 1)
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.watchRows().len == 0
    # Added the way the watch input form adds it (`StateVM.addWatch`, which on
    # a session with a collaboration core goes through the shared document
    # and its projection).
    session.stateVM.addWatch("total")
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.watchRows() == @["total=10"]
    session.store.moveTo(11, 2)
    loader.loadStop()
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsApplied
    check session.store.locals.locals.val.len == 1
    check session.store.watchRows() == @["total=11"]
    check mock.findLast("ct/load-locals")["watchExpressions"] == %*["total"]

  test "following session: a watch added and answered is still shown after a move":
    # The web renderer's shape: `ui_js` builds a `DebuggerSession` whose stop
    # loader follows the store (`slmFollow`).
    let mock = newMockBackendService(autoRespond = true)
    let s = newDebuggerSession(mock.answeringFromTheRequest())
    s.attach(localFolderTrace("/tmp/trace"))
    s.store.moveTo(20, 1)
    drainPlatformCallbacks()
    s.session.stateVM.addWatch("total")
    drainPlatformCallbacks()
    check s.store.watchRows() == @["total=20"]
    mock.clearReceivedCommands()
    s.store.moveTo(21, 2)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    check s.store.watchRows() == @["total=21"]
    # A second move, and a move back to the first stop, keep it too.
    s.store.moveTo(22, 3)
    drainPlatformCallbacks()
    check s.store.watchRows() == @["total=22"]
    s.store.moveTo(20, 1)
    drainPlatformCallbacks()
    check s.store.watchRows() == @["total=20"]
    s.dispose()

  test "after the session-load process list, a watch is still shown after a move":
    # Every launch is answered with an unsolicited `ct/listProcesses`, a
    # single-trace one too (`dap_server.rs::dispatch_session_load_event`,
    # over `wrap_single_trace_as_session`), and the renderer hands it to
    # `applyListProcessesResponse` (`ui_js`'s `subscribeListProcesses`). The
    # views, the watch input and the collaboration projection hold the
    # StateVM the session was built with, so that is the one the watch is
    # added to here.
    let mock = newMockBackendService(autoRespond = true)
    let s = newDebuggerSession(mock.answeringFromTheRequest())
    s.attach(localFolderTrace("/tmp/trace"))
    let shown = s.session.stateVM
    check not shown.isNil
    s.session.applyListProcessesResponse(%*{"processes": [{
      "recordingId": "main", "role": "", "displayName": "trace",
      "defaultThreadPrefix": "", "threadCount": 1, "threadIds": [1]}]})
    s.store.moveTo(40, 1)
    drainPlatformCallbacks()
    shown.addWatch("total")
    drainPlatformCallbacks()
    check s.store.watchRows() == @["total=40"]
    s.store.moveTo(41, 2)
    drainPlatformCallbacks()
    check mock.findLast("ct/load-locals")["watchExpressions"] == %*["total"]
    check s.store.watchRows() == @["total=41"]
    s.dispose()

  test "a stop where the watch no longer resolves still clears its old value":
    # The rule `writeLocalsResponse` documents, which a fix for #855 must not
    # undo: an answer that carries no row for a watch is not papered over
    # with the previous stop's value.
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.stateVM.addWatch("total")
    let loader = createStopLoader(session)
    session.store.moveTo(30, 1)
    mock.expect("ct/load-locals", %*{"success": true, "body": {"locals": [
      {"expression": "total", "value": {"kind": 7, "i": "5", "isWatch": true,
                                        "typ": {"kind": 7, "langType": "int"}}}]}})
    loader.loadStop()
    drainPlatformCallbacks()
    check session.store.watchRows() == @["total=5"]
    session.store.moveTo(31, 2)
    mock.expect("ct/load-locals", localsAnswer("x"))
    loader.loadStop()
    drainPlatformCallbacks()
    check loader.status[spLocals].val == plsApplied
    check mock.findLast("ct/load-locals")["watchExpressions"] == %*["total"]
    check session.store.watchRows().len == 0

suite "HSF-S1: the call-stack fallback (PLAT-47)":

  test "asked only when the recording has no call trace":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(3, 1)
    mock.expect("stackTrace", %*{"success": true, "body": {"stackFrames": [
      {"name": "evaluate"}, {"name": "main"}]}})
    let loader = createStopLoader(session, {spCallStackFallback})
    loader.loadStop()
    drainPlatformCallbacks()
    check mock.sent("stackTrace") == 1
    check session.calltraceVM.fallbackStack.val == @["evaluate", "main"]
    # A call trace arrives at the same stop: the fallback is cleared, with no
    # second request.
    session.store.updateCalltraceSection(
      @[makeCallLine("main", 0, 3'u64)], 0'i64, 1'u64)
    loader.loadStop()
    drainPlatformCallbacks()
    check mock.sent("stackTrace") == 1
    check session.calltraceVM.fallbackStack.val.len == 0

suite "HSF-S1: DebuggerSession runs the stop loader":

  test "slmFollow: one stop sends exactly one ct/load-locals, by itself":
    let mock = newMockBackendService(autoRespond = true)
    let s = newDebuggerSession(mock.toBackendService())
    s.attach(localFolderTrace("/tmp/trace"))
    mock.clearReceivedCommands()
    s.store.moveTo(42, 6)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    s.store.moveTo(43, 7)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 2
    s.dispose()

  test "slmHostDriven: nothing is sent until the host asks":
    let mock = newMockBackendService(autoRespond = true)
    let s = newDebuggerSession(mock.toBackendService(),
                               stopLoading = slmHostDriven)
    s.attach(localFolderTrace("/tmp/trace"))
    mock.clearReceivedCommands()
    s.store.moveTo(42, 6)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 0
    s.stops.loadStop()
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 1
    s.dispose()

  test "a disposed session's loader stops following":
    let mock = newMockBackendService(autoRespond = true)
    let s = newDebuggerSession(mock.toBackendService())
    s.attach(localFolderTrace("/tmp/trace"))
    let store = s.store
    s.dispose()
    mock.clearReceivedCommands()
    store.moveTo(50, 1)
    drainPlatformCallbacks()
    check mock.sent("ct/load-locals") == 0

proc flowUpdate(mode: string; line: int): JsonNode =
  ## A `ct/updated-flow` payload with one step at `line`, naming the query it
  ## answers as the engine does (`FlowUpdate.mode`).
  %*{"mode": mode, "error": false, "finished": true,
     "location": {"path": "/src/main.py", "line": line, "rrTicks": 1},
     "viewUpdates": [{
       "location": {"path": "/src/main.py", "line": line},
       "loops": [],
       "steps": [{"position": line, "stepCount": 1, "exprOrder": ["x"],
                  "beforeValues": {},
                  "afterValues": {"x": {"kind": 0, "i": "1",
                                        "typ": {"langType": "int"}}}}]}]}

proc diffRequests(mock: MockBackendService): int =
  for c in mock.receivedCommands:
    if c.command == "ct/load-flow" and c.args{"flowMode"}.getStr("") == "diff":
      inc result

suite "HSF-D4: the trace diff's flow":

  test "a diff session asks for the diff flow once, whatever the stops":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.flowVM.diffSession.val = true
    let loader = createStopLoader(session)
    # `FlowVM`'s own call-flow effect sends `ct/load-flow` on every move too,
    # and the mock answers by command, in order: queue a diff answer for each
    # request either sender can make. A diff answer to the call request is
    # routed to the diff signals by its `mode`, so it cannot fake the count.
    for _ in 1 .. 8:
      mock.expect("ct/load-flow", %*{"success": true,
                                      "body": flowUpdate("diff", 4)})
    for i in 1 .. 3:
      session.store.moveTo(uint64(i), i)
      loader.loadStop()
      drainPlatformCallbacks()
    check mock.diffRequests() == 1
    check loader.status[spDiffFlow].val == plsApplied
    check session.flowVM.diffSteps.val.len == 1
    check session.flowVM.diffLoadingState.val == lsIdle

  test "a session without a diff never asks for one":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let loader = createStopLoader(session)
    for i in 1 .. 3:
      session.store.moveTo(uint64(i), i)
      loader.loadStop()
    drainPlatformCallbacks()
    check mock.diffRequests() == 0
    check loader.status[spDiffFlow].val == plsNone

  test "a following loader asks when the host marks the session a diff":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(3, 3)
    let loader = createStopLoader(session)
    loader.follow()
    drainPlatformCallbacks()
    check mock.diffRequests() == 0
    session.flowVM.diffSession.val = true
    drainPlatformCallbacks()
    check mock.diffRequests() == 1

  test "a diff answer on the event never replaces the call window":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    let flow = session.flowVM
    mock.emitEvent(%*{"kind": UpdatedFlowCommandName,
                      "data": flowUpdate("call", 7)})
    check flow.steps.val.len == 1
    let callWindow = flow.steps.val
    mock.emitEvent(%*{"kind": UpdatedFlowCommandName,
                      "data": flowUpdate("diff", 12)})
    check flow.steps.val == callWindow
    check flow.diffSteps.val.len == 1
    check flow.diffSteps.val[0].location.endsWith(":12")

  test "an update without a mode (an older engine) is a call flow":
    check not isDiffFlowUpdate(%*{"viewUpdates": []})
    check isDiffFlowUpdate(%*{"mode": "diff"})
    check not isDiffFlowUpdate(%*{"mode": "call"})

suite "BackendService response envelopes":

  test "whole responses and bare bodies read the same":
    check responseSucceeded(%*{"success": true, "body": {"a": 1}})
    check not responseSucceeded(%*{"success": false, "message": "no"})
    check responseSucceeded(%*{"a": 1})
    check not responseSucceeded(newJNull())
    check responseBody(%*{"success": true, "body": {"a": 1}}) == %*{"a": 1}
    check responseBody(%*{"a": 1}) == %*{"a": 1}
    check responseBody(%*{"success": true}) == newJObject()
    check responseBody(newJNull()) == newJObject()

proc cutLocal(name: string; held, total: int): JsonNode =
  ## A `ct/load-locals` answer whose one local is a sequence the budget cut
  ## to its first `held` of `total` elements (`elementsTotal`).
  var elements = newJArray()
  for i in 0 ..< held:
    elements.add %*{"kind": 7, "i": $i, "typ": {"langType": "int"}}
  %*{"success": true, "body": {"locals": [{"expression": name, "value": {
    "kind": 0, "elements": elements, "elementsTotal": total,
    "typ": {"kind": 0, "langType": "seq[int]"}}}]}}

proc elementsAnswer(start, n: int; more: bool): JsonNode =
  var elements = newJArray()
  for i in start ..< start + n:
    elements.add %*{"kind": 7, "i": $i, "typ": {"langType": "int"}}
  %*{"success": true, "body": {"elements": elements, "startIndex": start,
                                "total": 120, "more": more}}

suite "V1 / Load More: the State pane's next elements":

  test "a cut collection says so, and Load More appends the next slice":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(10, 2)
    mock.expect("ct/load-locals", cutLocal("xs", 50, 120))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    let xs = session.store.locals.locals.val[0]
    check xs.moreElements
    check xs.elementsTotal == 120
    check xs.children.len == 50

    mock.clearReceivedCommands()
    mock.expect("ct/load-value-elements", elementsAnswer(50, 50, true))
    session.stateVM.loadMore("xs")
    check "xs" in session.stateVM.loadingMore.val
    session.stateVM.loadMore("xs")             # in flight: not asked twice
    check mock.sent("ct/load-value-elements") == 1
    let args = mock.findCommand("ct/load-value-elements").get.args
    check args["expression"].getStr == "xs"
    check args["startIndex"].getInt == 50
    check args["count"].getInt == LoadMoreCount
    check args["rrTicks"].getInt == 10
    drainPlatformCallbacks()
    let grown = session.store.locals.locals.val[0]
    check grown.children.len == 100
    check grown.children[50].name == "[50]"
    check grown.moreElements
    check "xs" notin session.stateVM.loadingMore.val

    mock.expect("ct/load-value-elements", elementsAnswer(100, 20, false))
    session.stateVM.loadMore("xs")
    drainPlatformCallbacks()
    let whole = session.store.locals.locals.val[0]
    check whole.children.len == 120
    check not whole.moreElements

  test "Load More adds the rows the measured pane shows, plus the lead buffer":
    # Viewport-Driven-Loading V2, "Value children": the count is the expanded
    # node's visible region, never a fixed number; unmeasured, the default.
    check loadMoreCountFor(Viewport()) == LoadMoreCount
    check loadMoreCountFor(Viewport(rows: 12)) == 12 + LeadRows
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(14, 2)
    mock.expect("ct/load-locals", cutLocal("xs", 50, 120))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    session.stateVM.setViewport(Viewport(rows: 12))
    mock.clearReceivedCommands()
    mock.expect("ct/load-value-elements", elementsAnswer(50, 32, true))
    session.stateVM.loadMore("xs")
    let args = mock.findCommand("ct/load-value-elements").get.args
    check args["startIndex"].getInt == 50
    check args["count"].getInt == 12 + LeadRows

  test "a row with nothing more asks nothing":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(11, 2)
    mock.expect("ct/load-locals", localsAnswer("x"))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    mock.clearReceivedCommands()
    session.stateVM.loadMore("x")
    session.stateVM.loadMore("nope")
    check mock.sent("ct/load-value-elements") == 0

  test "an answer about a stop the debugger has left is dropped":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(12, 2)
    mock.expect("ct/load-locals", cutLocal("xs", 50, 120))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    mock.expect("ct/load-value-elements", elementsAnswer(50, 50, true))
    session.stateVM.loadMore("xs")
    session.store.moveTo(13, 3)                # moved before the answer
    drainPlatformCallbacks()
    check session.stateVM.loadingMore.val.len == 0
    if session.store.locals.locals.val.len > 0 and
       session.store.locals.locals.val[0].name == "xs":
      check session.store.locals.locals.val[0].children.len <= 50

  test "a move frees the row at once, before the late answer":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(12, 2)
    mock.expect("ct/load-locals", cutLocal("xs", 50, 120))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    mock.expect("ct/load-value-elements", elementsAnswer(50, 50, true))
    session.stateVM.loadMore("xs")
    check "xs" in session.stateVM.loadingMore.val
    session.store.moveTo(13, 3)
    check session.stateVM.loadingMore.val.len == 0
    drainPlatformCallbacks()

  test "a request that cannot be sent leaves the row free to ask again":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(12, 2)
    mock.expect("ct/load-locals", cutLocal("xs", 50, 120))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    let inner = session.store.backend.sendProc
    session.store.backend.sendProc =
      proc(command: string; args: JsonNode): BackendFuture[JsonNode] =
        raise newException(ValueError, "the replay server is gone")
    session.stateVM.loadMore("xs")
    check session.stateVM.loadingMore.val.len == 0
    session.store.backend.sendProc = inner
    mock.expect("ct/load-value-elements", elementsAnswer(50, 50, true))
    session.stateVM.loadMore("xs")
    drainPlatformCallbacks()
    check session.store.locals.locals.val[0].children.len == 100

  test "an answer after the pane is disposed changes nothing":
    let mock = newMockBackendService(autoRespond = true)
    let session = newLoaderSession(mock)
    session.store.moveTo(12, 2)
    mock.expect("ct/load-locals", cutLocal("xs", 50, 120))
    let loader = createStopLoader(session)
    loader.loadStop()
    drainPlatformCallbacks()
    mock.expect("ct/load-value-elements", elementsAnswer(50, 50, true))
    session.stateVM.loadMore("xs")
    session.stateVM.dispose()
    drainPlatformCallbacks()
    check session.store.locals.locals.val[0].children.len == 50
