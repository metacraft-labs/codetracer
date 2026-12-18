import
  std/[ jsffi, jsconsole, strformat, strutils, asyncjs ],
  ../common/ct_event,
  lib/jslib,
  types,
  communication

type
  DapRequestOutcome* = object
    ## WHAT ACTUALLY HAPPENED to a `ct/...` request, as distinct from what
    ## came back in its body.
    ##
    ## Before this type existed the only thing a caller could observe was the
    ## response's `body`, and the backend answers a refusal with `body: {}`
    ## (`dap_server.rs::handle_message_browser` builds exactly that frame:
    ## `success: false`, `message: Some(...)`, `body: json!({})`). The
    ## liveness timeout also released the continuation with `js{}`. So the two
    ## were BYTE-IDENTICAL at every call site: a request the backend refused
    ## by name and a request that was never answered at all produced the same
    ## empty object, and no caller could tell which had happened — nor,
    ## therefore, render either one.
    ##
    ## That is the same defect shape as a check that cannot tell "did not run"
    ## from "failed": the diagnostic existed, reached the renderer process,
    ## and was dropped one layer above the wire.
    ##
    ## The three states are now separate fields rather than three spellings of
    ## absence:
    ## - `succeeded` — the backend answered and said `success: true`.
    ## - `timedOut`  — nothing came back within `DAP_RESPONSE_TIMEOUT_MS`.
    ##   Never set together with a `message` from the backend, because there
    ##   was no backend answer to take one from.
    ## - `message`   — THE BACKEND'S OWN SENTENCE, verbatim. Not a generic
    ##   string composed here: `toggle_breakpoint`'s named refusal, the
    ##   handshake error, "the trace handler exists but is not initialized"
    ##   are each more specific than anything this layer could invent.
    succeeded*: bool
    timedOut*: bool
    command*: cstring
    message*: cstring
    body*: JsObject
    sessionId*: int
      ## The `DapApi.sessionId` of the tab whose request this was — which
      ## tab's status bar a refusal belongs in (`middleware.setupMiddlewareApis`).

when not defined(ctInExtension):

  type
    DapApi* = ref object
      handlers*: array[CtEventKind, seq[proc(kind: CtEventKind, raw: JsObject)]]
      ipc*: Jsobject
      seq*: int
      sessionId*: int  ## M8: id of the owning ReplaySession, attached to outgoing DAP requests.
      hasReplay*: bool
      replayId*: int
        ## The replay this session's tab talks to — the id the Backend Manager
        ## answered `ct/start-replay` with for it — when `hasReplay`; set and
        ## cleared through `setReplay` (`types.assignReplay`). NOT the tab's
        ## `sessionId`: the Backend Manager numbers replays in start order and
        ## never reuses one, so the two numbers part (Stop and a new run, a
        ## refused start, a "+" tab left on the Welcome Screen). A flag beside
        ## the id rather than `-1`, because a `DapApi` built without naming
        ## the field would otherwise claim replay 0.
      routingThreadId*: int
        ## M42 §14.8: the composed thread id of the recording this session's
        ## requests go to (`setRoutingThreadId`); `0` for a single-recording
        ## session. PER SESSION: each tab's process tree chooses its own
        ## recording, and a choice made in one tab must not route another
        ## tab's requests.
      notificationsWired*: bool
        ## Whether `event_helpers.wireSessionNotifications` has already
        ## connected this API's `ct/notification` and `ct/launch-failed` to its
        ## session's views mediator. Every session's API is wired once, and a
        ## second wiring would show each notification twice.
      pendingResponses*: JsAssoc[cstring, proc(outcome: DapRequestOutcome)]
        ## M49 — in-flight `asyncSendCtRequest` continuations, keyed by
        ## the request's wire `seq`.
        ##
        ## Electron's DAP transport is one-way at the IPC layer: the
        ## renderer writes a request frame and the Backend Manager
        ## broadcasts the response back on a *separate* channel
        ## (`CODETRACER::dap-receive-response`, see
        ## `index/ipc_subsystems/dap.nim::handleFrame`). Before M49 the
        ## future `asyncSendCtRequest` returned was therefore resolved
        ## with an empty `js{}` the instant the frame was written — it
        ## announced a response it had never seen. Every ViewModel that
        ## read a resolved body got `{}`, which is why the Event Log's
        ## correlation-marker rows never rendered in the product even
        ## though `ct/event-load` answers with a populated `markers`
        ## array (pinned by `m25b_event_log_test.rs`): the VM's
        ## `applyMarkerRowsResponse` saw no `markers` key and returned.
        ##
        ## The Backend Manager already tags every response with the
        ## originating `request_seq`, so the correlation needs no new
        ## wire field — only a place to park the continuation until it
        ## arrives.

  proc newDapApi(ipc: JsObject) : DapApi =
    result = DapApi(
      seq: 0,
      sessionId: 0,
      pendingResponses: JsAssoc[cstring, proc(outcome: DapRequestOutcome)]{}
    )

else:
  import vscode
  # import ui / flow

  type
    DapApi* = ref object
      handlers*: array[CtEventKind, seq[proc(kind: CtEventKind, raw: JsObject)]]
      vscode*: VsCode
      context*: VsCodeContext
      editor*: JsObject
      sessionId*: int  ## M8: id of the owning ReplaySession (unused in extension mode for now).
      hasReplay*: bool
      replayId*: int
        ## See the fields of the same name in the desktop arm above.
      routingThreadId*: int
        ## M42 §14.8: the composed thread id of the recording this session's
        ## requests go to (`setRoutingThreadId`); `0` for a single-recording
        ## session. PER SESSION: each tab's process tree chooses its own
        ## recording, and a choice made in one tab must not route another
        ## tab's requests.
      notificationsWired*: bool
        ## See the field of the same name in the desktop arm above.
      # flowFunction*: proc(editor: JsObject)
      # completeMoveFunction*: proc(editor: JsObject, response: MoveState, dapApi: DapApi)

proc setReplay*(dap: DapApi; replayId: int) =
  ## `dap`'s tab talks to replay `replayId` from now on; none when negative.
  if dap.isNil:
    return
  dap.hasReplay = replayId >= 0
  dap.replayId = if replayId >= 0: replayId else: -1

