## viewmodel/headless_session.nim
##
## HeadlessDebugSession — high-level API for automated testing of the
## ViewModel layer with a real replay-server backend.
##
## Provides actions that mirror what a GUI user does (step, continue,
## inspect locals, read calltrace, etc.) but executed programmatically
## with synchronous blocking semantics.
##
## Architecture:
##   HeadlessDebugSession
##     ├── DapStdioBackend  (spawns replay-server, speaks DAP over pipes)
##     ├── SessionViewModel (all 10 VMs + shared ReplayDataStore)
##     └── High-level action methods
##
## Usage:
##   let session = newHeadlessDebugSession("/path/to/trace", replayServerBin)
##   defer: session.close()
##   echo session.getCurrentFile()
##   session.stepForward()
##   echo session.getLocals()
##
## Compile with ``nim c`` (native-only — depends on stdio_backend).

when defined(js):
  {.error: "headless_session.nim is native-only".}

# `strutils` went out with the parsing that moved to
# `store/replay_data_store.eventLogRowFromJson`: the inline wire decode this
# module used to carry was its last user here.
import std/[json, monotimes, options, asyncdispatch, osproc, os, streams, strutils, tables, times]

import isonim/core/[signals, computation, async_compat]

import backend/[backend_service, stdio_backend]
export stdio_backend.DapReadBound, stdio_backend.DapStalledError,
       stdio_backend.DapInterruptedError, stdio_backend.DapLaunchRefusedError,
       stdio_backend.DapRequestRefusedError
import store/[replay_data_store, types, locals_answer]
export locals_answer
# The one wording of a refused sweep, for every host that runs one through
# `runTracepoints` (the terminal, GPUI, the menus' "Run All Tracepoints").
export replay_data_store.TracepointRunRefused,
       replay_data_store.tracepointRefusalText
# PLAT-2's value-presentation pipeline. `json_adapter` is qualified at its call
# sites because `toPValue` also exists on the `Value` side of the bridge, and a
# reader of `headless_session` has to be able to tell which one is meant — this
# module is precisely the one that cannot see the other.
import ../../common/value_presentation
from ../../common/lang import toLangFromFilename, langWireName
import ../../common/value_presentation/json_adapter
from ../../common/value_visualisers import inProgramVisualiser,
  InProgramVisualiserFunction
import session_vm
import app/app_vm
import sdk/[debugger_session, trace_source, breakpoints]
import viewmodels/[state_vm, calltrace_vm, scratchpad_vm, event_log_vm,
                  flow_vm, origin_chain_types]

type
  EngineStalledAfterOpenError* = object of DapStalledError
    ## The engine went quiet AFTER it opened the recording: it reached its
    ## first stop, then sent nothing for a whole budget on a later request
    ## (the requests the session sends as it is built, the first pane loads).
    ##
    ## A SUBTYPE, so every `except DapStalledError` still catches it, and
    ## distinct, because it calls for a different remedy than a stall before
    ## the first stop: the engine READ this recording, so re-recording it
    ## cannot help (codetracer-pm `spec/CLI/ct/ui-selection.md` §8b).
    ## `newHeadlessDebugSession` raises it for a stall after the first
    ## `stopped`; the terminal's `tui_session` for one in the requests it
    ## sends after that.

type
  HeadlessDebugSession* = ref object
    ## Owns a replay-server process and the full ViewModel layer.
    ## Provides synchronous action methods for integration testing.
    ##
    ## Since the Embed SDK facade landed, the ViewModel graph and the session
    ## lifecycle are NOT built here: they come from `sdk.DebuggerSession`, and
    ## this type is the native, process-spawning *host* around it. What stays
    ## here is what the SDK cannot own — spawning `replay-server`, and the
    ## blocking `waitForEvent` pump that `BackendService` deliberately does
    ## not expose.
    backend*: DapStdioBackend
      ## The DAP stdio transport to the replay-server child process.
    sdk*: DebuggerSession
      ## The Embed SDK session this harness hosts. Owns the ViewModel graph,
      ## the lifecycle phase and the navigation history.
    app*: AppViewModel
      ## The app-level ViewModel graph. Alias for `sdk.app`, kept as a field
      ## so the 25 suites that read it are untouched.
    session*: SessionViewModel
      ## Convenience alias for app.session (all panel VMs + shared store).
    tracePath*: string
      ## Filesystem path to the trace folder being replayed.
    replayServerBin*: string
      ## Path to the replay-server binary.
    lastCompleteMoveEvent*: JsonNode
      ## Latest raw ``ct/complete-move`` event observed by the session.
    lastSweepId: int
      ## The id the last ``runTracepoints`` sweep was sent with (its
      ## request's ``session.id``, which the engine echoes back as the
      ## answer's ``sessionId``). Each sweep takes the next one, so a late
      ## answer to an earlier sweep can be told from this one's.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc drain() =
  ## Drain the async event loop so that synchronously-completed futures
  ## fire their callbacks (needed because the store uses asyncdispatch
  ## futures internally).
  try:
    poll(0)
  except ValueError:
    # "No handles or timers registered" — nothing to drain.
    discard
  drainPlatformCallbacks()

proc settle*(s: HeadlessDebugSession) =
  ## Let the requests the session's ViewModels sent apply their answers. The
  ## stdio backend answers each request as it is sent, and the ViewModel's
  ## continuation runs on the next turn of the event loop — this one. A host
  ## that reported a viewport (`setViewport`) reads the window it asked for
  ## after this.
  drain()

proc pumpCallbacks*() =
  ## Apply the answers to requests a ViewModel sent on its own (a viewport's
  ## window): the native backend answers synchronously, and the callbacks
  ## that apply each answer run here.
  drain()

proc updatePositionFromCompleteMove(session: HeadlessDebugSession;
                                    completeMoveEvent: JsonNode) =
  ## Extract the debugger position from a ``ct/complete-move`` event
  ## and push it into the store's reactive signals.
  ##
  ## The ``ct/complete-move`` event body is a ``MoveState`` JSON object
  ## with ``location.path``, ``location.line``, ``location.rrTicks``, etc.
  ## See ``src/db-backend/src/task.rs`` for the Rust definition.
  session.lastCompleteMoveEvent = completeMoveEvent
  let body = completeMoveEvent.getOrDefault("body")
  if body.isNil:
    return
  session.session.store.applyCompleteMove(body)
  # Tell the SDK session where the move landed. The SDK cannot observe this
  # itself on the stdio transport — the position arrives on an event this
  # harness pumps — so the host reports it rather than the session guessing.
  if not session.sdk.isNil:
    session.sdk.recordPosition("move")
  drain()

proc consumeCompleteMoveEvent(session: HeadlessDebugSession) =
  ## Wait for a ``ct/complete-move`` event from the backend and update
  ## the store.  This is the event that carries the actual debugger
  ## position after any navigation command (step, continue, etc.).
  ##
  ## The server may send both ``stopped`` and ``ct/complete-move`` events
  ## after a navigation command.  We consume both, but only use the
  ## ``ct/complete-move`` for position data.
  let completeMove = session.backend.waitForEvent("ct/complete-move")
  session.backend.deliverPendingEvents()
  session.updatePositionFromCompleteMove(completeMove)

proc consumeNextCompleteMove*(session: HeadlessDebugSession) =
  ## Public wrapper used by collaboration harnesses that route a debugger
  ## command through BackendCommandAuthority. The command has already been sent
  ## to replay-server; this consumes the resulting stop/move events and mirrors
  ## the real backend position into the ViewModel store.
  discard session.backend.waitForEvent("stopped")
  session.consumeCompleteMoveEvent()

# ---------------------------------------------------------------------------
# Construction
# ---------------------------------------------------------------------------

proc adoptHandshake(backend: DapStdioBackend; tracePath, replayServerBin: string;
                    initResp, completeMoveEvent: JsonNode): HeadlessDebugSession =
  ## Steps 6 and on of the open, once the handshake reached the first stop:
  ## the ViewModel layer over the channel, the position pushed from the first
  ## `ct/complete-move`. Shared by the blocking open
  ## (`newHeadlessDebugSession`) and the one a host drives from its own loop
  ## (`OpeningDebugSession`), so the two cannot build different sessions.
  # 6. Create the ViewModel layer through the Embed SDK session, with the
  #    stdio backend injected as the BackendService (spec §3.1 — the
  #    transport is injectable, so the same lifecycle code serves the mock,
  #    a worker and this spawned process).
  #
  #    `attach` rather than `launch`: steps 2-5 above already performed the
  #    DAP handshake on the raw channel, because they need the blocking
  #    `waitForEvent` that `BackendService.onEvent` does not provide.
  let backendService = backend.toBackendService()
  # HOST-DRIVEN STOP LOADING: the terminal's and GPUI's loops decide when a
  # stop has settled and then call `native_host.loadStopPanes`, which runs
  # the SDK's stop loader (`sdk/stop_loader`) — the same sender and decoder
  # the web uses, driven by this host's clock instead of by an effect. The
  # loader claims the locals, so `StateVM`'s own request stands down.
  let sdkSession = newDebuggerSession(backendService,
                                      stopLoading = slmHostDriven)
  # The locals are asked for in the language of the file the debugger is
  # stopped in.
  let store = sdkSession.session.store
  store.sourceLanguageOf = proc(file: string): string =
    langWireName(toLangFromFilename(file))
  # The engine's capabilities the panes read (the reverse steps; PLAT-60,
  # whether a step can go by instruction), from the `initialize` answer.
  store.applyDapCapabilities(initResp{"body"})
  sdkSession.attach(localFolderTrace(tracePath))

  result = HeadlessDebugSession(
    backend: backend,
    sdk: sdkSession,
    app: sdkSession.app,
    session: sdkSession.session,
    tracePath: tracePath,
    replayServerBin: replayServerBin,
  )

  # PLAT-47: the native front-ends show the call STACK when a recording has
  # no call trace; the GUI has no such pane, so only this host opens it.
  sdkSession.stops.setPaneOpen(spCallStackFallback, true)

  # Push initial position into the store from the ct/complete-move event.
  # The raw startup handshake preceded subscriber registration. Apply its
  # events after initialize defaults/attach, before publishing the session.
  backend.deliverPendingEvents()
  result.updatePositionFromCompleteMove(completeMoveEvent)

