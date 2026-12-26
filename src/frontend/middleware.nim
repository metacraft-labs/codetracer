import
  std/[jsffi, jsconsole],
  ../common/[ct_event, ct_logging, flow_wire],
  lib/[jslib, logging],
  types,
  communication, dap,
  event_helpers
from errors import NotImplementedError
from isonim/core/batch as isoBatch import batch

# The status bar is the renderer's. The VS Code extension host's middleware
# (`ct_vscode.js`, `-d:ctInCentralExtensionContext`) runs in Node, and the UI
# graph behind `ui/status` registers browser hooks on `window` as it loads.
when not defined(ctInCentralExtensionContext):
  import ui/status


# backend(dap) <-> middleware <-> view (self-contained, can be separate: 0, 1 or more components);
var tracepointMap: JsAssoc[cstring, JsAssoc[int, Tracepoint]] = Jsassoc[cstring, JsAssoc[int, Tracepoint]]{}
var sessionCounter = 0

proc getTraceSession(name: cstring): TraceSession =
  var results = JsAssoc[int, seq[Stop]]{}
  var tracepoints: seq[Tracepoint] = @[]

  for line, trace in tracepointMap[name]:
    if trace.expression != "" and trace.isChanged:
      tracepoints.add(trace)

  result = TraceSession(
    tracepoints: tracepoints,
    lastCount: 0,
    results: results,
    id: sessionCounter
  )
  sessionCounter += 1

  return result

proc updateTraceMap(tracepoint: Tracepoint) =
  if not tracepointMap.hasKey(tracepoint.name):
    tracepointMap[tracepoint.name] = JsAssoc[int, Tracepoint]{}
    tracepointMap[tracepoint.name][tracepoint.line] = tracepoint
    return

  if not tracepointMap[tracepoint.name].hasKey(tracepoint.line):
    tracepointMap[tracepoint.name][tracepoint.line] = tracepoint
    return

  tracepointMap[tracepoint.name][tracepoint.line] = tracepoint