proc replayOf*(dap: DapApi): int =
  ## The replay `dap`'s tab talks to, or `-1` when it has none.
  if dap.isNil or not dap.hasReplay: -1 else: dap.replayId

proc stampReplay*(packet: JsObject; dap: DapApi) =
  ## Name `dap`'s replay on an outgoing request (`replayId`), beside the tab's
  ## own `sessionId`: the main process selects the replay by it
  ## (`index/ipc_subsystems/dap.onDapRawMessage`), and the tab id says only
  ## which tab the answer and the events are for. A tab with no replay names
  ## none, and the main process then does not run the request on a replay
  ## another tab owns.
  if not dap.isNil and dap.hasReplay:
    packet["replayId"] = dap.replayId

type
  DapRequest* = ref object
    command*: cstring
    value*: JsObject

# From CtEventKind to DAP request commands and dap events
# empty strings represent two kind of situations:
# 1. Response CtEventKinds
# 2. Non backend related events
const EVENT_KIND_TO_DAP_MAPPING*: array[CtEventKind, cstring] = [
  CtUpdateTable: "ct/update-table",
  CtUpdatedTable: "ct/updated-table",
  CtUpdateTableResponse: "",
  CtSubscribe: "",
  CtLoadLocals: "ct/load-locals",
  CtLoadLocalsResponse: "",
  CtUpdatedCalltrace: "ct/updated-calltrace",
  CtLoadCalltraceSection: "ct/load-calltrace-section",
  CtCompleteMove: "ct/complete-move",
  DapStopped: "stopped",
  DapInitialized: "initialized",
  DapCapabilities: "capabilities",
  DapInitialize: "initialize",
  DapInitializeResponse: "",
  DapConfigurationDone: "configurationDone",
  DapConfigurationDoneResponse: "",
  DapLaunch: "launch",
  DapLaunchResponse: "",
  DapOutput: "output",
  DapStepIn: "stepIn",
  DapStepInResponse: "",
  DapStepOut: "stepOut",
  DapStepOutResponse: "",
  DapNext: "next",
  DapNextResponse: "",
  DapContinue: "continue",
  DapContinueResponse: "",
  DapStepBack: "stepBack",
  DapStepBackResponse: "",
  DapReverseContinue: "reverseContinue",
  DapReverseContinueResponse: "",
  DapSetBreakpoints: "setBreakpoints",
  CtReverseStepIn: "ct/reverseStepIn",
  CtReverseStepInResponse: "",
  CtReverseStepOut: "ct/reverseStepOut",
  CtReverseStepOutResponse: "",
  CtEventLoad: "ct/event-load",
  CtUpdatedEvents: "ct/updated-events",
  CtUpdatedEventsContent: "ct/updated-events-content",
  CtLoadTerminal: "ct/load-terminal",
  CtLoadedTerminal: "ct/loaded-terminal",
  CtCollapseCalls: "ct/collapse-calls",
  CtExpandCalls: "ct/expand-calls",
  CtCalltraceJump: "ct/calltrace-jump",
  CtEventJump: "ct/event-jump",
  CtLoadHistory: "ct/load-history",
  CtUpdatedHistory: "ct/updated-history",
  CtHistoryJump: "ct/history-jump",
  CtSearchCalltrace: "ct/search-calltrace",
  CtCalltraceSearchResponse: "ct/calltrace-search-res",
  CtSourceLineJump: "ct/source-line-jump",
  CtSourceCallJump: "ct/source-call-jump",
  CtLocalStepJump: "ct/local-step-jump",
  CtTracepointToggle: "ct/tracepoint-toggle",
  CtTracepointDelete: "ct/tracepoint-delete",
  CtTraceJump: "ct/trace-jump",
  CtUpdatedTrace: "ct/updated-trace",
  CtLoadFlow: "ct/load-flow",
  CtUpdatedFlow: "ct/updated-flow",
  CtRunToEntry: "ct/run-to-entry",
  CtRunTracepoints: "ct/run-tracepoints",
  CtRunTraceSession: "ct/run-trace-session",
  CtSetupTraceSession: "ct/setup-trace-session",
  CtLoadAsmFunction: "ct/load-asm-function",
  CtLoadAsmFunctionResponse: "",
  CtUpdateExpansion: "ct/update-expansion",
  CtUpdateExpansionResponse: "",
  InternalLastCompleteMove: "internal/last-complete-move",
  InternalAddToScratchpad: "",
  InternalAddToScratchpadFromExpression: "",
  InternalStatusUpdate: "",
  InternalNewOperation: "",
  InternalTraceMapUpdate: "",
  CtNotification: "ct/notification",
  CtLaunchFailed: "ct/launch-failed",
  TracepointLocals: "tracepoint-locals",
  CtTracepointResults: "ct/tracepoint-results",
  CtFlowJump: "ct/flow-jump",
  CtTimelineSeek: "ct/timeline-seek",
  CtShellEval: "ct/shell-eval",
  CtMcrGetRecordingHead: "ct/mcr-get-recording-head",
  CtMcrRestoreAt: "ct/mcr-restore-at",
  CtLiveRestoreAt: "ct/live-restore-at",
  CtMcrLiveStep: "ct/mcr-live-step",
  CtSeekToGeid: "ct/seek-to-geid",
  # Value Origin Tracking (M2) — the backend emits an event alongside the
  # `ct/originChain` response so frontends can react to lazy continuations
  # without re-issuing the request (spec §5.2).
  CtUpdatedOriginChain: "ct/updated-origin-chain",
  # Value Origin Tracking (M4) — frontend-initiated requests
  # (spec §5.3 + §5.3.2). The response CtEventKinds use empty strings
  # because the dispatch table only maps the request side; responses
  # are routed via `toCtDapResponseEventKind` below.
  CtOriginChain: "ct/originChain",
  CtOriginChainResponse: "",
  CtOriginSummary: "ct/originSummary",
  CtOriginSummaryResponse: "",
  # Column-Aware Replay Navigation (M3) — frontend-initiated requests.
  CtSetActiveSourceView: "ct/set-active-source-view",
  CtSetActiveSourceViewResponse: "",
  CtInstallSourceView: "ct/install-source-view",
  CtInstallSourceViewResponse: "",
  # Request Panel live sessions (RS-M3).  Both directions are registered here
  # so ``DAP_TO_EVENT_KIND_MAPPING`` (derived below) resolves the request name
  # for ``dapCommandToEventKind`` and the event name for
  # ``dapEventToCtEventKind`` without any further wiring.
  CtLoadRequestSpansSince: "ct/load-request-spans-since",
  CtUpdatedHttpRequests: "ct/updated-http-requests",
  # Viewport-Driven-Loading (HSF-V1) windowed reads, sent by ViewModels.
  CtLoadRequestSpans: "ct/load-request-spans",
  CtLoadSymbols: "ct/load-symbols",
  CtLoadValueElements: "ct/load-value-elements",
  CtLoadFlowValueElements: "ct/load-flow-value-elements",
  CtLoadTerminalLines: "ct/load-terminal-lines",
  CtLoadStepLines: "ct/load-step-lines",
  # Multi-process sessions (M29 §5.2 / M42 §14.8). The same command
  # string names both the request the frontend may issue and the
  # session-load event the backend dispatches unsolicited, so a single
  # mapping entry serves `asyncSendCtRequest` and `receiveEvent`.
  CtListProcesses: "ct/listProcesses",
  CtListProcessesResponse: "",
  # M25b §5.3 — Event Log boundary-chip counterpart lookup.
  CtPairIndexLookup: "ct/pairIndexLookup",
  CtPairIndexLookupResponse: "",
  CtSequenceDiagramLoad: "ct/sequence-diagram-load",
  CtSequenceDiagramLoadResponse: "",
  CtSequenceDiagramStats: "ct/sequence-diagram-stats",
  CtSequenceDiagramStatsResponse: "",
  CtSequenceDiagramJumpMatch: "ct/sequence-diagram-jump-match",
  CtSequenceDiagramJumpMatchResponse: "",
  CtGotoTicks: "ct/goto-ticks",
  CtAsyncLinks: "ct/async-links",
  CtAsyncLinksResponse: "",
  CtStepIntoAsync: "ct/step-into-async",
  CtStepIntoAsyncResponse: "",
  CtFollowContinuation: "ct/follow-continuation",
  CtFollowContinuationResponse: "",
]