proc newHeadlessDebugSession*(
    tracePath: string;
    replayServerBin: string;
    handshake: DapReadBound = DapReadBound(interruptFd: -1)
  ): HeadlessDebugSession =
  ## Create a headless debug session.
  ##
  ## Steps:
  ## 1. Spawn replay-server as a child process.
  ## 2. Perform the DAP initialization handshake.
  ## 3. Send the ``launch`` command with the trace folder.
  ## 4. Wait for the initial ``stopped`` event.
  ## 5. Create the full SessionViewModel wired to the stdio backend.
  ##
  ## Raises on failure (process spawn, handshake timeout, etc.).
  ##
  ## ``handshake`` is CTUI-14's ``DapReadBound``, and it applies to steps 2-5
  ## and then STAYS ON the backend for the rest of the session.  The default is
  ## the zero value — unbounded, exactly what every caller had before — and
  ## both native front-ends pass one through
  ## `src/frontend/host/native_host.openLocalTrace`: the terminal because
  ## it holds a terminal it would otherwise never give back, and the GPUI
  ## window (`gpui/host/gpui_host.openGpuiTrace`) because without it a silent
  ## engine left the process blocked for ever with nothing on stdout or
  ## stderr.  The GPUI window then takes the clock off again
  ## (`gpui_host.liftOpenBound`) when it starts taking input; the terminal
  ## keeps it.  ``stdio_backend.nim``'s header has the reproduction.

  # 1. Spawn
  let backend = startReplayServer(replayServerBin, bound = handshake)
  var reachedFirstStop = false

  # THE CHILD IS REAPED ON EVERY FAILING PATH, not only on the two the code
  # below already named. CTUI-14 made that matter: with a `DapReadBound`
  # installed a stalled handshake now RAISES where it used to hang, and the
  # raise used to leave `replay-server` running with nobody holding it — one
  # orphan per refused trace, which is exactly what
  # `tests/real_terminal/test_real_no_orphans.nim` counts. The two explicit
  # `backend.close()` calls inside stay where they are: they close a session
  # that answered and REFUSED, which is a different fact from one that broke.
  try:
    # 2. DAP initialization handshake
    let initResp = backend.sendDapRequest("initialize", %*{
      "clientID": "headless-test",
      "adapterID": "codetracer",
      "supportsProgressReporting": false,
    })
    if not initResp.getOrDefault("success").getBool(false):
      backend.close()
      raise newException(IOError,
        "DAP initialize failed: " & $initResp)

    # Wait for the "initialized" event that the server sends after
    # processing the initialize request.
    let initializedEvent = backend.waitForEvent("initialized")
    discard initializedEvent  # we just need to consume it

    # 3. Configuration done mirrors the GUI startup order.
    let configResp = backend.sendDapRequest("configurationDone")
    discard configResp

    # 4. Launch with the trace folder
    # The Rust backend deserializes ``traceFolder`` (camelCase) via serde
    # rename.
    let launchResp = backend.sendDapRequest("launch", %*{
      "traceFolder": tracePath,
    })
    if not launchResp.getOrDefault("success").getBool(false):
      backend.close()
      raise newException(IOError,
        "DAP launch failed: " & $launchResp)

    # 5. Wait for the initial stopped event and ct/complete-move.
    # The server sends a standard DAP "stopped" event plus a CT-specific
    # "ct/complete-move" event that carries the actual source location.
    #
    # `waitForEventOrRefusal`, NOT `waitForEvent`. The `launch` response above
    # is answered `success: true` before `replay-server` opens anything, so a
    # recording it turns out to be unable to read is reported afterwards, as a
    # `ct/notification` of kind `Error`. `waitForEvent` buffered that
    # notification and kept waiting for a `stopped` that was never coming, so
    # the open ended on the handshake clock and was reported as a stalled
    # engine — the engine had said why, in a sentence naming the container
    # version it found, the version it requires and the re-record remedy, and
    # the front-end threw it away. See `DapLaunchRefusedError`.
    discard backend.waitForEventOrRefusal("stopped")
    # THE ENGINE HAS READ THE RECORDING. A stall from here on is a stall after
    # the open (`EngineStalledAfterOpenError`): the session's first requests
    # (the flow window for this stop, sent as the first position is applied)
    # are answered by an engine that opened the recording.
    reachedFirstStop = true

    # 6. The ViewModel layer, over the channel the handshake opened.
    result = adoptHandshake(backend, tracePath, replayServerBin, initResp,
                            backend.waitForEvent("ct/complete-move"))
  except CatchableError as e:
    try:
      backend.close()
    except CatchableError:
      # A child that cannot be closed is not a reason to lose the diagnosis of
      # why the handshake failed, which is what re-raising from here would do.
      discard
    if reachedFirstStop and e of DapStalledError and
       not (e of EngineStalledAfterOpenError):
      raise newException(EngineStalledAfterOpenError, e.msg, e)
    raise

# ---------------------------------------------------------------------------
# The same open, driven from a host's own loop
# ---------------------------------------------------------------------------

type
  OpenStep = enum
    osInitialize         ## `initialize` sent; its answer and `initialized` owed
    osConfigurationDone  ## `configurationDone` sent
    osLaunch             ## `launch` sent
    osFirstStop          ## launched; the first `stopped` owed
    osFirstMove          ## stopped; the first `ct/complete-move` owed
    osOpened             ## the first stop's position is known

  OpeningDebugSession* = ref object
    ## `newHeadlessDebugSession`'s handshake, one step at a time, for a host
    ## whose loop must keep answering while the engine reads a recording
    ## (seconds on a large one, more on a loaded host): `beginOpening` sends
    ## the first request and returns, `advanceOpening` reads only what the
    ## engine has already written and sends the next request when the last is
    ## answered, and `finishOpening` builds the session once the first stop
    ## is known. The same requests, in the same order, with the same refusals
    ## and the same clock: the stall budget is `bound.timeoutMs` of silence
    ## (stdout and, with `progressCapMs`, stderr), as a blocking read's is.
    backend*: DapStdioBackend
    tracePath: string
    replayServerBin: string
    step: OpenStep
    awaiting: int
      ## The `seq` of the request whose answer the step waits for.
    initResp: JsonNode
    initialized: bool
    firstStop: bool
    completeMove: JsonNode
    heardAt: MonoTime
    startedAt: MonoTime
    heard: int

proc reachedFirstStop*(o: OpeningDebugSession): bool =
  ## The engine has read the recording: a stall from here on is a stall
  ## after the open (`EngineStalledAfterOpenError`).
  o.step >= osFirstMove

proc opened*(o: OpeningDebugSession): bool = o.step == osOpened

proc sendStep(o: OpeningDebugSession; command: string; args: JsonNode) =
  o.awaiting = o.backend.sendDapRequestNoResponse(command, args)

proc beginOpening*(tracePath, replayServerBin: string;
                   bound: DapReadBound = DapReadBound(interruptFd: -1)
                  ): OpeningDebugSession =
  ## Spawn `replay-server` and send `initialize`, without waiting for it.
  let backend = startReplayServer(replayServerBin, bound = bound)
  result = OpeningDebugSession(backend: backend, tracePath: tracePath,
                               replayServerBin: replayServerBin,
                               heardAt: getMonoTime(),
                               startedAt: getMonoTime(),
                               heard: backend.stderrBytes())
  try:
    result.sendStep("initialize", %*{
      "clientID": "headless-test",
      "adapterID": "codetracer",
      "supportsProgressReporting": false,
    })
  except CatchableError:
    backend.close()
    raise

proc abortOpening*(o: OpeningDebugSession) =
  ## Give the open up (the user cancelled it): the child is ended.
  if o.isNil or o.backend.isNil:
    return
  try:
    o.backend.close()
  except CatchableError:
    discard

proc take(o: OpeningDebugSession; msg: JsonNode) =
  ## One message of the handshake: the answer the step waits for moves it on
  ## (sending the next request); every event is queued and owed to the
  ## subscribers, as the blocking open queues it.
  let kind = msg.getOrDefault("type").getStr("")
  if kind == "event":
    let name = msg.getOrDefault("event").getStr("")
    o.backend.undelivered.add(msg)
    if name == "initialized" and not o.initialized:
      o.initialized = true
    elif name == "stopped" and o.step == osFirstStop:
      o.firstStop = true
    elif name == "ct/complete-move" and o.step == osFirstMove and
         o.completeMove.isNil:
      o.completeMove = msg
    else:
      o.backend.eventQueue.add(msg)
      if o.step in {osLaunch, osFirstStop}:
        let refusal = launchRefusalText(msg)
        if refusal.len > 0:
          raise newException(DapLaunchRefusedError, refusal)
  elif kind == "response" and
       msg.getOrDefault("request_seq").getInt(-1) == o.awaiting:
    let ok = msg.getOrDefault("success").getBool(false)
    case o.step
    of osInitialize:
      if not ok:
        raise newException(IOError, "DAP initialize failed: " & $msg)
      o.initResp = msg
    of osConfigurationDone:
      o.sendStep("launch", %*{"traceFolder": o.tracePath})
      o.step = osLaunch
    of osLaunch:
      if not ok:
        raise newException(IOError, "DAP launch failed: " & $msg)
      o.step = osFirstStop
    else: discard
  # The steps that wait for more than one message.
  if o.step == osInitialize and not o.initResp.isNil and o.initialized:
    o.sendStep("configurationDone", newJObject())
    o.step = osConfigurationDone
  if o.step == osFirstStop and o.firstStop:
    o.step = osFirstMove
  if o.step == osFirstMove and not o.completeMove.isNil:
    o.step = osOpened

proc advanceOpening*(o: OpeningDebugSession): bool =
  ## Read whatever the engine has already written — never waiting for a
  ## message to start — and move the handshake on. True once the first stop
  ## is known (`finishOpening`). Raises what the blocking open raises:
  ## `DapLaunchRefusedError` for a recording the engine refused,
  ## `DapStalledError` after `bound.timeoutMs` of silence
  ## (`EngineStalledAfterOpenError` once the first stop was reached),
  ## `IOError` for an engine that exited or refused the handshake — with
  ## the child closed.
  if o.step == osOpened:
    return true
  let backend = o.backend
  try:
    while backend.readable():
      let msg = backend.readDapMessage()
      o.heardAt = getMonoTime()
      o.take(msg)
      if o.step == osOpened:
        return true
    let budget = backend.bound.timeoutMs
    if budget > 0:
      let now = getMonoTime()
      let cap = backend.bound.progressCapMs
      if cap > 0:
        # the engine's stderr is progress: the silence starts again
        let said = backend.stderrBytes()
        if said != o.heard:
          o.heard = said
          o.heardAt = now
      let silent = (now - o.heardAt).inMilliseconds
      if silent >= budget or
         (cap > 0 and (now - o.startedAt).inMilliseconds >= cap):
        raise backend.stalledError(budget)
    false
  except CatchableError as e:
    o.abortOpening()
    if o.reachedFirstStop and e of DapStalledError and
       not (e of EngineStalledAfterOpenError):
      raise newException(EngineStalledAfterOpenError, e.msg, e)
    raise

proc finishOpening*(o: OpeningDebugSession): HeadlessDebugSession =
  ## The session, once `advanceOpening` said the first stop is known.
  doAssert o.opened, "finishOpening before the first stop"
  try:
    adoptHandshake(o.backend, o.tracePath, o.replayServerBin, o.initResp,
                   o.completeMove)
  except CatchableError as e:
    o.abortOpening()
    if e of DapStalledError and not (e of EngineStalledAfterOpenError):
      raise newException(EngineStalledAfterOpenError, e.msg, e)
    raise

proc newRefusedDebugSession*(tracePath, replayServerBin,
                             refusal: string): HeadlessDebugSession =
  ## The session of a recording the engine refused to replay: the ViewModel
  ## graph, built as `newHeadlessDebugSession` builds it, over a channel that
  ## is closed from the start (`newRefusedBackend`) — no child, no stop, no
  ## position. What the session can still show is what does not need an
  ## engine, and `engineRefusal` says why the rest is empty.
  let backend = newRefusedBackend(refusal)
  let sdkSession = newDebuggerSession(backend.toBackendService(),
                                      stopLoading = slmHostDriven)
  let store = sdkSession.session.store
  store.sourceLanguageOf = proc(file: string): string =
    langWireName(toLangFromFilename(file))
  sdkSession.attach(localFolderTrace(tracePath))
  backend.close()
  result = HeadlessDebugSession(
    backend: backend,
    sdk: sdkSession,
    app: sdkSession.app,
    session: sdkSession.session,
    tracePath: tracePath,
    replayServerBin: replayServerBin,
  )

proc engineRefusal*(s: HeadlessDebugSession): string =
  ## The engine's sentence when it refused this session's recording; "" for a
  ## session it opened.
  if s.isNil or s.backend.isNil: "" else: s.backend.refusal

# ---------------------------------------------------------------------------
# Stepping actions
# ---------------------------------------------------------------------------