when not defined(ctInExtension):
  import utils
  import services / debugger_service

  proc dapInitializationHandler(dapApi: DapApi) =
    # THE SESSION THE `initialized` EVENT CAME FROM, which is not necessarily
    # the tab on screen: every tab's `DapApi` is wired here
    # (`setupMiddlewareApis`), and an event reaches the API of the session it
    # was tagged for (`event_helpers.deliverDapEvent`). It launches that
    # session's own trace on that session's own API.
    var session = data.sessionOwning(dapApi)
    if session.isNil:
      session = data.activeSession
    if session.trace.isNil:
      infoPrint "middleware: initialized before the session has a trace; nothing to launch"
      return
    infoPrint "middleware: launching trace recordingId=", $session.trace.recordingId, " folder=", $session.trace.outputFolder
    if session.liveDebugSession:
      infoPrint "middleware: live debug session selected; skipping replay trace launch"
      return

    # it's important that this is in the `dapInitializationHandler` that is
    #   in the not defined(ctInExtension) case!
    # in vscode, we assume the vscode editors handle breakpoints
    # so we do this only for our codetracer non-extension editors
    # important to send this before configurationDone: to
    #   send the existing breakpoints and sync in this way even
    # however, try to do this only after restart of subsystem
    #   as this currently is the same trace where if no source edits have been done
    #   the breakpoints should continue making sense
    #
    # TODO
    # maybe for other trace restarts, like re-record/record-test we need to delete
    #   the breakpoints or move them? not sure for now
    # for just the beginning we might also send this, if we assume this code here happens a bit later
    #   and the user has already managed to setup breakpoints or if we start
    #   having storeable breakpoints between codetracer sessions
    infoPrint "last restart kind ", $data.lastRestartKind
    if data.lastRestartKind == RestartSubsystem:
      session.services.debugger.dapSetBreakpoints()

    # in db-backend/rust: interpret as Some(Location..) in the first case
    #   and None: in the second case
    let restoreLocation = if data.lastRestartKind == RestartSubsystem:
        session.services.debugger.location.toJs
      else:
        # in this case, it should just jump to entry
        cast[JsObject](nil) # Location(path: "", line: NO_LINE)
    # Guard against config or rrBackend being nil — this can happen in web
    # mode when the DapInitialized response arrives before onInit has set
    # data.config (race between bootstrap-cache replay and DAP handshake).
    let rrWorkerPath = if not data.config.isNil and
                          not data.config.rrBackend.isNil:
        data.config.rrBackend.path
      else:
        cstring""
    session.dapApi.sendCtRequest(DapConfigurationDone, js{})
    session.dapApi.sendCtRequest(DapLaunch, js{
      traceFolder: session.trace.outputFolder,
      rawDiffIndex: session.startOptions.rawDiffIndex,
      ctRRWorkerExe: rrWorkerPath,
      restoreLocation: restoreLocation,
      # A recording's sources are read from its own copies only, unless the
      # record command registered it here (`Trace.ownRecording`).
      hostSourceReads: session.trace.ownRecording == true
    })

  proc newOperationHandler*(viewsApi: MediatorWithSubscribers, operation: NewOperation) =
    data.status.currentOperation = operation.name
    data.status.stableBusy = operation.stableBusy
    inc data.status.operationCount
    viewsApi.emit(InternalStatusUpdate, data.status)

  proc addToScratchpadHandler*(viewsApi: MediatorWithSubscribers, value: ValueWithExpression) =
    # opens again or re-focuses scratchpad panel if needed
    let openNew = data.ui.componentMapping[Content.Scratchpad].isNil or
        data.ui.componentMapping[Content.Scratchpad].len == 0 or
        data.ui.componentMapping[Content.Scratchpad].toJs[0].isUndefined or
        data.ui.componentMapping[Content.Scratchpad][0].layoutItem.isNil
    if openNew:
      data.openLayoutTab(Content.Scratchpad)

    if not data.ui.componentMapping[Content.Scratchpad][0].layoutItem.parent.isNil:
      data.ui.componentMapping[Content.Scratchpad][0].
        layoutItem.parent.setActiveContentItem(
          data.ui.componentMapping[Content.Scratchpad][0].layoutItem)
    # if there is no parent, we assume it's a visible panel
    # with only tab scratchpad
    viewsApi.emit(InternalAddToScratchpad, value)

when not defined(ctInExtension):
  var requestFailureNoticesInstalled = false
    ## Whether the one `onCtRequestFailed` observer below is installed.

proc testStopDelayMs(): int =
  ## TEST-ONLY: how long to hold a replay's `ct/complete-move` before the
  ## window takes it — `CODETRACER_TEST_DELAY_STOP_MS`, read only in the
  ## Electron renderer and only when `CODETRACER_IN_UI_TEST` is set, so no
  ## user's session ever waits on it. The scenario pack sets it (stage
  ## `delay-stop-drawing`) to widen the window between "the replay answered"
  ## and "the window shows the stop" from one frame to a measurable one: a
  ## sync condition that fires early (`replay-idle` before the stop is drawn)
  ## is then observable. The status stays busy meanwhile, as it is while any
  ## move is in flight.
  when defined(ctInExtension) or defined(ctInCentralExtensionContext):
    0
  else:
    var ms = 0
    {.emit: """
    if (typeof process !== "undefined" && process.env &&
        process.env.CODETRACER_IN_UI_TEST) {
      const n = parseInt(process.env.CODETRACER_TEST_DELAY_STOP_MS || "0", 10);
      if (n > 0) `ms` = n;
    }
    """.}
    ms