# ---------------------------------------------------------------------------
# Multi-process request routing (M42 §14.8).
#
# `db-backend/src/dap_server.rs::handle_request_via_session` selects
# which recording of a multi-trace session serves a request purely from
# the request's `threadId` argument (composed as `slot << 24 | inner`,
# see `session_handler.rs::compose_thread_id`); a request without one
# falls back to slot 0, the first `[[trace]]` in `session.toml`.
#
# The renderer therefore has exactly one lever for "which process am I
# debugging": the `threadId` it stamps on outgoing requests. Rather
# than thread an id through every call site (the legacy step path in
# `renderer.nim` hardcodes `DapStepArguments(threadId: 1)`), we stamp it
# once here, at the single choke point every DAP request passes
# through.
#
# `0` means "not a multi-process session" and leaves every request
# byte-identical to the pre-M42 wire, so single-recording sessions —
# i.e. every existing test — are unaffected. The process tree installs
# a real id via `setRoutingThreadId` only once a session with more than
# one recording reports its process list. The id is the SESSION's
# (`DapApi.routingThreadId`): every window tab is its own session with its
# own process tree.
# ---------------------------------------------------------------------------

proc isMissingArgs(value: JsObject): bool {.
  importjs: "((function(v) { return v === undefined || v === null; })(#))".}
  ## `null`/`undefined` probe for a request's `arguments` slot. Nim's
  ## `isNil` covers `null` but not `undefined`, and both reach here from
  ## call sites that pass a bare `js{}` or omit the argument entirely.

proc setRoutingThreadId*(dap: DapApi; threadId: int) =
  ## Route `dap`'s subsequent requests — one session's — to the recording
  ## owning `threadId`. Pass `0` to restore the default (slot 0) routing.
  if not dap.isNil:
    dap.routingThreadId = threadId

var DAP_TO_EVENT_KIND_MAPPING = JsAssoc[cstring, CtEventKind]{}

for kind, command in EVENT_KIND_TO_DAP_MAPPING:
  if command != "":
    DAP_TO_EVENT_KIND_MAPPING[command] = kind

proc dapCommandToEventKind*(command: cstring): CtEventKind =
  ## Convert a DAP command string (e.g. "ct/load-locals") to its
  ## corresponding CtEventKind.  Used by the RealBackendService adapter
  ## to translate BackendService string commands into DapApi calls.
  ## Raises ValueError if the command is not in the mapping.
  if DAP_TO_EVENT_KIND_MAPPING.hasKey(command):
    DAP_TO_EVENT_KIND_MAPPING[command]
  else:
    raise newException(
      ValueError,
      "no ct event kind for command: \"" & $command & "\" defined"
    )

func toCtDapResponseEventKind*(kind: CtEventKind): CtEventKind =
  # TODO: based on $kind? or mapping?
  case kind:
  of CtLoadLocals: CtLoadLocalsResponse
  of DapInitialize: DapInitializeResponse
  of DapLaunch: DapLaunchResponse
  of DapStepIn: DapStepInResponse
  of DapStepOut: DapStepOutResponse
  of DapNext: DapNextResponse
  of DapContinue: DapContinueResponse
  of DapStepBack: DapStepBackResponse
  of DapReverseContinue: DapReverseContinueResponse
  of CtReverseStepIn: CtReverseStepInResponse
  of CtReverseStepOut: CtReverseStepOutResponse
  of CtMcrGetRecordingHead: CtMcrGetRecordingHead
  of CtMcrRestoreAt: CtMcrRestoreAt
  of CtLiveRestoreAt: CtLiveRestoreAt
  of CtMcrLiveStep: CtMcrLiveStep
  of CtSeekToGeid: CtSeekToGeid
  # Value Origin Tracking (M4)
  of CtOriginChain: CtOriginChainResponse
  of CtOriginSummary: CtOriginSummaryResponse
  # Column-Aware Replay Navigation (M3)
  of CtSetActiveSourceView: CtSetActiveSourceViewResponse
  of CtInstallSourceView: CtInstallSourceViewResponse
  # Multi-process sessions (M42 §14.8)
  of CtListProcesses: CtListProcessesResponse
  of CtPairIndexLookup: CtPairIndexLookupResponse
  of CtSequenceDiagramLoad: CtSequenceDiagramLoadResponse
  of CtSequenceDiagramStats: CtSequenceDiagramStatsResponse
  of CtSequenceDiagramJumpMatch: CtSequenceDiagramJumpMatchResponse
  of CtAsyncLinks: CtAsyncLinksResponse
  of CtStepIntoAsync: CtStepIntoAsyncResponse
  of CtFollowContinuation: CtFollowContinuationResponse
  else: raise newException(ValueError, fmt"no response ct event kind for {kind} defined")