proc stepForward*(s: HeadlessDebugSession) =
  ## Step forward one source line.  Blocks until the backend reports
  ## a new stopped position via ``ct/complete-move``.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest("next", %*{"threadId": 1})
  # The server sends "stopped" + "ct/complete-move" after navigation.
  # We consume both; position comes from ct/complete-move.
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc stepByInstruction*(s: HeadlessDebugSession; command: string;
                        args: JsonNode) =
  ## A step by one machine instruction — `command` (`next`, `stepIn`,
  ## `stepBack`, `ct/reverseStepIn`) with DAP's `granularity:
  ## "instruction"` in `args`, as `LowLevelCodeVM.instructionStepRequest`
  ## builds it for an engine that offers it. Blocks until the move is
  ## reported and applies it, as the line steps do: the stop's instruction
  ## (`StopLocation.frameOffset`, the pc) is what the Low Level Code
  ## listing's execution pointer follows. `sendDapRequest` alone leaves the
  ## move unapplied.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg
  let response = s.backend.sendDapRequest(command, args)
  if not response.getOrDefault("success").getBool(false):
    raise newException(IOError, "the engine refused " & command & " by " &
      "instruction: " & response{"message"}.getStr("no reason given"))
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc stepOverStatement*(s: HeadlessDebugSession) =
  ## M2 — Column-Aware Replay Navigation §M2: step forward by one
  ## /statement/ rather than by one source line.  Sends the DAP
  ## ``next`` request with ``granularity = "statement"`` on the wire
  ## so the replay-server dispatches to the column-aware runner.
  ##
  ## Back-compat: ``stepForward`` (above) keeps sending ``next``
  ## without ``granularity`` and therefore continues to behave as
  ## line-granularity step-over.  Tests that need to verify the
  ## legacy path stays intact use ``stepForward``; tests that need
  ## the new behaviour use ``stepOverStatement``.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest(
    "next",
    %*{"threadId": 1, "granularity": "statement"})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc setActiveSourceView*(s: HeadlessDebugSession; viewPath: string) =
  ## M3 — Column-Aware Replay Navigation §M3: activate the formatted
  ## srcview at ``viewPath``.  When non-empty, subsequent ``stepForward``
  ## / ``stepOverStatement`` calls advance one /formatted/ line (or
  ## statement) per invocation rather than one minified line — the
  ## replay-server's ``next_dap`` runner consults the active view's
  ## sourcemap to project each candidate step.
  ##
  ## Pass an empty string to clear the active view and return the
  ## runner to legacy minified-coordinate behaviour.
  ##
  ## See ``codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org``
  ## §M3 for the DAP wire contract.
  let args = if viewPath.len == 0:
    %*{ "viewPath": newJNull() }
  else:
    %*{ "viewPath": viewPath }
  let resp = s.backend.sendDapRequest("ct/set-active-source-view", args)
  if not resp.getOrDefault("success").getBool(false):
    raise newException(IOError,
      "ct/set-active-source-view failed: " & $resp)

proc installSourceViewForTest*(s: HeadlessDebugSession;
                               recordedPath, formattedViewPath,
                               sourcemapV3Json: string) =
  ## M3 — test-only debug request: install a synthetic Source Map V3
  ## record under ``recordedPath`` so the formatted-view runner has a
  ## real projection to consult.
  ##
  ## Production code path: the recorder writes a srcviews.dat record
  ## that the replay-server discovers at trace-open time via
  ## ``load_source_views``.  The test path uses this hook to inject the
  ## same parsed SourcemapIndex into the cache at runtime — bypassing
  ## the recorder's autoformat step (which requires ``prettier`` on
  ## PATH and would tie the M3 contract to an external toolchain).
  let args = %*{
    "recordedPath": recordedPath,
    "formattedViewPath": formattedViewPath,
    "sourcemapV3Json": sourcemapV3Json,
  }
  let resp = s.backend.sendDapRequest("ct/install-source-view", args)
  if not resp.getOrDefault("success").getBool(false):
    raise newException(IOError,
      "ct/install-source-view failed: " & $resp)

proc stepBackward*(s: HeadlessDebugSession) =
  ## Step backward one source line.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest("stepBack", %*{"threadId": 1})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc stepBackStatement*(s: HeadlessDebugSession) =
  ## M7 — Column-Aware Replay Navigation §M7: time-travel symmetric
  ## counterpart of ``stepOverStatement``.  Step BACKWARD by one
  ## /statement/ rather than by one source line.  Sends the DAP
  ## ``stepBack`` request with ``granularity = "statement"`` on the
  ## wire so the replay-server dispatches to the column-aware reverse
  ## runner.
  ##
  ## Back-compat: ``stepBackward`` (above) keeps sending ``stepBack``
  ## without ``granularity`` and therefore continues to behave as
  ## reverse-line-granularity step-back.  Tests that need to verify
  ## the legacy path stays intact use ``stepBackward``; tests that
  ## need the new behaviour use ``stepBackStatement``.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest(
    "stepBack",
    %*{"threadId": 1, "granularity": "statement"})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc stepIn*(s: HeadlessDebugSession) =
  ## Step into a function call.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest("stepIn", %*{"threadId": 1})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc stepOut*(s: HeadlessDebugSession) =
  ## Step out of the current function.
  var dbg = s.session.store.debugger.val
  dbg.status = dsStepping
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest("stepOut", %*{"threadId": 1})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc continueForward*(s: HeadlessDebugSession) =
  ## Continue execution forward until a breakpoint or end.
  var dbg = s.session.store.debugger.val
  dbg.status = dsRunning
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest("continue", %*{"threadId": 1})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc continueBackward*(s: HeadlessDebugSession) =
  ## Continue execution backward until a breakpoint or start.
  var dbg = s.session.store.debugger.val
  dbg.status = dsRunning
  s.session.store.debugger.val = dbg

  discard s.backend.sendDapRequest("reverseContinue", %*{"threadId": 1})
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

# ---------------------------------------------------------------------------
# Inspection
# ---------------------------------------------------------------------------

proc getLocals*(s: HeadlessDebugSession): seq[Variable] =
  ## Get the current local variables from the StateVM.
  ## This reads the reactive signal — the auto-load effect in StateVM
  ## should have requested locals when the debugger position changed.
  s.session.stateVM.currentVariables.val

proc getCalltraceLines*(s: HeadlessDebugSession): seq[CallLine] =
  ## Get the calltrace lines from the store.
  ##
  ## Reads directly from the store's ``calltrace.lines`` signal rather
  ## than the CalltraceVM's ``visibleLines`` memo.  The VM memo filters
  ## by viewport height (which defaults to 0 in headless mode), so
  ## reading from the store ensures we see all loaded data.
  ##
  ## Use ``getVisibleCalltraceLines`` to test the VM's viewport logic.
  s.session.store.calltrace.lines.val

proc getVisibleCalltraceLines*(s: HeadlessDebugSession): seq[CallLine] =
  ## Get the visible calltrace lines from the CalltraceVM's viewport memo.
  ## Requires a measured viewport
  ## (e.g. ``calltraceVM.setViewport(Viewport(rows: 50))``).
  s.session.calltraceVM.visibleLines.val

proc getCurrentFile*(s: HeadlessDebugSession): string =
  ## Get the current source file path from the debugger state.
  s.session.store.debugger.val.location.file

proc getCurrentLine*(s: HeadlessDebugSession): int =
  ## Get the current source line number from the debugger state.
  s.session.store.debugger.val.location.line

proc getCurrentColumn*(s: HeadlessDebugSession): Option[int] =
  ## M1 — return the 1-indexed column the current step landed on, as
  ## reported by the backend's most recent ``ct/complete-move`` event.
  ##
  ## The DAP-reported column is `Option<i64>` on the wire: ``None`` for
  ## legacy line-only recordings, ``Some(c)`` for column-aware traces
  ## (Python + JavaScript recorders).  We surface the same shape so
  ## tests can distinguish "the trace has no column data" from "the
  ## column is at position 0/1/..".  The store currently keeps only
  ## the line; the column is read straight off the cached complete-move
  ## event to avoid widening every downstream consumer mid-migration.
  if s.lastCompleteMoveEvent.isNil:
    return none(int)
  let body = s.lastCompleteMoveEvent.getOrDefault("body")
  if body.isNil:
    return none(int)
  if not body.hasKey("location"):
    return none(int)
  let loc = body["location"]
  if not loc.hasKey("column") or loc["column"].kind == JNull:
    return none(int)
  some(loc["column"].getInt(0))

proc getCurrentRRTicks*(s: HeadlessDebugSession): uint64 =
  ## Get the current rrTicks position from the debugger state.
  s.session.store.debugger.val.rrTicks

proc getCurrentGeid*(s: HeadlessDebugSession): Option[uint64] =
  ## Get the current visual replay GEID, if the backend reported one.
  s.session.store.currentGeid.val

proc getDebuggerStatus*(s: HeadlessDebugSession): DebuggerStatus =
  ## Get the current debugger status (idle, stepping, running, etc.).
  s.session.store.debugger.val.status

# ---------------------------------------------------------------------------
# `ct/load-locals` value decoding — PLAT-2
#
# The decoder is `store/locals_answer`, shared with every front-end (the stop
# loader applies the same answer on the web); it is re-exported here so the
# suites and hosts that name `variableFromValue` & co. through this module
# keep compiling.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Data loading — send DAP requests and feed responses into the store
# ---------------------------------------------------------------------------

proc fetchLocals*(s: HeadlessDebugSession): LocalsAnswer =
  ## Send ``ct/load-locals`` to the backend and parse the answer, WITHOUT
  ## applying it. The answer carries the stop it was requested at
  ## (``requestedAt``, taken immediately before the request is sent), which
  ## is what ``ReplayDataStore.applyLocalsResponse`` reconciles against the
  ## stop the store is at when the answer is applied — PLAT-29's
  ## asynchronous boundary for the DAP data that feeds the locals and the
  ## inline values. ``requestAndLoadLocals`` is fetch-then-apply; the split is
  ## what lets a host (or a suite) move the debugger between the two and see
  ## the answer dropped rather than drawn beside the wrong stop.
  ##
  ## This closes the data-flow loop that the GUI achieves via event-bus
  ## wiring: request -> response -> store update -> reactive signal change.
  # THE SESSION'S OWN WATCH LIST, not a literal `[]`.
  #
  # This surface exposes `addWatch` / `removeWatch` (below) which write
  # `stateVM.watchExpressions`, and then asked the backend for no watches
  # at all — so a headless or SDK caller could add a watch and never
  # receive an answer to it. Same crossed wiring the GUI had, on a
  # different surface.
  var watches: seq[string] = @[]
  if not s.session.isNil and not s.session.stateVM.isNil:
    watches = s.session.stateVM.watchExpressions.val
  # The language is the stopped-in file's wire name (LRS-1,
  # `sourceLanguageOf`, installed by `newHeadlessDebugSession`): the native
  # replay backend renders values through the named language's printers.
  let args = s.session.store.localsLoadArgs(s.getCurrentRRTicks(), watches)
  let requestedAt = s.session.store.stopStamp()
  let resp = s.backend.sendDapRequest("ct/load-locals", args)
  if responseSucceeded(resp):
    result = localsAnswerOf(responseBody(resp))
  result.requestedAt = requestedAt

proc applyLocals*(s: HeadlessDebugSession; answer: LocalsAnswer): bool =
  ## Apply a fetched answer through the store's reconciliation. `false` when
  ## it was not applied — the fetch failed, or the debugger moved after it
  ## was requested (counted in `store.stops.report`).
  if not answer.ok:
    return false
  if not s.session.store.applyLocalsResponse(answer.rows, answer.requestedAt):
    return false
  s.session.store.locals.loadedForRRTicks.val = s.getCurrentRRTicks()
  if not s.session.stateVM.isNil:
    s.session.stateVM.updateOriginSummaries(answer.origins)
  drain()
  true

proc requestAndLoadLocals*(s: HeadlessDebugSession) =
  ## Send ``ct/load-locals`` to the backend, parse the response, and
  ## feed the resulting Variable sequence into the store — ``fetchLocals``
  ## then ``applyLocals``. Synchronous: the debugger cannot move between the
  ## two here, so the answer is applied; the reconciliation is still the
  ## route it takes, so a host that CAN move in between gets the drop.
  discard s.applyLocals(s.fetchLocals())