proc setupMiddlewareApis*(dapApi: DapApi, viewsApi: MediatorWithSubscribers) {.exportc.}=
  ## Connect one replay session's DAP API to its views mediator, both ways.
  ## Called once for EVERY tab's session (`ui_js.configureSessionMiddleware`),
  ## each with its own `DapApi` and mediator: a session whose middleware is
  ## not set up sends none of its panes' requests and receives none of its
  ## backend's events.
  var lastCompleteMove: MoveState = nil

  when not defined(ctInExtension):
    # A REFUSED REQUEST BECOMES A NOTIFICATION THE USER CAN READ.
    #
    # This is the seam `dap.onCtRequestFailed` declares and nothing filled in
    # until now. `sendCtRequest` is fire-and-forget by design — the callers
    # below genuinely do not want the response body — but "I do not want the
    # body" was being implemented as "I do not want to know whether it
    # worked", and a backend that answered `success: false` with a sentence
    # explaining why produced no visible change of any kind.
    #
    # `ct/notification` is the route that already works: `ui/status.nim`
    # subscribes to `CtNotification` and renders every one into the status
    # bar, and the backend emits them for its own diagnostics
    # (`dap_handler.rs`). A client-side refusal is the same class of fact and
    # belongs in the same place, so `errorMessage` is used rather than a new
    # surface — one notification list, whoever noticed the problem.
    #
    # Installed ONCE, whichever session is set up first: the hook is
    # module-level in `dap` and a list, so installing it per session would
    # show every refusal once per open tab. It routes each refusal to the
    # views of the tab that sent the request (`DapRequestOutcome.sessionId`),
    # whose own status bar lists it; a refusal for a tab that has closed
    # meanwhile goes to the tab on screen rather than nowhere.
    if not requestFailureNoticesInstalled:
      requestFailureNoticesInstalled = true
      onCtRequestFailed(proc(outcome: DapRequestOutcome) =
        # A refused step or continue brings no move, so nothing else ends
        # the operation the status bar shows ("stable: reverse-next" stayed
        # up for as long as the window did): the refusal ends it.
        if isMotionCommand(outcome.command):
          for session in data.sessions:
            if not session.isNil and not session.dapApi.isNil and
               session.dapApi.sessionId == outcome.sessionId:
              session.status.stableBusy = false
              if not session.ui.isNil and not session.ui.status.isNil:
                session.ui.status.state.stableBusy = false
                session.ui.status.redraw()
        let text = requestFailureText(outcome)
        if text.len == 0:
          return
        var views: MediatorWithSubscribers = nil
        for session in data.sessions:
          if not session.isNil and not session.dapApi.isNil and
             session.dapApi.sessionId == outcome.sessionId:
            views = session.viewsApi
            break
        if views.isNil and data.sessions.len > 0:
          views = data.viewsApi
        if not views.isNil:
          views.errorMessage(text))

  # for event in ..
  # dapApi.onRaw(DapStopped, proc(kind: CtEventKind, value: JsObject) = viewsApi.emit(DapStopped, value))

  # for event in DapFirst..DapLast
  # viewsApi.subscribeRaw(DapStepIn, proc(kind: CtEventKind, value: JsObject, sub: Subscriber) = dapApi.sendCtRequest(kind, value))
  # for event in InternalFirst..InternalLast
  # or maybe custom for each case!
  # viewsApi.subscribeRaw(InternalAddToScratchpad, proc(kind: CtEventKind, value: JsObject, sub: Subscriber) =
    # viewsApi.emit(kind, value))
  # for other custom cases, manual overrides! maybe typed
  # problem: almost nowhere actual enforcing of types
  # maybe if we combine in big variant type, then ok, but then one big type (maybe that's still better? if one field with subcase?)
  # and a function that makes it possible to set/get as raw JsObject
  # case kind: CtEventKind:
  # of DapStopped: dapStoppedData*: DapStoppedEvent
  # ..
  # so one can either take a CtEvent
  # or a payload/kind+payload
  # or directly kind+raw


  dapApi.on(DapStopped, proc(kind: CtEventKind, value: DapStoppedEvent) = viewsApi.emit(DapStopped, value))
  dapApi.on(CtLoadLocalsResponse, proc(kind: CtEventKind, value: CtLoadLocalsResponseBody) = viewsApi.emit(CtLoadLocalsResponse, value))
  dapApi.on(CtUpdatedTable, proc(kind: CtEventKind, value: CtUpdatedTableResponseBody) = viewsApi.emit(CtUpdatedTable, value))
  dapApi.on(CtUpdatedCalltrace, proc(kind: CtEventKind, value: CtUpdatedCalltraceResponseBody) =
    viewsApi.emit(CtUpdatedCalltrace, value))
  dapApi.on(CtUpdatedEvents, proc(kind: CtEventKind, value: seq[ProgramEvent]) = viewsApi.emit(CtUpdatedEvents, value))
  dapApi.on(CtUpdatedEventsContent, proc(kind: CtEventKind, value: cstring) = viewsApi.emit(CtUpdatedEventsContent, value))
  # RS-M3 — the HTTP Request panel's live tail.  The body is a span delta
  # (`spans` / `cursor` / `reset` / `source`), forwarded raw so
  # `RequestPanelComponent.register`'s subscription can hand it to the
  # ReplayDataStore without a typed intermediate that would have to be kept
  # in sync with the backend's serde shape.
  dapApi.on(CtUpdatedHttpRequests, proc(kind: CtEventKind, value: JsObject) =
    viewsApi.emit(CtUpdatedHttpRequests, value))
  proc applyCompleteMove(value: MoveState) =
    cdebug "[PIPELINE] middleware.CtCompleteMove: received from dapApi, rrTicks=" &
      $value.location.rrTicks &
      ", emitting to viewsApi"
    when not defined(ctInExtension):
      # The move belongs to the session that owns `dapApi`, which is not
      # necessarily the tab on screen: events are routed by the session they
      # were tagged with (`event_helpers.deliverDapEvent`). Its own status bar
      # takes the move; the bar draws only while its tab is shown
      # (`ui/status.nim`). With no owning session (a `DapApi` no tab holds)
      # the tab on screen keeps taking it, as before that routing.
      var owner = data.sessionOwning(dapApi)
      if owner.isNil:
        owner = data.sessions[data.activeSessionIndex]
      if not owner.ui.isNil and not owner.ui.status.isNil:
        cdebug "[PIPELINE] middleware.CtCompleteMove: refreshing status before viewsApi fan-out"
        owner.ui.status.stopSignal = value.stopSignal
        owner.ui.status.location = value.location
        owner.ui.status.state.stableBusy = false
        inc owner.ui.status.completeMoveId
        owner.ui.status.redraw()
      else:
        # Stays at ERROR, for the same reason as the twin
        # branch in `ui_js.configureSessionMiddleware`.  This handler is installed
        # by `setupMiddlewareApis`, whose sole caller is
        # `configureSessionMiddleware`, whose call sites (the trace, edit and dataset-review
        # launch handlers) all run after
        # `createUIComponents` has unconditionally built the status
        # component — so "the event beat the status bar into existence" is
        # not a state the ordinary startup path can be in, and a clean
        # trace open reaches this branch ZERO times (measured off the
        # `CODETRACER_TEST_CONSOLE_DUMP_PATH` dump).
        #
        # Keeping it at ERROR therefore adds no noise, and the condition it
        # would report — `data.ui` rebuilt without its chrome, e.g. by
        # `renderer.resetLayoutState`, or an unbuilt session's components —
        # otherwise shows up only as a status bar stuck on a stale
        # location.  The fan-out below still reaches every subscriber; it
        # is the status bar specifically that goes stale.
        cerror "[PIPELINE] middleware.CtCompleteMove: status unavailable before fan-out"
    # Wrap the entire CtCompleteMove fan-out in a single isonim batch.
    # Subscribers (the legacy CalltraceComponent / StateComponent
    # `onCompleteMove` methods, the viewsApi-level fallback that calls
    # `syncCalltraceDebuggerPosition` + `syncStoreDebuggerPosition`, and
    # any future ones) all write to ReplayDataStore signals that drive
    # the CalltraceVM/StateVM autoLoad effects.  Without batching, each
    # subscriber's writes flush observers immediately, producing several
    # redundant backend round-trips per move.  Those round-trips clobber
    # the calltrace store mid-render and leave Playwright with stale
    # `.calltrace-call-line` locators (the python/ruby sudoku navigation
    # regression).  See `isonim/core/batch.nim` for the semantics.
    let captured = value
    isoBatch.batch proc() =
      viewsApi.emit(CtCompleteMove, captured)
    lastCompleteMove = value

    when not defined(ctInExtension):
      # The same session's run state as its status bar above (`owner`).
      owner.status.stableBusy = false
      owner.status.hasStarted = true
      if not owner.isNil and owner.calmSubTabLoad and not owner.onCalmSubTabMove.isNil:
        owner.onCalmSubTabMove(owner)
  dapApi.on(CtCompleteMove, proc(kind: CtEventKind, value: MoveState) =
    # TEST-ONLY (`testStopDelayMs`): the answer held before it is drawn.
    let held = testStopDelayMs()
    if held > 0:
      discard windowSetTimeout(proc() = applyCompleteMove(value), held)
    else:
      applyCompleteMove(value)
  )

  dapApi.on(CtLoadedTerminal, proc(kind: CtEventKind, value: seq[ProgramEvent]) = viewsApi.emit(CtLoadedTerminal, value))
  dapApi.on(CtUpdatedHistory, proc(kind: CtEventKind, value: HistoryUpdate) = viewsApi.emit(CtUpdatedHistory, value))
  dapApi.on(CtCalltraceSearchResponse, proc(kind: CtEventKind, value: seq[Call]) = viewsApi.emit(CtCalltraceSearchResponse, value))
  dapApi.on(CtUpdatedTrace, proc(kind: CtEventKind, value: TraceUpdate) = viewsApi.emit(CtUpdatedTrace, value))
  dapApi.on(CtTracepointResults, proc(kind: CtEventKind, value: TracepointResultsAggregate) = viewsApi.emit(CtTracepointResults, value))
  dapApi.on(CtUpdatedFlow, proc(kind: CtEventKind, value: FlowUpdate) =
    # Every step value whole before a view reads one (`common/flow_wire`);
    # an encoding this front end does not know is the flow's error.
    let unreadable = restoreElidedFlowValuesJs(value.toJs)
    if unreadable.len > 0:
      value.error = true
      value.errorMessage = unreadable
    viewsApi.emit(CtUpdatedFlow, value))
  # `ct/notification` and `ct/launch-failed`: wired by the one proc every
  # session's wiring goes through, so the first session and each later tab
  # forward them identically.
  wireSessionNotifications(dapApi, viewsApi)
  dapApi.on(CtLoadAsmFunctionResponse, proc(kind: CtEventKind, value: Instructions) = viewsApi.emit(CtLoadAsmFunctionResponse, value.toJs))
  dapApi.on(CtUpdateExpansionResponse, proc(kind: CtEventKind, value: Location) =
    viewsApi.emit(CtUpdateExpansionResponse, value)
    when not defined(ctInExtension):
      # The editor service opens the expansion (S6). Route through the owning
      # session's editor service (falling back to the active session), and
      # ensure module-level callbacks from `sessions[0]` are inherited so
      # workspace sub-tabs never drop `CtUpdateExpansionResponse`.
      let owner = data.sessionOwning(dapApi)
      if not owner.isNil and data.sessions.len > 0 and
         not data.sessions[0].isNil and data.sessions[0] != owner:
        inheritSessionServiceCallbacks(owner.services, data.sessions[0].services)
      let editor =
        if not owner.isNil and not owner.services.isNil and
           not owner.services.editor.isNil:
          owner.services.editor
        elif not data.services.isNil:
          data.services.editor
        else:
          nil
      if not editor.isNil and not editor.onExpansionResponse.isNil:
        discard editor.onExpansionResponse(editor, value))

    #when defined(ctInExtension):
    # TODO: For now not using in the extension
    # dapApi.on(CtUpdatedFlow, proc(kind: CtEventKind, value: FlowUpdate) =
    #   if not dapApi.flowFunction.isNil:
    #     dapApi.flowFunction(dapApi.editor, value)
    # )
    # dapApi.on(CtCompleteMove, proc(kind: CtEventKind, value: MoveState) =
    #   if not dapApi.completeMoveFunction.isNil:
    #     dapApi.completeMoveFunction(dapApi.editor, value, dapApi)
    # )
  viewsApi.subscribe(InternalAddToScratchpadFromExpression, proc(kind: CtEventKind, value: cstring, sub: Subscriber) = viewsApi.emit(InternalAddToScratchpadFromExpression, value))

  when not defined(ctInExtension):
    dapApi.on(DapInitialized, proc(kind: CtEventKind, value: JsObject) = dapInitializationHandler(dapApi))
    viewsApi.subscribe(InternalNewOperation, proc(kind: CtEventKind, value: NewOperation, sub: Subscriber) =
      newOperationHandler(viewsApi, value)
    )

    viewsApi.subscribe(InternalAddToScratchpad, proc(kind: CtEventKind, value: ValueWithExpression, sub: Subscriber) =
      addToScratchpadHandler(viewsApi, value))
  else:
    # TODO: also in extension: opening again/focusing scratchpad and
    # sending to it, maybe using a handler that we pass to setupMiddlewareApis ?
    # or a global function?
    viewsApi.subscribe(InternalAddToScratchpad, proc(kind: CtEventKind, value: ValueWithExpression, sub: Subscriber) = viewsApi.emit(InternalAddToScratchpad, value))


  viewsApi.subscribe(CtNotification, proc(kind: CtEventKind, value: Notification, sub: Subscriber) = viewsApi.emit(CtNotification, value))

  # Value Origin Tracking (M4) — forward the frontend-initiated
  # `CtOriginChain` / `CtOriginSummary` events to the DAP layer. The
  # right-click context-menu item and the "Show origin" history-popover
  # item both emit `CtOriginChain` with a `ValueWithExpression` payload;
  # the middleware unwraps that into the canonical
  # `CtOriginChainArguments` JSON shape the backend expects. The
  # backend's response arrives on `CtOriginChainResponse` which
  # `dapApi.on` (further down) routes back to subscribers.
  when not defined(ctInExtension):
    viewsApi.subscribe(CtOriginChain, proc(kind: CtEventKind,
                                           value: ValueWithExpression,
                                           sub: Subscriber) =
      let args = js{
        variableName: value.expression,
        variablePath: [],
        frameId: -1,
        stepId: -1,
        threadId: 0,
        maxHops: 16,
        lazy: false,
        sessionId: "",
        classifySource: true,
      }
      dapApi.sendCtRequest(CtOriginChain, args)
    )
    dapApi.on(CtUpdatedOriginChain, proc(kind: CtEventKind,
                                         value: JsObject) =
      viewsApi.emit(CtUpdatedOriginChain, value)
    )

  viewsApi.subscribe(DapStepIn, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(DapStepOut, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(DapNext, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(DapContinue, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(DapStepBack, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(DapReverseContinue, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(DapSetBreakpoints, proc(kind: CtEventKind, value: DapSetBreakpointsArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtReverseStepIn, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtReverseStepOut, proc(kind: CtEventKind, value: DapStepArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))

  viewsApi.subscribe(CtLoadLocals, proc(kind: CtEventKind, value: LoadLocalsArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtUpdateTable, proc(kind: CtEventKind, value: UpdateTableArgs, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtLoadCalltraceSection, proc(kind: CtEventKind, value: CalltraceLoadArgs, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtEventLoad, proc(kind: CtEventKind, value: EmptyArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtLoadTerminal, proc(kind: CtEventkind, value: EmptyArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtCollapseCalls, proc(kind: CtEventkind, value: CollapseCallsArgs, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtExpandCalls, proc(kind: CtEventkind, value: CollapseCallsArgs, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtCalltraceJump, proc(kind: CtEventKind, value: Location, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtEventJump, proc(kind: CtEventKind, value: ProgramEvent, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtLoadHistory, proc(kind: CtEventKind, value: LoadHistoryArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtHistoryJump, proc(kind: CtEventKind, value: Location, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtSearchCalltrace, proc(kind: CtEventKind, value: CallSearchArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtSourceLineJump, proc(kind: CtEventKind, value: SourceLineJumpTarget, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtSourceCallJump, proc(kind: CtEventKind, value: SourceCallJumpTarget, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtLocalStepJump, proc(kind: CtEventKind, value: LocalStepJump, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtTracepointToggle, proc(kind: CtEventKind, value: TracepointId, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtTracepointDelete, proc(kind: CtEventKind, value: TracepointId, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtTraceJump, proc(kind: CtEventKind, value: ProgramEvent, sub: Subscriber) =
    dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtLoadFlow, proc(kind: CtEventKind, value: CtLoadFlowArguments, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtRunToEntry, proc(kind: CtEventKind, value: EmptyArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtRunTracepoints, proc(kind: CtEventKind, value: RunTracepointsArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtSetupTraceSession, proc(kind: CtEventKind, value: RunTracepointsArg, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(CtLoadAsmFunction, proc(kind: CtEventKind, value: FunctionLocation, sub: Subscriber) = dapApi.sendCtRequest(kind, value.toJs))
  viewsApi.subscribe(InternalLastCompleteMove, proc(kind: CtEventKind, value: EmptyArg, sub: Subscriber) =
    let message =
      if lastCompleteMove.isNil:
        "[PIPELINE] middleware.InternalLastCompleteMove: lastCompleteMove=NULL"
      else:
        "[PIPELINE] middleware.InternalLastCompleteMove: lastCompleteMove=SET (rrTicks=" &
          $lastCompleteMove.location.rrTicks & ")"
    cdebug message
    if not lastCompleteMove.isNil:
      # Batched, for exactly the reason the real `CtCompleteMove` fan-out
      # above is batched: this replays the SAME fan-out, so unbatched it
      # flushed observers once per subscriber write and drove several
      # redundant round-trips and re-renders per replay. The live path got
      # its `isoBatch.batch` wrapper and this one, which is the same event
      # by another door, did not.
      #
      # Only the pane that asked is answered. Every other pane already had
      # this move when it happened; handing it to them again made each of
      # them repeat its per-move work — an editor showing the stop reloaded
      # its flow, so a jump that opened a new file built that file's flow
      # three times. `sub` is the asker's own subscriber (a component's
      # mediator sends with its `asSubscriber`); with no asker, or one that
      # cannot be written to, the cached move is fanned out as before.
      let cached = MoveState()
      cached[] = lastCompleteMove[]
      cached.redelivered = true
      isoBatch.batch proc() =
        var answered = false
        if not sub.isNil:
          try:
            sub.emitRaw(CtCompleteMove, cached.toJs, viewsApi.asSubscriber)
            answered = true
          except NotImplementedError:
            # A bare `Subscriber` (an asker that cannot be written to).
            discard
        if not answered:
          viewsApi.emit(CtCompleteMove, cached.toJs)
  )
  viewsApi.subscribe(InternalTraceMapUpdate, proc(kind: CtEventKind, value: Tracepoint, sub: Subscriber) =
    updateTraceMap(value)
  )
  viewsApi.subscribe(CtRunTraceSession, proc(kind: CtEventKind, value: SourceLocation, sub: Subscriber) =
    let traceSession = getTraceSession(value.path)
    dapApi.sendCtRequest(
      CtRunTracepoints,
      RunTracepointsArg(
        session: traceSession,
        stopAfter: NO_LIMIT
      ).toJs
    )
  )

when defined(ctInExtension):
  when defined(ctInCentralExtensionContext):
    # we don't want this in webview
    {.emit: "module.exports.setupVsCodeExtensionViewsApi = setupVsCodeExtensionViewsApi;".}
    {.emit: "module.exports.newDapVsCodeApi = newDapVsCodeApi;".}
    {.emit: "module.exports.setupEditorApi = setupEditorApi;".}
    {.emit: "module.exports.setupMiddlewareApis = setupMiddlewareApis;".}
    {.emit: "module.exports.receive = receive;".}
    {.emit: "module.exports.newWebviewSubscriber = newWebviewSubscriber;".}
    {.emit: "module.exports.ctSourceLineJump = ctSourceLineJump".}
    {.emit: "module.exports.ctAddToScratchpad = ctAddToScratchpad".}
    {.emit: "module.exports.getRecentTraces = getRecentTraces".}
    {.emit: "module.exports.getRecentTransactions = getRecentTransactions".}
    {.emit: "module.exports.getTransactionTrace = getTransactionTrace".}
    {.emit: "module.exports.getCurrentTrace = getCurrentTrace".}
    {.emit: "module.exports.getFlowList = getFlowList".}