func toDapCommandOrEvent(kind: CtEventKind): cstring =
  if EVENT_KIND_TO_DAP_MAPPING[kind] != "":
    EVENT_KIND_TO_DAP_MAPPING[kind]
  else:
    raise newException(ValueError, fmt"not mapped to request command yet: {kind}")


func commandToCtResponseEventKind(command: cstring): CtEventKind =
  ## The response table used to live here, as a hand-written `case` no guard
  ## read — which is how `ct/load-request-spans-since` came to be present in
  ## the other three command tables and absent from this one (#690). It is now
  ## `ct_event.commandToCtResponseEventKind`: pure Nim, so a headless ViewModel
  ## test running on the native (C) lane can call it — this module cannot be
  ## compiled there at all, because it imports `std/jsffi` unconditionally —
  ## and reconciled against the other three by `ci/test/dap-command-sync.py`.
  ## This wrapper only bridges the `cstring` the DAP wire hands us to the
  ## `string` the shared table takes.
  ct_event.commandToCtResponseEventKind($command)


proc dapEventToCtEventKind*(event: cstring): CtEventKind =
  console.log cstring"CONVERTING EVENT: ", event
  if DAP_TO_EVENT_KIND_MAPPING.hasKey(event):
    DAP_TO_EVENT_KIND_MAPPING[event]
  else:
    raise newException(
      ValueError,
      "no ct event kind for this string: \"" & $event & "\" defined"
    )

### DapApi procedures:

# Read/bump accessors for the `seq` field. The field is named after
# the DAP wire-format key (`seq`), which collides with Nim's `seq[T]`
# typedesc inside the `js{}` literal macro's field-access probe — see
# the call site in `renderer.nim`. dap.nim's own import set does not
# trip the lookup ambiguity, so we expose the access through a typed
# accessor here and call it from the noisy module. Only the
# non-extension `DapApi` carries this field; in `-d:ctInExtension`
# builds DAP dispatch goes through the VSCode runtime.
when not defined(ctInExtension):
  proc readSeq*(dap: DapApi): int {.inline.} = dap.seq
  proc bumpSeq*(dap: DapApi) {.inline.} = dap.seq += 1

proc on*[T](dap: DapApi, kind: CtEventKind, handler: proc(kind: CtEventKind, value: T)) =
  dap.handlers[kind].add(proc(kind: CtEventKind, rawValue: JsObject) =
    handler(kind, rawValue.to(T)))

var privateFlowInterceptor: proc(dap: DapApi; rawValue: JsObject): bool = nil

proc setPrivateFlowInterceptor*(interceptor: proc(dap: DapApi; rawValue: JsObject): bool) =
  ## Install or clear an exclusive interceptor for `CtUpdatedFlow` events
  ## belonging to background LiveDiff multi-invocation probes so they never
  ## clobber the active editor's `FlowVM` window.
  privateFlowInterceptor = interceptor

proc receive*(dap: DapApi, kind: CtEventKind, rawValue: JsObject) =
  if kind == CtUpdatedFlow and not privateFlowInterceptor.isNil:
    try:
      if privateFlowInterceptor(dap, rawValue):
        return
    except:
      echo "dap private flow interceptor error: ", getCurrentExceptionMsg()
  for handler in dap.handlers[kind]:
    try:
      handler(kind, rawValue)
    except:
      echo "dap handler error: ", getCurrentExceptionMsg()
      echo "   kind: ", kind
      console.log cstring"rawValue: ", rawValue

proc receiveResponse*(dap: DapApi, command: cstring, rawValue: JsObject) =
  dap.receive(commandToCtResponseEventKind(command), rawValue)

proc receiveEvent*(dap: DapApi, event: cstring, rawValue: JsObject) =
  dap.receive(dapEventToCtEventKind(event), rawValue)

# ---------------------------------------------------------------------------
# Request identity carried to the answer
# ---------------------------------------------------------------------------

type
  CtRequestTracker = object
    kind: CtEventKind
    onSent: proc(requestId: cstring)
    onAnswered: proc(requestId: cstring)

var ctRequestTrackers: seq[CtRequestTracker] = @[]

var privateCtRequests = JsAssoc[cstring, bool]{}
  ## The requests (`ctRequestId`) whose answers are their sender's alone: a
  ## WebAssembly core's, sent through its tab's connection
  ## (`web_core/renderer_transport.nim`). The core keeps its own ViewModels;
  ## fanning its answers out as well would hand them to the renderer's, which
  ## did not ask — a value origin the core's row asked for would open the
  ## renderer's side panel as if "Show value origin" had been chosen there.

const CtRequestIdField* = cstring"ctRequestId"
  ## The key under which `deliverDapResponse` writes the answering request's
  ## identity into a TRACKED response's `body`, before the fan-out. A
  ## subscriber receives only the body, so the body is where the identity has
  ## to travel.

proc trackCtRequests*(kind: CtEventKind;
                      onSent: proc(requestId: cstring);
                      onAnswered: proc(requestId: cstring)) =
  ## Name every `kind` request and its answer by one identity.
  ##
  ## `onSent(id)` runs as the request is written — from the ONE send path
  ## (`dispatchCtRequest`), whoever issued it — and the answer's `body`
  ## carries the same `id` under `CtRequestIdField` to every fan-out
  ## subscriber. `onAnswered(id)` runs once the fan-out has finished.
  ##
  ## WHY THIS EXISTS: an answer is otherwise anonymous. `receiveResponse` hands
  ## subscribers the body alone, so a consumer that needs to know WHICH request
  ## a body answers — `ct/load-locals`, whose answer is about the stop it was
  ## asked at — could only count, and counting desynchronises as soon as two
  ## callers send the command or two subscribers receive the answer.
  ##
  ## The identity is the transport's own (`ctRequestId`: the sending
  ## `DapApi`'s session and its wire `seq`, echoed back as `request_seq`), so
  ## no new wire field is needed. In `-d:ctInExtension` builds there is no
  ## `seq` and nothing fires: answers arrive untagged.
  ctRequestTrackers.add CtRequestTracker(
    kind: kind, onSent: onSent, onAnswered: onAnswered)