proc requestAndLoadCalltrace*(s: HeadlessDebugSession;
                              startIndex: int64 = 0;
                              height: int = 50;
                              depth: int = 20) =
  ## Send ``ct/load-calltrace-section`` to the backend, parse the
  ## response, and feed the resulting CallLine sequence into the store.
  let dbg = s.session.store.debugger.val
  let args = %*{
    "location": {
      "rrTicks": dbg.rrTicks.int64,
      "path": dbg.location.file,
      "line": dbg.location.line,
    },
    "startCallLineIndex": startIndex,
    "height": height,
    "depth": depth,
    "rawIgnorePatterns": "",
    "optimizeCollapse": true,
    "autoCollapsing": false,
    "renderCallLineIndex": 0,
  }
  let resp = s.backend.sendDapRequest("ct/load-calltrace-section", args)
  # The calltrace response also emits an event before the response —
  # drain any interleaved events from the queue.
  discard s.backend.drainEvents()
  if resp.getOrDefault("success").getBool(false):
    # The store's decoder, the one the desktop's calltrace path also ends in
    # (`callLineOf`), so a row reads the same on every front-end.
    if s.session.store.applyCalltraceResponse(resp.getOrDefault("body")) >= 0:
      drain()

# ---------------------------------------------------------------------------
# Navigation — calltrace and event jumps
# ---------------------------------------------------------------------------

proc calltraceJumpByLine*(s: HeadlessDebugSession; callLine: CallLine) =
  ## Go to the call a call-trace row names, as the desktop's double-click on
  ## that row does (`CalltraceVM.doubleClickEntry`). Every front end built on
  ## this session (the TUI, GPUI, the headless app) reaches the call trace's
  ## jump through here.
  ##
  ## The payload is `calltraceJumpArgs`, the one the desktop sends, so it
  ## carries the row's frame identity: `callstackDepth`, and on a native
  ## (rr / MCR) recording the `replayPosition` the replay worker stamped on the
  ## row. The backend refuses a native row without it, because the row's tick
  ## alone does not name the stop it was loaded at (Click-Navigation.md §2.2,
  ## §3.3). This helper used to send `{file, line, rrTicks}` only.
  ##
  ## Waits for the response, then for the `stopped` and `ct/complete-move`
  ## events the move sent before it. A refusal raises `IOError` with the
  ## backend's reason. Before it raises, a `ct/complete-move` sent with the
  ## refusal is applied to the store: the backend reports where the session
  ## is when it had to run the replay to find out that it could not serve the
  ## row.
  let resp = s.backend.sendDapRequest("ct/calltrace-jump",
    calltraceJumpArgs(callLine.location, callLine.rrTicks,
                      callLine.codeGeneration))
  if not resp.getOrDefault("success").getBool(false):
    var reportedMove = false
    for event in s.backend.eventQueue:
      if event.getOrDefault("event").getStr("") == "ct/complete-move":
        reportedMove = true
    if reportedMove:
      s.consumeCompleteMoveEvent()
    raise newException(IOError, "ct/calltrace-jump was refused: " &
      resp.getOrDefault("message").getStr("(no reason given)"))
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

# ---------------------------------------------------------------------------
# Breakpoints
# ---------------------------------------------------------------------------

proc setBreakpoint*(s: HeadlessDebugSession; file: string; line: int;
                    column: int = 0; condition: string = "") =
  ## Send a ``setBreakpoints`` DAP request for a single breakpoint at the
  ## given file and line.  The standard DAP ``setBreakpoints`` command
  ## replaces all breakpoints for the specified source, so calling this
  ## multiple times for the same file will overwrite previous breakpoints
  ## in that file.
  ##
  ## M1 — Column-Aware Replay Navigation: when ``column`` is non-zero the
  ## breakpoint is anchored at ``(line, column)`` and the next ``continue``
  ## stops only at recorded steps whose ``(line, column)`` match exactly.
  ## When ``column`` is ``0`` (the default) the legacy line-only semantics
  ## apply: the next ``continue`` stops at the first recorded step on
  ## ``line``, regardless of column.
  ##
  ## M9 — Column-Aware Conditional Breakpoint: when ``condition`` is
  ## non-empty the replay engine evaluates the expression against the
  ## locals recorded at the candidate stop step and only fires the
  ## breakpoint when the expression yields a truthy value.  Composes
  ## orthogonally with ``column``: both filters apply when both are
  ## set.  ``condition = ""`` (the default) preserves the M1
  ## unconditional behaviour.
  ##
  ## See ``codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org``
  ## §M1 and §M9 for the DAP wire contract.
  var bp = %*{"line": line}
  if column > 0:
    bp["column"] = %column
  if condition.len > 0:
    bp["condition"] = %condition
  let args = %*{
    "source": {
      "path": file,
    },
    "breakpoints": [bp],
  }
  let resp = s.backend.sendDapRequest("setBreakpoints", args)
  if not resp.getOrDefault("success").getBool(false):
    raise newException(IOError,
      "setBreakpoints failed: " & $resp)

proc addColumnTracepoint*(s: HeadlessDebugSession; file: string; line: int;
                           column: int; logMessage: string) =
  ## M10 — register a column-aware DAP *tracepoint* (logpoint) by
  ## sending a ``setBreakpoints`` DAP request whose
  ## ``SourceBreakpoint`` carries a non-empty ``logMessage``.  The
  ## replay engine routes the request to its tracepoint registry
  ## instead of the breakpoint registry: when the next ``continue``
  ## traverses the matched ``(file, line, column)`` step the engine
  ## emits a DAP ``output`` event carrying ``logMessage`` and
  ## continues WITHOUT stopping.
  ##
  ## ``column`` may be ``0`` for the legacy line-only logpoint
  ## behaviour (fires on every step on the line).  ``logMessage``
  ## must be non-empty — a tracepoint with no message is a
  ## breakpoint, so callers should use ``setBreakpoint`` instead.
  ##
  ## See ``codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org``
  ## §M10 for the DAP wire contract.
  doAssert logMessage.len > 0,
    "addColumnTracepoint: logMessage must be non-empty (a logpoint without " &
    "a message is a breakpoint — use setBreakpoint instead)"
  var bp = %*{"line": line, "logMessage": logMessage}
  if column > 0:
    bp["column"] = %column
  let args = %*{
    "source": {
      "path": file,
    },
    "breakpoints": [bp],
  }
  let resp = s.backend.sendDapRequest("setBreakpoints", args)
  if not resp.getOrDefault("success").getBool(false):
    raise newException(IOError,
      "setBreakpoints (logpoint) failed: " & $resp)

proc lastSetTracepointResponse*(s: HeadlessDebugSession;
                                file: string; line: int;
                                column: int;
                                logMessage: string): JsonNode =
  ## M10 — same wire shape as ``addColumnTracepoint`` but returns the
  ## raw DAP response so tests can assert on the bound column the
  ## backend echoes back (mirrors ``lastSetBreakpointsResponse``).
  doAssert logMessage.len > 0
  var bp = %*{"line": line, "logMessage": logMessage}
  if column > 0:
    bp["column"] = %column
  let args = %*{
    "source": {
      "path": file,
    },
    "breakpoints": [bp],
  }
  result = s.backend.sendDapRequest("setBreakpoints", args)

proc drainEvents*(s: HeadlessDebugSession): seq[JsonNode]
  ## Forward: defined with the rest of the event queue below.

proc sendBreakpoints(s: HeadlessDebugSession; path: string;
                     plan: seq[BreakpointSpec]): bool =
  ## `setBreakpoints` for `path` with the planned set (`sdk/breakpoints`, the
  ## planners every front-end shares), and the store's rows for `path`
  ## replaced by what the engine verified (`answeredBreakpoints`). False (and
  ## nothing changed) when the engine refused.
  let resp = s.backend.sendDapRequest("setBreakpoints",
    setBreakpointsArgs(path, plan))
  discard s.drainEvents()
  if not resp.getOrDefault("success").getBool(false):
    return false
  s.session.store.applyVerifiedBreakpoints(path,
    answeredBreakpoints(plan, resp.getOrDefault("body")))
  true

proc armHeldBreakpoints*(s: HeadlessDebugSession; path: string): bool =
  ## Send `path`'s held breakpoints to the engine as they are — the set a
  ## project's point collection put on the list (`point_collection_source
  ## .mergeCollections`) included — so the ones that are enabled STOP the
  ## replay. False when the engine refused.
  s.sendBreakpoints(path, heldBreakpoints(s.session.store, path))

proc heldBreakpoints*(s: HeadlessDebugSession; path: string): seq[BreakpointSpec] =
  ## `path`'s breakpoints as the store holds them, armed and disabled.
  heldBreakpoints(s.session.store, path)

proc toggleBreakpoint*(s: HeadlessDebugSession; path: string;
                       line: int): bool =
  ## Toggle a breakpoint at `path:line` through the engine, and keep the
  ## store's point list equal to what the ENGINE verified.
  ##
  ## **THE ONE PRODUCER OF BREAKPOINT ROWS** (PLAT-40). Every surface that
  ## shows a breakpoint — the terminal's gutter, the GPUI editor's gutter,
  ## the point-list pane on either front-end — reads `store.pointList.rows`,
  ## and this is what writes the breakpoint rows there. Until 2026-09-23 the
  ## terminal kept its own list and GPUI placed a point on its editor without
  ## asking the engine at all, so the two could mark different lines for one
  ## request.
  ##
  ## DAP's `setBreakpoints` REPLACES the source's whole set
  ## (https://microsoft.github.io/debug-adapter-protocol/specification#Requests_SetBreakpoints),
  ## so the request carries every breakpoint held for `path`, with `line`
  ## added or removed — a toggle that sent one line would clear the others on
  ## the engine while the rows still showed them. The rows recorded are the
  ## lines the engine BOUND, which need not be the line asked for. Returns
  ## false (and changes nothing) when the engine refused the request; rows of
  ## other kinds and other files are untouched.
  ##
  ## PLAT-50: a DISABLED breakpoint (`setBreakpointEnabled`) is not sent — the
  ## engine holds only the enabled ones, as the desktop's
  ## `dapSetBreakpoints` sends only `b.enabled` — and its row is kept,
  ## disabled, unless it is the line being toggled (toggling a disabled
  ## breakpoint removes it, as a gutter click does on the desktop). A column
  ## breakpoint on another line keeps its column.
  s.sendBreakpoints(path, plannedToggle(s.heldBreakpoints(path), line))

proc setColumnBreakpoint*(s: HeadlessDebugSession; path: string; line,
                          column: int): bool =
  ## PLAT-50: a breakpoint at `path:line` ANCHORED AT `column`, which replaces
  ## what that column held and is never a toggle
  ## (`plannedAnchored`). The engine stops on it only at a step recorded at
  ## that column. False when the engine refused, or `column` is not a column.
  if column < 1:
    return false
  s.sendBreakpoints(path, plannedAnchored(s.heldBreakpoints(path), line, column))

proc toggleInlineBreakpoint*(s: HeadlessDebugSession; path: string; line, column,
                             lineMaxColumn: int): bool =
  ## Shift+F9 and the context menu's inline entry, at the caret
  ## (Editor-Pane.md § Inline breakpoints).
  s.sendBreakpoints(path, inlineBreakpointPlan(s.heldBreakpoints(path), line,
                                               column, lineMaxColumn))

proc clearBreakpoints*(s: HeadlessDebugSession; path: string): bool =
  ## PLAT-50: delete every breakpoint of `path` — the editor menu's "Delete
  ## breakpoints in file" (and, file by file, "Delete ALL breakpoints"): one
  ## `setBreakpoints` with none, which also drops its disabled rows.
  s.sendBreakpoints(path, @[])

