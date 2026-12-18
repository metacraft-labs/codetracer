type
  CtEventKind* = enum
    CtUpdateTable,
    CtUpdatedTable,
    CtUpdateTableResponse
    CtSubscribe,
    CtLoadLocals,
    CtLoadLocalsResponse,
    CtUpdatedCalltrace,
    CtLoadCalltraceSection,
    CtCompleteMove,
    DapStopped,
    DapInitialized,
    DapCapabilities,
    DapInitialize,
    DapInitializeResponse,
    DapConfigurationDone,
    DapConfigurationDoneResponse,
    DapLaunch,
    DapLaunchResponse,
    DapOutput,
    DapStepIn,
    DapStepInResponse,
    DapStepOut,
    DapStepOutResponse,
    DapNext,
    DapNextResponse,
    DapContinue,
    DapContinueResponse,
    DapStepBack,
    DapStepBackResponse,
    DapReverseContinue,
    DapReverseContinueResponse,
    DapSetBreakpoints,
    CtReverseStepIn,
    CtReverseStepInResponse,
    CtReverseStepOut,
    CtReverseStepOutResponse,
    CtEventLoad,
    CtUpdatedEvents,
    CtUpdatedEventsContent,
    CtLoadTerminal,
    CtLoadedTerminal,
    CtCollapseCalls,
    CtExpandCalls,
    CtCalltraceJump,
    CtEventJump,
    CtLoadHistory,
    CtUpdatedHistory,
    CtHistoryJump,
    CtSearchCalltrace,
    CtCalltraceSearchResponse,
    CtSourceLineJump,
    CtSourceCallJump,
    CtLocalStepJump,
    CtTracepointToggle,
    CtTracepointDelete,
    CtTraceJump,
    CtUpdatedTrace,
    CtLoadFlow,
    CtUpdatedFlow,
    CtRunToEntry,
    CtRunTracepoints,
    CtRunTraceSession,
    CtSetupTraceSession,
    CtLoadAsmFunction,
    CtLoadAsmFunctionResponse,
    CtUpdateExpansion,
    CtUpdateExpansionResponse,
    InternalLastCompleteMove,
    InternalAddToScratchpad,
    InternalAddToScratchpadFromExpression,
    InternalStatusUpdate,
    InternalNewOperation,
    InternalTraceMapUpdate,
    CtNotification,
    # `ct/launch-failed`: the replay server's statement that a `launch` it
    # acknowledged cannot succeed, with the reason as `{message}`. It travels
    # beside the Error `ct/notification` carrying the same sentence; the
    # notification is what the status bar shows, and this event is what ends
    # the tab's busy state (`ui/status.nim`). Without a kind here the renderer
    # dropped it as an unmapped event.
    CtLaunchFailed,
    TracepointLocals,
    CtTracepointResults,
    CtFlowJump,
    CtTimelineSeek,
    CtShellEval,
    CtMcrGetRecordingHead,
    CtMcrRestoreAt,
    CtLiveRestoreAt,
    CtMcrLiveStep,
    CtSeekToGeid,
    # Value Origin Tracking (M2). See
    # codetracer-specs/GUI/Debugging-Features/Value-Origin-Tracking.md §5.2.
    CtUpdatedOriginChain,
    # Value Origin Tracking (M4) — frontend-initiated requests
    # (spec §5.3 / §5.3.2). Listed here so the IsoNim event
    # router can dispatch them through the same DapApi pipeline as
    # every other ct/* command.
    CtOriginChain,
    CtOriginChainResponse,
    CtOriginSummary,
    CtOriginSummaryResponse,
    # Column-Aware Replay Navigation (M3) — frontend-initiated requests
    # that toggle the formatted-view step-over runner.  See
    # codetracer-specs/Planned-Features/Column-Aware-Navigation.status.org §M3.
    CtSetActiveSourceView,
    CtSetActiveSourceViewResponse,
    CtInstallSourceView,
    CtInstallSourceViewResponse,
    # Request Panel live sessions (RS-M3). ``CtLoadRequestSpansSince`` is the
    # frontend-initiated poll that carries the opaque cursor; the backend
    # answers with a delta body AND emits ``CtUpdatedHttpRequests`` carrying an
    # identically-shaped body so a panel that never polls still grows.  See
    # codetracer-specs/Planned-Features/Request-Panel-Live-Sessions.milestones.org
    # §RS-M3 and codetracer-specs/GUI/Core-Panes/Request-Panel.md.
    CtLoadRequestSpansSince,
    CtUpdatedHttpRequests,
    # Viewport-Driven-Loading (HSF-V1): windowed reads a ViewModel sends
    # through `BackendService`. Each needs a kind, or `dapCommandToEventKind`
    # raises and the Electron renderer never writes the request. Their
    # answers come back to the sender's continuation (M49); the response
    # fans out as the request's own kind, as `ct/load-request-spans-since`'s.
    CtLoadRequestSpans,
    CtLoadSymbols,
    CtLoadValueElements,
    CtLoadFlowValueElements,
    CtLoadTerminalLines,
    CtLoadStepLines,
    # Multi-process sessions (M29 §5.2 / M42 §14.8). `ct/listProcesses`
    # is unusual in that the backend speaks it in BOTH directions: as a
    # request the frontend may issue, and as an unsolicited event
    # dispatched once per session load
    # (`db-backend/src/dap_server.rs::dispatch_session_load_event`).
    # Both carry the same body shape, so both route to this kind and
    # `SessionViewModel.applyListProcessesResponse` decodes either.
    CtListProcesses,
    CtListProcessesResponse,
    # M25b §5.3 / M49 — Event Log correlation-marker counterpart lookup.
    # The boundary chip's jump resolves a marker's counterpart through
    # this request; without a kind here `dapCommandToEventKind` raises
    # and the request is never written to the wire, so the click
    # resolved nothing and rotated nothing.
    CtPairIndexLookup,
    CtPairIndexLookupResponse,
    CtSequenceDiagramLoad,
    CtSequenceDiagramLoadResponse,
    CtSequenceDiagramStats,
    CtSequenceDiagramStatsResponse,
    CtSequenceDiagramJumpMatch,
    CtSequenceDiagramJumpMatchResponse,
    # M25b §5.3 / M49 — seek the active recording's timeline to a
    # marker firing's step. `EventLogVM.jumpToCounterpart` has always
    # named this command; it had no kind, so the send raised and the
    # jump landed wherever the process switch happened to leave the
    # cursor instead of on the correlated step.
    CtGotoTicks,
    # Async continuation links, Step Into Async (CoStepIn), and logical
    # fork-join group queries.
    CtAsyncLinks,
    CtAsyncLinksResponse,
    CtStepIntoAsync,
    CtStepIntoAsyncResponse,
    CtFollowContinuation,
    CtFollowContinuationResponse,