proc isTracked(kind: CtEventKind): bool =
  for t in ctRequestTrackers:
    if t.kind == kind:
      return true
  false

proc ctRequestSessionId*(requestId: cstring): int =
  ## The session id `ctRequestId` wrote into `requestId` — which tab's
  ## `DapApi` sent the request, so an observer of every tab's requests
  ## (`trackCtRequests`) can act on that tab's ViewModels. -1 for an id
  ## this module did not make.
  let text = $requestId
  var colon = -1
  for i, c in text:
    if c == ':':
      colon = i
      break
  if colon <= 0:
    return -1
  result = 0
  for i in 0 ..< colon:
    let c = text[i]
    if c < '0' or c > '9':
      return -1
    result = result * 10 + (ord(c) - ord('0'))

proc ctRequestIdOf*(body: JsObject): cstring =
  ## The identity `deliverDapResponse` wrote into a tracked answer's body, or
  ## "" for an answer that carries none.
  if body.isNil or jsTypeOf(body) != cstring"object":
    return cstring""
  let v = body[CtRequestIdField]
  if v.isNil or jsTypeOf(v) != cstring"string":
    return cstring""
  v.to(cstring)

when not defined(ctInExtension):
  import errors

  proc stringify(o: JsObject): cstring {.importjs: "JSON.stringify(#)".}

  proc setResponseTimeout(cb: proc(); delayMs: int) {.importjs: "setTimeout(#, #)".}

  func jsHasOwn(obj: JsObject; key: cstring): bool {.
    importjs: "Object.prototype.hasOwnProperty.call(# || {}, #)", noSideEffect.}
    ## Presence probe that tolerates `null`/`undefined` receivers — a
    ## response frame can reach us without a `body`, and calling
    ## `.hasOwnProperty` on `undefined` throws.

  proc jsDeleteKey[A, B](a: JsAssoc[A, B]; key: A) {.importjs: "delete #[#]".}

  proc ensurePendingResponses(dap: DapApi) =
    ## Lazily create the pending-response table.
    ##
    ## `newDapApi` is not the only way a `DapApi` comes into existence:
    ## `types.nim` and `ui/session_switch.nim` build one from an object
    ## literal per replay session, so a field initialised only in the
    ## constructor is nil on every session the user opens after the
    ## first. Initialising on first use keeps the invariant with the
    ## code that depends on it instead of spread across every
    ## construction site.
    if dap.pendingResponses.isNil:
      dap.pendingResponses = JsAssoc[cstring, proc(outcome: DapRequestOutcome)]{}

  const DAP_RESPONSE_TIMEOUT_MS* = 60_000
    ## M49 — how long a request waits for its response before its
    ## continuation is released with an empty body.
    ##
    ## The timeout is a liveness guard, not a policy: a handler that
    ## answers with events only (or a request the backend drops on the
    ## floor) must not leave a ViewModel's loading state pinned
    ## forever. Releasing with `js{}` reproduces exactly the value
    ## every caller received before M49, so the worst case after this
    ## change is the pre-M49 behaviour arriving late rather than a new
    ## failure mode.

  proc isMotionCommand*(command: cstring): bool =
    ## A request that moves the replay (a step, a continue, either way). The
    ## status bar shows it as the running operation until the move arrives
    ## (`CtCompleteMove`); a refused one brings no move, so its refusal is
    ## what ends it.
    command in [cstring"next", cstring"stepIn", cstring"stepOut",
                cstring"continue", cstring"stepBack", cstring"reverseContinue",
                cstring"ct/reverseStepIn", cstring"ct/reverseStepOut",
                cstring"ct/step"]

  proc requestFailureText*(outcome: DapRequestOutcome): cstring =
    ## The sentence a user reads when a request they triggered did not
    ## succeed — or "" when it did, which is what keeps this from firing on
    ## healthy traffic.
    ##
    ## THE THREE OUTCOMES GET THREE DIFFERENT SENTENCES, and that is the
    ## whole requirement. A pane that shows the same thing for "refused
    ## instantly" and "still working after 30s" has not removed the
    ## ambiguity, only moved it.
    ##
    ## - A refusal quotes THE BACKEND'S OWN WORDS. `toggle_breakpoint`'s
    ##   named refusal for an unknown id, `handshake_error`, "the trace
    ##   handler exists but is not initialized" — each says something this
    ##   layer could not have known and a user can act on. Composing a
    ##   generic "the request failed" here would throw away the only part
    ##   worth reading, which is precisely what dropping `message` did.
    ## - A refusal with an EMPTY message still says it was refused, and says
    ##   that no reason was given, rather than falling through to silence.
    ## - A timeout says it TIMED OUT and deliberately does not say "refused":
    ##   nothing refused anything, nothing answered at all, and the backend
    ##   may still be working on it.
    if outcome.succeeded:
      return cstring""
    let named =
      if outcome.command.len > 0: outcome.command else: cstring"the request"
    if outcome.timedOut:
      return cstring(&"{named} got no answer from the debugger after " &
        $(DAP_RESPONSE_TIMEOUT_MS div 1000) & " seconds")
    if outcome.message.len == 0:
      return cstring(&"the debugger refused {named}, without saying why")
    cstring(&"the debugger refused {named}: {outcome.message}")

  proc isSupersededFlowRefusal*(outcome: DapRequestOutcome): bool =
    ## Whether `outcome` is the engine's answer to a `ct/load-flow` that a
    ## newer one of the same `flowMode` superseded, before it started or
    ## while it ran: `success: false`, a `message` that starts with
    ## `superseded`.
    ##
    ## Nothing failed there: the engine skipped the flow of a stop the user
    ## has already left and is computing the newer one. Painted as a failure,
    ## every quick step on a slow recording would add a notification.
    not outcome.succeeded and not outcome.timedOut and
      outcome.command == cstring"ct/load-flow" and
      ($outcome.message).startsWith("superseded")

  var ctRequestFailedObservers: seq[proc(outcome: DapRequestOutcome)] = @[]

  proc onCtRequestFailed*(handler: proc(outcome: DapRequestOutcome)) =
    ## Register interest in every `sendCtRequest` that does not succeed.
    ##
    ## A SEAM RATHER THAN A DIRECT CALL because the notification system lives
    ## in `event_helpers`/`middleware`, which already import this module —
    ## calling into it from here is a cycle. This mirrors the pattern the Test
    ## Results pane uses for `runTests`: the transport declares the seam and
    ## the wiring layer fills it in. With nobody registered, a refusal is
    ## logged and dropped exactly as it was before.
    ##
    ## A LIST, NOT ONE SLOT, because a refusal is two different facts to two
    ## different places and they must not have to fight over the hook: the
    ## status bar has to SAY what happened, and the pane that made the request
    ## has to STOP CLAIMING IT IS LOADING. A single assignable hook would let
    ## whichever module initialised second silently disable the other, which
    ## is the kind of defect this whole change exists to stop shipping.
    ##
    ## Module-level rather than per-`DapApi`: every replay session's refusals
    ## go to the same status bar, and a per-session hook would silently drop
    ## the second tab's.
    if not handler.isNil:
      ctRequestFailedObservers.add(handler)

  proc notifyCtRequestFailed*(outcome: DapRequestOutcome) =
    ## Fan a failed outcome out to every observer.
    ##
    ## Each is isolated: an observer that raises must not stop the ones after
    ## it from running, or a bug in the pane's cleanup would take the user's
    ## only notification down with it.
    for handler in ctRequestFailedObservers:
      try:
        handler(outcome)
      except:
        console.log cstring"ct request failure observer raised: ",
          cstring(getCurrentExceptionMsg())

  proc ctRequestId*(dap: DapApi; requestSeq: int): cstring =
    ## The identity of request `requestSeq` sent through `dap`: its session
    ## and wire `seq`. Every replay session's `DapApi` numbers from zero, so
    ## the `seq` alone is not unique.
    cstring($dap.sessionId & ":" & $requestSeq)


  proc resolvePendingDapResponse*(dap: DapApi, raw: JsObject) =
    ## M49 — hand a DAP response frame to the `asyncSendCtRequest`
    ## continuation that is waiting for it, if any.
    ##
    ## Keyed on the DAP wire field `request_seq`, which
    ## `index/ipc_subsystems/dap.nim` forwards untouched from the
    ## Backend Manager. A response with no `request_seq`, or one whose
    ## sender has already timed out, is simply not claimed — the
    ## legacy `receiveResponse` fan-out still delivers it to every
    ## `dap.on(...)` subscriber either way, so this is purely
    ## additive.
    if dap.isNil or dap.pendingResponses.isNil or raw.isNil:
      return
    if not jsHasOwn(raw, cstring"request_seq"):
      return
    let key = cstring($(raw["request_seq"].to(int)))
    if not dap.pendingResponses.hasKey(key):
      return
    let pending = dap.pendingResponses[key]
    dap.pendingResponses.jsDeleteKey(key)
    let body = if jsHasOwn(raw, cstring"body"): raw["body"] else: js{}

    # `success` AND `message` ARE READ HERE, and this is the fix.
    #
    # They were on the wire all along — `handle_message_browser` has been
    # sending `success: false` with the refusal's own sentence in `message`
    # since it learned to answer an `Err` with a response instead of letting
    # the worker die. This proc simply threw both away and handed on `body`,
    # which for every failure is `{}`.
    #
    # A frame with no `success` key is treated as a SUCCESS, not a failure:
    # DAP makes the field mandatory on responses, but events and any
    # hand-rolled frame that reaches here without one must not be reported to
    # the user as a refusal. Defaulting the other way would make the
    # notification fire on traffic that never failed.
    let succeeded =
      if jsHasOwn(raw, cstring"success"): raw["success"].to(bool) else: true
    let message =
      if jsHasOwn(raw, cstring"message"): raw["message"].to(cstring) else: cstring""
    let command =
      if jsHasOwn(raw, cstring"command"): raw["command"].to(cstring) else: cstring""

    pending(DapRequestOutcome(
      succeeded: succeeded,
      timedOut: false,
      command: command,
      message: message,
      body: body))

  proc dispatchCtRequest(dap: DapApi,
                         kind: CtEventKind,
                         rawValue: JsObject,
                         onOutcome: proc(outcome: DapRequestOutcome);
                         private = false) =
    ## Write one `ct/...` request frame and hand its OUTCOME to `onOutcome`.
    ##
    ## The single send path. It exists so that the two ways of issuing a
    ## request — `asyncSendCtRequest`, which wants the body, and
    ## `sendCtRequest`, which wants to know whether it was refused — cannot
    ## drift apart in how they park continuations, stamp thread ids or time
    ## out. Before this split, `sendCtRequest` was `discard
    ## dap.asyncSendCtRequest(...)` and the second question had no answer at
    ## all.

    # M42 §14.8 — stamp the active recording's composed thread id so the
    # session router in `dap_server.rs` dispatches to the process the
    # user selected in the process tree. No-op (and no allocation) for
    # single-recording sessions, where the session's `routingThreadId` is 0.
    var args = rawValue
    if dap.routingThreadId != 0:
      if isMissingArgs(args):
        args = JsObject{}
      args["threadId"] = dap.routingThreadId

    let requestSeq = dap.seq
    let command = toDapCommandOrEvent(kind)
    let packet = JsObject{
      seq:        requestSeq,
      `type`:     cstring"request",
      command:    command,
      arguments:  args
    }

    dap.seq += 1

    # M8: the TAB's id, which the answer and the events come back tagged
    # with; and the tab's REPLAY, which the main process selects the request
    # onto (`stampReplay`). Two numbers: see `DapApi.replayId`.
    packet["sessionId"] = dap.sessionId
    packet.stampReplay(dap)

    # M49 — park the continuation under this request's `seq` *before*
    # writing the frame. The IPC round-trip cannot complete inside this
    # synchronous block, but registering first keeps the ordering
    # obviously correct rather than merely true in practice.
    let key = cstring($requestSeq)
    let api = dap
    api.ensurePendingResponses()
    var settled = false
    api.pendingResponses[key] = proc(outcome: DapRequestOutcome) =
      if settled:
        return
      settled = true
      var claimed = outcome
      # The response frame's `command` is authoritative when present, but a
      # frame that arrived without one must still name the request the user
      # is waiting on — otherwise the notification says "something failed".
      if claimed.command.len == 0:
        claimed.command = command
      claimed.sessionId = api.sessionId
      onOutcome(claimed)
    setResponseTimeout(proc() =
      if settled:
        return
      settled = true
      api.pendingResponses.jsDeleteKey(key)
      # A TIMEOUT IS ITS OWN OUTCOME, and saying so is half the point of
      # `DapRequestOutcome`. `succeeded: false` with `timedOut: true` and no
      # `message`: nothing answered, so there is no backend sentence to
      # quote, and the caller must not present this as a refusal — the
      # backend may still be working.
      onOutcome(DapRequestOutcome(
        succeeded: false,
        timedOut: true,
        command: command,
        message: cstring"",
        body: js{},
        sessionId: api.sessionId)), DAP_RESPONSE_TIMEOUT_MS)
    # THE REQUEST IS NAMED BEFORE IT IS WRITTEN, from this one send path, so
    # no caller can issue a tracked request its answer cannot be matched to.
    # A PRIVATE request's answer is its sender's alone (`privateCtRequests`):
    # nobody else tracks it either.
    if private:
      privateCtRequests[ctRequestId(api, requestSeq)] = true
    elif isTracked(kind):
      let requestId = ctRequestId(api, requestSeq)
      for t in ctRequestTrackers:
        if t.kind == kind and not t.onSent.isNil:
          t.onSent(requestId)
    api.ipc.send("CODETRACER::dap-raw-message", packet)

  proc sendCtRequestForOutcome*(dap: DapApi,
                                kind: CtEventKind,
                                rawValue: JsObject,
                                onOutcome: proc(outcome: DapRequestOutcome);
                                private = false) =
    ## `dispatchCtRequest` for a caller that relays the whole outcome rather
    ## than reading a body: the WebAssembly panes' transport
    ## (`web_core/renderer_transport.nim`), which answers its core in DAP's
    ## own shape and so has to tell a refusal and a timeout from an answer.
    ## `private`: the answer goes to `onOutcome` only, not to the renderer's
    ## subscribers (`privateCtRequests`).
    dap.dispatchCtRequest(kind, rawValue, onOutcome, private)

  proc asyncSendCtRequest*(dap: DapApi,
                         kind: CtEventKind,
                         rawValue: JsObject): Future[JsObject] =
    ## Unchanged in shape for its 16 callers: still `Future[JsObject]`, still
    ## resolved with the response `body`, still `js{}` when nothing came back.
    ## The outcome is available to anyone who needs it via
    ## `dispatchCtRequest`; forcing every existing caller to destructure one
    ## would have been a wide change for no gain at sites that only read a
    ## body.
    newPromise proc(resolve: proc(response: JsObject)) =
      dap.dispatchCtRequest(kind, rawValue, proc(outcome: DapRequestOutcome) =
        resolve(outcome.body))

  proc asyncSendCtRequestMarkingTimeouts*(dap: DapApi,
                                          kind: CtEventKind,
                                          rawValue: JsObject): Future[JsObject] =
    ## `asyncSendCtRequest`, except that a request nothing answered within
    ## `DAP_RESPONSE_TIMEOUT_MS` resolves with `{"timedOut": true}` instead
    ## of the empty body a refusal leaves: the backend may still be working
    ## on it. The ViewModel store's transport (`dap_backend`) sends with it.
    newPromise proc(resolve: proc(response: JsObject)) =
      dap.dispatchCtRequest(kind, rawValue, proc(outcome: DapRequestOutcome) =
        if outcome.timedOut:
          resolve(js{timedOut: true})
        else:
          resolve(outcome.body))