proc setBreakpointEnabled*(s: HeadlessDebugSession; path: string; line: int;
                           enabled: bool): bool =
  ## PLAT-50: enable or disable the breakpoint at `path:line` — the desktop's
  ## gutter right-click. A disabled breakpoint stays on the point list and the
  ## gutter, dimmed, and is NOT sent to the engine, so the replay no longer
  ## stops there; its column, if it has one, is kept (`plannedEnabled`).
  ## False when there is no breakpoint at the line or the engine refused.
  let plan = plannedEnabled(s.heldBreakpoints(path), line, enabled)
  if plan.isNone:
    return false
  s.sendBreakpoints(path, plan.get)

proc hasBreakpointAt*(s: HeadlessDebugSession; path: string;
                      line: int): bool =
  ## Whether the store holds a breakpoint — enabled or disabled — at
  ## `path:line`.
  breakpointAt(s.heldBreakpoints(path), line).isSome

proc deleteBreakpointAt*(s: HeadlessDebugSession; path: string;
                         line: int): bool =
  ## M76: the program menu's "Delete Breakpoint" — the breakpoint at
  ## `path:line` removed (the desktop's `removeBreakpointAtPosition`), and
  ## NEVER a toggle: with none there, nothing is sent and the answer is
  ## false, where `toggleBreakpoint` would have ADDED one.
  if not s.hasBreakpointAt(path, line):
    return false
  s.toggleBreakpoint(path, line)

proc clearAllBreakpoints*(s: HeadlessDebugSession; path = ""): int =
  ## Delete every breakpoint of `path`, or of every file when `path` is ""
  ## — the editor menu's "Delete breakpoints in file" / "Delete ALL
  ## breakpoints" and the program menu's "Delete All Breakpoints", one
  ## `setBreakpoints` with none per file (`clearBreakpoints`). Answers how
  ## many files the engine cleared; a file it refused keeps its rows.
  for p in breakpointFiles(s.session.store, path):
    if s.clearBreakpoints(p):
      inc result

proc setAllBreakpointsEnabled*(s: HeadlessDebugSession; enabled: bool): int =
  ## M76: the program menu's "Enable / Disable All Breakpoints" — every
  ## breakpoint of every file enabled or disabled, one `setBreakpoints` per
  ## file with the enabled set (a disabled breakpoint is not on the engine;
  ## see `setBreakpointEnabled`), columns kept. Answers how many breakpoints
  ## CHANGED state; a file already in the asked state is not sent again.
  for p in breakpointFiles(s.session.store, ""):
    var plan = s.heldBreakpoints(p)
    var changing = 0
    for sp in plan.mitems:
      if sp.enabled != enabled:
        sp.enabled = enabled
        inc changing
    if changing == 0:
      continue
    if s.sendBreakpoints(p, plan):
      result += changing

const LineJumpQuietMs* = 15_000
  ## How long `sourceLineJump` waits for the engine's next message before it
  ## takes silence for "no step reaches that line" (a stepping engine answers
  ## a reachable line well inside it; the materialized replay at once).

const NotificationErrorWire = 2
  ## `task.rs`' `NotificationKind::Error` (`Serialize_repr`: Info 0,
  ## Warning 1, Error 2, Success 3).

proc awaitJump(s: HeadlessDebugSession; command: string; args: JsonNode;
               what: string; settle = false) =
  ## Send a jump request and wait for the move it makes, BOUNDED: the engine
  ## (`dap_handler`) answers a move with `stopped`, then `ct/complete-move`,
  ## then (mostly) the response; a jump that finds nothing with a warning
  ## notification and the response only, or — on its error paths, which do
  ## not respond — with nothing at all. So this reads until `stopped` or the
  ## response, each message under `LineJumpQuietMs`, and raises — the
  ## debugger where it was — on a response without a move or on silence
  ## (`what` is the message). Waiting for `stopped` alone
  ## froze the front-end on "Jump backward to line" from the first stop.
  s.backend.sendDapRequestNoResponse(command, args)
  let saved = s.backend.bound
  if saved.timeoutMs == 0 or saved.timeoutMs > LineJumpQuietMs:
    s.backend.bound.timeoutMs = LineJumpQuietMs
  var moved = false
  try:
    while true:
      let msg = s.backend.readDapMessage()
      case msg.getOrDefault("type").getStr("")
      of "event":
        if msg.getOrDefault("event").getStr("") == "stopped":
          moved = true
          break
        s.backend.undelivered.add msg
        s.backend.eventQueue.add msg
      of "response":
        if msg.getOrDefault("command").getStr("") == command:
          break
      else: discard
  except DapStalledError:
    s.backend.bound = saved
    raise newException(CatchableError,
      what & " (the engine did not move)")
  if not moved:
    s.backend.bound = saved
    raise newException(CatchableError, what)
  # `settle`: a move is not yet the answer — the engine may have moved only
  # part of the way and then refuse (`source_call_jump` reaches the LINE,
  # then finds no call of the token: an error notification and no
  # response). Read on to the response or that notification.
  var refused = ""
  if settle:
    try:
      while true:
        let msg = s.backend.readDapMessage()
        case msg.getOrDefault("type").getStr("")
        of "response":
          if msg.getOrDefault("command").getStr("") == command:
            # The engine's error path answers `success: false` (the stdio
            # server turns a handler's error into one).
            if not msg.getOrDefault("success").getBool(true) and
               refused.len == 0:
              refused = msg.getOrDefault("message").getStr("refused")
            break
        of "event":
          s.backend.undelivered.add msg
          s.backend.eventQueue.add msg
          if msg.getOrDefault("event").getStr("") == "ct/notification" and
             msg{"body", "kind"}.getInt(-1) == NotificationErrorWire:
            refused = msg{"body", "text"}.getStr("")
        else: discard
    except DapStalledError:
      refused = "the engine did not answer"
  s.backend.bound = saved
  s.consumeCompleteMoveEvent()
  if refused.len > 0:
    raise newException(CatchableError, refused)

proc gotoTick*(s: HeadlessDebugSession; tick: uint64)
  ## Forward-declared for `sourceLineJump`'s backward guard.

func jumpWire(behaviour: string): int =
  ## The engine's `JumpBehaviour` is `Serialize_repr` (`task.rs`): Smart 0,
  ## Forward 1, Backward 2.
  case behaviour
  of "forward": 1
  of "backward": 2
  else: 0

proc sourceLineJump*(s: HeadlessDebugSession; path: string; line: int;
                     behaviour = "smart") =
  ## PLAT-50: go to `path:line` — the desktop's editor "Jump to line" (Ctrl+
  ## click / middle click; `behaviour` "smart"), "Run to Cursor" ("forward")
  ## and "Reverse Run to Cursor" ("backward", DM-AREQ5) — `ct/source-line-jump` with a
  ## `SourceLocation` (`DebuggerService.sourceLineJump`), waiting for the
  ## move as the other jumps do (`awaitJump`: a jump that finds nothing does
  ## not move, and must not hang).
  ##
  ## DM-AREQ5: a `backward` motion NEVER moves forward. The engine picks the
  ## last visit strictly before the current step (`find_step_for_jump`), and
  ## a line reached only later is refused before anything moves; should an
  ## engine ever answer with a LATER position, the session is returned to the
  ## tick it left and the motion raises, so no front-end shows it as done.
  let before = s.getCurrentRRTicks()
  s.awaitJump("ct/source-line-jump",
              %*{"path": path, "line": line, "behaviour": jumpWire(behaviour)},
              "no " & (if behaviour == "smart": "" else: behaviour & " ") &
                "step reaches " & path & ":" & $line)
  let after = s.getCurrentRRTicks()
  if behaviour == "backward" and after > before:
    try:
      s.gotoTick(before)
    except CatchableError:
      discard   # the raise below says what happened either way
    raise newException(CatchableError,
      "Reverse Run to Cursor to " & path & ":" & $line &
      " moved FORWARD (tick " & $before & " -> " & $after &
      "); returned to tick " & $before)

proc sourceCallJump*(s: HeadlessDebugSession; path: string; line: int;
                     token: string; behaviour = "smart") =
  ## PLAT-50: go to the call of `token` on `path:line` — the desktop's
  ## Ctrl+Alt+click on a function's name and its editor menu's "Jump to
  ## call" / "Jump forward to call" / "Jump backward to call"
  ## (`ui/editor.sourceCallJump` → `ct/source-call-jump` with a
  ## `SourceCallJumpTarget`). The engine reaches the line, then the first
  ## step inside a function named `token` (`dap_handler.get_call_target`);
  ## it reads no `behaviour` (`task.rs`' `SourceCallJumpTarget` declares
  ## none), so the three entries move alike on every front-end — sent anyway,
  ## as the desktop sends it. A name the line does not call leaves the
  ## debugger ON THE LINE and raises with the engine's own message ("Line
  ## reached but couldn't find the function!"), as the desktop reports it.
  s.awaitJump("ct/source-call-jump",
              %*{"path": path, "line": line, "token": token,
                 "behaviour": jumpWire(behaviour)},
              "no step reaches a call of " & token & " on " & path & ":" &
                $line,
              settle = true)

proc loadFlow*(s: HeadlessDebugSession) =
  ## Ask the real replay-server for the enclosing call's Omniscience flow window
  ## through `FlowVM.requestWindow()` and deliver the resulting `ct/updated-flow`
  ## event into `s.session.flowVM`.
  let beforeApplied = s.session.flowVM.appliedWindows
  s.session.flowVM.requestWindow()
  s.backend.deliverPendingEvents()
  drain()
  if s.session.flowVM.appliedWindows == beforeApplied:
    # Some servers deliver `ct/updated-flow` asynchronously right after the ack.
    let ev = s.backend.waitForEvent("ct/updated-flow")
    let body = ev.getOrDefault("body")
    if not body.isNil and body.kind == JObject:
      s.session.flowVM.applyFlowUpdate(body)
    s.backend.deliverPendingEvents()
    drain()

proc selectLoopIteration*(s: HeadlessDebugSession; loopIndex, iteration: int) =
  ## Drive the production `FlowVM.selectLoopIteration` against the real
  ## `replay-server`, consuming the resulting `stopped` + `ct/complete-move`
  ## into `ReplayDataStore.debugger` so the debugger cursor lands at the
  ## beginning of the selected loop iteration's block.
  let dispatched = s.session.flowVM.selectLoopIteration(loopIndex, iteration)
  if not dispatched:
    raise newException(CatchableError,
      "FlowVM.selectLoopIteration did not dispatch a move for loop=" &
      $loopIndex & " iteration=" & $iteration)
  s.consumeNextCompleteMove()

proc selectIteration*(s: HeadlessDebugSession; iteration: int) =
  ## Drive `FlowVM.selectIteration` for the currently focused loop against the
  ## real `replay-server` and consume the resulting debugger move.
  s.selectLoopIteration(s.session.flowVM.focusedLoop.val, iteration)

proc lastSetBreakpointsResponse*(s: HeadlessDebugSession;
                                 file: string; line: int;
                                 column: int = 0;
                                 condition: string = ""): JsonNode =
  ## Send a ``setBreakpoints`` request and return the raw DAP response
  ## body.  Mirrors ``setBreakpoint`` but exposes the response so tests
  ## can assert on the bound ``column`` the backend echoes back.
  ##
  ## M9 — Column-Aware Conditional Breakpoint: the optional
  ## ``condition`` parameter is forwarded to the replay engine
  ## alongside the column.  The DAP response doesn't echo the
  ## condition back (DAP doesn't define that round-trip slot), but
  ## the ``verified`` flag and the bound ``column`` confirm the
  ## request was accepted.
  var bp = %*{"line": line}
  if column > 0:
    bp["column"] = %column
  if condition.len > 0:
    bp["condition"] = %condition
  let args = %*{
    "source": {
      "path": file,
    },
    "breakpoints": [bp],
  }
  result = s.backend.sendDapRequest("setBreakpoints", args)