func commandToCtResponseEventKind*(command: string): CtEventKind =
  ## The `CtEventKind` a DAP **response** bearing `command` fans out as.
  ##
  ## This is the fourth of the four command tables, and until #690 it was the
  ## only one nothing checked. The other three are
  ## `EVENT_KIND_TO_DAP_MAPPING` (`src/frontend/dap.nim`), `VALID_DAP_COMMANDS`
  ## (`src/frontend/viewmodel/backend/dap_commands.nim`) and the engine's own
  ## dispatch (`src/db-backend/src/dap_server.rs`);
  ## `ci/test/dap-command-sync.py` now reconciles all four.
  ##
  ## It lives here, next to the enum it returns, rather than in `dap.nim`, for
  ## two reasons. It needs nothing from the JS FFI — it is a pure string-to-enum
  ## map — and `dap.nim` imports `std/jsffi` unconditionally, so a headless
  ## ViewModel test that has to run on the NATIVE (C) lane as well as the JS one
  ## cannot reach anything behind it. The one table with no guard therefore also
  ## had no test that could name it. `dap.nim::receiveResponse` is still the
  ## only production caller.
  ##
  ## Note what the guard does and does not check: it reconciles which commands
  ## have an arm, not which `CtEventKind` each arm returns. An arm pointing at
  ## the wrong kind is a Nim-level assertion's job — see *the poll's response
  ## round-trips through the DAP response table* in
  ## `src/tests/gui/tests/request-panel/request_panel_live_vm_test.nim`, which
  ## asserts the kind and not merely the absence of a raise.
  ##
  ## Raises `ValueError` for a command with no arm. The caller
  ## (`src/frontend/ui_js.nim::onDapReceiveResponse`) catches it and logs
  ## `dap: ignoring response for unmapped command: …`, which is the console
  ## line issue #690 reported.
  case command:
  of "ct/load-locals": CtLoadLocalsResponse
  of "initialize": DapInitializeResponse
  of "launch": DapLaunchResponse
  of "configurationDone": DapConfigurationDoneResponse
  of "stepIn": DapStepInResponse
  of "stepOut": DapStepOutResponse
  of "next": DapNextResponse
  of "continue": DapContinueResponse
  of "stepBack": DapStepBackResponse
  of "reverseContinue": DapReverseContinueResponse
  of "ct/reverseStepIn": CtReverseStepInResponse
  of "ct/reverseStepOut": CtReverseStepOutResponse
  of "ct/load-asm-function": CtLoadAsmFunctionResponse
  of "ct/update-expansion": CtUpdateExpansionResponse
  of "ct/mcr-get-recording-head": CtMcrGetRecordingHead
  of "ct/mcr-restore-at": CtMcrRestoreAt
  of "ct/live-restore-at": CtLiveRestoreAt
  of "ct/mcr-live-step": CtMcrLiveStep
  of "ct/seek-to-geid": CtSeekToGeid
  # Value Origin Tracking (M4)
  of "ct/originChain": CtOriginChainResponse
  of "ct/originSummary": CtOriginSummaryResponse
  # Column-Aware Replay Navigation (M3)
  of "ct/set-active-source-view": CtSetActiveSourceViewResponse
  of "ct/install-source-view": CtInstallSourceViewResponse
  # Request Panel live sessions (RS-M3) — issue #690.
  #
  # The response fans out as the REQUEST's own kind, not as a dedicated
  # `…Response` kind, because the two bodies are the same body: the backend
  # answers the poll with a span delta and emits `ct/updated-http-requests`
  # carrying an identically-shaped one
  # (`db-backend/src/dap_handler.rs::load_request_spans_since`). That is the
  # same shape as the five `ct/mcr-*` / `ct/seek-to-geid` arms above, and it
  # is what `ReplayDataStore.installBackendEventHandlers` was already written
  # against — its branch names `CtLoadRequestSpansSince` next to
  # `CtUpdatedHttpRequests`
  # (`src/frontend/viewmodel/store/replay_data_store.nim`), a branch that
  # could never fire while this arm was missing.
  #
  # Applying the delta twice is safe and is asserted headlessly
  # ("applying the same delta twice is idempotent",
  # `src/tests/gui/tests/request-panel/request_panel_live_vm_test.nim`):
  # `reset` replaces and a non-reset delta merges on `id`, last wins.
  of "ct/load-request-spans-since": CtLoadRequestSpansSince
  of "ct/load-request-spans": CtLoadRequestSpans
  # The engine answers both with an empty body once the call trace's
  # expansion state has changed (every request is answered, as the DAP
  # requires). The answer fans out as the request's own kind, as the
  # request-span arms above do. Nothing acts on it there: the desktop's
  # subscriptions to these kinds are on the views mediator, where they SEND
  # the request, and the one `DapApi` handler that receives every mapped kind
  # (`dap_backend.newDapBackendService`) hands it to `BackendService.onEvent`
  # handlers, each of which matches the event kinds it applies and ignores
  # the rest. So the fan-out is a no-op instead of the `ignoring response for
  # unmapped command` log line, and the caller reads the change through its
  # next `ct/load-calltrace-section`.
  of "ct/collapse-calls": CtCollapseCalls
  of "ct/expand-calls": CtExpandCalls
  # Likewise for the commands whose outcome travels in events: the moves
  # (`stopped` / `ct/complete-move`) and the tracepoint commands
  # (`ct/updated-trace`, and `ct/tracepoint-results` for a run). The engine
  # answers each with an empty body after those events; the answer fans out
  # as the request's own kind, which no handler acts on.
  of "ct/history-jump": CtHistoryJump
  of "ct/local-step-jump": CtLocalStepJump
  of "ct/run-to-entry": CtRunToEntry
  of "ct/tracepoint-toggle": CtTracepointToggle
  of "ct/tracepoint-delete": CtTracepointDelete
  of "ct/setup-trace-session": CtSetupTraceSession
  of "ct/run-tracepoints": CtRunTracepoints
  of "ct/load-symbols": CtLoadSymbols
  of "ct/load-value-elements": CtLoadValueElements
  of "ct/load-flow-value-elements": CtLoadFlowValueElements
  of "ct/load-terminal-lines": CtLoadTerminalLines
  of "ct/load-step-lines": CtLoadStepLines
  # Multi-process sessions (M42 §14.8)
  of "ct/listProcesses": CtListProcessesResponse
  of "ct/pairIndexLookup": CtPairIndexLookupResponse
  of "ct/sequence-diagram-load": CtSequenceDiagramLoadResponse
  of "ct/sequence-diagram-stats": CtSequenceDiagramStatsResponse
  of "ct/sequence-diagram-jump-match": CtSequenceDiagramJumpMatchResponse
  # Navigation jumps and seeks (#762). The engine calls respond_dap after
  # each of these, but the navigated-to position travels in the standard
  # stopped / ct/complete-move event sequence, not in the response body.
  # Mapping them to their own request kind produces a no-op fan-out (no
  # handler is subscribed to the request kind on the receiving side) and
  # stops the `ignoring response for unmapped command` log line.
  of "ct/calltrace-jump": CtCalltraceJump
  of "ct/event-jump": CtEventJump
  of "ct/event-load": CtEventLoad
  of "ct/goto-ticks": CtGotoTicks
  of "ct/async-links": CtAsyncLinksResponse
  of "ct/step-into-async": CtStepIntoAsyncResponse
  of "ct/follow-continuation": CtFollowContinuationResponse
  of "ct/source-call-jump": CtSourceCallJump
  of "ct/source-line-jump": CtSourceLineJump
  of "ct/timeline-seek": CtTimelineSeek
  of "ct/trace-jump": CtTraceJump
  # `ct/load-terminal` data arrives via the `ct/loaded-terminal` event;
  # the response is an empty acknowledgment → no-op fan-out.
  of "ct/load-terminal": CtLoadTerminal
  # `ct/search-calltrace` results travel as the `ct/calltrace-search-res`
  # event (kind `CtCalltraceSearchResponse`, handled by middleware.nim).
  # The response body duplicates that payload, so fan out as the request
  # kind to avoid double-delivering to the search handler.
  of "ct/search-calltrace": CtSearchCalltrace
  # setBreakpoints: standard DAP response, fans out as the matching kind.
  of "setBreakpoints": DapSetBreakpoints
  # The four commands below (#762) call respond_dap AND emit a
  # `ct/updated-*` event carrying the same body. Following the same
  # pattern as `ct/collapse-calls` / `ct/expand-calls` above: map the
  # response to the request's own kind, which no subscriber acts on, so
  # the fan-out is a no-op. The ViewModel receives the payload exactly
  # once, through the `ct/updated-*` event.
  of "ct/load-calltrace-section": CtLoadCalltraceSection
  of "ct/load-flow": CtLoadFlow
  of "ct/load-history": CtLoadHistory
  of "ct/update-table": CtUpdateTable
  else: raise newException(
    ValueError,
    "no ct event kind response for command: \"" & command & "\" defined")

when defined(js):
  import std / jsffi

  type
    CtRawEvent* = ref object
      kind*: CtEventKind
      value*: JsObject

type
  CtEvent*[T] = ref object
    kind*: CtEventKind
    value: T