else:
  proc sendCtRequest*(dap: DapApi, kind: CtEventKind, rawValue: JsObject)

  proc resolvePendingDapResponse*(dap: DapApi, raw: JsObject) =
    ## The extension arm's counterpart to M49's continuation table, and it is
    ## deliberately a no-op RATHER THAN ABSENT.
    ##
    ## There is nothing to settle here. In `-d:ctInExtension` builds
    ## `asyncSendCtRequest` is `vscode.debug.activeDebugSession.customRequest`,
    ## whose promise VS Code resolves with the response itself, so this arm's
    ## `DapApi` carries no `pendingResponses` field and no request `seq` — the
    ## correlation M49 has to reconstruct for Electron's one-way IPC is done
    ## for us by the debug adapter protocol client.
    ##
    ## It exists because `ui_js.nim`'s `onDapReceiveResponse` calls it
    ## unconditionally, and the ALTERNATIVE — guarding that one call site with
    ## a `when` — puts a second copy of this reasoning in a renderer file that
    ## has no business knowing how either transport correlates responses. When
    ## M49 landed, the proc was added to the non-extension arm only and the
    ## renderer stopped compiling under `-d:ctInExtension`:
    ##
    ##     src/frontend/ui_js.nim(1791, 3)
    ##     Error: undeclared identifier: 'resolvePendingDapResponse'
    ##
    ## Nothing in CI compiled that configuration, so it sat broken on a
    ## mainline. `ci/test/renderer-extension-build.sh` compiles it now.
    discard

  proc asyncSendCtRequest*(dap: DapApi, kind: CtEventKind, rawValue: JsObject): Future[JsObject] {.async.} =
    console.log cstring"-> dap request: ", toDapCommandOrEvent(kind), rawValue
    return await dap.vscode.debug.activeDebugSession.customRequest(toDapCommandOrEvent(kind), rawValue)

  proc asyncSendCtRequestMarkingTimeouts*(dap: DapApi, kind: CtEventKind,
                                          rawValue: JsObject): Future[JsObject] =
    ## VS Code's debug client has no response timeout of ours to mark.
    dap.asyncSendCtRequest(kind, rawValue)

  proc newDapVsCodeApi*(vscode: VsCode, context: VsCodeContext): DapApi {.exportc.} =
    let dap = DapApi(vscode: vscode, context: context)
    proc onDidSendMessage(message: VsCodeDapMessage) =
      console.log cstring"<- dap message:", message.`type`, message.command, message.event, message
      if message.`type` == cstring"event":
        # An event this front-end has no kind for (an advisory one such as
        # `ct/flow-progress`) is ignored, as the desktop does.
        try:
          dap.receiveEvent(message.event, message.body)
        except ValueError as e:
          console.warn cstring"  receive event error: ", cstring(e.msg)
      elif message.`type` == cstring"response":
        try:
          dap.receiveResponse(message.command, message.body)
        except ValueError as e:
          console.warn cstring"  receive response error: ", cstring(e.msg)

    context.subscriptions.push(
      vscode.debug.toJs.registerDebugAdapterTrackerFactory(cstring"*", js{
        createDebugAdapterTracker: proc(session: VsCodeDebugSession): JsObject =
          JsObject{
            onDidSendMessage: onDidSendMessage,
          }
        }
      )
    )
    dap

  type
    VsCodeEditor* = ref object
      editor*: JsObject
      # flow*: FlowComponent

  var vsCodeEditor* = VsCodeEditor()

  proc setupEditorApi*(dapApi: DapApi, vscode: VsCode, context: VsCodeContext, editor: JsObject) {.exportc.} =
    dapApi.editor = editor
    vsCodeEditor.editor = editor
    context.subscriptions.push(
      vscode.window.toJs.onDidChangeActiveTextEditor(proc(editor: JsObject) =
        if not editor.isNil:
          let uri = editor["document"]["uri"]
          dapApi.editor = editor
          vsCodeEditor.editor = editor
      )
    )