# ---------------------------------------------------------------------------
# Event log
# ---------------------------------------------------------------------------

type
  EventLogEntry* = object
    ## A single entry from the ``ct/event-load`` response.
    content*: string
    rrTicks*: uint64
    line*: int
    file*: string
    sourceGeneration*: int
    sourceDigest*: string
    # CTUI-8 added the four fields below. They were already on the wire — every
    # one is a field of ``ProgramEvent``
    # (``libs/ct-dap-client/src/types/common.rs``) that this decoder discarded —
    # and a timeline pane needs all four: ``kind`` and ``stdout`` are what
    # decide whether a recorded write is a print or a storage mutation,
    # ``eventIndex`` is the row's position in the WHOLE log rather than in the
    # page, and ``maxRRTicks`` is the recording's last step id, which is the
    # only surface in this workspace that reports a completed replay's extent.
    kind*: int
      ## ``EventLogKind`` ordinal: 0 = Write, 1 = WriteFile, … 11 = Error.
    stdout*: bool
    eventIndex*: int
    maxRRTicks*: uint64
    noPosition*: bool
      ## The producer reported no position (`EventLogRow.noPosition`): the
      ## entry is shown but is not a place to jump to.

func toEventLogEntry*(row: EventLogRow): EventLogEntry =
  ## One store row in this module's legacy compatibility shape.
  ##
  ## A FIELD RENAME OVER AN ALREADY-DECODED ROW, and deliberately nothing more.
  ## It is not a second decoder: the wire has been read exactly once, by
  ## `ReplayDataStore.eventLogRowFromJson`, before this is called. See
  ## `requestAndLoadEventLog`'s header for why `EventLogEntry` still exists.
  EventLogEntry(
    content: row.value,
    rrTicks: row.rrTicks,
    line: row.line,
    file: row.file,
    sourceGeneration: row.sourceGeneration,
    sourceDigest: row.sourceDigest,
    kind: row.kindId,
    stdout: row.stdout,
    eventIndex: row.eventIndex,
    maxRRTicks: row.maxRRTicks,
    noPosition: row.noPosition)

proc requestAndLoadEventLog*(s: HeadlessDebugSession;
                             start: int = 0;
                             count: int = 0;
                             order = RecordedEventOrder;
                             atRRTicks: int64 = -1): seq[EventLogEntry] =
  ## Send ``ct/event-load``, feed the answer into the store, and return the
  ## window that was loaded.
  ##
  ## When ``count`` is 0 (default) the backend returns the first 20 events
  ## (legacy behaviour); pass an explicit ``count`` for pagination.
  ##
  ## ## THE STORE IS WRITTEN, AS `requestAndLoadLocals` DOES
  ##
  ## `s.session.store.applyEventLogResponse` is where the payload is decoded,
  ## and it is the ONLY place in this repository that decodes it. This proc used
  ## to do the decoding itself and hand a sequence back, which is how three
  ## front-ends came to hold three different conversions of one payload —
  ## `store/types.EventLogRow`'s own header names them.
  ##
  ## ## AND IT STILL RETURNS, WHICH `requestAndLoadLocals` DOES NOT
  ##
  ## A deliberate divergence, stated rather than left to be noticed.
  ## `requestAndLoadLocals` returns nothing because it never had a caller that
  ## wanted a value; this proc has twenty-five, across nine files, and all but
  ## two of them read the returned sequence (`tui/host/tui_session.nim` and
  ## `tui/tests/test_cross_renderer_panes.nim` `discard` it and read the store,
  ## which is what this change made possible). Making it `void` would have
  ## been a signature change those callers depend on, for no gain — the
  ## invariant that matters is *one decoder*, and that holds either way.
  ##
  ## What the return value IS has changed, and that is the part worth knowing:
  ## it is now a PROJECTION OF WHAT THE STORE HOLDS (`toEventLogEntry` over
  ## `store.eventLog.rows`), not a parallel parse. A caller that reads the
  ## sequence and a caller that reads the store are reading the same rows, so
  ## the two cannot drift.
  # SETTLE FIRST, and this is load-bearing rather than tidy.
  #
  # `EventLogVM`'s auto-load effect is a SECOND producer into
  # `store.eventLog.rows`, and its answer lands on the async dispatcher:
  # `DapStdioBackend.toBackendService` blocks for the reply and hands back an
  # already-complete future, but `async_compat.onComplete` defers the callback
  # regardless — a fact this repository has measured twice (see
  # `tui_session.serveSourceWindow`). So the effect's window sits queued until
  # something polls, and a poll AFTER this request would overwrite the window
  # this caller just asked for with the one the effect asked for — its own
  # viewport's window (`listWindow`), once a host has measured the pane with
  # `setViewport`. An unmeasured pane's effect asks for nothing.
  #
  # STATED AS A MECHANISM RATHER THAN AS A MEASUREMENT, because it was
  # PREVENTED rather than observed: this flush was written before the first run
  # on a fixture large enough to show it. The recording that would have shown
  # it is `noir_space_ship`, which has 70 events against the 20 the effect's
  # request answered when this flush was written, and
  # `tui/tests/test_event_log_jump.nim` asserts all 70 reach the ViewModel —
  # so the case that would catch a regression here exists and is green.
  #
  # Flushing before the request puts the effect's write where it belongs — in
  # the past — so the last writer is the caller. Bounded rather than looped to
  # quiescence: `poll(0)` advances one round, the effect fires only when the
  # viewport, the sort or the search changes, and an unbounded drain in a
  # harness is a hang waiting for a producer that never stops.
  for _ in 0 ..< 4:
    drain()
  var args = %*{
    "start": start,
    "count": count,
  }
  # PLAT-50: THE HEADER CLICK'S ORDER (`EventLogOrder`), which the engine
  # applies before cutting the window (`dap_handler.event_load`'s `sortKey`).
  if order != RecordedEventOrder:
    args["sortKey"] = %($order.column)
    args["sortAscending"] = %order.ascending
  # PLAT-51: name the position, so the answer says which row of the whole log
  # is "now" (`indexAtTick`) — the scrubber's mark. The window does not depend
  # on it.
  if atRRTicks >= 0:
    args["atRRTicks"] = %atRRTicks
  let resp = s.backend.sendDapRequest("ct/event-load", args)
  # Drain interleaved events (the server may push events before the response).
  discard s.backend.drainEvents()
  if resp.getOrDefault("success").getBool(false):
    let body = resp.getOrDefault("body")
    # `hasKey("events")` and not merely "the body is an object":
    # `applyEventLogResponse` deliberately leaves the store ALONE for a payload
    # that carries no events, so reading the store back unconditionally would
    # answer with the PREVIOUS window on a response that had none of its own.
    if not body.isNil and body.kind == JObject and body.hasKey("events"):
      s.session.store.applyEventLogResponse(body, start)
      if atRRTicks >= 0:
        s.session.store.eventLog.currentIndex.val =
          body.getOrDefault("indexAtTick").getInt(-1)
      for row in s.session.store.eventLog.rows.val:
        result.add(toEventLogEntry(row))

proc showEventLogWindow*(s: HeadlessDebugSession; top, rows: int;
                         order = RecordedEventOrder) =
  ## Show the event log from row `top` in a pane that shows `rows`, through
  ## the session's ``EventLogVM`` (Viewport-Driven-Loading V3, HSF-D6): the
  ## pane's order and its viewport are reported, the ViewModel asks for the
  ## window the shared policy derives (``listWindow``) naming the stop
  ## (``followStop``), and its answer lands in the store — rows,
  ## ``loadedStart``, ``recordsTotal`` and the "now" row
  ## (``eventLog.currentIndex``). The window is settled before this returns:
  ## the answer's callback runs on the dispatcher, so it is polled here.
  let vm = s.session.eventLogVM
  if vm.isNil or rows <= 0:
    return
  vm.followStop()
  if vm.order != order:
    vm.sortBy(order)
  vm.setViewport(Viewport(rows: rows, firstRow: max(0, top)))
  for _ in 0 ..< 4:
    drain()

proc eventJump*(s: HeadlessDebugSession; event: EventLogEntry) =
  ## Jump to the location of an event log entry.
  ## Sends ``ct/event-jump`` and waits for the position update.
  ##
  ## The ProgramEvent struct uses ``serde(rename_all = "camelCase")`` with
  ## explicit ``#[serde(rename)]`` overrides for some fields.  The JSON
  ## keys must match what the Rust deserializer expects.
  ## EventLogKind is repr(u8) with Serialize_repr/Deserialize_repr:
  ##   0 = Write, 1 = WriteFile, 2 = WriteOther, 3 = Read, etc.
  ##
  ## An entry with no reported position is not a place to go, so nothing is
  ## sent for it.
  if event.noPosition:
    return
  let rrTicks = if event.rrTicks != 0'u64: event.rrTicks else: event.eventIndex.uint64
  let maxRRTicks = event.maxRRTicks
  let args = %*{
    "kind": event.kind,
    "content": event.content,
    "rrEventId": event.eventIndex,
    "eventId": event.eventIndex,
    "highLevelPath": event.file,
    "highLevelLine": event.line,
    "line": event.line,
    "metadata": "",
    "bytes": event.content.len,
    "stdout": event.stdout,
    "directLocationRRTicks": rrTicks.int64,
    "tracepointResultIndex": -1,
    "eventIndex": event.eventIndex,
    "base64Encoded": false,
    "maxRRTicks": maxRRTicks,
    "sourceGeneration": event.sourceGeneration,
    "sourceDigest": event.sourceDigest,
  }
  s.backend.sendDapRequestNoResponse("ct/event-jump", args)
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

# ---------------------------------------------------------------------------
# Absolute tick seeking (CTUI-8)
# ---------------------------------------------------------------------------

proc settleAfterSeek*(s: HeadlessDebugSession) =
  ## Consume the ``stopped`` + ``ct/complete-move`` pair a seek produces and
  ## mirror the landed position into the store.
  ##
  ## EXPOSED SEPARATELY BECAUSE THE SEEK ITSELF BELONGS TO THE PRODUCT.  CTUI-8's
  ## contract is that selecting an event issues ONE atomic ``goto`` through
  ## ``TimelineVM.seek`` — a ViewModel action, on the store's own
  ## ``BackendService`` — and a harness that also sent the request would be
  ## testing its own path instead of the product's.  So a caller drives
  ## ``TimelineVM.seek`` and then calls this to pump the events; nothing else in
  ## this module can do the pumping for it, because ``consumeCompleteMoveEvent``
  ## is private and the position mirroring is what makes every pane agree.
  discard s.backend.waitForEvent("stopped")
  s.consumeCompleteMoveEvent()

proc gotoTick*(s: HeadlessDebugSession; tick: uint64) =
  ## Seek to an absolute recorded tick with ``ct/goto-ticks`` and block until
  ## the backend reports the new position.
  ##
  ## ``ct/goto-ticks`` and ``ct/timeline-seek`` reach the SAME handler —
  ## ``dap_server.rs`` routes both into ``Handler::goto_ticks`` — so this is the
  ## raw twin of the product path above, for callers that need a position
  ## without a ViewModel in the picture.
  s.backend.sendDapRequestNoResponse("ct/goto-ticks", %*{"ticks": tick.int64})
  s.settleAfterSeek()

# ---------------------------------------------------------------------------
# Post-hoc tracepoints (CTUI-8)
# ---------------------------------------------------------------------------

# BOTH TYPES MOVED TO `store/types.nim` and are re-exported here.
#
# They had to move for the store to be able to name a sweep's answer:
# `ReplayDataStore` is below every ViewModel and below this module, and
# `applyTracepointResults` is the one place a sweep becomes data. Re-exported so
# that the suites which reach them through `headless_session` are untouched.
export types.TracepointSweepSpec, types.TracepointSweepHit

proc runTracepoints*(s: HeadlessDebugSession;
                     specs: seq[TracepointSweepSpec];
                     maxMessages = 40): seq[TracepointSweepHit] =
  ## Run post-hoc tracepoints over the WHOLE recording, feed the answer into
  ## the store, and return every hit.
  ##
  ## ## THE STORE IS WRITTEN, AS `requestAndLoadLocals` DOES
  ##
  ## `s.session.store.applyTracepointResults(specs, hits)` is where the answer
  ## becomes data: the hits land on `store.pointList.tracepointHits` and each
  ## spec becomes a row on `store.pointList.rows` — which is
  ## `PointListVM.points`, and is the backend producer that signal did not have.
  ## The return value is read back out of the store, for the reason
  ## `requestAndLoadEventLog`'s header gives: existing callers depend on it and
  ## the invariant that matters is that there is one conversion, not that the
  ## proc is `void`.
  ##
  ## The hits are the ``ct/tracepoint-results`` EVENT, so this synchronises on
  ## the event and sends the request without reading its reply.
  ## ``Handler::run_tracepoints`` (``src/db-backend/src/dap_handler.rs``) sends
  ## ``ct/updated-trace`` and ``ct/tracepoint-results`` and then answers the
  ## request with an empty body; that answer is left unread here, and every
  ## later read skips it (``sendDapRequest`` matches its own ``request_seq``,
  ## ``waitForEvent`` reads events only). Until 2026-10-27 the engine sent no
  ## answer at all, which is why a ``sendDapRequest`` here hung — measured on
  ## ``calc`` on 2026-09-06 — and the shape
  ## ``codetracer-specs/Testing/Verification-Harness-Traps.md`` §3 describes.
  ##
  ## Raises ``ValueError`` (from ``waitForEvent``) when the event does not
  ## arrive within the message budget, rather than returning an empty sequence:
  ## "the sweep found nothing" and "the sweep never answered" are different
  ## facts and only one of them is a result.
  ##
  ## ## A REFUSED SWEEP ENDS THE WAIT
  ##
  ## The engine can refuse a sweep: any error in ``handle_trace_steps`` (and
  ## a panic) returns before ``ct/tracepoint-results`` is sent, and the
  ## request is answered ``success: false`` with the engine's sentence and no
  ## event. So the wait ends on EITHER this sweep's event OR the response to
  ## this sweep's request (``waitForEvent``'s ``answerOf``, the request's own
  ## ``seq``); a refusal raises ``DapRequestRefusedError`` carrying the
  ## engine's sentence, and the session is left as usable as the engine left
  ## it. Until then an attended terminal — no clock on a sweep, no interrupt
  ## — waited for that event for ever (codetracer#880). A slow sweep is still
  ## waited out: the response is what ends the wait, not a clock.
  ##
  ## ## THE SWEEP IS SILENT UNTIL IT IS DONE, AND ITS ANSWER IS ITS OWN
  ##
  ## Nothing at all arrives while the engine sweeps, so the wait is an
  ## OPERATION wait (``waitForEvent(operation = true)``): untimed on a channel
  ## whose bound says so (``DapReadBound.untimedOperations``, an attended
  ## front-end), timed — and, when the clock runs out, the channel declared
  ## dead — on one nobody watches. Either way a slow sweep is never reported
  ## as a stall in front of a user, and its late answer is never read as the
  ## answer to a later request (codetracer-pm `spec/CLI/ct/ui-selection.md`
  ## §8b).
  ##
  ## Each sweep is also sent with its own id, ``lastSweepId``, as the
  ## request's ``session.id``; the engine echoes it as the answer's
  ## ``sessionId`` (``TracepointResultsAggregate``, ``task.rs``). An answer
  ## carrying another id is an earlier sweep's — left in the stream when that
  ## sweep's wait ran out of its message budget — and is discarded rather than
  ## returned as this one's.
  # The request body is `store/replay_data_store.tracepointSweepRequest`, the
  # one place this side spells a `Tracepoint`'s keys (and, since LRS-1, does
  # NOT spell a `lang`: the ordinal that used to ride here was dead on both
  # sides and is gone from both).
  inc s.lastSweepId
  let sweepId = s.lastSweepId
  let requestSeq = s.backend.sendDapRequestNoResponse(
    "ct/run-tracepoints", tracepointSweepRequest(specs, sweepId = sweepId))
  let event = s.backend.waitForEvent("ct/tracepoint-results",
                                     maxMessages = maxMessages,
                                     operation = true,
                                     accept = proc(e: JsonNode): bool =
    e{"body", "sessionId"}.getInt(-1) == sweepId,
                                     answerOf = requestSeq)
  let body = event.getOrDefault("body")
  if body.isNil or body.kind != JObject:
    return
  let results = body.getOrDefault("results")
  if results.isNil or results.kind != JArray:
    return
  var hits: seq[TracepointSweepHit] = @[]
  for stop in results:
    var hit = TracepointSweepHit(
      tracepointId: stop.getOrDefault("tracepointId").getInt(0),
      rrTicks: stop.getOrDefault("rrTicks").getBiggestInt(0).uint64,
      path: stop.getOrDefault("path").getStr(""),
      line: stop.getOrDefault("line").getBiggestInt(0).int,
      values: @[],
      errorMessage: stop.getOrDefault("errorMessage").getStr(""))
    # The sweep answers ticks and locations (Q4); a hit's locals are read by
    # window, for the hits a pane shows (`loadTracepointHitValues`).
    hits.add hit
  # THE ONE PLACE THE SWEEP BECOMES DATA. The `Value` rendering above is
  # PLAT-2's presenter and cannot move into the store — the store is below
  # `value_presentation` and knows nothing of budgets — so the split is:
  # this module turns wire `Value`s into text, the store turns the resulting
  # hits into rows, and neither does the other's half twice.
  s.session.store.applyTracepointResults(specs, hits)
  drain()
  result = s.session.store.pointList.tracepointHits.val

const TracepointValueWindow* = 64
  ## How many hits' values a text listing of a sweep reads at a time: a
  ## screenful of the overlay that lists them, with room to scroll.

proc hitValuesOf(local: JsonNode): seq[(string, string)] =
  ## One hit's locals, as `StringAndValueTuple`s serialise them —
  ## `{"Field0": name, "Field1": value}`, a tuple struct whose names are
  ## positional — presented at the tracepoint budget.
  if local.isNil or local.kind != JArray:
    return
  for pair in local:
    result.add (pair.getOrDefault("Field0").getStr(""),
                presentedValueText(pair.getOrDefault("Field1"),
                                   TracepointBudget))

proc loadTracepointHitValues*(s: HeadlessDebugSession;
                              hits: var seq[TracepointSweepHit];
                              first, count: int) =
  ## Read the locals of `hits[first ..< first + count]` that are not read yet
  ## (Viewport-Driven-Loading, Decided Q4): for each tracepoint among them,
  ## ONE `ct/update-table` on its event slot for the window of its hits they
  ## span. The engine answers the window's locals on the `tracepoint-locals`
  ## event, indexed by the hit's place among that tracepoint's hits.
  let lo = max(0, first)
  let hi = min(hits.len, first + count)
  if lo >= hi:
    return
  # Each hit's place among its own tracepoint's hits.
  var ordinal = newSeq[int](hits.len)
  var seen = initTable[int, int]()
  for i, h in hits:
    ordinal[i] = seen.getOrDefault(h.tracepointId, 0)
    seen[h.tracepointId] = ordinal[i] + 1
  var spans = initTable[int, (int, int)]()   # tracepoint -> (first, last)
  for i in lo ..< hi:
    if hits[i].valuesLoaded:
      continue
    let id = hits[i].tracepointId
    let (a, b) = spans.getOrDefault(id, (high(int), -1))
    spans[id] = (min(a, ordinal[i]), max(b, ordinal[i]))
  for id, span in spans:
    let (start, last) = span
    discard s.backend.sendDapRequest("ct/update-table", %*{
      "tableArgs": {"columns": [], "draw": 0, "length": last - start + 1,
                    "order": [], "search": {"value": "", "regex": false},
                    "start": start},
      "selectedKinds": {},
      "isTrace": true,
      "eventSlot": id})
    var locals = newJArray()
    for event in s.backend.drainEvents():
      if event.getOrDefault("event").getStr("") == "tracepoint-locals":
        locals = event{"body", "locals"}
    for i in lo ..< hi:
      if hits[i].tracepointId == id and not hits[i].valuesLoaded and
         ordinal[i] < locals.len:
        hits[i].values = hitValuesOf(locals[ordinal[i]])
        hits[i].valuesLoaded = true

proc tracepointHitsText*(s: HeadlessDebugSession;
                         hits: var seq[TracepointSweepHit];
                         top: int): string =
  ## A sweep's hits as a text listing, one line per hit, with the values of
  ## the hits around line `top` read (`loadTracepointHitValues`); a hit whose
  ## values are not read yet shows its tick alone until it is scrolled to.
  s.loadTracepointHitValues(hits, top - TracepointValueWindow div 4,
                            TracepointValueWindow)
  for h in hits:
    var parts: seq[string] = @[]
    for (name, value) in h.values:
      parts.add name & " = " & value
    result.add "tick " & $h.rrTicks & "  " &
               (if h.errorMessage.len > 0: h.errorMessage
                else: parts.join(", ")) & "\n"

# ---------------------------------------------------------------------------
# Trace recording
# ---------------------------------------------------------------------------

proc findCtBinary*(): string =
  ## Locate the ``ct`` binary for recording traces.
  ## Falls back to the CT_BIN environment variable.
  let envBin = getEnv("CT_BIN", "")
  if envBin.len > 0 and fileExists(envBin):
    return envBin
  # headless_session.nim is at src/frontend/viewmodel/headless_session.nim
  # so 4 parentDir calls reach the repo root.
  let thisFile = currentSourcePath()
  let repoRoot = thisFile.parentDir.parentDir.parentDir.parentDir
  let candidate = repoRoot / "src" / "build-debug-repro" / "bin" / "ct"
  if fileExists(candidate):
    return candidate
  raise newException(IOError,
    "Could not find ct binary. Set CT_BIN or build it. Tried: " & candidate)

proc recordTrace*(programPath: string; outputDir: string = "";
                  lang: string = ""): string =
  ## Record a trace for the given program and return the trace folder path.
  ##
  ## If ``outputDir`` is empty, a temporary directory is created.
  ## The returned path is the directory containing the trace files.
  ##
  ## This shells out to ``ct record -o <dir> <program>`` which invokes
  ## the appropriate recorder for the language.
  let ctBin = findCtBinary()
  let traceDir = if outputDir.len > 0: outputDir
                 else: getTempDir() / "ct-headless-test-traces" /
                       programPath.extractFilename().changeFileExt("")
  createDir(traceDir)

  var args = @["record", "-o", traceDir]
  if lang.len > 0:
    args.add("--lang")
    args.add(lang)
  args.add(programPath)

  let process = startProcess(ctBin, args = args,
                             options = {poStdErrToStdOut, poUsePath})
  let exitCode = process.waitForExit()
  let output = process.outputStream.readAll()
  process.close()
  if exitCode != 0:
    raise newException(IOError,
      "ct record failed (exit " & $exitCode & "): " & output)
  return traceDir

# ---------------------------------------------------------------------------
# PLAT-50: a value's history, the scratchpad
# ---------------------------------------------------------------------------