proc sendCtRequest*(dap: DapApi, kind: CtEventKind, rawValue: JsObject) =
  ## Fire a `ct/...` request whose body the caller does not need.
  ##
  ## ## `discard dap.asyncSendCtRequest(...)` WAS THE ROOT OF THE INVISIBLE
  ## ## REFUSAL, and it is the line this proc used to be
  ##
  ## This is the send that 66 of the 82 call sites in `src/frontend` use —
  ## every menu action, every pane's refresh, `ct/run-tracepoints` among them
  ## (`middleware.nim:316`). "The caller does not need the body" is true and
  ## was never the problem. The problem is that discarding the future also
  ## discarded WHETHER THE REQUEST SUCCEEDED, so a caller could not observe
  ## the outcome of its own request, and a thing that cannot be observed
  ## cannot be rendered. Fixing one pane to read its own result would have
  ## left the other 65 exactly as blind.
  ##
  ## So the future is no longer discarded. The body still is — that part was
  ## right — but a failure now reaches `onCtRequestFailed`, which the wiring
  ## layer points at the notification system. One change, every call site.
  console.log "Sending ct request: ", kind, " with val ", rawValue
  when not defined(ctInExtension):
    dap.dispatchCtRequest(kind, rawValue, proc(outcome: DapRequestOutcome) =
      if outcome.succeeded:
        return
      if isSupersededFlowRefusal(outcome):
        console.log cstring"ct request superseded: ", outcome.message
        return
      let text = requestFailureText(outcome)
      # LOGGED WHETHER OR NOT ANYBODY IS LISTENING. If no host installed the
      # hook the refusal must still leave a trace, or this proc reintroduces
      # the silence it exists to remove.
      console.log cstring"ct request failed: ", text
      notifyCtRequestFailed(outcome))
  else:
    discard dap.asyncSendCtRequest(kind, rawValue)

proc isTrackedCommand(command: cstring): bool =
  for t in ctRequestTrackers:
    try:
      if toDapCommandOrEvent(t.kind) == command:
        return true
    except ValueError:
      discard
  false

proc deliverDapResponse*(fanOut: DapApi; responseDap: DapApi; raw: JsObject) =
  ## Deliver one DAP response frame: settle the continuation waiting on it
  ## (on `responseDap`, the `DapApi` that SENT the request), then fan its
  ## `body` out to every `fanOut.on(...)` subscriber.
  ##
  ## A TRACKED command's body is stamped with the answering request's identity
  ## (`trackCtRequests`) before the fan-out, and its trackers told once the
  ## fan-out is over — so every subscriber can say which request it is
  ## looking at the answer to, and the record of that request lives exactly
  ## as long as the answer is being delivered.
  ##
  ## The continuation is settled first and outside the fan-out's `try`, as
  ## `ui_js.onDapReceiveResponse` has always done it: the fan-out raises for a
  ## command with no `*Response` kind, and that must not swallow the
  ## continuation of a command the fan-out has no mapping for.
  resolvePendingDapResponse(responseDap, raw)
  if raw.isNil:
    return
  when not defined(ctInExtension):
    if jsHasOwn(raw, cstring"request_seq") and not responseDap.isNil:
      let own = ctRequestId(responseDap, raw["request_seq"].to(int))
      if privateCtRequests[own]:
        privateCtRequests.jsDeleteKey(own)
        return
  let command = raw["command"].to(cstring)
  var body = raw["body"]
  var requestId = cstring""
  when not defined(ctInExtension):
    if jsHasOwn(raw, cstring"success") and not raw["success"].to(bool):
      # A refusal reaches its subscribers as an answer with nothing in it;
      # the reason is only in the frame, so the log is where it can be read.
      console.warn(cstring"dap: request refused: ", command, cstring" ",
                   raw["message"])
  when not defined(ctInExtension):
    if isTrackedCommand(command) and jsHasOwn(raw, cstring"request_seq"):
      # A frame with no body (a bare refusal) still answers its request, and
      # must say which one — or it would be taken for an answer about the
      # stop the debugger is at now.
      if body.isNil or jsTypeOf(body) != cstring"object":
        body = newJsObject()
        raw["body"] = body
      requestId = ctRequestId(responseDap, raw["request_seq"].to(int))
      body[CtRequestIdField] = requestId
  try:
    receiveResponse(fanOut, command, body)
  except ValueError:
    console.log(cstring"dap: ignoring response for unmapped command: ", command)
  if requestId.len > 0:
    for t in ctRequestTrackers:
      if not t.onAnswered.isNil:
        try:
          if toDapCommandOrEvent(t.kind) == command:
            t.onAnswered(requestId)
        except ValueError:
          discard