proc currentLocationJson(s: HeadlessDebugSession): JsonNode =
  ## The engine's own `Location` for the current stop — the one its last
  ## `ct/complete-move` carried, echoed back verbatim so no field of it is
  ## re-spelled here; the three fields every request reads when no move has
  ## been seen.
  let body = if s.lastCompleteMoveEvent.isNil: nil
             else: s.lastCompleteMoveEvent.getOrDefault("body")
  if not body.isNil and body.kind == JObject and body.hasKey("location"):
    return body["location"]
  %*{"path": s.getCurrentFile(), "line": s.getCurrentLine(),
     "rrTicks": s.getCurrentRRTicks()}

proc loadValueHistory*(s: HeadlessDebugSession; expression: string;
                       budget: Budget = tuiValueBudget()):
    seq[ValueHistoryRow] =
  ## PLAT-50: the history of `expression`'s value — the Variables row menu's
  ## "Toggle value history" (`StateVM.toggleHistory` →
  ## `ui/state.stateHistoryBridge` → `ct/load-history` with the stop's
  ## location). The rows are the engine's: each recorded value with the tick
  ## it was observed at, rendered one line each as the desktop's history row
  ## shows them (`"<rrTicks>  <value>"`). They are also stored on the State
  ## ViewModel (`updateHistory`), keyed by `expression`, as the desktop's
  ## `CtUpdatedHistory` subscriber stores them.
  let resp = s.backend.sendDapRequest("ct/load-history", %*{
    "expression": expression,
    "location": s.currentLocationJson(),
    "isForward": false})
  discard s.backend.drainEvents()
  if not resp.getOrDefault("success").getBool(false):
    raise newException(CatchableError,
      "the engine has no history for " & expression)
  for r in resp{"body", "results"}.getElems:
    result.add ValueHistoryRow(
      locationTicks: r{"location", "rrTicks"}.getBiggestInt(0),
      valueText: presentedValueText(r{"value"}, budget),
      locationPath: r{"location", "path"}.getStr(""),
      locationLine: r{"location", "line"}.getInt(0),
      functionName: r{"location", "functionName"}.getStr(""))
  if not s.session.stateVM.isNil:
    s.session.stateVM.updateHistory(expression, result)

proc loadInProgramVisualiser*(s: HeadlessDebugSession;
                              function = InProgramVisualiserFunction;
                              limit = 256): Visualiser =
  ## §5.1 mechanism 1 — the recorded program's OWN visualiser function, as
  ## the recording remembers it: every call the program made to `function`
  ## (`ct/search-calltrace`), its first argument and what it returned. See
  ## `value_visualisers.inProgramVisualiser` for how a value on screen meets
  ## one of those answers.
  ##
  ## A recording whose program defines no such function answers no calls,
  ## and the visualiser carries no answers — it then claims nothing, and the
  ## tiers below it render as before. An engine that refuses the search is
  ## treated the same way: this is an enrichment, never a reason to fail.
  let pattern = "(^|[.:])" & function & "$"
  var resp: JsonNode
  try:
    resp = s.backend.sendDapRequest("ct/search-calltrace",
                                    %*{"value": pattern, "limit": limit})
    discard s.backend.drainEvents()
  except CatchableError:
    return inProgramVisualiser(function, [])
  if resp.isNil or not resp.getOrDefault("success").getBool(false):
    return inProgramVisualiser(function, [])
  var answers: seq[ComputedSummary] = @[]
  for call in resp{"body", "calls"}.getElems:
    let args = call{"args"}.getElems
    if args.len == 0: continue
    let arg = json_adapter.toPValue(args[0]{"value"})
    let ret = json_adapter.toPValue(call{"returnValue"})
    # A call whose return the engine did not answer (`None`) is not an
    # answer: rendering it would put `nil` where the program said something.
    if arg.isNil or ret.isNil or ret.kind in {pvkNil, pvkNotExpanded}: continue
    let text =
      if ret.kind in {pvkString, pvkCString}: ret.text
      else: presentText(ret, ExecutableInputBudget)
    answers.add ComputedSummary(input: executableInputOf(arg), text: text)
  inProgramVisualiser(function, answers)

proc loadValueOrigin*(s: HeadlessDebugSession; expression: string;
                      maxHops = 16): OriginChain =
  ## PLAT-50: where `expression`'s value came from — the Variables row
  ## menu's "Show value origin" (`StateVM.onShowOrigin` → `ct/originChain`
  ## for the current step), answered with the chain the desktop's origin
  ## panel lists, nearest cause first. Raises when the engine refuses.
  let resp = s.backend.sendDapRequest("ct/originChain",
    originChainArgs(expression = expression, stepId = -1, maxHops = maxHops))
  discard s.backend.drainEvents()
  if not resp.getOrDefault("success").getBool(false):
    raise newException(CatchableError,
      resp.getOrDefault("message").getStr("the engine has no origin for " &
                                          expression))
  parseOriginChain(resp.getOrDefault("body"))

proc addToScratchpad*(s: HeadlessDebugSession; expression, value: string;
                      moment = ScratchpadMoment()) =
  ## PLAT-50: pin `expression = value` to the scratchpad — the desktop's
  ## "Add value to scratchpad" on a call-trace argument
  ## (`isonim_calltrace_view.addCallArgToScratchpad`) and on a flow value
  ## (`ui/flow`'s `openValueInScratchpad`), both of which hand the
  ## Scratchpad ViewModel the value's TEXT (`rawScratchpadValue`). One row
  ## per expression: a second capture of the same expression appends its
  ## sample (`ScratchpadVM.addValue`).
  ##
  ## `moment` is the moment the value belongs to (`DM-AREQ3`): a call
  ## argument's call (`CalltraceVM.callMomentAt`), a history entry's tick
  ## (`tickMomentOf`). Left uncaptured, the session's current stop is
  ## stamped (`ScratchpadVM.addValue`).
  let vm = s.session.scratchpadVM
  if vm.isNil or expression.len == 0:
    return
  vm.addValue(ScratchpadValueEntry(expression: expression, valueText: value,
                                   moment: moment))

proc historyPlaceAt(s: HeadlessDebugSession; tick: uint64):
    tuple[file: string; line: int; functionName: string] =
  ## Where the value-history entry recorded at `tick` was observed, from the
  ## rows the State ViewModel holds (`loadValueHistory` stores them); empty
  ## when no loaded history has an entry there.
  let vm = s.session.stateVM
  if vm.isNil:
    return
  for rows in vm.valueHistory.val.values:
    for row in rows:
      if row.locationTicks >= 0 and uint64(row.locationTicks) == tick and
         row.locationPath.len > 0:
        return (row.locationPath, row.locationLine, row.functionName)

proc scratchpadMomentOf*(s: HeadlessDebugSession; source: string;
                         index: int64; tick: uint64; path = "";
                         line = 0): ScratchpadMoment =
  ## The moment a scratchpad pin names by its source
  ## (`pane_clicks.scratchpadMomentSourceOf`): `"call"` — the loaded
  ## call-trace row `index`'s; `"tick"` — a stop at `tick` (a value-history
  ## entry, an editor's flow value), placed at `path:line` when the caller
  ## knows it (`pane_clicks.scratchpadMomentPlaceOf`: a flow value's line),
  ## else where the loaded value history observed it, so its label names a
  ## place and not a bare tick (DM-AREQ3 Observation 4); anything else —
  ## none, so `ScratchpadVM.addValue` stamps the current stop.
  case source
  of "call":
    if s.session.calltraceVM.isNil: ScratchpadMoment()
    else: s.session.calltraceVM.callMomentAt(index)
  of "tick":
    if path.len > 0:
      tickMomentOf(tick, Location(file: path, line: line))
    else:
      let place = s.historyPlaceAt(tick)
      tickMomentOf(tick, Location(file: place.file, line: place.line),
                   functionName = place.functionName)
  else:
    ScratchpadMoment()

proc rememberCallMoment*(s: HeadlessDebugSession; lineIndex: int64): string =
  ## DM-AREQ4: Call Trace's "Remember Moment" on the row at `lineIndex` — the
  ## call's moment (`CalltraceVM.callMomentAt`: frame, tick, function,
  ## location) pinned into the Scratchpad as a bare moment entry
  ## (`ScratchpadVM.rememberMoment`). Returns "" when it was pinned, else why
  ## not (no such loaded row, no Scratchpad).
  let calltrace = s.session.calltraceVM
  let scratchpad = s.session.scratchpadVM
  if calltrace.isNil or scratchpad.isNil:
    return "the session has no call trace or no scratchpad"
  let moment = calltrace.callMomentAt(lineIndex)
  if not moment.captured:
    return "call-trace row " & $lineIndex & " is not loaded"
  if not scratchpad.rememberMoment(moment):
    return "the call's moment could not be pinned"
  ""

proc refocusScratchpad*(s: HeadlessDebugSession; index: int;
                        sampleIndex = -1) =
  ## DM-AREQ3: "Jump to Pinned Moment" on Scratchpad entry `index` (or its
  ## `sampleIndex`-th sample): the session returned to the moment it was
  ## pinned at, by the request the ViewModel's own refocus sends
  ## (`momentJumpRequest`: `ct/calltrace-jump` for a remembered call,
  ## `ct/history-jump` for a value's stop), waiting for the move. Raises —
  ## the session where it was — when the entry has no moment or the engine
  ## does not move.
  let vm = s.session.scratchpadVM
  if vm.isNil:
    raise newException(CatchableError, "the session has no scratchpad")
  let entries = vm.entries.val
  if index < 0 or index >= entries.len:
    raise newException(CatchableError, "no scratchpad entry " & $index)
  let request = momentJumpRequest(entries[index].momentOf(sampleIndex))
  if request.command.len == 0:
    raise newException(CatchableError,
      "scratchpad entry " & $index & " was pinned without a moment")
  s.awaitJump(request.command, request.args,
              "could not return to the moment scratchpad entry " & $index &
                " was pinned at")

# ---------------------------------------------------------------------------
# Watch expressions
# ---------------------------------------------------------------------------

proc addWatch*(s: HeadlessDebugSession; expression: string) =
  ## Add a watch expression to the StateVM.
  state_vm.addWatch(s.session.stateVM, expression)

proc removeWatch*(s: HeadlessDebugSession; expression: string) =
  ## Remove a watch expression from the StateVM.
  state_vm.removeWatch(s.session.stateVM, expression)

# ---------------------------------------------------------------------------
# Raw DAP access
# ---------------------------------------------------------------------------

proc sendRawDapRequest*(s: HeadlessDebugSession; command: string;
                        args: JsonNode = newJObject()): JsonNode =
  ## Send an arbitrary DAP request and return the response.
  ## Useful for testing custom ct/* commands.
  s.backend.sendDapRequest(command, args)

proc drainEvents*(s: HeadlessDebugSession): seq[JsonNode] =
  ## Return and clear all buffered DAP events.
  s.backend.drainEvents()

# ---------------------------------------------------------------------------
# Teardown
# ---------------------------------------------------------------------------

proc close*(s: HeadlessDebugSession) =
  ## Shut down the session: dispose VMs, disconnect backend, kill process.
  ##
  ## `disconnectBackend = false` because this harness owns the child process
  ## and closes it on the next line; letting the SDK also route a disconnect
  ## through `toBackendService`'s `disconnectProc` would call
  ## `DapStdioBackend.close` twice on the same handle.
  s.sdk.dispose(disconnectBackend = false)
  s.backend.close()

proc replayPid*(s: HeadlessDebugSession): int =
  ## The `replay-server` child's process id, or -1 when there is none. Still
  ## answered after `close` (the id of the process that was ended), so a
  ## caller can ask the OS whether it is really gone.
  if s.isNil or s.backend.isNil or s.backend.process.isNil:
    return -1
  int(s.backend.process.processID)

proc replayRunning*(s: HeadlessDebugSession): bool =
  ## Whether this session's `replay-server` is still being driven: the
  ## channel is open and the child has not exited. False after `close`.
  not s.isNil and not s.backend.isNil and not s.backend.isClosed and
    s.backend.process.running
