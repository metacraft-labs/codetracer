## store/replay_data_store.nim
##
## ReplayDataStore — the central reactive data layer for the ViewModel
## architecture.
##
## Holds IsoNim signals for every piece of state that panels display and
## exposes high-level request procs that talk to the BackendService.
## The store owns the RequestTracker to avoid duplicate in-flight
## requests and updates LoadingState signals so the UI can show
## spinners / errors.
##
## Usage:
##   let store = createReplayDataStore(backend)
##   # read reactive state
##   echo store.debugger.val.status       # dsIdle
##   # issue a command — signals update asynchronously
##   store.requestStep(sdForward)

import std/[json, options, strutils, tables]
# Diagnostics go through `vm_log`, not the renderer's `lib/logging`: that
# module reaches `dom`/`kdom` and would put a DOM shim in the Embed SDK's
# package graph (CodeTracer-Embed-SDK.md §3.2). See vm_log.nim.
import ../vm_log

import isonim/core/[signals, owner, async_compat, batch]
import isonim/viewmodel

import ../backend/backend_service
import ../viewmodels/action_sink   # `actionSink`: a mirror's breakpoint changes
import types, request_tracker, degraded_state, stop_timeline
import locals_answer   # the one `ct/load-locals` answer decoder
import ../viewport   # the windowed panes' debounce timer
# PLAT-49 part B: a call's arguments and return value, rendered by the one
# presenter at the `calltrace-arg` budget — the desktop renders its chips with
# the same budget (`ui/presented_value.callArgValue`).
from ../../../common/value_presentation import present, CalltraceArgBudget
from ../../../common/value_presentation/json_adapter import toPValue

export stop_timeline
export degraded_state

const
  LiveMcrGetRecordingHeadCommand* = "ct/mcr-get-recording-head"
  LiveMcrRestoreAtCommand* = "ct/mcr-restore-at"
  LiveRecordingRestoreAtCommand* = "ct/live-restore-at"
  LiveMcrStepCommand* = "ct/mcr-live-step"
  SeekToGeidCommand* = "ct/seek-to-geid"
  LoadRequestSpansSinceCommand* = "ct/load-request-spans-since"
    ## RS-M3 — poll the backend for HTTP request spans committed since the
    ## cursor we last received.  The response body and the body of the
    ## ``ct/updated-http-requests`` event are the same shape, so both are fed
    ## through ``applyRequestSpanDelta``.

  UpdatedHttpRequestsEventKind* = "CtUpdatedHttpRequests"
    ## ``CtEventKind`` name the RealBackendService stamps into the envelope's
    ## ``kind`` field (see ``backend/real_backend.nim`` — it forwards
    ## ``$CtEventKind`` plus the raw body under ``data``).
  LoadRequestSpansSinceEventKind* = "CtLoadRequestSpansSince"
    ## The same envelope for the *response* to our own poll.  The renderer's
    ## ``asyncSendCtRequest`` resolves its promise immediately with an empty
    ## object and delivers the real body through the DAP response channel, so
    ## the response has to be consumed here rather than off the future.
    ## Applying it is harmless when the event already arrived: a delta merge is
    ## idempotent (same ids, same cursor).
  ReplayStatusEventKind* = "CtReplayStatus"
    ## The degraded-state channel (Page-Descriptions.md §14).
    ##
    ## One event carries all four axes because they are read together —
    ## `resolveDegradation` takes a snapshot, not four arguments — and
    ## because a host that knows one of them usually learns the rest at the
    ## same moment (session start, a validation verdict, a capability
    ## probe). Every field is optional and an absent field leaves its
    ## signal alone, so a host that only ever learns about capability can
    ## send `{"capability": "..."}` and nothing else.
  RecordingHeadEventKind* = "CtMcrGetRecordingHead"
    ## The live recording head (MCR).
  StoreEventKindOfDapName* = {
    "ct/mcr-get-recording-head": RecordingHeadEventKind,
    "ct/updated-http-requests": UpdatedHttpRequestsEventKind,
    "ct/load-request-spans-since": LoadRequestSpansSinceEventKind,
  }
    ## The DAP event name each store branch also answers to. The desktop's
    ## transport stamps the ``CtEventKind`` spelling into ``kind``. The core's
    ## (``WorkerBackend``, and every DAP-speaking transport) stamps the DAP
    ## event name, so without this table those branches never ran on the
    ## WebAssembly core: the recording head, the Request panel's live tail and
    ## its poll response were dropped there without a word. Replay status has no
    ## DAP spelling yet; it is a ``CtEventKind`` alone.

# ---------------------------------------------------------------------------
# Store identity tracking — unique ID per store instance for diagnostics
# ---------------------------------------------------------------------------
var storeIdCounter {.global.}: int = 0

# ---------------------------------------------------------------------------
# Cross-platform future callback helper
# ---------------------------------------------------------------------------

proc onComplete(fut: BackendFuture[JsonNode];
                onSuccess: proc(); onError: proc()) =
  ## Convenience wrapper around `async_compat.onComplete` that discards
  ## the result value and error message, matching the fire-and-forget
  ## pattern used by store request procs.
  async_compat.onComplete(fut,
    onSuccess = proc(val: JsonNode) = onSuccess(),
    onError = proc(msg: string) = onError())

proc readRRTicks(response: JsonNode; fallback: uint64): uint64 =
  ## Accept the likely fake/real backend response shapes used while MCR live
  ## support is still behind test seams.
  if response.kind != JObject:
    return fallback

  for key in ["rrTicks", "recordingHead", "head"]:
    if response.hasKey(key):
      let raw = response[key].getBiggestInt
      if raw < 0:
        return 0'u64
      return uint64(raw)

  fallback

# ---------------------------------------------------------------------------
# Sub-store aggregates — group related signals
# ---------------------------------------------------------------------------

type
  CalltraceStore* = object
    ## Reactive state for the calltrace panel.
    lines*: Signal[seq[CallLine]]
    ## Per-call argument values keyed by ``CallLine.callKey``. The old
    ## Karax calltrace rows read the same map (``CalltraceComponent.args``)
    ## to render each row's ``.call-arg`` children. Mirroring it into the
    ## store lets the IsoNim view emit identical DOM driven purely by
    ## reactive data.
    args*: Signal[Table[string, seq[CallArg]]]
    startLineIndex*: Signal[int64]
    totalCallsCount*: Signal[uint64]
    currentLineIndex*: Signal[int64]
      ## PLAT-51: the global call-line index of the call the debugger is in
      ## (the engine's `currentCallLineIndex`), -1 when unknown — the row a
      ## list pane's scrollbar scrubber marks (Scrollbar-Scrubbers.md §3.5).
    answeredStop*: Signal[string]
      ## The stop (`stopIdentityOf(debugger)`) the store was at when the
      ## section held arrived, "" before any. The engine answers in order, so
      ## an answer that arrives after a move describes the new position and
      ## one that arrives before it describes the old: `currentLineIndex` is
      ## the current call's line only while this equals the current stop. A
      ## pane that follows the debugger's call reads it so it never marks the
      ## PREVIOUS stop's call for the new one.
    finished*: Signal[bool]
    loadingState*: Signal[LoadingState]
    asyncLinks*: Signal[seq[AsyncContinuationLink]]
      ## Discovered async continuation links (`ct/async-links`).
    forkJoinGroups*: Signal[seq[ForkJoinGroup]]
      ## Reconstructed logical fork-join parallelism groups across OS threads,
      ## async tasks, and Go goroutines.
    asyncLinksLoading*: Signal[LoadingState]
    asyncLinksAskedFor*: string
      ## The key (`asyncLinksQueryKey`) of the last `ct/async-links` request:
      ## the session generation, plus the recording head on a live session.
      ## `ensureAsyncLinks` asks again only when it changes. Not a signal:
      ## nothing renders it.
    asyncStepNotice*: Signal[AsyncStepNotice]
      ## Why the last Step Into Async did not move (`asnNone` when it moved,
      ## or after the next move). Set from the `ct/step-into-async` answer.
    requestSerial*: int
      ## The serial of the latest `ct/load-calltrace-section` request
      ## (`requestCalltraceSection`), bumped by every send and by
      ## `supersedeCalltraceRequests`. Only the answer carrying it is applied:
      ## an answer for a window the viewport has since left never replaces
      ## the rows of the one it now shows, in whatever order answers arrive
      ## (Viewport-Driven-Loading V2). Not a signal: nothing
      ## renders it.
    heldQuery*: string
      ## The query the held section answers (`calltraceQueryKey`: the stop,
      ## the location, the depth, the filter and the collapse flags — every
      ## argument but the window), "" when the rows came from anywhere but an
      ## answer to `requestCalltraceSection` (a collab snapshot, a test's
      ## `updateCalltraceSection`), and "" while a reload of a section the
      ## engine changed under the same query is in flight
      ## (`CalltraceVM.requestWindow` with `force`). `holdsCalltraceRows`
      ## covers a viewport only for the same query, so rows of unknown
      ## provenance, or stale ones, never stand in for an answer.

  LocalsStore* = object
    ## Reactive state for the locals / globals panel.
    locals*: Signal[seq[Variable]]
    globals*: Signal[seq[Variable]]
    watches*: Signal[seq[Variable]]
      ## Answers to the user's watch expressions at the loaded step.
      ##
      ## Watches ride the `ct/load-locals` response — there is no separate
      ## `evaluate` route — so they arrive interleaved with the locals and
      ## are told apart by `value.isWatch`, which the backend sets. They
      ## are kept in their OWN signal rather than filtered out of `locals`
      ## at render time for two reasons: the Watches tab must be able to
      ## show a watch whose expression equals a local's name, and a watch
      ## that was REFUSED still has to be a row (its value is an `Error`
      ## carrying the reason), which a locals list has no place for.
    loadingState*: Signal[LoadingState]
    loadedForRRTicks*: Signal[uint64]
      ## The rrTicks value that the currently loaded data corresponds to.
      ## Lets the UI know whether the data is stale relative to the
      ## debugger position.
    codeStateLine*: Signal[string]
      ## Pre-formatted "<line> | <sourceCode>" string shown above the
      ## variables list (rendered as the `#code-state-line-{id}`
      ## element in the IsoNim state view).  The legacy Karax
      ## ``StateComponent.excerpt`` proc rendered the same text from
      ## ``data.ui.editors[path].sourceLines[line - 1]``; mirroring it
      ## into the store lets the IsoNim view emit the DOM the
      ## Playwright tests look for, regardless of whether the trace is
      ## RR or Materialized.  Empty string means "no source" — the
      ## view falls back to the ``no-code`` class with a blank label.

  EventLogWindowSource* = enum
    ## WHICH BACKEND ROUTE PRODUCED THE WINDOW `EventLogStore.rows` HOLDS.
    ##
    ## Two routes answer with the same underlying events in different shapes
    ## and, crucially, with different WINDOWS:
    ##
    ##   * `ct/event-load` answers a slice of the log chosen by `start`/`count`
    ##     — and, when the caller supplies neither, a fixed prefix of 20 rows
    ##     (`Handler::event_load`, `src/db-backend/src/dap_handler.rs`). It
    ##     applies no kind filter and no search.
    ##   * `ct/update-table` answers the window the PANE asked for: the user's
    ##     page (`start`/`length`), their kind filter (`selectedKinds`) and
    ##     their search (`search.value`), all applied server-side by
    ##     `EventDb::update_table`.
    ##
    ## A host that has both — the Electron desktop, whose DataTables widget
    ## pages with the second while `EventLogVM`'s auto-load effect issues the
    ## first — therefore has two producers writing one signal with two
    ## different answers to "which rows are on screen". Before this enum
    ## existed, whichever reply landed last won, so the shared rows flipped
    ## between the pane's actual page and an unfiltered 20-row prefix
    ## depending on network ordering.
    ##
    ## The precedence rule is in `applyEventLogRows`, and it is not arbitrary:
    ## the window the user is LOOKING AT is the one the pane paged, filtered
    ## and sorted to, so once a table window has been applied an event-load
    ## window no longer replaces the rows. It still raises the totals and the
    ## recording's extent, because those are facts about the recording rather
    ## than about the window. A host with only `ct/event-load` (the terminal,
    ## the GPUI shell, the storybook, an out-of-tree consumer) never sets
    ## `elwsTable` and is completely unaffected.
    elwsUnknown
      ## No window has been applied yet, or the producer did not say. A
      ## producer that passes this neither claims nor yields precedence: it is
      ## what `appendLiveEventRow` uses to re-apply the window it just grew.
    elwsEventLoad
      ## `ct/event-load` / the `ct/updated-events` echo of the same answer.
    elwsTable
      ## `ct/update-table` — the paged, filtered, sorted window a DataTables
      ## host renders.

  EventLogStore* = object
    ## Reactive state for the event-log panel.
    ##
    ## THE ROWS LIVE HERE AND NOT ON `EventLogVM`, for the reason
    ## `applyLocalsResponse` states about the locals: a payload that three
    ## front-ends each decode is a payload three front-ends can disagree
    ## about. `applyEventLogResponse` is the one decoder; `EventLogVM.eventRows`
    ## IS this signal, and the terminal, the desktop and any out-of-tree
    ## consumer read the same object.
    rows*: Signal[seq[EventLogRow]]
      ## The rows of the window most recently applied — `loadedStart` says
      ## which window that is. A page and not the whole log, because
      ## `ct/event-load` is paginated (`start`/`count`) and a store that
      ## pretended otherwise would have to decide what to do with the gap
      ## between two non-adjacent pages.
    recordsTotal*: Signal[int]
      ## The largest number of rows this session has been told about. It is a
      ## HIGH-WATER MARK rather than the engine's own count: `ct/event-load`'s
      ## response body carries `events`, `content` and `markers` and no total
      ## (`Handler::event_load`, `src/db-backend/src/dap_handler.rs`), so the
      ## only honest total available here is derived from what has arrived.
      ## The desktop's DataTables path has a real `recordsTotal` and publishes
      ## it through `applyEventLogRows`.
      ##
      ## PLAT-51: `ct/event-load` now carries the log's `total` too, and an
      ## answer that does sets `totalReported`; this is then the engine's own
      ## count.
    totalReported*: Signal[bool]
      ## PLAT-51: whether `recordsTotal` is the ENGINE'S count of the whole
      ## log (an answer carried `total`) rather than a high-water mark — the
      ## population a list pane's scrollbar scrubber spans.
    currentIndex*: Signal[int]
      ## PLAT-51: the row (in the log's current order) of the last event at
      ## or before the tick a request named (`ct/event-load`'s `atRRTicks` →
      ## `indexAtTick`), -1 when unknown — the scrubber's current-position
      ## mark (Scrollbar-Scrubbers.md §3.5).
    recordsFiltered*: Signal[int]
      ## The same count after the server-side search filter, for a host that
      ## has one. Equal to `recordsTotal` when nothing filtered.
    windowSearched*: Signal[bool]
      ## Whether the rows on hand are the engine's answer to a SEARCH
      ## (`ct/event-load`'s `search`). A live debugger stop does not enter
      ## such a window (`appendLiveEventRow`): whether it matches is the
      ## engine's question, answered by the next searched request. A table
      ## page (`ct/update-table`) is not one: the desktop's live stops are
      ## synthetic rows the engine never reports, so they join its window.
    maxRRTicks*: Signal[uint64]
      ## The recording's last step id, as reported by the events themselves.
      ## CTUI-8 established that this is the ONLY surface in the workspace that
      ## reports a completed replay's extent, which is why the terminal reads
      ## a whole page at open just to learn it.
    loadedStart*: Signal[int]
      ## The `start` offset of the window `rows` holds.
    windowSource*: Signal[EventLogWindowSource]
      ## Which route produced the window `rows` holds. See
      ## `EventLogWindowSource` for why one signal needs to remember this.
    loadingState*: Signal[LoadingState]

  PointListStore* = object
    ## Reactive state for the point list (tracepoints / breakpoints) and for
    ## the answers a post-hoc tracepoint sweep produced.
    ##
    ## Both are here for the same reason the event log's rows are: a point row
    ## is read by the terminal's list pane, the desktop's point list and the
    ## vocabulary's `tracepointsPaneView`, and the sweep that produces the
    ## engine-side ones has exactly one decoder — `applyTracepointResults`.
    rows*: Signal[seq[PointListEntry]]
      ## Every declared point, whatever became of it. `PointListVM.points` IS
      ## this signal.
      ##
      ## TWO PRODUCERS, deliberately, and they do not fight: project
      ## definitions (`point_collection_source.applyCollections`, which resolves
      ## anchors against source text) and the engine
      ## (`applyTracepointResults`, which reports what a sweep actually found).
      ## The second MERGES by `(path, line)` rather than replacing, so running a
      ## sweep over a collection's points annotates those rows instead of
      ## deleting the ones the sweep did not name.
    tracepointHits*: Signal[seq[TracepointSweepHit]]
      ## Every `Stop` the last sweep answered, in the engine's own order
      ## (ascending `rrTicks`). Cleared and replaced per sweep: a sweep is a
      ## complete walk of the recording, so merging two of them would report a
      ## history rather than a result.
    loadingState*: Signal[LoadingState]

  RequestSpansStore* = object
    ## RS-M3 — reactive state for the HTTP Request panel's live tail.
    ##
    ## The store, not the panel VM, owns the span list: the tail keeps
    ## growing while the panel is closed, and a panel re-mount must show the
    ## rows that arrived meanwhile rather than an empty table.
    requests*: Signal[seq[RequestRecord]]
      ## Merged rows in capture order (ascending ``id``, oldest first — the
      ## order the pane spec's Layout section requires).  A delta record
      ## whose ``id`` is already present replaces that row *in place*, so an
      ## open row settling into its completion never produces a second row.
    cursor*: Signal[int64]
      ## The cursor to send with the next poll.  **Opaque**: a chunk count
      ## for a span stream, a record count for a legacy sidecar.  It is
      ## echoed back verbatim and never has arithmetic done to it.  ``0``
      ## means "no cursor yet", which asks the backend for a snapshot.
    source*: Signal[string]
      ## ``"span-stream"`` / ``"legacy-jsonl"`` / ``"none"`` — which
      ## producer the last delta came from.  Diagnostics only; the merge
      ## rules do not depend on it.
    loadingState*: Signal[LoadingState]
    snapshotAnswered*: bool
      ## A count/snapshot has succeeded. Ordinary completed replay stops;
      ## explicit following continues (`requestRequestSpansSince`).
    following*: bool
      ## Backend explicitly requests continued count polls for replay-follow.
    windowRevision*: Signal[int]
      ## Invalidates the bounded viewport, including same-count completions.
    recordedTotal*: Signal[int]
      ## How many requests the replay currently serves, -1 until known. Its
      ## rows are loaded by the window the panel shows
      ## (`RequestPanelVM.setViewport`, `ct/load-request-spans`).

  DegradedStateStore* = object
    ## The degraded-state catalogue's four axes, as signals
    ## (`store/degraded_state.nim`, Page-Descriptions.md §14).
    ##
    ## They live on the store rather than on a pane because §14's whole
    ## point is that each condition has *one* canonical treatment: five
    ## panes reading five copies would be five chances to disagree about
    ## whether this replay is windowed. The panes differ only in which
    ## rows they render, which is `store/degraded_state.nim`'s per-pane
    ## sensitivity sets.
    availability*: Signal[ReplayAvailability]
    integrity*: Signal[TraceIntegrity]
    capability*: Signal[ReplayCapability]
    sourceAvailability*: Signal[SourceAvailability]

  LocalsRequestRecord* = object
    ## One in-flight `ct/load-locals` request (`ReplayDataStore.pendingLocals`).
    requestId*: string
      ## The transport's identity for the request — what its answer names.
    requestedAt*: StopStamp
      ## The stop it was SENT at.
    answered*: bool
      ## An answer naming `requestId` has been reconciled. The web delivers
      ## one answer to several subscribers; the second and later deliveries
      ## are told the first verdict rather than reconciled (and counted)
      ## again.
    applied*: bool
      ## The verdict, meaningful once `answered`.

  ReplayDataStore* = ref object of ViewModel
    ## Central reactive store.  Created via `createReplayDataStore`.
    storeId*: int  ## Unique identity for diagnostics — assigned in createReplayDataStore.
    breakpointRequests*: Table[string, int]
      ## Per file, how many `setBreakpoints` requests have been sent
      ## (`sdk/breakpoints.requestBreakpoints`). An answer is applied only
      ## while its request is still the file's latest: answers can arrive
      ## after a newer request was held, and an older answer applied then
      ## would replace the newer set with the one it superseded.
    session*: Signal[SessionState]
    debugger*: Signal[DebuggerState]
    stop*: Signal[StopLocation]
      ## The stop's whole location, for an editor (`applyStopLocation`).
    positionReported*: Signal[bool]
      ## Whether the engine has stated a position for this session yet.
      ##
      ## `debugger.rrTicks` starts at 0, and 0 is also a real position — the
      ## first step of the trace, where `run-to-entry` lands — so "no answer
      ## yet" and "parked on tick 0" cannot be told apart from the tick. A host
      ## that shows a served or cached frame until the engine answers reads
      ## this instead (BlockTracer's `arrived`, moved here by
      ## Shared-DOM-Front-Ends D8). Set by every write of an engine-reported
      ## position (`updateDebuggerPosition`), whatever tick it names.
    stopReported*: Signal[int]
      ## Bumped each time a move is reported AT THE STOP the store already
      ## holds (`updateDebuggerPosition`), which leaves `debugger` unchanged.
      ## The stop loader reads it to retry a load that failed at this stop
      ## (`sdk/stop_loader.follow`): with `debugger` alone, a user who moved
      ## to the same stop again (a click on the current call in the call
      ## trace) got nothing new, and a flow the engine failed to load was
      ## never asked for again.
    currentGeid*: Signal[Option[uint64]]
    timeline*: Signal[TimelineState]
    agentSessions*: Signal[AgentSessionsState]
    calltrace*: CalltraceStore
    locals*: LocalsStore
    eventLog*: EventLogStore
    pointList*: PointListStore
    requestSpans*: RequestSpansStore
    degraded*: DegradedStateStore
    backend*: BackendService
    navigationBackend*: BackendService
      ## Where `requestHistoricalNavigation` sends a move to a recorded
      ## moment, when it is not `backend`. A `ct host` page's store is its
      ## mirror's, over an inert backend (`sync/mirror_session`), while the
      ## page drives the replay it launched — its toolbar steps through the
      ## page's own connection and the server's session follows the moves
      ## it makes. A jump from a pane that runs on the page (a Pixel History
      ## entry, a frame, an event) has to take that same connection, or it
      ## is sent to a backend that never answers. nil: `backend`.
      ##
      ## The same holds for the requests of the ViewModels whose state is
      ## the page's own and is not mirrored from the server's session (the
      ## step list, the origin chain, the event log's counterpart lookup):
      ## they ask over this connection too (`directBackend`).
    actionSink*: ActionSink
      ## Where a MIRROR's store hands the changes it does not make itself:
      ## a breakpoint change (`sdk/breakpoints.requestBreakpoints`, as
      ## `breakpoints` / `set`). Set by `mirror_session` with the panels'
      ## sinks; nil on a primary, which sends them over `backend`.
    requestTracker*: RequestTracker
    stops*: StopTimeline
      ## PLAT-29. The stops the debugger has been at, as versions — so a
      ## `ct/load-locals` answer names the stop it was REQUESTED at and is
      ## reconciled against the stop the store is at when it arrives
      ## (`store/stop_timeline`). `stops.report` counts every arrival.
    localsStamp*: StopStamp
      ## The stop the locals in `locals` were requested at. Meaningful when
      ## `hasLocalsStamp`: a store whose locals were written by some other
      ## route (`updateLocals` from a replica or a snapshot) has none, and
      ## `inline_value_timeline.InlineValueGate` withholds its values rather
      ## than guessing which stop they are about.
    hasLocalsStamp*: bool
    pendingLocals*: seq[LocalsRequestRecord]
      ## The `ct/load-locals` requests in flight on a host whose answers
      ## arrive asynchronously (the web renderer), KEYED BY THE REQUEST'S
      ## IDENTITY — the transport's own request id, which the answer carries
      ## back — never by arrival order. The web sends `ct/load-locals` from
      ## more than one place (the legacy State component and the StateVM's
      ## auto-load effect) and may deliver one answer to more than one
      ## subscriber, so a count of recorded requests and a count of answers
      ## need not agree; a queue popped per answer desynchronises the first
      ## time they do. `noteLocalsRequestSent` records, `applyLocalsAnswer` matches,
      ## `forgetLocalsRequest` retires. Only a host that calls the first ever
      ## holds an entry (the native hosts fetch and apply synchronously and
      ## never do), and the ledger is bounded (`LocalsLedgerDepth`).
    sourceLanguageOf*: proc(file: string): string {.closure.}
      ## The host's answer to "which language is this source file in", as the
      ## language's WIRE NAME (`langWireName(toLangFromFilename(file))`).
      ## `ct/load-locals` carries it: the native replay backend renders a
      ## value through the language's own printers (a Rust `String` or `Vec`
      ## as Rust, not as a C struct), so a request that says `c` about a Rust
      ## stop gets C-shaped values back. Installed by every host that can
      ## answer (the web's `ui/state.installSourceLanguage`, the native hosts'
      ## `headless_session`); nil means "unknown", and `localsLanguage` falls
      ## back to `LoadLocalsDefaultLang`. A hook rather than an import
      ## because this module is in the Embed SDK's package graph and does not
      ## import `common_lang` (see `LoadLocalsDefaultLang`).
    viewportScheduler*: ViewportScheduler
    symbols*: Signal[seq[RecordedSymbol]]
      ## Every function the recording called, once (`ct/load-symbols`) — the
      ## omnibar's symbol index, independent of the call-trace window held.
      ## The timer every windowed ViewModel over this store debounces its
      ## viewport reports with (Viewport-Driven-Loading V2). Immediate by
      ## default; a host that reports on every resize and scroll event (the
      ## DOM's) installs a deferring one, a test a `TestClock`'s.
    sessionGeneration*: Signal[int]
      ## Bumped each time a backend becomes reachable for a different trace
      ## (`resetForNewSession`). What a ViewModel remembers across stops —
      ## the toolbar's jump history — starts again on it.
    localsLoadedByHost*: bool
      ## The host requests and applies the locals itself, synchronously, after
      ## each stop (`headless_session.fetchLocals` / `applyLocals`, which the
      ## terminal and GPUI front-ends call from `native_host.loadStopPanes`).
      ## The StateVM's auto-load then sends nothing: its answer would reach
      ## no decoder on such a host, so it would be a second `ct/load-locals`
      ## per stop that nothing reads.

# ---------------------------------------------------------------------------
# Degraded state (Page-Descriptions.md §14)
# ---------------------------------------------------------------------------

proc degradedSnapshot*(store: ReplayDataStore): DegradedStateSnapshot =
  ## Read all four axes as one value. Every pane memo calls this, so a
  ## memo depends on exactly the signals the resolution needs and on all
  ## of them — a memo that read three would go stale on the fourth.
  DegradedStateSnapshot(
    availability: store.degraded.availability.val,
    integrity: store.degraded.integrity.val,
    capability: store.degraded.capability.val,
    sourceAvailability: store.degraded.sourceAvailability.val,
  )

proc setReplayAvailability*(store: ReplayDataStore;
                            availability: ReplayAvailability) =
  ## §14.1a. Set by the host when it learns whether the trace behind this
  ## session is retained, windowed, expired or terminal.
  store.degraded.availability.val = availability

proc setTraceIntegrity*(store: ReplayDataStore; integrity: TraceIntegrity) =
  ## §14's "Trace truncated" / "Divergence detected" rows.
  store.degraded.integrity.val = integrity

proc setReplayCapability*(store: ReplayDataStore;
                          capability: ReplayCapability) =
  ## §14.2. Set from the host's capability probe or from the failure that
  ## terminated the worker.
  store.degraded.capability.val = capability

proc setSourceAvailability*(store: ReplayDataStore;
                            availability: SourceAvailability) =
  ## §14's "No verified source" row.
  store.degraded.sourceAvailability.val = availability

proc parseReplayAvailability*(raw: string;
                              fallback: ReplayAvailability): ReplayAvailability =
  ## Wire spellings for `ReplayAvailability`, taken from §14.1a's own
  ## table rows rather than from the Nim identifiers, so the enum can be
  ## renamed without breaking a host.
  case raw
  of "retained": raRetained
  of "windowed-live": raWindowedLive
  of "window-expired": raWindowExpired
  of "never-generated": raNeverGenerated
  of "unreplayable": raUnreplayable
  else: fallback

proc parseTraceIntegrity*(raw: string; fallback: TraceIntegrity): TraceIntegrity =
  case raw
  of "complete": tiComplete
  of "truncated": tiTruncated
  of "divergent": tiDivergent
  else: fallback

proc parseReplayCapability*(raw: string;
                            fallback: ReplayCapability): ReplayCapability =
  ## §14.2's four failure rows, plus the capable case. The names are the
  ## detections in §14.2's "Detected" column, not generic error codes —
  ## that distinction is the row's entire point.
  case raw
  of "capable": rcCapable
  of "wasm-compilation-failed": rcWasmCompilationFailed
  of "insufficient-memory": rcInsufficientMemory
  of "range-requests-unsupported": rcRangeRequestsUnsupported
  of "worker-unsupported": rcWorkerUnsupported
  else: fallback

proc parseSourceAvailability*(raw: string;
                              fallback: SourceAvailability): SourceAvailability =
  case raw
  of "verified": savVerified
  of "unverified": savUnverified
  of "absent": savAbsent
  else: fallback

proc applyReplayStatus*(store: ReplayDataStore; body: JsonNode) =
  ## Decode a `CtReplayStatus` body into the four axes.
  ##
  ## Absent and unrecognised fields leave the corresponding signal
  ## untouched. An unrecognised value must NOT fall back to the
  ## undegraded default: a host that starts speaking a spelling this
  ## build does not know would otherwise silently report a healthy
  ## replay, which is the failure §14 exists to prevent.
  if body.isNil or body.kind != JObject:
    return
  if body.hasKey("availability") and body["availability"].kind == JString:
    store.setReplayAvailability(parseReplayAvailability(
      body["availability"].getStr, store.degraded.availability.val))
  if body.hasKey("integrity") and body["integrity"].kind == JString:
    store.setTraceIntegrity(parseTraceIntegrity(
      body["integrity"].getStr, store.degraded.integrity.val))
  if body.hasKey("capability") and body["capability"].kind == JString:
    store.setReplayCapability(parseReplayCapability(
      body["capability"].getStr, store.degraded.capability.val))
  if body.hasKey("sourceAvailability") and body["sourceAvailability"].kind == JString:
    store.setSourceAvailability(parseSourceAvailability(
      body["sourceAvailability"].getStr, store.degraded.sourceAvailability.val))

proc setDebuggerSnapshot(store: ReplayDataStore; rrTicks: uint64;
                         status: DebuggerStatus) =
  let current = store.debugger.val
  store.debugger.val = DebuggerState(
    rrTicks: rrTicks,
    location: current.location,
    status: status,
    threadId: current.threadId,
  )

proc setSessionMode*(store: ReplayDataStore; mode: DebugSessionMode) =
  ## Update only the debug-session mode, preserving connection/head state.
  var session = store.session.val
  session.debugSessionMode = mode
  if mode in {liveMcr, liveMaterialized}:
    session.lastLiveDebugSessionMode = mode
  store.session.val = session

proc enterCompletedReplayMode*(store: ReplayDataStore) =
  ## Declare that this session is now an ordinary completed replay.
  ##
  ## THE SYMMETRIC PARTNER OF `setSessionMode(liveMcr)`, and it was missing.
  ## `ui_js.handleDapLiveSessionSelected` announces a live session to the store;
  ## `handleDapReplaySelected` announced nothing, and pure replay was correct
  ## only because `completedReplay` is the enum's zero value and a fresh store
  ## therefore starts there.
  ##
  ## A REUSED TAB IS NOT A FRESH STORE. *Stop* now ends a debugging session and
  ## leaves the tab open precisely so a new one can be started in it
  ## (`ui/stop_command.nim`), so "this tab last held a live MCR session and now
  ## holds a replay" went from unlikely to the specified flow. Without this,
  ## `debugSessionMode` stayed `liveMcr` over the new replay, and two things
  ## broke that have nothing to do with liveness:
  ##
  ## * `backwardNavigationAvailable` (`debug_controls_vm.nim`) excludes
  ##   `{liveMcr, liveMaterialized}`, so reverse step over / in / out and
  ##   reverse continue were all greyed out on a replay that fully supports
  ##   them;
  ## * `invokeToolbarStep` routes `liveMcr` through `requestLiveToolbarAction`,
  ##   whose `liveToolbarActionAllowed` admits only `next`, `step-in`,
  ##   `step-out` and `continue` — so the reverse controls were dead as well as
  ##   grey, and the forward ones went to `ct/mcr-live-step` instead of the DAP
  ##   step path.
  ##
  ## `lastLiveDebugSessionMode` is cleared too, and that is not tidiness.
  ## It is what `rememberedLiveMode` returns to on *Jump to live*; carrying a
  ## previous session's live mode into a new replay would offer a jump back to
  ## a recording head that belongs to a program that is no longer running.
  ## Clearing it is safe because `completedReplay` cannot reach
  ## `historicalFromLive`: `enterHistoricalModeForNavigation` refuses unless
  ## the session is already live.
  var session = store.session.val
  session.debugSessionMode = completedReplay
  session.lastLiveDebugSessionMode = completedReplay
  store.session.val = session

proc setSupportsStepBack*(store: ReplayDataStore; supports: bool) =
  ## Update the supportsStepBack capability in the session state.
  var session = store.session.val
  session.supportsStepBack = supports
  store.session.val = session

proc setSupportsSteppingGranularity*(store: ReplayDataStore; supports: bool) =
  ## PLAT-60. Record the engine's `supportsSteppingGranularity` capability.
  var session = store.session.val
  if session.supportsSteppingGranularity == supports:
    return
  session.supportsSteppingGranularity = supports
  store.session.val = session

proc applyDapCapabilities*(store: ReplayDataStore; capabilities: JsonNode;
                           partial = false) =
  ## The capabilities an `initialize` response's body carries that the
  ## session's panes read: `supportsStepBack` and (PLAT-60)
  ## `supportsSteppingGranularity`. Initialize replaces the flags; a DAP
  ## capabilities event is a partial update and preserves omitted fields.
  if capabilities.isNil or capabilities.kind != JObject:
    return
  if not partial or capabilities.hasKey("supportsStepBack"):
    store.setSupportsStepBack(capabilities{"supportsStepBack"}.getBool(false))
  if not partial or capabilities.hasKey("supportsSteppingGranularity"):
    store.setSupportsSteppingGranularity(
      capabilities{"supportsSteppingGranularity"}.getBool(false))

proc isLiveSessionMode*(mode: DebugSessionMode): bool =
  mode in {liveMcr, liveMaterialized}

proc historicalModeTarget*(mode: DebugSessionMode): bool =
  mode.isLiveSessionMode or mode == historicalFromLive

proc rememberedLiveMode(session: SessionState): DebugSessionMode =
  if session.lastLiveDebugSessionMode in {liveMcr, liveMaterialized}:
    session.lastLiveDebugSessionMode
  elif session.debugSessionMode in {liveMcr, liveMaterialized}:
    session.debugSessionMode
  else:
    liveMcr

proc requestRecordingHead*(store: ReplayDataStore)

proc enterHistoricalModeForNavigation*(store: ReplayDataStore) =
  ## Mark a live recording session as browsing recorded history. Completed
  ## replay sessions stay completed replay: there is no live head to return to.
  var session = store.session.val
  if session.debugSessionMode in {liveMcr, liveMaterialized}:
    session.lastLiveDebugSessionMode = session.debugSessionMode
    session.debugSessionMode = historicalFromLive
    store.session.val = session
    store.requestRecordingHead()

proc directBackend*(store: ReplayDataStore): BackendService =
  ## The connection this side's own requests to the replay take: the host's
  ## `navigationBackend` when it set one (a `ct host` page's connection),
  ## else `backend`. For a move made from a pane that runs on this side, and
  ## for a query whose answer only this side keeps.
  if store.navigationBackend.isNil: store.backend
  else: store.navigationBackend

proc requestHistoricalNavigation*(store: ReplayDataStore; command: string;
                                  args: JsonNode) =
  ## Send a navigation command that targets a recorded moment. When invoked
  ## from a live session, the UI enters historical mode immediately; the
  ## backend's complete-move event will refresh the exact debugger position.
  store.enterHistoricalModeForNavigation()
  discard store.directBackend.send(command, args)

proc updateRecordingHead*(store: ReplayDataStore; rrTicks: uint64) =
  ## Mirror a backend recording-head update into session and timeline state.
  var session = store.session.val
  session.recordingHeadRRTicks = rrTicks
  session.recordingHeadLoadingState = lsIdle
  store.session.val = session

  var timeline = store.timeline.val
  if rrTicks > timeline.maxRRTicks:
    timeline.maxRRTicks = rrTicks
  store.timeline.val = timeline

# ---------------------------------------------------------------------------
# RS-M3 — HTTP request span deltas
#
# Wire contract (implemented and tested backend-side in
# ``src/db-backend/src/request_spans.rs``; see
# ``codetracer-specs/Planned-Features/Request-Panel-Live-Sessions.milestones.org``
# §RS-M3):
#
#   { "spans": RequestRecord[], "cursor": <opaque>, "reset": bool,
#     "source": "span-stream" | "legacy-jsonl" | "none" }
#
# The same body is the ``ct/load-request-spans-since`` response AND the
# ``ct/updated-http-requests`` event payload, so one apply proc serves both.
#
# Client algorithm:
#   reset == true  -> replace the list with ``spans``
#   reset == false -> merge each record keyed on ``id``, last wins
#
# Filtering stays on the client (``RequestPanelVM.filteredRequests``). The
# backend deliberately never filters a delta: a row that matches a filter
# while it is open may stop matching once it completes, and if the backend
# had filtered the open row out, the superseding completion would never be
# sent and the panel would keep a stale in-flight row forever.
# ---------------------------------------------------------------------------

proc parseRequestRecord*(node: JsonNode): RequestRecord =
  ## Decode one wire ``RequestRecord``.  Every field is read defensively:
  ## a recorder that omits an optional key (``responseSize``,
  ## ``externalTracePath``) or a backend built before a field existed must
  ## degrade to a usable row rather than drop the request.
  if node.isNil or node.kind != JObject:
    return RequestRecord(status: "unknown")
  RequestRecord(
    id: node{"id"}.getInt(0),
    httpMethod: node{"httpMethod"}.getStr(""),
    url: node{"url"}.getStr(""),
    statusCode: node{"statusCode"}.getInt(0),
    durationMs: node{"durationMs"}.getInt(0),
    responseSize: node{"responseSize"}.getInt(0),
    startGeid: node{"startGeid"}.getBiggestInt(0).int64,
    isOpen: node{"isOpen"}.getBool(false),
    # An absent status byte is "unknown", matching the backend's
    # ``SpanStatus::Unknown`` default rather than silently reading as "ok".
    status:
      if node{"status"}.getStr("").len > 0: node{"status"}.getStr("")
      else: "unknown",
    # ``externalTracePath`` is nullable on the wire; ``getStr`` maps both
    # ``null`` and an absent key to "", which is this layer's "no external
    # container" sentinel (avoids Option noise across the JS/native split).
    externalTracePath: node{"externalTracePath"}.getStr(""),
    seekUnavailableReason: node{"seekUnavailableReason"}.getStr(""),
  )

proc mergeRequestSpans*(existing: seq[RequestRecord];
                        delta: seq[RequestRecord]): seq[RequestRecord] =
  ## Merge ``delta`` into ``existing`` keyed on ``id``, last wins.
  ##
  ## ``id`` is the span id — 1-based and stable — so a re-delivered range
  ## (deltas may overlap; the backend re-sends a record whose completion
  ## superseded an earlier open one) updates the row in place and never
  ## appends a duplicate.  New ids are appended in delta order, which is
  ## ascending, preserving the panel's oldest-first ordering.
  result = existing
  var indexById = initTable[int, int]()
  for i, req in result:
    indexById[req.id] = i
  for req in delta:
    if indexById.hasKey(req.id):
      result[indexById[req.id]] = req
    else:
      indexById[req.id] = result.len
      result.add(req)

proc applyRequestSpanDelta*(store: ReplayDataStore; body: JsonNode) =
  ## Apply one delta body (response or event) to the store.
  ##
  ## Malformed bodies are ignored rather than clearing the panel: a
  ## truncated or unexpected payload must not destroy rows the user is
  ## looking at.
  if body.isNil or body.kind != JObject:
    return
  if not body.hasKey("spans") and not body.hasKey("cursor"):
    # Not a delta envelope at all (e.g. the empty object the renderer's
    # ``asyncSendCtRequest`` resolves its promise with).
    return

  var incoming: seq[RequestRecord] = @[]
  let spansNode = body{"spans"}
  if not spansNode.isNil and spansNode.kind == JArray:
    incoming = newSeqOfCap[RequestRecord](spansNode.len)
    for item in spansNode:
      incoming.add(parseRequestRecord(item))

  let reset = body{"reset"}.getBool(false)
  store.requestSpans.requests.val =
    if reset: incoming
    else: mergeRequestSpans(store.requestSpans.requests.val, incoming)

  if body.hasKey("cursor"):
    store.requestSpans.cursor.val = body{"cursor"}.getBiggestInt(0).int64
  let source = body{"source"}.getStr("")
  if source.len > 0:
    store.requestSpans.source.val = source
  store.requestSpans.loadingState.val = lsIdle

proc clearRequestSpans*(store: ReplayDataStore) =
  ## Drop every tailed row and forget the cursor, so the next poll asks for
  ## a fresh snapshot.  Used when the session restarts or the panel's
  ## "Clear" button is pressed.
  store.requestSpans.requests.val = @[]
  store.requestSpans.cursor.val = 0'i64
  store.requestSpans.snapshotAnswered = false
  store.requestSpans.following = false
  store.requestSpans.windowRevision.val = 0
  store.requestSpans.recordedTotal.val = -1
  store.requestSpans.source.val = ""
  store.requestSpans.loadingState.val = lsIdle

proc clearEventLog*(store: ReplayDataStore)
  ## Forward-declared: the event-log appliers are grouped with the other
  ## response handlers further down, and this is the one caller above them.

proc resetForNewSession*(store: ReplayDataStore) =
  ## Forget the requests a previous session — or no session at all — left
  ## outstanding, now that there is a backend able to answer.
  ##
  ## WHY A STORE CAN HOLD A REQUEST THAT WAS NEVER ASKED. The panel
  ## ViewModels issue their first request from an effect that runs at
  ## CONSTRUCTION, and construction happens in `configureSessionMiddleware` —
  ## before `openSession` has made a worker on the web path, and before
  ## the DAP session is selected on the desktop one. `requestLocals` marks
  ## `"load-locals"` pending, hands the frame to a channel with no peer
  ## (`ipc.send` warns `no host for ...` and drops it), and the future is
  ## never settled, so `markComplete` in its `onComplete` is never reached.
  ##
  ## The entry then outlives the moment it was made for. When the worker
  ## does arrive and the first move re-fires the effect, the request is
  ## byte-identical — `rrTicks` is 0 at every position on a db-backend
  ## trace, so the dedup key `"0|"` matches exactly — and `isDuplicate`
  ## returns true. The store skips the send. Nothing asks, nothing
  ## answers, and the pane sits on the `lsLoading` the dead boot request
  ## set, waiting for a reply to a question that was never put. Thirty
  ## seconds later the DAP timeout (`dap.nim:428`) settles the original
  ## future, `markComplete` finally runs, and the pane converts from a
  ## stuck spinner into a silently empty one — a clear that arrives after
  ## the moment it was needed is not a clear.
  ##
  ## `ui/calltrace.nim:383` already carries this fix by hand, for one key
  ## (`"load-calltrace"`) at one handover. This is the same repair made
  ## once, for every key, at the moment that actually defines it: a
  ## backend became reachable, so nothing recorded before now is in
  ## flight.
  ##
  ## THE LOADING FLAG GOES WITH IT. Clearing the tracker alone would let
  ## the next request through but leave `lsLoading` set from the dead one,
  ## so the pane would paint "Loading..." over rows it had already
  ## received. The flag and the tracker entry were set by the same
  ## statement pair (`replay_data_store.nim:710-711`); they are cleared
  ## by the same one.
  ##
  ## Issuing one duplicate request is the acceptable failure here. A
  ## request asked twice is answered twice; a request never asked is
  ## never answered.
  store.requestTracker.clear()
  store.locals.loadingState.val = lsIdle
  store.sessionGeneration.val = store.sessionGeneration.val + 1
  # AND THE PREVIOUS RECORDING'S EVENT ROWS GO WITH THEM. All three call sites
  # in `ui_js.nim` run at the moment a backend first becomes reachable for a
  # DIFFERENT trace — two immediately before `DapLaunch`, one on the web path
  # once the replay worker exists — so
  # from this instant every row held here is a row of a recording nobody is
  # looking at any more. `EventLogComponent.clear` covers the desktop's own
  # copy; this covers the store, which is what a second host reads.
  #
  # `pointList` is deliberately NOT cleared. A declared point is a property of
  # the CHECKOUT — `applyCollections` resolves it against source text — and it
  # is still true of the next recording of the same program. Only the sweep
  # results are recording-specific, and the next sweep replaces them whole.
  store.clearEventLog()

proc applySymbolsResponse*(store: ReplayDataStore; payload: JsonNode) =
  ## Write a `ct/load-symbols` answer (the body, or the whole response) into
  ## `symbols`. An answer without a `symbols` list leaves them alone.
  if payload.isNil or payload.kind != JObject:
    return
  let body =
    if payload.hasKey("symbols"): payload
    else: payload.getOrDefault("body")
  if body.isNil or body.kind != JObject:
    return
  # `{}` RATHER THAN `getOrDefault`, and the nil tested before `.kind` is
  # read. `getOrDefault` answers a MISSING key with `nil`, so
  # `body.getOrDefault("symbols").kind` dereferenced nil for exactly the
  # answer the docstring above promises to tolerate -- a body carrying no
  # `symbols` list. Under `--mm:orc -d:release` there is no nil check to
  # turn that into an exception: `kind` sits at offset 1 of the object, so
  # the read faults at address 0x1 and the process dies with SIGSEGV.
  #
  # Measured 2026-10-31 on aarch64-darwin at codetracer `3eb04f9cc5`:
  # `codetracer-gpui` died in `applySymbolsResponse` on every one of the
  # seven PLAT-37 scenarios, before it could open a window
  # (`EXC_BAD_ACCESS ... KERN_INVALID_ADDRESS at 0x0000000000000001`,
  # `ldrb w8, [x0, #0x1]` at `applySymbolsResponse+244`), which is why no
  # macOS window capture has succeeded since `0d7cf7926c` introduced the
  # line on 2026-10-20.
  let symbolsNode = body{"symbols"}
  if symbolsNode.isNil or symbolsNode.kind != JArray:
    return
  var symbols: seq[RecordedSymbol]
  for node in symbolsNode:
    symbols.add RecordedSymbol(
      name: node{"name"}.getStr(""),
      path: node{"path"}.getStr(""),
      line: node{"line"}.getInt(0),
      firstCallTicks: node{"firstCallTicks"}.getBiggestInt(0).int64)
  store.symbols.val = symbols

proc requestRequestSpansSince*(store: ReplayDataStore) =
  ## Poll for spans committed since the stored cursor.
  ##
  ## The cursor is echoed back untouched.  A zero cursor asks for a
  ## snapshot, which is exactly what the first poll of a session wants.
  ##
  ## Every transport resolves the future with either the DAP response or
  ## its body (`responseBody` normalizes the envelope). Live deltas may also
  ## arrive through `installBackendEventHandlers`; merging both is idempotent.
  let key = "load-request-spans-since"
  let cursor = store.requestSpans.cursor.val
  if store.requestTracker.isDuplicate(key, $cursor):
    return
  # Ordinary completed replay stops after its count answer. Explicit follow
  # is independent of live-debugger mode: it keeps bounded replay pages fresh
  # without enabling controls for a recording process that this session owns.
  if store.requestSpans.snapshotAnswered and not store.requestSpans.following and
      not store.session.val.debugSessionMode.historicalModeTarget():
    return
  # A COMPLETED RECORDING IS READ BY WINDOW (Viewport-Driven-Loading V2): its
  # requests are not loaded whole into a snapshot. One `limit: 1` page says
  # how many there are; the panel asks for the rows it shows.
  if not store.session.val.debugSessionMode.historicalModeTarget():
    store.requestTracker.markPending(key, $cursor)
    let s = store
    async_compat.onComplete(
      store.backend.send("ct/load-request-spans", %*{"limit": 1}),
      onSuccess = proc(response: JsonNode) =
        s.requestTracker.markComplete(key, $cursor)
        let body = responseBody(response)
        if responseSucceeded(response) and body.hasKey("total"):
          let wasFollowing = s.requestSpans.following
          s.requestSpans.snapshotAnswered = true
          s.requestSpans.following = body{"open"}.getBool(false)
          s.requestSpans.recordedTotal.val = body{"total"}.getInt(0)
          # A completion can change a row without changing the count. The
          # final closed answer must also publish the last row changes.
          if wasFollowing or s.requestSpans.following:
            s.requestSpans.windowRevision.val = s.requestSpans.windowRevision.val + 1,
      onError = proc(msg: string) =
        s.requestTracker.markComplete(key, $cursor))
    return

  store.requestTracker.markPending(key, $cursor)
  store.requestSpans.loadingState.val = lsLoading

  let fut = store.backend.send(LoadRequestSpansSinceCommand,
                               %*{"cursor": cursor})
  let s = store
  async_compat.onComplete(fut,
    onSuccess = proc(response: JsonNode) =
      s.requestTracker.markComplete(key, $cursor)
      # THE BODY, whatever the transport resolved with: the mock resolves
      # with the delta itself, the stdio transport (the terminal and GPUI)
      # with the whole DAP response — whose delta is its `body`, and which
      # `applyRequestSpanDelta` would otherwise ignore as "not a delta
      # envelope", so a native host's live tail never showed a row.
      s.applyRequestSpanDelta(responseBody(response))
      s.requestSpans.snapshotAnswered = true
      if s.requestSpans.loadingState.val == lsLoading:
        s.requestSpans.loadingState.val = lsIdle,
    onError = proc(msg: string) =
      s.requestTracker.markComplete(key, $cursor)
      s.requestSpans.loadingState.val = lsError,
  )

proc storeEventKind*(kind: string): string =
  ## The store's spelling of an event ``kind``: a DAP event name becomes the
  ## ``CtEventKind`` the branches below match, and anything else is itself.
  for (dap, ct) in StoreEventKindOfDapName:
    if kind == dap: return ct
  kind

proc installBackendEventHandlers(store: ReplayDataStore) =
  ## Consume backend responses/events that are not mirrored through the
  ## legacy component bridge. Most panel data still arrives through the
  ## existing event-bus subscriptions; live recording-head updates are a
  ## small session-level signal owned directly by the shared store.
  let s = store
  store.backend.onEvent proc(event: JsonNode) =
    if event.kind != JObject or not event.hasKey("kind"):
      return
    let kind = storeEventKind(event["kind"].getStr)
    case kind
    of "capabilities", "DapCapabilities":
      # The engine becomes known only after launch. Stdio and worker
      # transports use the wire name; the desktop uses CtEventKind names.
      let payload = if event.hasKey("data"): event["data"] else: event
      s.applyDapCapabilities(payload{"capabilities"}, partial = true)
    of RecordingHeadEventKind:
      let payload =
        if event.hasKey("data"): event["data"]
        else: event
      let head = payload.readRRTicks(s.session.val.recordingHeadRRTicks)
      s.updateRecordingHead(head)
    of UpdatedHttpRequestsEventKind, LoadRequestSpansSinceEventKind:
      # RS-M3 — the live Request-panel tail.  The RealBackendService wraps
      # the DAP body under ``data``; the mock backend (and any caller that
      # already holds a bare delta) emits the envelope itself, so fall back
      # to the event node, exactly as the CtMcrGetRecordingHead branch does.
      let payload =
        if event.hasKey("data"): event["data"]
        else: event
      s.applyRequestSpanDelta(payload)
    of ReplayStatusEventKind:
      # Page-Descriptions.md §14. Same envelope convention as the two
      # branches above: RealBackendService nests the body under ``data``,
      # a mock emits the envelope itself.
      let payload =
        if event.hasKey("data"): event["data"]
        else: event
      s.applyReplayStatus(payload)
    else:
      discard

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createReplayDataStore*(backend: BackendService): ReplayDataStore =
  ## Create the store inside a reactive root.  The root's dispose proc
  ## is stored on the ViewModel base so the caller can tear everything
  ## down with `store.dispose()`.
  withViewModel proc(dispose: proc()): ReplayDataStore =
    inc storeIdCounter
    let assignedId = storeIdCounter
    when defined(js):
      vmDebug "[PIPELINE] createReplayDataStore: creating store id=" & $assignedId
    let store = ReplayDataStore(
      sessionGeneration: createSignal(0),
      storeId: assignedId,
      stops: initStopTimeline(),
      viewportScheduler: immediateScheduler(),
      symbols: createSignal(newSeq[RecordedSymbol]()),
      # -- top-level state --
      session: createSignal(SessionState(
        connectionStatus: csDisconnected,
      )),
      stop: createSignal(StopLocation(frameOffset: -1)),
      debugger: createSignal(DebuggerState(
        location: Location(file: "", line: 0, column: 0),
        rrTicks: 0'u64,
        status: dsIdle,
        threadId: 0'u32,
      )),
      positionReported: createSignal(false),
      stopReported: createSignal(0),
      currentGeid: createSignal(none(uint64)),
      timeline: createSignal(TimelineState(
        minRRTicks: 0'u64,
        maxRRTicks: 0'u64,
        currentRRTicks: 0'u64,
      )),
      agentSessions: createSignal(AgentSessionsState()),

      # -- calltrace --
      calltrace: CalltraceStore(
        lines: createSignal(newSeq[CallLine]()),
        args: createSignal(initTable[string, seq[CallArg]]()),
        startLineIndex: createSignal(0'i64),
        totalCallsCount: createSignal(0'u64),
        currentLineIndex: createSignal(-1'i64),
        answeredStop: createSignal(""),
        finished: createSignal(false),
        loadingState: createSignal(lsIdle),
        asyncLinks: createSignal(newSeq[AsyncContinuationLink]()),
        forkJoinGroups: createSignal(newSeq[ForkJoinGroup]()),
        asyncLinksLoading: createSignal(lsIdle),
        asyncStepNotice: createSignal(AsyncStepNotice()),
      ),

      # -- locals --
      locals: LocalsStore(
        locals: createSignal(newSeq[Variable]()),
        globals: createSignal(newSeq[Variable]()),
        watches: createSignal(newSeq[Variable]()),
        loadingState: createSignal(lsIdle),
        loadedForRRTicks: createSignal(0'u64),
        codeStateLine: createSignal(""),
      ),

      # -- event log --
      eventLog: EventLogStore(
        rows: createSignal(newSeq[EventLogRow]()),
        recordsTotal: createSignal(0),
        totalReported: createSignal(false),
        currentIndex: createSignal(-1),
        recordsFiltered: createSignal(0),
        windowSearched: createSignal(false),
        maxRRTicks: createSignal(0'u64),
        loadedStart: createSignal(0),
        windowSource: createSignal(elwsUnknown),
        loadingState: createSignal(lsIdle),
      ),

      # -- point list + tracepoint sweep results --
      pointList: PointListStore(
        rows: createSignal(newSeq[PointListEntry]()),
        tracepointHits: createSignal(newSeq[TracepointSweepHit]()),
        loadingState: createSignal(lsIdle),
      ),

      # -- HTTP request spans (RS-M3 live tail) --
      requestSpans: RequestSpansStore(
        requests: createSignal(newSeq[RequestRecord]()),
        cursor: createSignal(0'i64),
        source: createSignal(""),
        loadingState: createSignal(lsIdle),
        recordedTotal: createSignal(-1),
        windowRevision: createSignal(0),
      ),

      # -- degraded state (Page-Descriptions.md §14) --
      #
      # Seeded undegraded, deliberately: a session that has learned
      # nothing yet has not learned that something is wrong. The three
      # states that would justify refusing to open a debugger all arrive
      # from the host or the wire.
      degraded: DegradedStateStore(
        availability: createSignal(raRetained),
        integrity: createSignal(tiComplete),
        capability: createSignal(rcCapable),
        sourceAvailability: createSignal(savVerified),
      ),

      # -- services --
      backend: backend,
      requestTracker: newRequestTracker(),
      disposeProc: dispose,
    )
    store.installBackendEventHandlers()
    store

# ---------------------------------------------------------------------------
# Request procs
# ---------------------------------------------------------------------------

const
  LoadLocalsDefaultLang* = "c"
    ## What ``requestLocals`` sends for ``lang`` when the caller does not know
    ## the language: the wire name of ``LangC``, which is the Rust
    ## ``Lang::default()`` and is what the integer ``0`` this field used to
    ## carry decoded to.  Spelled as a literal here because this module is in
    ## the Embed SDK's package graph and deliberately does not import
    ## ``common_lang`` (see ``FlowTokenLanguage`` in ``flow_layout.nim``);
    ## ``store_test.nim`` pins it against ``langWireName(LangC)`` so the two
    ## cannot drift.

proc localsLanguage*(store: ReplayDataStore): string =
  ## The wire name of the language of the file the debugger is stopped in —
  ## what a `ct/load-locals` sent now must say. `LoadLocalsDefaultLang` when
  ## the host installed no `sourceLanguageOf` or no file is known yet.
  let file = store.debugger.val.location.file
  if store.sourceLanguageOf.isNil or file.len == 0:
    return LoadLocalsDefaultLang
  result = store.sourceLanguageOf(file)
  if result.len == 0:
    result = LoadLocalsDefaultLang

const
  LocalsCountBudget* = 3000
    ## `ct/load-locals`' value budget while the state pane has not been
    ## measured — the Electron GUI's number (`ui/state.nim` `loadLocals`).
    ## Once it has, the budget follows the pane (`localsCountBudgetFor`).
  LocalsMinCountLimit* = 50
  LocalsDepthLimit* = 7

func localsCountBudgetFor*(v: Viewport): int =
  ## The value budget for a state pane showing `v` (Viewport-Driven-Loading
  ## Q2): every row the pane shows or pre-fetches may be a collection that
  ## shows its first `LocalsMinCountLimit` items, so the budget is those rows
  ## times that. A 30-row pane gets (30 + 30) x 50 = 3000, the GUI's
  ## constant; an unmeasured pane gets that constant.
  # The pane's rows plus both buffers, independent of where it is scrolled:
  # the budget bounds the values held for the stop, not a window of them.
  if not v.measured: LocalsCountBudget
  else: (v.rows + LeadRows + TrailRows) * LocalsMinCountLimit

proc localsLoadArgs*(store: ReplayDataStore; rrTicks: uint64;
                     watchExpressions: seq[string];
                     countBudget = LocalsCountBudget;
                     minCountLimit = LocalsMinCountLimit;
                     depthLimit = LocalsDepthLimit;
                     lang = ""): JsonNode =
  ## The full `CtLoadLocalsArguments` for a `ct/load-locals` sent now. An
  ## empty `lang` is the language of the file the debugger is stopped in
  ## (`localsLanguage`).
  %*{
    "rrTicks": rrTicks,
    "countBudget": countBudget,
    "minCountLimit": minCountLimit,
    "depthLimit": depthLimit,
    "watchExpressions": watchExpressions,
    "lang": (if lang.len > 0: lang else: store.localsLanguage()),
  }

type
  LocalsVerdict* = enum
    ## What `adoptLocalsAnswer` did with a decoded `ct/load-locals` answer.
    lvRefused
      ## The answer carried no locals list: the locals are marked failed
      ## (`lsError`) and the rows are left as they were.
    lvDropped
      ## The answer is about a stop the debugger has since left: dropped and
      ## counted in `stops.report`, the rows left as they were.
    lvApplied
      ## The answer's rows are now the store's locals and watches, and
      ## `loadedForRRTicks` names the tick they were asked at.

proc adoptLocalsAnswer*(store: ReplayDataStore; answer: LocalsAnswer;
                        rrTicks: uint64): LocalsVerdict
  ## Forward-declared: `requestLocals` adopts its own answer.

proc stopStamp*(store: ReplayDataStore): StopStamp
  ## Forward-declared: `requestLocals` stamps the stop it sends at.

proc requestLocals*(store: ReplayDataStore; rrTicks: uint64;
                    countBudget: int = LocalsCountBudget;
                    minCountLimit: int = LocalsMinCountLimit;
                    depthLimit: int = LocalsDepthLimit;
                    watchExpressions: seq[string] = @[];
                    onApplied: proc(answer: LocalsAnswer) = nil;
                    lang: string = "") =
  ## Request locals/globals from the backend for the given rrTicks.
  ## Skipped if an identical request is already in flight.
  ##
  ## THE ANSWER IS DECODED HERE, by the one decoder (`localsAnswerOf`), and
  ## adopted by `adoptLocalsAnswer`, the same rule the stop loader applies:
  ##
  ##   * an answer carrying a `locals` list becomes the store's locals and
  ##     watch rows, unless the debugger has left the stop the request was
  ##     sent at (stamped with `stopStamp` immediately before the send), in
  ##     which case it is dropped and counted; `onApplied` is then called
  ##     with the applied answer (the StateVM reads its origin summaries);
  ##   * a refused request (`responseSucceeded` false) or a failed future
  ##     marks the locals failed and leaves the rows;
  ##   * a successful answer with NO `locals` list leaves the rows as they
  ##     are and marks the locals loaded at `rrTicks`. This is what the
  ##     stand-in transport's empty auto-reply (`{}`) produces, and front-ends
  ##     that fill the rows by other means rely on it.
  ##
  ## The backend expects the full ``CtLoadLocalsArguments`` set
  ## (rrTicks, countBudget, minCountLimit, depthLimit,
  ## watchExpressions, lang).  Default values match the legacy
  ## ``loadLocals`` in state.nim so callers that only know the
  ## tick position still produce a valid request.
  ##
  ## ``lang`` is the language's WIRE NAME -- ``langWireName(lang)`` on the Nim
  ## side, ``Lang::wire_name`` on the Rust side, decoded by ``ct-lang``'s
  ## ``lang_wire`` adapter -- never the ``Lang`` ordinal.  Until LRS-1 this
  ## field was ``lang: int = 0`` and the doc here said "the ordinal of the
  ## ``Lang`` enum (matching the Rust backend's ``#[repr(u8)]`` Lang which
  ## uses ``serde_repr``)"; that made the enum's declaration order a wire
  ## contract, and two hand-written senders had already got it wrong
  ## (``gui_ops.rs`` said Cairo = 32 and Solana = 35; the canonical ordinals
  ## were 30 and 36).  A name cannot be off by two.  The receiver refuses a
  ## bare integer, so a caller that still passes one gets an error rather
  ## than a silently wrong language.
  ##
  ## An empty ``lang`` (the default) is the language of the file the debugger
  ## is stopped in, as the host answers it (``localsLanguage``). The StateVM's
  ## auto-load, which is the web renderer's ONE ``ct/load-locals`` sender per
  ## stop, relies on that default.
  let key = "load-locals"
  # Include watch expressions in the dedup key so that adding a new
  # watch at the same rrTicks position still triggers a fresh request.
  #
  # THE EXPRESSIONS THEMSELVES, not how many there are. Keying on the
  # COUNT made the dedup blind to the most ordinary edit a user makes:
  # replacing one watch with another — remove `total`, add `n` — leaves
  # the count unchanged at the same step, so the request was suppressed
  # and the pane went on showing the answer to an expression that had
  # been deleted.
  #
  # AND THE STOP, not only its tick. Two stops can share a tick — a jump to
  # another frame or line at the same `rrTicks` — and a request about the
  # first, still in flight, is no answer about the second: the store drops it
  # (`applyLocalsAnswer`) once the debugger has moved. Keyed on the tick
  # alone, the second request was suppressed and the pane showed nothing
  # current; while the web's legacy State component still sent its own
  # undeduplicated request, that request papered over it.
  let argsStr = $rrTicks & "|" & stopIdentityOf(store.debugger.val) & "|" &
    watchExpressions.join("\x1f")
  if store.requestTracker.isDuplicate(key, argsStr):
    return

  store.requestTracker.markPending(key, argsStr)
  store.locals.loadingState.val = lsLoading

  let args = store.localsLoadArgs(rrTicks, watchExpressions, countBudget,
                                  minCountLimit, depthLimit, lang)
  # The stop this request is about: taken immediately before the send, so an
  # answer that lands after a move is reconciled against it and dropped.
  let requestedAt = store.stopStamp()
  let fut = store.backend.send("ct/load-locals", args)

  let s = store
  let ticks = rrTicks
  async_compat.onComplete(fut,
    onSuccess = proc(resp: JsonNode) =
      s.requestTracker.markComplete(key, argsStr)
      if not responseSucceeded(resp):
        s.locals.loadingState.val = lsError
        return
      var answer = localsAnswerOf(responseBody(resp))
      if not answer.ok:
        # No list to adopt: the rows stay; the request itself succeeded.
        s.locals.loadingState.val = lsIdle
        s.locals.loadedForRRTicks.val = ticks
        return
      answer.requestedAt = requestedAt
      if s.adoptLocalsAnswer(answer, ticks) == lvApplied and
          not onApplied.isNil:
        onApplied(answer),
    onError = proc(message: string) =
      s.requestTracker.markComplete(key, argsStr)
      s.locals.loadingState.val = lsError,
  )

proc applyCalltraceResponse*(store: ReplayDataStore; body: JsonNode): int
  ## Forward-declared: `requestCalltraceSection` decodes its own answer.

proc calltraceQueryKey*(store: ReplayDataStore;
                        depth: int;
                        rrTicks: uint64 = 0;
                        file: string = "";
                        line: int = 0;
                        rawIgnorePatterns: string = "";
                        optimizeCollapse: bool = true;
                        autoCollapsing: bool = false): string =
  ## What a call-trace section answers, apart from WHICH rows: the stop the
  ## debugger is at (two stops can share a tick and a line), the location,
  ## the pane's depth, its filter and the collapse flags. Two requests with
  ## the same key answer the same rows for the same indices.
  $rrTicks & "|" & stopIdentityOf(store.debugger.val) & "|" & file & "|" &
    $line & "|" & $depth & "|" & rawIgnorePatterns & "|" &
    $optimizeCollapse & "|" & $autoCollapsing

proc holdsCalltraceRows*(store: ReplayDataStore; firstRow, rows: int;
                         query: string): bool =
  ## Whether the section the store holds already answers `query` for every
  ## visible row `firstRow ..< firstRow + rows` (clipped to the trace's end).
  ## A viewport past the trace's end, or rows of unknown provenance
  ## (`heldQuery` empty), are never held.
  if query.len == 0 or store.calltrace.heldQuery != query:
    return false
  let total = store.calltrace.totalCallsCount.val.int64
  let first = max(0, firstRow).int64
  if rows <= 0 or first >= total:
    return false
  let last = min(first + rows.int64, total)       # exclusive
  let heldStart = store.calltrace.startLineIndex.val
  let heldEnd = heldStart + store.calltrace.lines.val.len.int64
  first >= heldStart and last <= heldEnd

proc supersedeCalltraceRequests*(store: ReplayDataStore) =
  ## Drop every call-trace section request in flight: their answers are for
  ## windows the viewport has left, and the rows held already show where it
  ## is. Their answers are ignored when they arrive (`requestSerial`), and
  ## the pane stops showing itself as loading.
  inc store.calltrace.requestSerial
  store.requestTracker.forget("load-calltrace")
  if store.calltrace.loadingState.val == lsLoading:
    store.calltrace.loadingState.val = lsIdle

proc requestCalltraceSection*(store: ReplayDataStore;
                              startIndex: int64;
                              height: int;
                              depth: int;
                              rrTicks: uint64 = 0;
                              file: string = "";
                              line: int = 0;
                              rawIgnorePatterns: string = "";
                              optimizeCollapse: bool = true;
                              autoCollapsing: bool = false;
                              renderCallLineIndex: int = 0) =
  ## Request a window of calltrace lines from the backend.
  ## Skipped if an identical request is already in flight.
  ##
  ## ONLY THE LATEST REQUEST'S ANSWER IS APPLIED. Each send takes a new
  ## `requestSerial`; an answer whose serial is no longer the latest — a
  ## window the viewport has since left, or one `supersedeCalltraceRequests`
  ## dropped — is discarded without touching the held rows or the loading
  ## state. A slow engine answers every request in turn, and applying the
  ## old answers in between drew rows away from where the viewport is and
  ## marked the pane idle while its window was still loading.
  ##
  ## The command name matches the legacy CtLoadCalltraceSection event
  ## ("ct/load-calltrace-section") so that the RealBackendService can
  ## translate it to the correct CtEventKind via dapCommandToEventKind.
  ## The backend responds with CtUpdatedCalltrace which is handled by
  ## the existing event-bus subscription in calltrace.nim.
  let key = "load-calltrace"
  # Build a location sub-object matching the legacy CalltraceLoadArgs format.
  let args = %*{
    "location": {
      "rrTicks": rrTicks,
      "path": file,
      "line": line,
    },
    "startCallLineIndex": startIndex,
    "height": height,
    "depth": depth,
    "rawIgnorePatterns": rawIgnorePatterns,
    "optimizeCollapse": optimizeCollapse,
    "autoCollapsing": autoCollapsing,
    "renderCallLineIndex": renderCallLineIndex,
  }
  # THE KEY IS EVERY FIELD THE ANSWER DEPENDS ON — the canonical
  # serialisation of the arguments themselves (Pattern 5). It used to be
  # `start|height|depth|rrTicks`, so a change of filter patterns, location or
  # collapsing at the same window was taken for the request already in flight.
  let argsStr = $args
  if store.requestTracker.isDuplicate(key, argsStr):
    return

  store.requestTracker.markPending(key, argsStr)
  inc store.calltrace.requestSerial
  let serial = store.calltrace.requestSerial
  let query = store.calltraceQueryKey(depth, rrTicks, file, line,
                                      rawIgnorePatterns, optimizeCollapse,
                                      autoCollapsing)
  store.calltrace.loadingState.val = lsLoading
  let fut = store.backend.send("ct/load-calltrace-section", args)

  let s = store
  onComplete(fut,
    proc(response: JsonNode) =
      s.requestTracker.markComplete(key, argsStr)
      if serial != s.calltrace.requestSerial:
        return   # superseded: a window the viewport has left
      # THE STORE DECODES ITS OWN ANSWER, on every transport, through the one
      # section decoder (`applyCalltraceResponse`). The desktop used to read
      # it from the legacy call-trace component's event subscription instead,
      # so a host without that component showed an empty pane. A body that is
      # not a section (an older engine answering only with the event) leaves
      # the store as it was.
      if responseSucceeded(response):
        if s.applyCalltraceResponse(responseBody(response)) >= 0:
          s.calltrace.heldQuery = query
        # Applying the rows runs the pane's effects, and one of them can
        # send the next request (a reveal that scrolls the pane): the pane
        # is then still loading.
        s.calltrace.loadingState.val =
          if s.requestTracker.hasPending(key): lsLoading else: lsIdle
      else:
        s.calltrace.loadingState.val = lsError,
    proc(message: string) =
      s.requestTracker.markComplete(key, argsStr)
      if serial == s.calltrace.requestSerial:
        s.calltrace.loadingState.val = lsError)

# ---------------------------------------------------------------------------
# Bridge procs — used by the legacy UI layer to feed data into the store
# without importing store/types (which would cause name conflicts with
# the legacy types).
# ---------------------------------------------------------------------------

proc updateDebuggerPosition*(store: ReplayDataStore;
                             rrTicks: uint64;
                             file: string = "";
                             line: int = 0;
                             geid: Option[uint64] = none(uint64);
                             sourceGeneration: int = 0;
                             sourceDigest: string = "") =
  ## Update the store's debugger signal with a new rrTicks position.
  ## Used by legacy UI code to mirror move events into the ViewModel layer.
  let current = store.debugger.val
  # A reported stop retires the notice of an earlier Step Into Async that did
  # not move: it explained THAT stop, not this one.
  if store.calltrace.asyncStepNotice.val.kind != asnNone:
    store.calltrace.asyncStepNotice.val = AsyncStepNotice()
  # The engine has spoken, whatever it said — tick 0 included.
  if not store.positionReported.val:
    store.positionReported.val = true
  when defined(js):
    vmDebug "[PIPELINE] updateDebuggerPosition: storeId=" &
      $store.storeId & " setting rrTicks=" & $rrTicks & " (was " &
      $current.rrTicks & ") file=" & file & " line=" & $line
  # Multiple components (Debug, State, Calltrace, EventLog, EditorView) all
  # subscribe to CtCompleteMove and each call this proc. Only the first call
  # per step carries new position data; subsequent calls are identical.
  # Guard against firing reactive effects 5× per step: check all position
  # fields (rrTicks, file, line, sourceGeneration) so DB-based traces that
  # keep rrTicks=0 but change file/line are still handled correctly.
  if current.rrTicks == rrTicks and
     current.location.file == file and
     current.location.line == line and
     current.location.sourceGeneration == sourceGeneration:
    if geid.isSome:
      store.currentGeid.val = geid
    store.stopReported.val = store.stopReported.val + 1
    return
  # Construct a NEW object — on JS backend, var = signal.val gets a
  # reference, so mutating and writing back the same object doesn't
  # trigger the signal's equality check (it compares to itself).
  store.debugger.val = DebuggerState(
    rrTicks: rrTicks,
    location: Location(
      file: file,
      line: line,
      sourceGeneration: sourceGeneration,
      sourceDigest: sourceDigest,
    ),
    status: current.status,
    threadId: current.threadId,
  )
  if geid.isSome:
    store.currentGeid.val = geid
  if store.session.val.debugSessionMode in {liveMcr, liveMaterialized} and
      rrTicks > store.session.val.recordingHeadRRTicks:
    store.updateRecordingHead(rrTicks)
  # PLAT-29: a move is a new stop, so a locals answer requested before it is
  # about a stop the debugger has left.
  store.stops.observe(store.debugger.val)

proc expansionCallSiteOf*(loc: JsonNode): tuple[path: string; line: int] =
  ## The macro call a stop is inside the expansion of: `expansionParents[0]`
  ## of a `Location` with `isExpanded` (`db-backend`
  ## `apply_macro_expansion_level`), ("", 0) for any other. Each parent is
  ## `(path, line, expansion's first line)`, which serde writes as a JSON
  ## array; a `Field0..` object (Nim's tuple spelling) is read as well, as the
  ## desktop's `utils.expansionParent` does.
  if loc.isNil or loc.kind != JObject or
     not loc.getOrDefault("isExpanded").getBool(false):
    return ("", 0)
  let parents = loc.getOrDefault("expansionParents")
  if parents.isNil or parents.kind != JArray or parents.len == 0:
    return ("", 0)
  let first = parents[0]
  case first.kind
  of JArray:
    if first.len >= 2:
      result = (first[0].getStr(""), first[1].getInt(0))
  of JObject:
    result = (first.getOrDefault("Field0").getStr(""),
              first.getOrDefault("Field1").getInt(0))
  else:
    discard
  if result.path.len == 0 or result.line <= 0:
    result = ("", 0)

proc applyStopLocation*(store: ReplayDataStore; body: JsonNode) =
  ## Adopt the whole location a `ct/complete-move` event reports
  ## (`MoveState`: `location`, `cLocation`, `frameInfo`) as `stop` — what an
  ## editor needs beyond the position (`StopLocation`). The desktop's renderer
  ## calls it with each move it receives; `applyCompleteMove` calls it for
  ## the hosts that read the event themselves.
  if body.isNil or body.kind != JObject:
    return
  var stop = StopLocation(frameOffset: -1)
  let loc = body.getOrDefault("location")
  if not loc.isNil and loc.kind == JObject:
    stop.path = loc.getOrDefault("path").getStr("")
    stop.line = loc.getOrDefault("line").getInt(0)
    stop.highLevelLine = loc.getOrDefault("highLevelLine").getInt(0)
    stop.functionName = loc.getOrDefault("functionName").getStr("")
    stop.key = loc.getOrDefault("key").getStr("")
    stop.functionFirst = loc.getOrDefault("functionFirst").getInt(0)
    stop.functionLast = loc.getOrDefault("functionLast").getInt(0)
    stop.asmName = loc.getOrDefault("asmName").getStr("")
    stop.isExpanded = loc.getOrDefault("isExpanded").getBool(false)
    stop.expansionFirstLine = loc.getOrDefault("expansionFirstLine").getInt(0)
    stop.expansionLastLine = loc.getOrDefault("expansionLastLine").getInt(0)
    (stop.expansionCallPath, stop.expansionCallLine) = expansionCallSiteOf(loc)
    stop.rrTicks = loc.getOrDefault("rrTicks").getBiggestInt(0).uint64
    # Native moves carry the top frame's PC here. An explicitly selected
    # frame below overrides it; an absent PC stays absent rather than a tick.
    stop.frameOffset = loc.getOrDefault("offset").getBiggestInt(-1)
  let c = body.getOrDefault("cLocation")
  if not c.isNil and c.kind == JObject:
    stop.cPath = c.getOrDefault("path").getStr("")
    stop.cLine = c.getOrDefault("line").getInt(0)
    stop.cAsmName = c.getOrDefault("asmName").getStr("")
    stop.cFunctionName = c.getOrDefault("functionName").getStr("")
    stop.cKey = c.getOrDefault("key").getStr("")
  let frame = body.getOrDefault("frameInfo")
  if not frame.isNil and frame.kind == JObject and
     frame.getOrDefault("hasSelected").getBool(false):
    stop.frameOffset = frame.getOrDefault("offset").getBiggestInt(-1)
  store.stop.val = stop

proc asmFunctionOf*(path, name, key: string; line: int;
                    cPath, cName, cKey: string; cLine: int): AsmFunctionLocation =
  ## The function a stop's low-level code is for: the C-level location for a
  ## Nim recording (its assembly is the generated C's, and the engine names
  ## that function by the C path and name), the location itself otherwise. A
  ## Noir recording asks again on every move. The desktop's low-level pane
  ## made the same choice (`data.trace.lang == LangNim and cLocation.path !=
  ## ""`); the recording's language is read here from the source path.
  let nim = path.endsWith(".nim") and cPath.len > 0
  if nim:
    AsmFunctionLocation(path: cPath, name: cName, key: cKey, line: cLine)
  else:
    AsmFunctionLocation(path: path, name: name, key: key, line: line,
                        forceReload: path.endsWith(".nr"))

proc asmFunction*(store: ReplayDataStore): AsmFunctionLocation =
  ## The function the debugger's stop is in, for the low-level code pane —
  ## read from `stop`, so a reader of it follows the stop.
  let s = store.stop.val
  asmFunctionOf(s.path, s.functionName, s.key, s.line,
                s.cPath, s.cFunctionName, s.cKey, s.cLine)

proc applyCompleteMove*(store: ReplayDataStore; body: JsonNode) =
  ## Adopt the position a `ct/complete-move` event reports, and mark the
  ## debugger idle again.
  ##
  ## The event body is a `MoveState` (`src/db-backend/src/task.rs`): the
  ## position is nested under `location` (`path`, `line`, `rrTicks`,
  ## `geid`, `sourceGeneration`, `sourceDigest`), with the global event id
  ## optionally on the body itself (`geid` / `currentGeid`). One decoder for
  ## every host that reads the event itself — the native harness that pumps
  ## it, and a host whose session follows its backend's events
  ## (`DebuggerSession.followBackendMoves`).
  if body.isNil or body.kind != JObject:
    return
  var rrTicks: uint64 = 0
  var file = ""
  var line = 0
  var sourceGeneration = 0
  var sourceDigest = ""
  var geid = none(uint64)
  let loc = body.getOrDefault("location")
  if not loc.isNil and loc.kind == JObject:
    file = loc.getOrDefault("path").getStr("")
    line = loc.getOrDefault("line").getInt(0)
    # A stop inside an expanded macro call (Editor-Hosted-Front-Ends §E15):
    # the position every source follows is the CALL, and where in the
    # expansion the stop is stays in `stop` (`applyStopLocation`), which the
    # Macro Expansion pane draws. The position was the compiler's
    # `expanded.nim`, and every source showed the whole generated file.
    let call = expansionCallSiteOf(loc)
    if call.line > 0:
      (file, line) = call
    sourceGeneration = loc.getOrDefault("sourceGeneration").getInt(0)
    sourceDigest = loc.getOrDefault("sourceDigest").getStr("")
    if loc.hasKey("rrTicks"):
      rrTicks = loc["rrTicks"].getBiggestInt().uint64
    if loc.hasKey("geid"):
      geid = some(loc["geid"].getBiggestInt().uint64)
  if body.hasKey("geid"):
    geid = some(body["geid"].getBiggestInt().uint64)
  elif body.hasKey("currentGeid"):
    geid = some(body["currentGeid"].getBiggestInt().uint64)
  # One batch: a reader of the stop (the stop loader) must see the position
  # and the stop's location together, not the new position with the
  # previous stop's function first.
  batch(proc() =
    store.updateDebuggerPosition(rrTicks, file, line, geid,
                                 sourceGeneration = sourceGeneration,
                                 sourceDigest = sourceDigest)
    store.applyStopLocation(body))
  # A FRESH object: on the JS backend `var dbg = store.debugger.val` is the
  # signal's own reference, so writing it back compares equal to itself and
  # the status change never fires — the debugger stayed `dsStepping` and every
  # step control stayed disabled after the first move.
  let moved = store.debugger.val
  if moved.status != dsIdle:
    store.debugger.val = DebuggerState(
      rrTicks: moved.rrTicks, location: moved.location, status: dsIdle,
      threadId: moved.threadId)

proc updateCurrentGeid*(store: ReplayDataStore; geid: Option[uint64]) =
  ## Update the current visual replay GEID independently of rrTicks. MCR
  ## backends can report a graphics event id for the debugger stop even when
  ## the source-level rrTicks position is unchanged or unavailable.
  store.currentGeid.val = geid

proc updateLocals*(store: ReplayDataStore;
                   variables: seq[Variable]) =
  ## Replace the store's locals signal with a new variable list.
  ## Used by legacy UI code to mirror locals responses into the
  ## ViewModel layer.
  when defined(js):
    vmDebug "[PIPELINE] updateLocals: setting " & $variables.len & " variables"
  store.locals.locals.val = variables
  store.locals.loadingState.val = lsIdle

proc updateWatches*(store: ReplayDataStore;
                    watches: seq[Variable]) =
  ## Replace the store's watch-results signal.
  ##
  ## Called from the same response that populates `updateLocals`, because
  ## watches ride the `ct/load-locals` reply. Written UNCONDITIONALLY,
  ## including with an empty seq: a step where a watch stops resolving must
  ## clear the previous step's answer, or the pane keeps showing a stale
  ## value that is no longer true of where the debugger is standing.
  when defined(js):
    vmDebug "[PIPELINE] updateWatches: setting " & $watches.len & " watch result(s)"
  store.locals.watches.val = watches

proc writeLocalsResponse(store: ReplayDataStore;
                         rows: seq[Variable]) =
  ## Write ONE `ct/load-locals` response into the store, splitting the
  ## watch answers out of the locals.
  ##
  ## THE ONE PLACE THE SPLIT HAPPENS. Watch answers ride this response
  ## (there is no `evaluate` route) and are marked `isWatch` by the
  ## backend, so every host that reads the response has to separate them.
  ## Before this existed each host did it — or failed to — on its own:
  ## the GUI asked for watches and discarded the answers, and the headless
  ## session asked for none at all while exporting `addWatch`. A single
  ## entry point is what stops the next host from inventing a third
  ## behaviour.
  ##
  ## Both signals are written on every response, INCLUDING with an empty
  ## seq: a step where a watch stops resolving must clear the previous
  ## step's answer rather than leave a stale value on screen next to a
  ## position it is no longer true of.
  var locals = newSeq[Variable]()
  var watches = newSeq[Variable]()
  for row in rows:
    if row.isWatch:
      watches.add(row)
    else:
      locals.add(row)
  store.updateLocals(locals)
  store.updateWatches(watches)

proc observeStop*(store: ReplayDataStore) =
  ## Bring the stop timeline up to `store.debugger` — see `stop_timeline`'s
  ## "Observed, not only notified". Called by everything that reads the
  ## timeline, so a host that writes the position directly cannot leave it
  ## behind.
  store.stops.observe(store.debugger.val)

proc stopStamp*(store: ReplayDataStore): StopStamp =
  ## The stop a `ct/load-locals` request is being SENT at. Taken by the host
  ## immediately before it sends, and handed back with the answer to
  ## `applyLocalsResponse`.
  store.observeStop()
  store.stops.stamp()

proc applyLocalsResponse*(store: ReplayDataStore;
                          rows: seq[Variable];
                          requestedAt: StopStamp): bool =
  ## PLAT-29: THE ANSWER NAMES THE STOP IT WAS REQUESTED AT. When the
  ## debugger has moved since, the answer is about a stop the user has left
  ## and it is DROPPED — counted in `store.stops.report`, the locals left as
  ## they were, and `false` returned — never written as though the debugger
  ## had not moved. `true` when it was applied.
  ##
  ## There is no overload without `requestedAt`, deliberately: a host that
  ## cannot say when it asked is a host whose answer cannot be reconciled,
  ## and the compiler is what makes every host say.
  store.observeStop()
  if not store.stops.admit(requestedAt):
    return false
  store.localsStamp = store.stops.stamp()
  store.hasLocalsStamp = true
  store.writeLocalsResponse(rows)
  true

proc adoptLocalsAnswer*(store: ReplayDataStore; answer: LocalsAnswer;
                        rrTicks: uint64): LocalsVerdict =
  ## Adopt one decoded `ct/load-locals` answer (`localsAnswerOf`), asked at
  ## `rrTicks` and stamped with the stop it was sent at
  ## (`answer.requestedAt`, from `stopStamp`). The one rule for what an
  ## answer does to the locals:
  ##
  ##   * no locals list: `lsError`, rows untouched (`lvRefused`);
  ##   * otherwise `lsIdle`, then `applyLocalsResponse` reconciles it against
  ##     the current stop: dropped and counted when the debugger has moved
  ##     (`lvDropped`), or written, with `loadedForRRTicks = rrTicks`
  ##     (`lvApplied`).
  ##
  ## Origin summaries are the caller's: they belong to the StateVM, which
  ## the store does not know.
  if not answer.ok:
    store.locals.loadingState.val = lsError
    return lvRefused
  store.locals.loadingState.val = lsIdle
  if not store.applyLocalsResponse(answer.rows, answer.requestedAt):
    return lvDropped
  store.locals.loadedForRRTicks.val = rrTicks
  lvApplied

const
  LocalsLedgerDepth* = StopTimelineDepth
    ## In-flight `ct/load-locals` requests remembered. A request that is never
    ## answered (the transport timed it out) must not hold its entry forever;
    ## past this many the OLDEST is forgotten, and an answer naming a
    ## forgotten request is dropped as `drVersionForgotten`.

proc findLocalsRequest(store: ReplayDataStore; requestId: string): int =
  for i, r in store.pendingLocals:
    if r.requestId == requestId:
      return i
  -1

proc noteLocalsRequestSent*(store: ReplayDataStore; requestId: string) =
  ## The `ct/load-locals` request identified by `requestId` is being sent
  ## NOW; its answer will arrive later, naming the same id. Records the stop
  ## it is sent at. An id already in the ledger is REPLACED — a transport that
  ## restarted its numbering is sending a new request, and the entry left by
  ## the old one belongs to a question that will never be answered.
  let at = store.findLocalsRequest(requestId)
  if at >= 0:
    store.pendingLocals.delete(at)
  store.pendingLocals.add LocalsRequestRecord(
    requestId: requestId, requestedAt: store.stopStamp())
  while store.pendingLocals.len > LocalsLedgerDepth:
    store.pendingLocals.delete(0)

proc applyLocalsAnswer*(store: ReplayDataStore;
                        rows: seq[Variable];
                        requestId: string): bool =
  ## The answer to the request `requestId` arrived: reconcile it against the
  ## stop THAT request was sent at (`applyLocalsResponse`). `true` when
  ## applied.
  ##
  ## - A second delivery of the same answer is told the first verdict and
  ##   writes nothing.
  ## - An id the ledger does not hold — never recorded, or forgotten past
  ##   `LocalsLedgerDepth` — names no stop this store can vouch for: DROPPED,
  ##   counted as `drVersionForgotten`.
  ## - An EMPTY id is an answer from a transport that carries no request
  ##   identity at all (the VS Code extension's `customRequest`); it is
  ##   reconciled against the stop the store is at now, which is all such a
  ##   host can say.
  if requestId.len == 0:
    return store.applyLocalsResponse(rows, store.stopStamp())
  let at = store.findLocalsRequest(requestId)
  if at < 0:
    store.stops.dropUnvouched()
    return false
  if store.pendingLocals[at].answered:
    return store.pendingLocals[at].applied
  let verdict = store.applyLocalsResponse(rows,
    store.pendingLocals[at].requestedAt)
  store.pendingLocals[at].answered = true
  store.pendingLocals[at].applied = verdict
  verdict

proc forgetLocalsRequest*(store: ReplayDataStore; requestId: string) =
  ## Every subscriber has seen the answer to `requestId`: retire its entry.
  let at = store.findLocalsRequest(requestId)
  if at >= 0:
    store.pendingLocals.delete(at)

# ---------------------------------------------------------------------------
# Event log — one decoder for `ct/event-load`
# ---------------------------------------------------------------------------

func eventKindLabel*(kindId: int; stdout: bool; semanticKind: string): string =
  ## The row's DISPLAY kind, in one place.
  ##
  ## `ProgramEvent` carries two spellings of "what is this row": a numeric
  ## `kind` (`EventLogKind`, `src/db-backend/src/task.rs`) and an optional
  ## `semanticKind` string whose own doc comment says *"Empty means use
  ## `kind`"*. A pane needs a word, so the choice between them has to be made
  ## somewhere; making it here is what stops the terminal and the desktop from
  ## choosing differently for the same recorded event.
  ##
  ## `kindId` is deliberately NOT turned into an enum name. The numeric value
  ## is kept verbatim on `EventLogRow.kindId` and the terminal's
  ## `categoryFor(kindId, stdout)` classifies from it, so a value this
  ## function has never heard of stays visible as a number rather than being
  ## flattened into a plausible-looking label.
  if semanticKind.len > 0: semanticKind
  elif stdout: "stdout"
  else: "event"

func isNumber(node: JsonNode): bool =
  ## A JSON number in either of the two shapes `std/json` produces.
  ##
  ## `JFloat` is not hypothetical here: the Electron renderer hands this layer
  ## objects that went through `JSON.parse`, where every number is a double,
  ## and `getInt` answers its DEFAULT on a `JFloat` rather than truncating —
  ## so a check that tested only `JInt` would silently read 0 for a line number
  ## that was present.
  (not node.isNil) and node.kind in {JInt, JFloat}

func asInt(node: JsonNode): int =
  ## A JSON number as an `int`, whichever shape it arrived in.
  if node.isNil: 0
  elif node.kind == JInt: node.getInt(0)
  elif node.kind == JFloat: int(node.getFloat(0.0))
  else: 0

func firstTicks(node: JsonNode; names: varargs[string]): uint64 =
  ## The first of `names` this object carries as a number, as a tick count.
  ##
  ## `BiggestInt` rather than `int` because a tick is a 64-bit quantity and
  ## this module compiles for the JS backend too, where `int` is not one.
  ## Negative is clamped to 0: `directLocationRRTicks` is an `i64` on the wire
  ## and -1 is how some producers spell "no position".
  if node.isNil or node.kind != JObject:
    return 0'u64
  for name in names:
    let child = node.getOrDefault(name)
    if child.isNil:
      continue
    if child.kind == JInt:
      let raw = child.getBiggestInt(0)
      return if raw > 0: uint64(raw) else: 0'u64
    if child.kind == JFloat:
      let raw = child.getFloat(0.0)
      return if raw > 0.0: uint64(raw) else: 0'u64
  0'u64

func hasTicks(node: JsonNode; names: varargs[string]): bool =
  ## Whether this object reports a tick under any of `names` — a number that
  ## is not negative (-1 is how some producers spell "no position"). Tick 0 is
  ## a position; absence is not.
  if node.isNil or node.kind != JObject:
    return false
  for name in names:
    let child = node.getOrDefault(name)
    if child.isNil: continue
    if child.kind == JInt: return child.getBiggestInt(0) >= 0
    if child.kind == JFloat: return child.getFloat(0.0) >= 0.0
  false

func firstInt(node: JsonNode; names: varargs[string]): int =
  ## The first of `names` this object carries as a number, or 0.
  ##
  ## The wire has BOTH spellings in circulation: `ProgramEvent` serialises
  ## camelCase (`#[serde(rename_all(serialize = "camelCase"))]`) while the
  ## legacy echo path and several fixtures carry snake_case. Reading one and
  ## silently defaulting the other is how `line` came to be 0 on a payload
  ## that had it.
  if node.isNil or node.kind != JObject:
    return 0
  for name in names:
    let child = node.getOrDefault(name)
    if child.isNumber:
      return child.asInt
  0

func firstStr(node: JsonNode; names: varargs[string]): string =
  ## `firstInt` for strings.
  if node.isNil or node.kind != JObject:
    return ""
  for name in names:
    let child = node.getOrDefault(name)
    if not child.isNil and child.kind == JString and child.getStr("").len > 0:
      return child.getStr("")
  ""

func parseEventImportance*(raw: string): EventImportance =
  case raw.strip().toLowerAscii()
  of "high_level", "high-level", "highlevel", "high": eiHighLevel
  else: eiDetail

func parseChronologyCategory*(raw: string): ChronologyCategory =
  case raw.strip().toLowerAscii()
  of "http", "web", "web-request", "request": ccHttp
  of "tx", "evm", "blockchain", "on-chain", "on_chain", "transaction": ccTx
  of "p2p", "gossipsub", "libp2p", "correlation", "marker", "message": ccP2p
  of "error", "errors", "err": ccError
  of "trace", "tracepoint": ccTrace
  of "process", "proc", "exec": ccProcess
  of "custom", "plugin", "user": ccCustom
  else: ccIo

func inferBaseChronologyClassification*(row: var EventLogRow) =
  ## Pure base classification from `kind` / `kindId` (usable from `func`).
  let kindLower = row.kind.toLowerAscii()
  if kindLower == "http" or kindLower == "web-request" or kindLower.startsWith("http."):
    row.importance = eiHighLevel
    row.category = ccHttp
    if row.schemaId.len == 0: row.schemaId = "http"
  elif row.kindId == 13 or kindLower == "tx" or kindLower.startsWith("tx.") or
       kindLower.startsWith("evm") or kindLower.startsWith("on-chain"):
    # EventLogKind.EvmEvent ordinal = 13
    row.importance = eiHighLevel
    row.category = ccTx
    if row.schemaId.len == 0: row.schemaId = "tx"
  elif "p2p" in kindLower or "gossipsub" in kindLower or "libp2p" in kindLower:
    row.importance = eiHighLevel
    row.category = ccP2p
    if row.schemaId.len == 0: row.schemaId = "p2p"
  elif row.kindId == 11 or kindLower == "error":
    # EventLogKind.Error ordinal = 11
    row.importance = eiHighLevel
    row.category = ccError
    if row.statusLabel.len == 0: row.statusLabel = "ERROR"
    if row.statusTone.len == 0: row.statusTone = "error"
  elif row.kindId == 12 or kindLower == "trace":
    # EventLogKind.TraceLogEvent ordinal = 12
    row.category = ccTrace
  elif row.kindId in [15, 16, 17, 23]:
    # Exec, ReadEnv, WriteEnv, ChangeDir
    row.category = ccProcess
  else:
    row.category = ccIo

proc inferChronologyClassification*(row: var EventLogRow; metadata: string = "") =
  ## Auto-classify an `EventLogRow` when the wire payload predates explicit
  ## `importance`/`category` fields, keeping legacy traces 100% compatible.
  inferBaseChronologyClassification(row)
  let trimmed = metadata.strip()
  if trimmed.len > 1 and trimmed[0] == '{':
    try:
      let obj = parseJson(trimmed)
      if obj.kind == JObject:
        if obj.getOrDefault("highLevel").getBool(false) or
           obj.getOrDefault("high_level").getBool(false):
          row.importance = eiHighLevel
        let imp = firstStr(obj, "importance", "importance")
        if imp.len > 0:
          row.importance = parseEventImportance(imp)
        let cat = firstStr(obj, "category", "category")
        if cat.len > 0:
          row.category = parseChronologyCategory(cat)
        let sch = firstStr(obj, "schemaId", "schema_id")
        if sch.len > 0:
          row.schemaId = sch
        let pname = firstStr(obj, "processName", "process_name")
        if pname.len > 0:
          row.processName = pname
        let html = firstStr(obj, "customHtml", "custom_html")
        if html.len > 0:
          row.customHtml = html
          row.importance = eiHighLevel
          if row.category in {ccIo, ccTrace}:
            row.category = ccCustom
          if row.schemaId.len == 0:
            row.schemaId = "custom"
        if obj.hasKey("boundaryId") or obj.hasKey("boundary_id"):
          row.importance = eiHighLevel
          if row.category in {ccIo, ccTrace}:
            row.category = ccP2p
          if row.schemaId.len == 0:
            row.schemaId = "p2p"
    except CatchableError:
      discard

proc chronologyRowFromRequestRecord*(req: RequestRecord;
                                     processName = ""): EventLogRow =
  ## Project a `RequestRecord` (from `store.requestSpans.requests`) into a
  ## unified high-level `EventLogRow` (`schemaId = "http"`).
  let statusLbl =
    if req.isOpen: "—"
    elif req.statusCode > 0: $req.statusCode
    elif req.status == "error": "ERR"
    elif req.status == "ok": "OK"
    else: "—"
  let tone =
    if req.isOpen: "neutral"
    elif req.statusCode >= 200 and req.statusCode < 300: "success"
    elif req.statusCode >= 300 and req.statusCode < 400: "redirect"
    elif req.statusCode >= 400 and req.statusCode < 500: "warning"
    elif req.statusCode >= 500 and req.statusCode < 600: "error"
    elif req.status == "error": "error"
    elif req.status == "ok": "success"
    else: "neutral"
  let geid = max(0'i64, req.startGeid)
  EventLogRow(
    eventId: uint64(max(1, req.id)),
    eventIndex: max(0, req.id - 1),
    kindId: 9, # EventLogKind.Socket
    kind: "http",
    file: req.externalTracePath,
    line: 0,
    value: req.httpMethod & " " & req.url,
    rrTicks: uint64(geid),
    noPosition: geid <= 0 and req.externalTracePath.len == 0,
    maxRRTicks: uint64(geid),
    importance: eiHighLevel,
    category: ccHttp,
    schemaId: "http",
    processName: processName,
    spanId: uint64(max(0, req.id)),
    durationMs: req.durationMs,
    responseSize: req.responseSize,
    statusLabel: statusLbl,
    statusTone: tone,
    fields: @[
      ("http.method", req.httpMethod),
      ("http.url", req.url),
      ("http.status_code", $req.statusCode),
      ("http.duration_ms", $req.durationMs),
      ("http.response_size", $req.responseSize),
    ],
    startGeid: req.startGeid,
    externalTracePath: req.externalTracePath,
    isOpen: req.isOpen,
  )

proc eventLogRowFromJson*(node: JsonNode; positionIndex: int): EventLogRow =
  ## ONE `ProgramEvent` off the wire as ONE `EventLogRow`.
  ##
  ## THE ONE PLACE THE `ct/event-load` WIRE SHAPE IS READ. Three front-ends
  ## used to do this independently — the terminal built `EventRow`s in
  ## `tui/host/tui_session.nim`, the desktop built `ProgramEvent`s in
  ## `ui/event_log.nim`, and `headless_session` built a third shape for its
  ## callers — which is three chances to disagree about which key holds the
  ## line number and what an absent `semanticKind` means.
  ##
  ## `positionIndex` is the row's absolute position in the log (the request's
  ## `start` plus its offset in the page) and is used only when the payload
  ## omits `eventIndex`. It is not a substitute for the wire's value: a page
  ## fetched at `start = 40` has page-local offsets 0..n and absolute indices
  ## 40..n+40, and the cursor of every pane is in the absolute coordinate.
  result = EventLogRow()
  if node.isNil or node.kind != JObject:
    return
  result.value = node.getOrDefault("content").getStr("")
  result.file = firstStr(node, "highLevelPath", "high_level_path")
  result.line = firstInt(node, "highLevelLine", "high_level_line")
  result.rrTicks = firstTicks(node, "directLocationRRTicks",
                              "direct_location_rr_ticks")
  result.noPosition = not hasTicks(node, "directLocationRRTicks",
                                   "direct_location_rr_ticks")
  result.sourceGeneration = firstInt(node, "sourceGeneration",
                                     "source_generation")
  result.sourceDigest = firstStr(node, "sourceDigest", "source_digest")
  result.kindId = node.getOrDefault("kind").asInt
  result.stdout = node.getOrDefault("stdout").getBool(false)
  result.kind = eventKindLabel(result.kindId, result.stdout,
                               firstStr(node, "semanticKind", "semantic_kind"))
  let wireIndex = node.getOrDefault("eventIndex")
  let snakeIndex = node.getOrDefault("event_index")
  result.eventIndex =
    if wireIndex.isNumber: wireIndex.asInt
    elif snakeIndex.isNumber: snakeIndex.asInt
    else: positionIndex
  result.maxRRTicks = firstTicks(node, "maxRRTicks", "max_rr_ticks")
  # `rrEventId` is the recorder's own id for the event and is what the jump
  # payload echoes back; it is absent on some producers, and the tick is the
  # next best stable identity. Falling back to the POSITION would make two
  # different events in two different pages share an id.
  let rrEventId = firstInt(node, "rrEventId", "rr_event_id")
  result.eventId =
    if rrEventId > 0: uint64(rrEventId)
    elif result.rrTicks > 0'u64: result.rrTicks
    else: uint64(result.eventIndex + 1)
  # Unified chronology fields: infer defaults first, then apply explicit wire values.
  inferChronologyClassification(result, node.getOrDefault("metadata").getStr(""))
  let wireImp = firstStr(node, "importance", "importance")
  if wireImp.len > 0:
    result.importance = parseEventImportance(wireImp)
  let wireCat = firstStr(node, "category", "category")
  if wireCat.len > 0:
    result.category = parseChronologyCategory(wireCat)
  let wireSchema = firstStr(node, "schemaId", "schema_id")
  if wireSchema.len > 0:
    result.schemaId = wireSchema
  let wireProc = firstStr(node, "processName", "process_name")
  if wireProc.len > 0:
    result.processName = wireProc
  let wireSpan = firstTicks(node, "spanId", "span_id")
  if wireSpan > 0'u64:
    result.spanId = wireSpan
  let wireDur = firstInt(node, "durationMs", "duration_ms")
  if wireDur > 0:
    result.durationMs = wireDur
  let wireRespSize = firstInt(node, "responseSize", "response_size")
  if wireRespSize > 0:
    result.responseSize = wireRespSize
  let wireStatusLbl = firstStr(node, "statusLabel", "status_label")
  if wireStatusLbl.len > 0:
    result.statusLabel = wireStatusLbl
  let wireStatusTone = firstStr(node, "statusTone", "status_tone")
  if wireStatusTone.len > 0:
    result.statusTone = wireStatusTone
  let wireHtml = firstStr(node, "customHtml", "custom_html")
  if wireHtml.len > 0:
    result.customHtml = wireHtml
  let wireGeid = firstInt(node, "startGeid", "start_geid")
  if wireGeid > 0:
    result.startGeid = int64(wireGeid)
  let fieldsNode = node.getOrDefault("fields")
  if not fieldsNode.isNil and fieldsNode.kind == JArray:
    for item in fieldsNode:
      if item.kind == JArray and item.len >= 2:
        result.fields.add((item[0].getStr(""), item[1].getStr("")))
      elif item.kind == JObject:
        let k = item.getOrDefault("key").getStr("")
        let v = item.getOrDefault("value").getStr("")
        if k.len > 0:
          result.fields.add((k, v))

proc eventLogRowsFromJson*(payload: JsonNode; start: int = 0): seq[EventLogRow] =
  ## Every row of a `ct/event-load` answer, tolerant of the three envelopes
  ## this payload arrives in: the full DAP response (`{"body": {"events": …}}`),
  ## the response body alone (`{"events": …}`), and the bare array the
  ## `ct/updated-events` event carries.
  result = @[]
  if payload.isNil:
    return
  var eventsNode: JsonNode = nil
  if payload.kind == JArray:
    eventsNode = payload
  elif payload.kind == JObject:
    let body = payload.getOrDefault("body")
    let container =
      if not body.isNil and body.kind == JObject and body.hasKey("events"):
        body
      else:
        payload
    let events = container.getOrDefault("events")
    if not events.isNil and events.kind == JArray:
      eventsNode = events
  if eventsNode.isNil:
    return
  for i in 0 ..< eventsNode.len:
    result.add eventLogRowFromJson(eventsNode[i], start + i)

# ---------------------------------------------------------------------------
# `ct/update-table` — the OTHER wire shape the same events arrive in
#
# `EventDb::update_table` (src/db-backend/src/event_db.rs) answers with
# `TableRow`s, which `TableRow::new(&ProgramEvent)` derives from exactly the
# events `ct/event-load` serialises whole. The shape differs in three ways and
# only three, so the mapping below is short and total:
#
#   * the location is pre-joined into `fullPath` (`"<basename>:<line>"`) with
#     the unjoined path repeated in `lowLevelLocation`;
#   * `maxRRTicks` and `eventIndex` are NOT on the row — a paged answer knows
#     neither the recording's extent nor the absolute position of the slice it
#     was asked for, so both are supplied by the caller, which does;
#   * `bytes` and `tracepointResultIndex` are dropped by the backend before the
#     row is built, which is the first piece of evidence that neither belongs
#     on a shared row.
#
# WHY THIS IS GENERIC AND NOT TYPED AGAINST `TableRow`. There is no one
# `TableRow` type to be typed against: `common_types/codetracer_features/
# events.nim` is INCLUDED into two hosts that bind `langstring` differently —
# `common/types.nim` (`string`) and `frontend/types.nim` (`cstring`) — so the
# native and the renderer builds hold two unrelated Nim types with the same
# field names. A generic proc is one decoder that both instantiate, which is
# what keeps this store free of a `dom`-reaching import while still refusing to
# let a second copy of this mapping exist.
# ---------------------------------------------------------------------------

func tableRowSourceLine*[R](row: R): int =
  ## The line `TableRow.fullPath` carries after its final `:`.
  ##
  ## `TableRow::new` builds `fullPath` as `"<basename>:<high_level_line>"`, so
  ## the line is recoverable and nothing else on the row carries it. A path
  ## with no `:`, or a trailing `:` with nothing after it, yields 0 — the same
  ## "no line" this layer uses everywhere else, and a row a pane must not offer
  ## as a jump target.
  let fullPath = $row.fullPath
  let colon = fullPath.rfind(":")
  if colon < 0 or colon >= fullPath.len - 1:
    return 0
  try:
    fullPath[colon + 1 .. ^1].parseInt
  except ValueError:
    0

func tableRowSourcePath*[R](row: R): string =
  ## The row's source path.
  ##
  ## `lowLevelLocation` holds `ProgramEvent.high_level_path` verbatim and is
  ## preferred for that reason; `fullPath`'s prefix is only a BASENAME and is
  ## the fallback for a producer that left `lowLevelLocation` empty.
  let lowLevel = $row.lowLevelLocation
  if lowLevel.len > 0:
    return lowLevel
  let fullPath = $row.fullPath
  let colon = fullPath.rfind(":")
  if colon > 0: fullPath[0 ..< colon] else: fullPath

func eventLogRowFromTableRow*[R](row: R; absoluteIndex: int;
                                 maxRRTicks: int64 = 0): EventLogRow =
  ## ONE `ct/update-table` row as ONE `EventLogRow`.
  ##
  ## THE ONE PLACE THE TABLE WIRE SHAPE IS READ, the way
  ## `eventLogRowFromJson` is the one place the `ct/event-load` shape is. The
  ## desktop used to read it twice over: `programEventFromTableRow` built a
  ## legacy `ProgramEvent` for DataTables and `storeRowOf` then built a second
  ## row out of that for the store, so the rows a user looked at and the rows a
  ## second host read were two conversions that could drift apart. They are one
  ## conversion now, and the desktop's own `ProgramEvent` is projected back OUT
  ## of this row (`ui/event_log.nim:programEventOf`).
  ##
  ## `absoluteIndex` is the row's position in the WHOLE log — the request's
  ## `start` plus its offset in the page. The row carries no index of its own
  ## (see the header above), so unlike `eventLogRowFromJson` there is nothing
  ## to prefer over it; every cursor in every pane is in this coordinate.
  ##
  ## `maxRRTicks` likewise comes from the caller, which learns the recording's
  ## extent from the `ct/updated-events` echo. 0 means "not known here", and
  ## `applyEventLogRows` only ever raises the store's own high-water mark, so
  ## an unknown extent cannot lower one that is known.
  let ticks = row.directLocationRRTicks
  let rrEventId = row.rrEventId
  result = EventLogRow(
    eventId:
      if rrEventId > 0: uint64(rrEventId)
      elif ticks > 0: uint64(ticks)
      else: uint64(absoluteIndex + 1),
    eventIndex: absoluteIndex,
    kindId: ord(row.kind),
    kind: eventKindLabel(ord(row.kind), row.stdout, $row.semanticKind),
    file: tableRowSourcePath(row),
    line: tableRowSourceLine(row),
    value: $row.content,
    rrTicks: if ticks > 0: uint64(ticks) else: 0'u64,
    maxRRTicks: if maxRRTicks > 0: uint64(maxRRTicks) else: 0'u64,
    sourceGeneration: row.sourceGeneration,
    sourceDigest: $row.sourceDigest,
    stdout: row.stdout,
  )

func eventLogRowsFromTableRows*[R](rows: seq[R]; start: int = 0;
                                   maxRRTicks: int64 = 0): seq[EventLogRow] =
  ## One `ct/update-table` window as store rows, absolute indices assigned
  ## from `start` — which is the `TableArgs.start` the request asked for.
  result = newSeqOfCap[EventLogRow](rows.len)
  for i, row in rows:
    result.add eventLogRowFromTableRow(row, start + i, maxRRTicks)

func eventLogRowFromProgramEvent*[E](event: E;
                                     positionIndex: int): EventLogRow =
  ## ONE already-deserialised `ProgramEvent` as ONE `EventLogRow`.
  ##
  ## The typed sibling of `eventLogRowFromJson`, for the host that receives
  ## `ct/updated-events` through a typed event bus rather than as raw JSON —
  ## which is every renderer build. It is the SAME mapping, expressed over
  ## fields instead of over keys, and generic for the reason
  ## `eventLogRowFromTableRow` is: `ProgramEvent` is two unrelated Nim types
  ## depending on which host included `codetracer_features/events.nim`.
  ##
  ## `positionIndex` is used only when the event carries no `eventIndex` of its
  ## own; the wire's value wins, exactly as in `eventLogRowFromJson`, because a
  ## page fetched at `start = 40` has page-local offsets and absolute indices
  ## and every pane's cursor is in the absolute one.
  let ticks = event.directLocationRRTicks
  let rrEventId = event.rrEventId
  result = EventLogRow(
    eventId:
      if rrEventId > 0: uint64(rrEventId)
      elif ticks > 0: uint64(ticks)
      else: uint64(positionIndex + 1),
    eventIndex: if event.eventIndex > 0: event.eventIndex else: positionIndex,
    kindId: ord(event.kind),
    kind: eventKindLabel(ord(event.kind), event.stdout, $event.semanticKind),
    file: $event.highLevelPath,
    line: event.highLevelLine,
    value: $event.content,
    rrTicks: if ticks > 0: uint64(ticks) else: 0'u64,
    maxRRTicks: if event.maxRRTicks > 0: uint64(event.maxRRTicks) else: 0'u64,
    sourceGeneration: event.sourceGeneration,
    sourceDigest: $event.sourceDigest,
    stdout: event.stdout,
  )
  inferBaseChronologyClassification(result)

proc raiseEventLogExtent(store: ReplayDataStore; rows: openArray[EventLogRow]) =
  ## Raise the recording's extent to the largest `maxRRTicks` of `rows`.
  ##
  ## THE TIMELINE'S EXTENT FOLLOWS WHAT THE LOG LEARNS (PLAT-41). The
  ## recording's extent is one fact, and for a completed recording the event
  ## log's `maxRRTicks` is where every front-end learns it; the timeline's own
  ## copy was raised only by LIVE recording-head updates, so on a replay the
  ## native timeline drew `tick 4 / 0`. Raised, never lowered — as the log's.
  var maxTicks = store.eventLog.maxRRTicks.val
  for row in rows:
    if row.maxRRTicks > maxTicks:
      maxTicks = row.maxRRTicks
  store.eventLog.maxRRTicks.val = maxTicks
  if maxTicks > store.timeline.val.maxRRTicks:
    var timeline = store.timeline.val
    timeline.maxRRTicks = maxTicks
    store.timeline.val = timeline

proc applyEventLogRows*(store: ReplayDataStore;
                        rows: seq[EventLogRow];
                        start: int = 0;
                        recordsTotal: int = -1;
                        recordsFiltered: int = -1;
                        source: EventLogWindowSource = elwsUnknown) =
  ## Write ONE window of already-decoded event rows into the store.
  ##
  ## THE ONE PLACE EVERY PRODUCER ENDS. `applyEventLogResponse` decodes the
  ## wire and calls this; the desktop's DataTables path, whose rows arrive
  ## through `ct/update-table` in a different shape entirely, converts once and
  ## calls this; the live debugger head appends through `appendLiveEventRow`,
  ## which is this with one row.
  ##
  ## `recordsTotal` / `recordsFiltered` default to -1 meaning "the producer does
  ## not know", in which case the totals are raised to at least what this window
  ## implies and never lowered. A producer that DOES know (the desktop's table
  ## update carries the engine's own count) passes it and it is taken verbatim,
  ## including downwards — a filter that matched fewer rows has to be able to
  ## say so.
  ##
  ## `source` says WHICH ROUTE this window came from and decides one thing: an
  ## `elwsEventLoad` window does not replace an `elwsTable` one. See
  ## `EventLogWindowSource` for the whole rule and the reason. Everything below
  ## the rows — the totals, the recording's extent, the loading flag — is
  ## applied either way, because those are facts about the recording rather
  ## than about which slice of it is on screen.
  let yieldsToTableWindow =
    source == elwsEventLoad and
    store.eventLog.windowSource.val == elwsTable
  if not yieldsToTableWindow:
    store.eventLog.rows.val = rows
    store.eventLog.loadedStart.val = start
    if source != elwsUnknown:
      store.eventLog.windowSource.val = source
    # A SEARCHED `ct/event-load` window reports its matches and not the
    # log's size (`applyEventLogResponse`). See `windowSearched`.
    store.eventLog.windowSearched.val =
      source == elwsEventLoad and recordsFiltered >= 0 and recordsTotal < 0
  if recordsTotal >= 0:
    store.eventLog.recordsTotal.val = recordsTotal
  else:
    store.eventLog.recordsTotal.val =
      max(store.eventLog.recordsTotal.val, start + rows.len)
  if recordsFiltered >= 0:
    store.eventLog.recordsFiltered.val = recordsFiltered
  elif not yieldsToTableWindow:
    # ONLY when this producer owns the window. `recordsFiltered` equals
    # `recordsTotal` for a producer that filters nothing, which is true of
    # `ct/event-load` and false of the table route — so letting an event-load
    # answer infer it here would erase the smaller count a live search had
    # just established and put the pane's footer back to "of <everything>"
    # while it is showing a filtered page.
    store.eventLog.recordsFiltered.val = store.eventLog.recordsTotal.val
  store.raiseEventLogExtent(rows)
  store.eventLog.loadingState.val = lsIdle

func isDefaultHiddenBinarySyscallRow(r: EventLogRow): bool =
  ## Raw non-stdout/stderr binary syscall payloads (`fstat` 144B, `ioctl` 36B,
  ## loader ELF header reads `<832 bytes of binary data>`, etc.) and raw
  ## startup `readlink("/proc/self/exe")` executable-path rows (`kindId == 5`,
  ## `ReadOther`, bare absolute path with no source location) are hidden from
  ## the default unfiltered Event Log view.
  if r.kindId == 0 or r.kindId == 14 or r.kind == "stdout" or
     r.kind == "stderr" or r.kind == "trace" or r.kind == "debugger-stop":
    return false
  let t = r.value.strip()
  const Suffix = " bytes of binary data>"
  if t.len > Suffix.len + 1 and t[0] == '<' and t.endsWith(Suffix):
    var allDigits = true
    for c in t[1 ..< t.len - Suffix.len]:
      if c notin {'0'..'9'}:
        allDigits = false
        break
    if allDigits:
      return true
  if r.kindId == 5 and t.len > 1 and t[0] == '/' and
     r.file.len == 0 and r.line <= 0 and
     '\n' notin t and '\r' notin t and ' ' notin t and '\t' notin t:
    return true
  false

proc applyEventLogResponse*(store: ReplayDataStore;
                            payload: JsonNode;
                            start: int = 0;
                            searched: bool = false) =
  ## Write ONE `ct/event-load` answer into the store.
  ##
  ## THE `applyLocalsResponse` OF THE EVENT LOG, and it exists for the same
  ## reason: *"A single entry point is what stops the next host from inventing
  ## a third behaviour."* Before it, `requestAndLoadEventLog` returned a
  ## sequence and each caller converted it — the terminal into `EventRow`, the
  ## desktop into `ProgramEvent`, and a cross-renderer suite into
  ## `EventLogRow` by hand through a door meant for the live debugger stop.
  ##
  ## A payload with no `events` array leaves the store ALONE rather than
  ## clearing it. "The answer had no events" and "the answer was not an event
  ## load" are different facts and only one of them means the log is empty; the
  ## marker-only answers `EventLogVM`'s own effect routes through here are the
  ## second kind.
  ##
  ## `searched`: the answer is to a filtered request (`ct/event-load`'s
  ## `search` or `selectedKinds`), so its `total` counts the matching events
  ## only.
  if payload.isNil:
    return
  var hasEvents = false
  if payload.kind == JArray:
    hasEvents = true
  elif payload.kind == JObject:
    let body = payload.getOrDefault("body")
    hasEvents = payload.hasKey("events") or
      (not body.isNil and body.kind == JObject and body.hasKey("events"))
  if not hasEvents:
    return
  # PLAT-51: THE WHOLE LOG'S SIZE, when the engine says it (`ct/event-load`'s
  # `total`) — the population a list pane's scrollbar scrubber spans
  # (Scrollbar-Scrubbers.md §2). Absent from an older engine's answer, in
  # which case the totals are inferred from the window as before.
  var total = -1
  if payload.kind == JObject:
    let body = payload.getOrDefault("body")
    let holder = if payload.hasKey("total"): payload
                 elif not body.isNil and body.kind == JObject: body
                 else: nil
    if not holder.isNil and holder.hasKey("total") and
        holder["total"].kind == JInt:
      total = holder["total"].getInt
  # `unfilteredTotal`: the whole log's size, which the engine reports beside
  # the filtered `total` (a search, a kind selection).
  var unfilteredTotal = -1
  if payload.kind == JObject:
    let body = payload.getOrDefault("body")
    let holder = if payload.hasKey("unfilteredTotal"): payload
                 elif not body.isNil and body.kind == JObject: body
                 else: nil
    if not holder.isNil and holder.hasKey("unfilteredTotal") and
        holder["unfilteredTotal"].kind == JInt:
      unfilteredTotal = holder["unfilteredTotal"].getInt
  if total >= 0:
    store.eventLog.totalReported.val = true

  # A SEARCHED (or kind-filtered) answer's `total` is the number of MATCHING
  # events — the filtered count; the log's size is its `unfilteredTotal` when
  # the engine says it, and otherwise stays what it was.
  var rows = eventLogRowsFromJson(payload, start)
  var dropped = 0
  if not searched:
    var filtered: seq[EventLogRow] = @[]
    for r in rows:
      if isDefaultHiddenBinarySyscallRow(r):
        inc dropped
      else:
        # A kept row keeps its `eventIndex`: the event's place in the
        # RECORDED log, which the `#` column shows and an event jump sends.
        # The window places rows by `start`, not by this index, so a dropped
        # row leaves a gap in the numbers and not a shift; renumbering by the
        # page position numbered a sorted log 0..n and sent a click on a row
        # after a dropped one to a different event.
        filtered.add r
    rows = filtered
  let adjTotal = if total >= 0: max(0, total - dropped) else: total
  let adjUnfiltered = if unfilteredTotal >= 0: max(0, unfilteredTotal - dropped) else: unfilteredTotal
  store.applyEventLogRows(rows, start,
                          recordsTotal = (if adjUnfiltered >= 0: adjUnfiltered
                                          elif searched: -1
                                          else: adjTotal),
                          recordsFiltered = (if searched: total else: -1),
                          source = elwsEventLoad)

proc appendLiveEventRow*(store: ReplayDataStore; row: EventLogRow): bool =
  ## Append one live debugger-stop row, and say whether it was new.
  ##
  ## Persisted event rows come from the backend through
  ## `applyEventLogResponse`; this covers the live debugger head, where each
  ## stop is visible immediately and may later be mirrored by a backend event
  ## load. The duplicate test is the identity the live producer can supply —
  ## `(eventId, kind, sourceGeneration, sourceDigest)` — because a live stop
  ## has no `eventIndex` of its own until it is appended.
  ##
  ## NOT INTO A SEARCHED WINDOW (`windowSearched`). The rows on hand are then
  ## the engine's answer to a search, and so is the count the pager reads.
  ## Whether the stop matches is the engine's question, not one to answer by
  ## filtering on the client. Appending it anyway put an unmatched row among
  ## the matches and reset the match count to the whole log. Only the
  ## recording's extent, a fact about the recording, is raised; the next
  ## searched request reports the stop if it matches. Answers false: the row
  ## was not added.
  if store.eventLog.windowSearched.val:
    store.raiseEventLogExtent([row])
    return false
  var rows = store.eventLog.rows.val
  for existing in rows:
    if existing.eventId == row.eventId and
       existing.kind == row.kind and
       existing.sourceGeneration == row.sourceGeneration and
       existing.sourceDigest == row.sourceDigest:
      return false
  var nextRow = row
  nextRow.eventIndex = store.eventLog.loadedStart.val + rows.len
  rows.add(nextRow)
  store.applyEventLogRows(rows, store.eventLog.loadedStart.val)
  true

proc clearEventLog*(store: ReplayDataStore) =
  ## Drop every row and every count. Used when a session restarts, so a new
  ## recording cannot inherit the previous one's log.
  store.eventLog.rows.val = @[]
  store.eventLog.recordsTotal.val = 0
  store.eventLog.totalReported.val = false
  store.eventLog.currentIndex.val = -1
  store.eventLog.recordsFiltered.val = 0
  store.eventLog.windowSearched.val = false
  store.eventLog.maxRRTicks.val = 0'u64
  store.eventLog.loadedStart.val = 0
  # AND THE WINDOW'S OWNER. A restart that left `elwsTable` behind would make
  # the store refuse the next `ct/event-load` window for a table that no longer
  # has any rows — the log would stay empty for every store consumer until the
  # new session's first `ct/update-table` reply happened to land.
  store.eventLog.windowSource.val = elwsUnknown
  store.eventLog.loadingState.val = lsIdle

# ---------------------------------------------------------------------------
# Point list + tracepoint sweeps
# ---------------------------------------------------------------------------

func pointRowId*(r: PointListEntry): string =
  ## A point row's stable identity: WHAT the point is, never where in the
  ## list it sits.
  ##
  ## A collection's point is its collection, kind, file and anchor — not its
  ## line, which an edit above it moves, and not its index, which a sibling
  ## added above it moves. A breakpoint is its file, line and column, which is
  ## what DAP's `setBreakpoints` keys a breakpoint by; a tracepoint is its file
  ## and line, which is what a sweep merges by (`applyTracepointResults`).
  if r.collection.len > 0:
    "collection:" & r.collection & ":" & r.kind & ":" & r.path & ":" &
      (if r.anchor.len > 0: r.anchor else: r.label)
  elif r.kind == PointKindBreakpoint:
    "breakpoint:" & r.path & ":" & $r.line & ":" & $r.column
  else:
    r.kind & ":" & r.path & ":" & $r.line &
      (if r.line == 0: ":" & r.label else: "")

func withoutOrdinal(id: string): string =
  ## `id` without the `#<n>` `withStableIds` may have appended.
  let hash = id.rfind('#')
  if hash < 0 or hash == id.len - 1: return id
  for c in id[hash + 1 .. ^1]:
    if c notin {'0' .. '9'}: return id
  id[0 ..< hash]

func withStableIds*(rows: seq[PointListEntry]): seq[PointListEntry] =
  ## Every row with its `id`: the one a producer gave it, or `pointRowId`'s.
  ## Two rows that would share an id — two identical points declared twice —
  ## are told apart by their order among themselves (`#2`, `#3`), which is
  ## stable for as long as the declaration is.
  result = rows
  var seen: seq[string] = @[]
  for r in result.mitems:
    let base = if r.id.len > 0: withoutOrdinal(r.id) else: pointRowId(r)
    var id = base
    var n = 1
    while id in seen:
      inc n
      id = base & "#" & $n
    seen.add id
    r.id = id

proc applyPointRows*(store: ReplayDataStore; rows: seq[PointListEntry]) =
  ## Replace the declared point rows.
  ##
  ## The definition-side producer (`point_collection_source.applyCollections`)
  ## ends here, as does `PointListVM.setPoints`. Written unconditionally,
  ## including with an empty seq: disabling every collection has to be able to
  ## empty the pane.
  store.pointList.rows.val = withStableIds(rows)
  store.pointList.loadingState.val = lsIdle

type
  BreakpointAnchor* = tuple[line, column: int]
    ## PLAT-50: where a breakpoint is — a line, and the column it is anchored
    ## at (0: the whole line).
  BreakpointSpec* = object
    ## One breakpoint as a front-end holds it: where it is, what it asks of
    ## the engine, and whether it is armed. A DISABLED one is not sent (the
    ## engine holds only the enabled ones) and stays a row of the point list.
    line*: int
    column*: int
      ## The column it is anchored at; 0 for the whole line.
    condition*: string
    logMessage*: string
    enabled*: bool

proc applyVerifiedBreakpoints*(store: ReplayDataStore; path: string;
                               specs: openArray[BreakpointSpec];
                               resolution = "verified") =
  ## Replace `path`'s breakpoint rows with the anchors the ENGINE verified.
  ##
  ## **THE ONE DECODER OF BREAKPOINT ROWS** (PLAT-40), on every runtime: the
  ## native front-ends reach it through `HeadlessDebugSession.toggleBreakpoint`
  ## and Electron through its debugger service's `setBreakpoints` answer, so a
  ## breakpoint is on the point list because the engine bound it, whichever
  ## front-end asked. The lines are the engine's — a breakpoint binds to a
  ## recorded step, which need not be the line asked for — and a line below 1
  ## is not a place and is dropped. Rows of other kinds and other files are
  ## untouched; `path`'s breakpoint set is replaced whole, as DAP's
  ## `setBreakpoints` replaces it.
  ##
  ## PLAT-50: an anchor carries its COLUMN (a column breakpoint, the
  ## desktop's Alt+click), and a DISABLED breakpoint is not on the engine
  ## (only enabled ones are sent, as the desktop's `dapSetBreakpoints` sends
  ## them) and stays a row of the point list — and a dimmed mark in the
  ## gutter — until it is deleted.
  ##
  ## `specs` is the set held for `path` after the engine answered: the
  ## enabled ones at the line and column it BOUND, the disabled ones as they
  ## were. A breakpoint carries its condition and log message (Column-Aware
  ## Navigation M9 and M10) onto its row. `resolution` is `requested` for a
  ## set held before the engine has answered (`sdk/breakpoints.requestBreakpoints`).
  var rows: seq[PointListEntry] = @[]
  # A PROJECT COLLECTION'S BREAKPOINT IS STILL ITS COLLECTION'S once the
  # engine has bound it (Project-Definitions §4): the engine's answer for its
  # line carries the collection, the anchor and the id onto the row, and a
  # collection point the answer does not mention is kept as it was — reported,
  # never dropped.
  var declared: seq[PointListEntry] = @[]
  for r in store.pointList.rows.val:
    if not (r.kind == PointKindBreakpoint and r.path == path):
      rows.add r
    elif r.collection.len > 0:
      declared.add r
  var name = path
  let slash = max(path.rfind('/'), path.rfind('\\'))
  if slash >= 0: name = path[slash + 1 .. ^1]
  var lines: seq[int] = @[]
  # The armed ones first: a line carrying both an armed and a disabled
  # breakpoint stops, so the armed one is the line's row.
  for armed in [true, false]:
    for sp in specs:
      if sp.enabled != armed or sp.line < 1 or sp.line in lines:
        continue
      lines.add sp.line
      var row = PointListEntry(kind: PointKindBreakpoint,
        label: name & ":" & $sp.line &
               (if sp.column > 0: ":" & $sp.column else: ""),
        path: path, line: sp.line, column: max(0, sp.column),
        enabled: sp.enabled, resolution: resolution,
        condition: sp.condition, logMessage: sp.logMessage)
      for i in 0 ..< declared.len:
        if declared[i].line == sp.line and declared[i].column == row.column:
          row.collection = declared[i].collection
          row.anchor = declared[i].anchor
          row.label = declared[i].label
          row.id = declared[i].id
          row.detail = declared[i].detail
          declared.delete(i)
          break
      rows.add row
  for d in declared:
    rows.add d
  store.applyPointRows(rows)

proc applyVerifiedBreakpoints*(store: ReplayDataStore; path: string;
                               verified: openArray[BreakpointAnchor];
                               disabled: openArray[BreakpointAnchor] = []) =
  ## The anchor form: `verified` armed, `disabled` held unarmed, none of them
  ## conditional.
  var specs: seq[BreakpointSpec] = @[]
  for a in verified:
    specs.add BreakpointSpec(line: a.line, column: a.column, enabled: true)
  for a in disabled:
    specs.add BreakpointSpec(line: a.line, column: a.column, enabled: false)
  store.applyVerifiedBreakpoints(path, specs)

proc applyVerifiedBreakpoints*(store: ReplayDataStore; path: string;
                               verifiedLines: openArray[int];
                               disabledLines: openArray[int] = []) =
  ## The line-only form (every producer before PLAT-50's column
  ## breakpoints): each line a whole-line breakpoint.
  var verified, disabled: seq[BreakpointAnchor] = @[]
  for l in verifiedLines: verified.add (l, 0)
  for l in disabledLines: disabled.add (l, 0)
  store.applyVerifiedBreakpoints(path, verified, disabled)

const TracepointRunRefused* = "the replay refused to run the tracepoint"
  ## What every front-end says when the engine refused a tracepoint sweep:
  ## the VS Code host on the tracepoint's row, the terminal and GPUI on their
  ## status lines. One sentence, here beside the request it answers, so the
  ## front-ends cannot drift into three different wordings of one fact.

proc tracepointRefusalText*(engineMessage: string): string =
  ## ``TracepointRunRefused`` followed by the engine's own sentence, when it
  ## gave one.
  if engineMessage.len == 0: TracepointRunRefused
  else: TracepointRunRefused & ": " & engineMessage

proc tracepointSweepRequest*(specs: openArray[TracepointSweepSpec];
                             stopAfter = -1; withLocals = false;
                             sweepId = 0): JsonNode =
  ## The ``ct/run-tracepoints`` arguments for ``specs``: THE ONE PLACE THE
  ## WIRE SHAPE OF A ``Tracepoint`` IS SPELLED on this side, so that a
  ## reader of the Rust ``task::Tracepoint`` has exactly one Nim builder to
  ## hold it against.  ``headless_session.runTracepoints`` sends this
  ## verbatim; ``store_test.nim`` pins the key set.
  ##
  ## Every key is one the Rust struct declares.  There is NO ``lang`` key --
  ## since LRS-1 neither side has the field.  Until then a ``Lang`` ORDINAL
  ## was sent here (``spec.lang``, ``TracepointSweepSpec.lang: int``) because
  ## the Rust struct required the key, while the engine never read it; it was
  ## measured dead on ``calc`` (12 and 21 answered identically) and deleted on
  ## both sides rather than moved to a name.
  ##
  ## ``withLocals`` (Viewport-Driven-Loading, Decided Q4): the answer carries
  ## each hit's tick and location; its locals only when asked. A pane reads
  ## the locals of the hits it shows by window (`ct/update-table`).
  ##
  ## ``sweepId`` is sent as ``session.id``, which the engine echoes as the
  ## answer's ``sessionId`` (``TracepointResultsAggregate``): how
  ## ``headless_session.runTracepoints`` tells its own answer from an earlier
  ## sweep's late one.
  var tracepoints = newJArray()
  for spec in specs:
    tracepoints.add %*{
      "tracepointId": spec.tracepointId,
      "mode": 0,
      "line": spec.line,
      "offset": 0,
      "name": spec.path,
      "expression": spec.expression,
      "lastRender": 0,
      "isDisabled": false,
      "isChanged": true,
      "results": newJArray(),
      "tracepointError": "",
    }
  %*{
    "session": {
      "tracepoints": tracepoints,
      "found": newJArray(),
      "lastCount": 0,
      "results": newJObject(),
      "id": sweepId,
    },
    "stopAfter": stopAfter,
    "withLocals": withLocals,
  }

proc applyTracepointResults*(store: ReplayDataStore;
                             specs: seq[TracepointSweepSpec];
                             hits: seq[TracepointSweepHit];
                             replaceHits = true) =
  ## Write ONE `ct/tracepoint-results` answer into the store.
  ##
  ## THE ONE PLACE A SWEEP BECOMES DATA, and it produces two things because the
  ## answer is two things:
  ##
  ##   * `tracepointHits` — every `Stop`, with its tick, its location and the
  ##     locals the expression named. This is what a timeline draws diamonds
  ##     from and what a trace pane lists.
  ##   * `pointList.rows` — one row per SPEC, because the sweep is also the
  ##     engine's answer to "where is this tracepoint and did it fire". A spec
  ##     with hits resolves to the location the ENGINE reported (which is the
  ##     authority — an anchor resolved against source text is a guess until
  ##     the engine agrees); a spec with none keeps the location it asked for
  ##     and says it found nothing.
  ##
  ## MERGED BY `(path, line)` RATHER THAN REPLACING. `applyCollections` is the
  ## other producer of these rows and it names points a sweep may not have run,
  ## so replacing would delete them. A spec that matches an existing row
  ## annotates it in place, which is what lets a pane show a declared
  ## collection and the engine's verdict on it as one list.
  ##
  ## `replaceHits = false` annotates the rows only and keeps the hits the
  ## last sweep answered: the caller's `hits` are not a sweep's answer but a
  ## verdict on the run itself (a refused request, `entries/vscode_host`).
  if replaceHits:
    store.pointList.tracepointHits.val = hits

  var hitCounts: seq[int] = @[]
  var hitLines: seq[int] = @[]
  var hitPaths: seq[string] = @[]
  var errors: seq[string] = @[]
  for _ in specs:
    hitCounts.add 0
    hitLines.add 0
    hitPaths.add ""
    errors.add ""
  for hit in hits:
    for i, spec in specs:
      # `tracepointId` is the engine's echo of what the request supplied, so it
      # is the identity to match on. A hit whose id names no spec is still in
      # `tracepointHits`; it just annotates no row.
      if spec.tracepointId == hit.tracepointId:
        inc hitCounts[i]
        if hitLines[i] == 0:
          hitLines[i] = hit.line
          hitPaths[i] = hit.path
        if errors[i].len == 0 and hit.errorMessage.len > 0:
          errors[i] = hit.errorMessage
        break

  var rows = store.pointList.rows.val
  for i, spec in specs:
    let located = hitCounts[i] > 0
    let path = if located and hitPaths[i].len > 0: hitPaths[i] else: spec.path
    let line = if located and hitLines[i] > 0: hitLines[i] else: spec.line
    let resolution =
      if errors[i].len > 0: "swept, errored"
      elif located: "swept"
      else: "swept, no hits"
    let detail =
      if errors[i].len > 0: errors[i]
      elif located: $hitCounts[i] & " hit(s)"
      else: "the sweep reached this line no times"
    var replaced = false
    for j in 0 ..< rows.len:
      # A BREAKPOINT at the line is not this tracepoint (M76): merging into
      # it would leave the sweep with no tracepoint row — none for the Debug
      # menu's tracepoint items to act on, none for "Run All Tracepoints" to
      # send again — and would mark the breakpoint as swept.
      if rows[j].kind != PointKindBreakpoint and
         rows[j].path == spec.path and rows[j].line == spec.line and
         rows[j].line != 0:
        rows[j].line = line
        rows[j].path = path
        rows[j].resolution = resolution
        rows[j].detail = detail
        # The expression this sweep RAN: a second `:tracepoint` on the line
        # replaces the first, and "Run All Tracepoints" sends the row's
        # expression again (`enabledTracepointSpecs`).
        if spec.expression.len > 0:
          rows[j].expression = spec.expression
        replaced = true
        break
    if not replaced:
      rows.add PointListEntry(
        kind: PointKindTracepoint,
        label: (if spec.expression.len > 0: spec.expression
                else: "tracepoint " & $spec.tracepointId),
        path: path,
        # 0 when the sweep found nothing and the request named no line: a row
        # whose line is 0 is a row a pane must not offer as a jump target, and
        # inventing one here would be the silent mislocation `rowOf`'s own
        # comment refuses.
        line: line,
        enabled: true,
        collection: "",
        resolution: resolution,
        detail: detail,
        expression: spec.expression)
  store.pointList.rows.val = withStableIds(rows)
  store.pointList.loadingState.val = lsIdle

# ---------------------------------------------------------------------------
# The program menu's tracepoint items (M76, codetracer#843)
# ---------------------------------------------------------------------------
#
# The desktop's Debug menu enables, disables and deletes the tracepoint at the
# editor's caret line, or all of them, and "Run All Tracepoints" sweeps the
# enabled ones again (`ui_js.nim`'s `enableTracepointAtPosition` …
# `ui/trace.runTracepoints`, which skips a disabled trace). The native front
# ends hold their tracepoints as `pointList.rows` of kind
# `PointKindTracepoint` — what a sweep wrote — so the operations are written
# HERE, once, over those rows, and both native menus call them. Pure store
# writes: no request is sent, because a post-hoc tracepoint is not on the
# engine between sweeps; what an enabled flag changes is the next sweep.

proc tracepointMatches(r: PointListEntry; path: string; line: int;
                       every: bool): bool =
  ## Whether row `r` is a tracepoint the operation names: every tracepoint, or
  ## the one at `path:line` (a row with no line — an unresolved point — is
  ## never "at" a line).
  r.kind == PointKindTracepoint and
    (every or (r.line != 0 and r.line == line and r.path == path))

proc setTracepointsEnabled*(store: ReplayDataStore; path: string; line: int;
                            enabled: bool; every = false): int =
  ## Enable or disable the tracepoint at `path:line` — or, with `every`, every
  ## tracepoint (the menu's "Enable / Disable All Tracepoints"). Answers how
  ## many rows CHANGED; 0 when none was there to change, which the caller
  ## reports rather than claiming it acted. Rows of other kinds are untouched.
  var rows = store.pointList.rows.val
  for r in rows.mitems:
    if r.tracepointMatches(path, line, every) and r.enabled != enabled:
      r.enabled = enabled
      inc result
  if result > 0:
    store.pointList.rows.val = withStableIds(rows)

proc deleteTracepoint*(store: ReplayDataStore; path: string; line: int): bool =
  ## Delete the tracepoint at `path:line` — its point-list row and the hits
  ## its sweeps left at that line (`tracepointHits`), so the gutter and a trace
  ## pane stop showing what is no longer a tracepoint. False when there was
  ## none.
  var kept: seq[PointListEntry] = @[]
  for r in store.pointList.rows.val:
    if r.tracepointMatches(path, line, every = false):
      result = true
    else:
      kept.add r
  if not result:
    return
  store.pointList.rows.val = withStableIds(kept)
  var hits: seq[TracepointSweepHit] = @[]
  for h in store.pointList.tracepointHits.val:
    if not (h.path == path and h.line == line):
      hits.add h
  store.pointList.tracepointHits.val = hits

proc enabledTracepointSpecs*(store: ReplayDataStore;
                             firstId: int): seq[TracepointSweepSpec] =
  ## The sweep "Run All Tracepoints" sends: one spec per ENABLED tracepoint
  ## row that has a line and an expression, numbered from `firstId` (a sweep's
  ## ids are how its hits are matched back to its specs, so a caller that has
  ## swept before passes the next unused id). A disabled tracepoint is not
  ## swept, as the desktop's `runTracepoints` skips a disabled trace.
  var id = firstId
  for r in store.pointList.rows.val:
    if r.kind == PointKindTracepoint and r.enabled and r.line != 0 and
       r.expression.len > 0:
      result.add TracepointSweepSpec(tracepointId: id, path: r.path,
                                     line: r.line, expression: r.expression)
      inc id

proc updateCodeStateLine*(store: ReplayDataStore;
                          line: int;
                          sourceCode: string) =
  ## Update the formatted "<line> | <sourceCode>" string displayed above
  ## the variables list. Empty ``sourceCode`` means "no source available
  ## yet" — callers pass it that way when the editor for the current
  ## file has not loaded its source lines yet, or when the trace's
  ## position is on a synthetic location with no source mapping.
  ## The IsoNim state view reads this signal to decide between the
  ## populated ``code-state-line`` markup and the ``no-code`` fallback.
  let formatted =
    if sourceCode.len == 0: ""
    else: $line & CodeStateLineSeparator & sourceCode
  when defined(js):
    vmDebug "[PIPELINE] updateCodeStateLine: storeId=" &
      $store.storeId & " line=" & $line & " has_source=" &
      $(sourceCode.len > 0)
  store.locals.codeStateLine.val = formatted

proc makeVariable*(name, value, typeName: string;
                   hasChildren: bool = false;
                   children: seq[Variable] = @[];
                   isWatch: bool = false): Variable =
  ## Convenience constructor for Variable — avoids the need for callers
  ## to import store/types.
  Variable(name: name, value: value, typeName: typeName,
           hasChildren: hasChildren, children: children, isWatch: isWatch)

proc newVariableSeq*(): seq[Variable] =
  ## Create an empty seq of store Variables. Useful for callers that
  ## cannot name the Variable type due to import conflicts.
  newSeq[Variable]()

proc updateCalltraceSection*(store: ReplayDataStore;
                             lines: seq[CallLine];
                             startIndex: int64;
                             totalCount: uint64;
                             args: Table[string, seq[CallArg]] =
                                 initTable[string, seq[CallArg]]()) =
  ## Replace the store's calltrace signals with new section data.
  ## Used by legacy UI code to mirror calltrace responses into the
  ## ViewModel layer.
  ##
  ## ``args`` holds per-call argument values keyed by ``CallLine.callKey``.
  ## When omitted, the args signal is left untouched so callers that only
  ## know about lines (the legacy headless tests) still work; callers that
  ## carry args (notably ``syncCalltraceData`` in
  ## ``frontend/ui/calltrace.nim``) pass the parsed map alongside lines.
  when defined(js):
    vmDebug "[PIPELINE] updateCalltraceSection: storeId=" &
      $store.storeId & " setting " & $lines.len & " lines (was " &
      $store.calltrace.lines.val.len & "), startIndex=" & $startIndex &
      " totalCount=" & $totalCount
  store.calltrace.lines.val = lines
  # Rows from here answer no known query until `requestCalltraceSection`
  # says which one (`heldQuery`).
  store.calltrace.heldQuery = ""
  # Replace args atomically with the new section's args.  If the caller
  # didn't supply any (the VM tests that only know about lines), the
  # existing args are cleared so stale entries from a prior section
  # don't bleed into the freshly loaded rows.
  store.calltrace.args.val = args
  store.calltrace.startLineIndex.val = startIndex
  store.calltrace.totalCallsCount.val = totalCount
  store.calltrace.loadingState.val = lsIdle

proc updateCalltraceArgs*(store: ReplayDataStore;
                          args: Table[string, seq[CallArg]]) =
  ## Replace the store's per-call argument map. Separate from
  ## ``updateCalltraceSection`` for callers that already have lines but
  ## want to feed args separately (e.g. when args arrive on a follow-up
  ## response). The signal is set unconditionally so empty maps overwrite
  ## stale data on a fresh navigation.
  store.calltrace.args.val = args

proc makeCallArg*(name, text: string): CallArg =
  ## Convenience constructor for the ViewModel ``CallArg``. Mirrors the
  ## ``makeCallLine`` helper above so callers in ``frontend/ui`` don't
  ## have to import ``store/types`` directly (which would clash with the
  ## legacy ``CallArg`` ref-object name).
  CallArg(name: name, text: text)

proc makeCallLine*(name: string; depth: int; rrTicks: uint64;
                   file: string = ""; line: int = 0;
                   sourceGeneration: int = 0;
                   sourceDigest: string = "";
                   codeGeneration: int = 0;
                   callstackDepth: int = 0;
                   hasChildren: bool = false; isExpanded: bool = false;
                   callKey: string = "";
                   replayPosition: string = ""): CallLine =
  ## Convenience constructor for CallLine — avoids the need for callers
  ## to import store/types.
  CallLine(
    index: 0,
    name: name,
    depth: depth,
    rrTicks: rrTicks,
    location: Location(
      file: file,
      line: line,
      sourceGeneration: sourceGeneration,
      sourceDigest: sourceDigest,
      callstackDepth: callstackDepth,
      replayPosition: replayPosition),
    codeGeneration: codeGeneration,
    hasChildren: hasChildren,
    isExpanded: isExpanded,
    callKey: callKey,
  )

# ---------------------------------------------------------------------------
# The calltrace decoder — ONE policy for what a `callLines[]` entry becomes
# ---------------------------------------------------------------------------

type
  CallLineWire* = object
    ## **One `callLines[]` entry of `ct/load-calltrace-section`, reduced to
    ## the fields a calltrace row is made of.** Both decoders fill this — the
    ## native front-ends from the response's JSON (`callLineWireOf`), the
    ## desktop from its typed `CtUpdatedCalltraceResponseBody`
    ## (`ui/calltrace.syncCalltraceData`) — and `callLineOf` alone decides
    ## what the row says.
    ##
    ## PLAT-40 found the two decoders disagreeing: the native one named a row
    ## by the call's `rawName` and located it at the LOW-level `path`/`line`,
    ## never set `hasChildren`, `isExpanded` or `callKey`; the desktop named it
    ## by `highLevelFunctionName` at the high-level location. The same
    ## recording's call trace read differently on the terminal and on the
    ## desktop, and both panes were internally consistent about it.
    rawName*, highLevelFunctionName*: string
    path*, highLevelPath*: string
    line*, highLevelLine*: int
    rrTicks*: uint64
    depth*: int
    sourceGeneration*: int
    sourceDigest*: string
    callstackDepth*: int
    replayPosition*: string
      ## `location.replayPosition`: a native row's exact stop.
    count*: int
      ## `content.count` — the backend's child count for the line.
    hiddenChildren*: bool
      ## `content.hiddenChildren`.
    loadedChildren*: int
      ## `content.call.children.len` — children the section already carries.
    callKey*: string

proc callLineOf*(w: CallLineWire; globalIndex: int64): CallLine =
  ## **What a calltrace row IS**, for every front-end.
  ##
  ## Named by the high-level function name, located at the high-level path and
  ## line: the language's own view of the call, the one the editor shows. The
  ## raw name and low-level location are the fallback for a recorder that
  ## leaves the high-level fields empty, so a row is never nameless while the
  ## backend sent a name.
  ##
  ## A line HAS children when the backend counts any or the section carries
  ## some; it is shown EXPANDED when it has children that are not hidden, or
  ## when its children are loaded — the legacy call-line semantics the IsoNim
  ## calltrace view mirrors.
  let children = if w.count > 0: w.count else: w.loadedChildren
  let hasChildren = children > 0
  let name =
    if w.highLevelFunctionName.len > 0: w.highLevelFunctionName else: w.rawName
  let (file, line) =
    if w.highLevelPath.len > 0: (w.highLevelPath, w.highLevelLine)
    else: (w.path, w.line)
  result = makeCallLine(
    name = name, depth = w.depth, rrTicks = w.rrTicks, file = file,
    line = line, sourceGeneration = w.sourceGeneration,
    sourceDigest = w.sourceDigest, codeGeneration = w.sourceGeneration,
    callstackDepth = w.callstackDepth, replayPosition = w.replayPosition,
    hasChildren = hasChildren,
    isExpanded = hasChildren and (not w.hiddenChildren or w.loadedChildren > 0),
    callKey = w.callKey)
  result.index = globalIndex

proc callLineWireOf*(entry: JsonNode): Option[CallLineWire] =
  ## One `callLines[]` entry of the JSON response, or `none` when it carries
  ## no call (the desktop's decoder skips such an entry, and so does this).
  if entry.isNil or entry.kind != JObject: return none(CallLineWire)
  let content = entry.getOrDefault("content")
  if content.isNil or content.kind != JObject: return none(CallLineWire)
  let call = content.getOrDefault("call")
  if call.isNil or call.kind != JObject: return none(CallLineWire)
  var w = CallLineWire(
    rawName: call.getOrDefault("rawName").getStr(""),
    depth: entry.getOrDefault("depth").getInt(0),
    count: content.getOrDefault("count").getInt(0),
    hiddenChildren: content.getOrDefault("hiddenChildren").getBool(false),
    callKey: call.getOrDefault("key").getStr(""))
  let children = call.getOrDefault("children")
  if not children.isNil and children.kind == JArray:
    w.loadedChildren = children.len
  let loc = call.getOrDefault("location")
  if not loc.isNil and loc.kind == JObject:
    w.path = loc.getOrDefault("path").getStr("")
    w.line = loc.getOrDefault("line").getInt(0)
    w.highLevelPath = loc.getOrDefault("highLevelPath").getStr("")
    w.highLevelLine = loc.getOrDefault("highLevelLine").getInt(0)
    w.highLevelFunctionName =
      loc.getOrDefault("highLevelFunctionName").getStr("")
    w.rrTicks = loc.getOrDefault("rrTicks").getBiggestInt(0).uint64
    w.sourceGeneration = loc.getOrDefault("sourceGeneration").getInt(0)
    w.sourceDigest = loc.getOrDefault("sourceDigest").getStr("")
    w.callstackDepth = loc.getOrDefault("callstackDepth").getInt(0)
    w.replayPosition = loc.getOrDefault("replayPosition").getStr("")
  some(w)

const NoneValueKind = 30
  ## `TypeKind.None`'s ordinal on the wire: the value of a call that returned
  ## nothing (`common_types/language_features/type.nim`).

proc callArgTextOf*(arg: JsonNode): string =
  ## One argument's text: the engine's own spelling when it sent one, else
  ## its value rendered at the `calltrace-arg` budget.
  if arg.isNil or arg.kind != JObject: return ""
  let t = arg.getOrDefault("text").getStr("")
  if t.len > 0: return t
  let v = arg.getOrDefault("value")
  if v.isNil or v.kind != JObject: return ""
  present(toPValue(v), CalltraceArgBudget).root.text

proc callArgTooltipOf*(arg: JsonNode): string =
  ## Hover tooltip for a call argument (full 64-digit hex for Noir `Field`).
  if arg.isNil or arg.kind != JObject: return ""
  let v = arg.getOrDefault("value")
  if v.isNil or v.kind != JObject: return ""
  valueTooltip(toPValue(v))

proc callReturnTextOf*(call: JsonNode): string =
  ## A call's return value as text, "" when it returned none — the rule both
  ## decoders apply (the desktop's in `ui/calltrace.syncCalltraceData`).
  if call.isNil or call.kind != JObject: return ""
  let v = call.getOrDefault("returnValue")
  if v.isNil or v.kind != JObject: return ""
  if v.getOrDefault("kind").getInt(NoneValueKind) == NoneValueKind: return ""
  present(toPValue(v), CalltraceArgBudget).root.text

proc callReturnTooltipOf*(call: JsonNode): string =
  if call.isNil or call.kind != JObject: return ""
  let v = call.getOrDefault("returnValue")
  if v.isNil or v.kind != JObject: return ""
  if v.getOrDefault("kind").getInt(NoneValueKind) == NoneValueKind: return ""
  valueTooltip(toPValue(v))

proc callArgsOf*(call: JsonNode): seq[CallArg] =
  ## A call's `CallArg`s — its arguments, then its return value as
  ## `__return` when it returned one (PLAT-49 part B).
  if call.isNil or call.kind != JObject: return
  let args = call.getOrDefault("args")
  if not args.isNil and args.kind == JArray:
    for a in args:
      result.add CallArg(name: a.getOrDefault("name").getStr(""),
                         text: callArgTextOf(a),
                         tooltip: callArgTooltipOf(a))
  let r = callReturnTextOf(call)
  if r.len > 0:
    result.add CallArg(name: "__return", text: r,
                       tooltip: callReturnTooltipOf(call))

proc applyCalltraceResponse*(store: ReplayDataStore; body: JsonNode): int =
  ## Decode a `ct/load-calltrace-section` response body into the store.
  ## Answers the number of rows written, or `-1` when the body is not a
  ## calltrace section (the store is then left ALONE, as
  ## `applyEventLogResponse` leaves it for a payload with no events).
  if body.isNil or body.kind != JObject: return -1
  let entries = body.getOrDefault("callLines")
  if entries.isNil or entries.kind != JArray: return -1
  let start = body.getOrDefault("startCallLineIndex").getBiggestInt(0).int64
  var lines: seq[CallLine] = @[]
  # PLAT-49 part B: THE ARGUMENTS AND RETURN VALUES TOO, keyed by call key —
  # the desktop's decoder merges the response's `args` table with each call's
  # own `args` (the table wins); this one does the same. Until part B the
  # native front-ends decoded neither and their rows read `name #index`.
  var argsTable = initTable[string, seq[CallArg]]()
  let table = body.getOrDefault("args")
  if not table.isNil and table.kind == JObject:
    for key, list in table:
      var converted: seq[CallArg] = @[]
      if list.kind == JArray:
        for a in list:
          converted.add CallArg(name: a.getOrDefault("name").getStr(""),
                                text: callArgTextOf(a),
                                tooltip: callArgTooltipOf(a))
      argsTable[key] = converted
  for i in 0 ..< entries.len:
    let w = callLineWireOf(entries[i])
    if w.isSome:
      lines.add callLineOf(w.get, start + i.int64)
      # Defensive: `callArgsOf` answers nothing for a missing call.
      let call = entries[i]{"content", "call"}
      let key = w.get.callKey
      var a = if key in argsTable: argsTable[key] else: @[]
      let own = callArgsOf(call)
      if key notin argsTable:
        a = own
      else:
        for x in own:
          if x.name == "__return":
            a.add x
      if a.len > 0 and key.len > 0:
        argsTable[key] = a
  store.updateCalltraceSection(
    lines, start, body.getOrDefault("totalCallsCount").getBiggestInt(0).uint64,
    args = argsTable)
  # PLAT-51: where the debugger is in the whole trace, for the scrubber's mark.
  let current = body.getOrDefault("currentCallLineIndex")
  store.calltrace.currentLineIndex.val =
    if not current.isNil and current.kind == JInt: current.getBiggestInt.int64
    else: -1'i64
  store.calltrace.answeredStop.val = stopIdentityOf(store.debugger.val)
  lines.len

proc stepDirectionToDapCommand*(direction: StepDirection): string =
  ## Map a StepDirection to the correct DAP command string.
  ## Each direction corresponds to a standard DAP command or a
  ## CodeTracer extension command, all of which are registered
  ## in the EVENT_KIND_TO_DAP_MAPPING table in dap.nim.
  case direction
  of sdForward:          "next"
  of sdBackward:         "stepBack"
  of sdStepIn:           "stepIn"
  of sdStepOut:          "stepOut"
  of sdContinue:         "continue"
  of sdReverseContinue:  "reverseContinue"
  of sdReverseStepIn:    "ct/reverseStepIn"
  of sdReverseStepOut:   "ct/reverseStepOut"
  of sdStepIntoAsync:    "ct/step-into-async"
  of sdReverseStepIntoAsync: "ct/step-into-async"

func parseAsyncLinkType*(raw: string): AsyncLinkType =
  case raw.toLowerAscii()
  of "await": altAwait
  of "callback": altCallback
  of "then": altThen
  of "spawn": altSpawn
  of "fork": altFork
  else: altAwait

func parseAsyncLinkOutcome*(raw: string): AsyncLinkOutcome =
  case raw.toLowerAscii()
  of "linked": aloLinked
  of "ambiguous": aloAmbiguous
  of "unresolved": aloUnresolved
  else: aloLinked

func parseConcurrencyModel*(raw: string): ConcurrencyModel =
  case raw.toLowerAscii()
  of "os_thread", "osthread", "thread": cmOsThread
  of "goroutine", "go": cmGoroutine
  else: cmAsyncTask

proc asyncLinkFromJson*(j: JsonNode): AsyncContinuationLink =
  if j.isNil or j.kind != JObject:
    return AsyncContinuationLink()
  AsyncContinuationLink(
    id: j.getOrDefault("id").getBiggestInt(0).uint64,
    registrationStep: j.getOrDefault("registrationStep").getBiggestInt(-1).int64,
    continuationStep: j.getOrDefault("continuationStep").getBiggestInt(-1).int64,
    registrationCallKey: j.getOrDefault("registrationCallKey").getStr(""),
    continuationCallKey: j.getOrDefault("continuationCallKey").getStr(""),
    registrationFunction: j.getOrDefault("registrationFunction").getStr(""),
    continuationFunction: j.getOrDefault("continuationFunction").getStr(""),
    registrationPath: j.getOrDefault("registrationPath").getStr(""),
    registrationLine: j.getOrDefault("registrationLine").getInt(0),
    continuationPath: j.getOrDefault("continuationPath").getStr(""),
    continuationLine: j.getOrDefault("continuationLine").getInt(0),
    contextId: j.getOrDefault("contextId").getStr(""),
    linkType: parseAsyncLinkType(j.getOrDefault("linkType").getStr("await")),
    outcome: parseAsyncLinkOutcome(j.getOrDefault("outcome").getStr("linked")),
    asyncThreadId: j.getOrDefault("asyncThreadId").getBiggestInt(0).uint64,
    pattern: j.getOrDefault("pattern").getStr(""),
    label: j.getOrDefault("label").getStr(""),
    concurrencyModel: parseConcurrencyModel(j.getOrDefault("concurrencyModel").getStr("async_task")),
    forkGroupId: j.getOrDefault("forkGroupId").getStr(""),
  )

proc forkJoinGroupFromJson*(j: JsonNode): ForkJoinGroup =
  if j.isNil or j.kind != JObject:
    return ForkJoinGroup()
  var branches: seq[ForkJoinBranch] = @[]
  let rawBranches = j.getOrDefault("branches")
  if not rawBranches.isNil and rawBranches.kind == JArray:
    for b in rawBranches:
      if b.kind != JObject: continue
      var keys: seq[string] = @[]
      let rawKeys = b.getOrDefault("callKeys")
      if not rawKeys.isNil and rawKeys.kind == JArray:
        for k in rawKeys:
          if k.kind == JString: keys.add k.getStr()
      branches.add ForkJoinBranch(
        branchId: b.getOrDefault("branchId").getStr(""),
        label: b.getOrDefault("label").getStr(""),
        concurrencyModel: parseConcurrencyModel(b.getOrDefault("concurrencyModel").getStr("async_task")),
        threadId: b.getOrDefault("threadId").getBiggestInt(0).uint64,
        linkId: b.getOrDefault("linkId").getBiggestInt(0).uint64,
        entryCallKey: b.getOrDefault("entryCallKey").getStr(""),
        entryFunction: b.getOrDefault("entryFunction").getStr(""),
        entryStepId: b.getOrDefault("entryStepId").getBiggestInt(-1).int64,
        endStepId: b.getOrDefault("endStepId").getBiggestInt(-1).int64,
        entryPath: b.getOrDefault("entryPath").getStr(""),
        entryLine: b.getOrDefault("entryLine").getInt(0),
        callKeys: keys,
        callKeyCount: b.getOrDefault("callKeyCount").getInt(keys.len),
        callKeysTruncated: b.getOrDefault("callKeysTruncated").getBool(false),
      )
  ForkJoinGroup(
    id: j.getOrDefault("id").getStr(""),
    label: j.getOrDefault("label").getStr(""),
    concurrencyModel: parseConcurrencyModel(j.getOrDefault("concurrencyModel").getStr("async_task")),
    parentCallKey: j.getOrDefault("parentCallKey").getStr(""),
    parentFunction: j.getOrDefault("parentFunction").getStr(""),
    forkStepId: j.getOrDefault("forkStepId").getBiggestInt(-1).int64,
    joinStepId: j.getOrDefault("joinStepId").getBiggestInt(-1).int64,
    joinCallKey: j.getOrDefault("joinCallKey").getStr(""),
    joinPath: j.getOrDefault("joinPath").getStr(""),
    joinLine: j.getOrDefault("joinLine").getInt(0),
    branches: branches,
  )

proc applyAsyncLinksResponse*(store: ReplayDataStore; body: JsonNode): int =
  ## Decode a `ct/async-links` response body into the store's reactive signals.
  if body.isNil or body.kind != JObject:
    return -1
  var links: seq[AsyncContinuationLink] = @[]
  let rawLinks = body.getOrDefault("links")
  if not rawLinks.isNil and rawLinks.kind == JArray:
    for item in rawLinks:
      links.add asyncLinkFromJson(item)
  var groups: seq[ForkJoinGroup] = @[]
  let rawGroups = body.getOrDefault("forkJoinGroups")
  if not rawGroups.isNil and rawGroups.kind == JArray:
    for item in rawGroups:
      groups.add forkJoinGroupFromJson(item)
  batch(proc() =
    store.calltrace.asyncLinks.val = links
    store.calltrace.forkJoinGroups.val = groups
    store.calltrace.asyncLinksLoading.val = lsIdle)
  links.len

func asyncLinksQueryKey*(sessionGeneration: int; mode: DebugSessionMode;
                         recordingHead: uint64): string =
  ## The key `ensureAsyncLinks` asks `ct/async-links` again for. The links of
  ## a finished recording never change, so one answer serves the whole
  ## session; a live recording grows, so its links are asked for again each
  ## time the recording head moves.
  result = $sessionGeneration
  if mode in {liveMcr, liveMaterialized}:
    result.add "|" & $recordingHead

proc requestAsyncLinks*(store: ReplayDataStore) =
  ## Query the backend for discovered async continuation links and fork-join
  ## groups (`ct/async-links`) and write the answer into
  ## `calltrace.asyncLinks` / `calltrace.forkJoinGroups`. Hosts normally reach
  ## this through `ensureAsyncLinks`, which every front-end's CalltraceVM runs
  ## once the engine has reported a position.
  if store.isNil or store.backend.isNil:
    return
  let key = "async-links"
  if store.requestTracker.isDuplicate(key, ""):
    return
  store.requestTracker.markPending(key, "")
  store.calltrace.asyncLinksLoading.val = lsLoading
  let fut = store.directBackend.send("ct/async-links", %*{})
  let s = store
  async_compat.onComplete(fut,
    onSuccess = proc(response: JsonNode) =
      s.requestTracker.markComplete(key, "")
      if responseSucceeded(response):
        discard s.applyAsyncLinksResponse(responseBody(response))
      else:
        s.calltrace.asyncLinksLoading.val = lsError,
    onError = proc(msg: string) =
      s.requestTracker.markComplete(key, "")
      s.calltrace.asyncLinksLoading.val = lsError)

proc ensureAsyncLinks*(store: ReplayDataStore) =
  ## Ask `ct/async-links` once per session (and again each time a live
  ## recording's head moves): the call that loads the Call Trace's async
  ## connectors, its Physical/Logical toggle and its fork-join groups in
  ## every front-end. Safe to call on every move; it sends only when
  ## `asyncLinksQueryKey` changed since the last request.
  if store.isNil or store.backend.isNil:
    return
  let session = store.session.val
  let queryKey = asyncLinksQueryKey(store.sessionGeneration.val,
    session.debugSessionMode, session.recordingHeadRRTicks)
  if store.calltrace.asyncLinksAskedFor == queryKey:
    return
  store.calltrace.asyncLinksAskedFor = queryKey
  store.requestAsyncLinks()

proc asyncStepNoticeOf*(body: JsonNode; reverse: bool): AsyncStepNotice =
  ## The notice a `ct/step-into-async` answer that did NOT move carries
  ## (`moved: false`); `asnNone` for one that moved. The engine answers
  ## `status` `none` / `unresolved` / `ambiguous` with a `reason`, plus the
  ## `link` (unresolved) or the `candidates` (ambiguous) it means.
  result = AsyncStepNotice(kind: asnNone, reverse: reverse)
  if body.isNil or body.kind != JObject:
    return AsyncStepNotice(kind: asnFailed, reverse: reverse,
                           reason: "Step Into Async: no answer from the engine")
  if body.getOrDefault("moved").getBool(false):
    return
  let status = body.getOrDefault("status").getStr("none")
  result.kind =
    case status
    of "unresolved": asnUnresolved
    of "ambiguous": asnAmbiguous
    of "linked": asnFailed   # "linked" yet not moved: the jump itself failed
    else: asnNoLink
  result.reason = body.getOrDefault("reason").getStr("")
  if result.reason.len == 0:
    result.reason =
      case result.kind
      of asnUnresolved: "The async continuation was never resumed"
      of asnAmbiguous: "Several async continuations match this point"
      of asnFailed: "Step Into Async did not move"
      else: "No async continuation link at this point"
  let candidates = body.getOrDefault("candidates")
  if not candidates.isNil and candidates.kind == JArray:
    for c in candidates:
      result.candidates.add asyncLinkFromJson(c)
  let link = body.getOrDefault("link")
  if result.candidates.len == 0 and not link.isNil and link.kind == JObject:
    result.candidates.add asyncLinkFromJson(link)

func asyncStepNoticeText*(notice: AsyncStepNotice): string =
  ## One line for a notice, as a status bar or a pane header shows it:
  ## the reason, then — for an ambiguous step — the candidates to choose
  ## from (`function:line` of each target).
  if notice.kind == asnNone:
    return ""
  result = "Step Into Async: " & notice.reason
  if notice.kind == asnAmbiguous and notice.candidates.len > 0:
    var parts: seq[string] = @[]
    for c in notice.candidates:
      let fn =
        if notice.reverse: c.registrationFunction else: c.continuationFunction
      let line = if notice.reverse: c.registrationLine else: c.continuationLine
      parts.add (if fn.len > 0: fn else: "link " & $c.id) & ":" & $line
    result.add " — candidates: " & parts.join(", ")

proc applyAsyncStepAnswer*(store: ReplayDataStore; response: JsonNode;
                           reverse: bool) =
  ## Settle a Step Into Async request. An answer that moved is followed by
  ## the engine's `ct/complete-move`, which returns the debugger to idle. An
  ## answer that did NOT move (`none` / `unresolved` / `ambiguous`) is never
  ## followed by one, so the debugger is returned to `dsIdle` here — else
  ## every step control stays disabled at "Stepping..." — and the reason, or
  ## the candidates to choose from, is published as `asyncStepNotice`.
  let ok = responseSucceeded(response)
  let notice =
    if ok: asyncStepNoticeOf(responseBody(response), reverse)
    else: AsyncStepNotice(kind: asnFailed, reverse: reverse,
      reason: "Step Into Async failed: " &
        responseBody(response).getOrDefault("error").getStr(
          if response.isNil: "no answer" else: response{"message"}.getStr("engine error")))
  if notice.kind == asnNone:
    return
  let current = store.debugger.val
  batch(proc() =
    if current.status == dsStepping:
      # A FRESH object (see `applyCompleteMove`): mutating the signal's own
      # reference on the JS backend would never fire the status change.
      store.debugger.val = DebuggerState(
        rrTicks: current.rrTicks,
        location: current.location,
        status: dsIdle,
        threadId: current.threadId,
      )
    store.calltrace.asyncStepNotice.val = notice)

proc requestStepIntoAsync*(store: ReplayDataStore; reverse = false;
                           linkId = none(uint64); callKey = "";
                           stepId = -1'i64) =
  ## Dispatch `ct/step-into-async` (`CoStepIn`) to jump directly
  ## between an async initiating call and its continuation/callback.
  if store.isNil or store.backend.isNil:
    return
  var args = %*{
    "direction": (if reverse: "reverse" else: "forward"),
    "reverse": reverse,
  }
  if linkId.isSome:
    args["linkId"] = %int64(linkId.get)
  if callKey.len > 0:
    args["callKey"] = %callKey
  if stepId >= 0:
    args["stepId"] = %stepId
  # A navigation to a recorded moment (`requestHistoricalNavigation`), whose
  # answer is read: one that did not move (an unresolved link, a click that
  # names no link) gets no complete-move event, so its reason is published
  # as `asyncStepNotice` instead of vanishing.
  store.enterHistoricalModeForNavigation()
  let fut = store.directBackend.send("ct/step-into-async", args)
  let s = store
  async_compat.onComplete(fut,
    onSuccess = proc(response: JsonNode) =
      s.applyAsyncStepAnswer(response, reverse),
    onError = proc(msg: string) =
      s.applyAsyncStepAnswer(%*{"success": false,
        "message": (if msg.len > 0: msg else: "transport error")}, reverse))

proc requestStep*(store: ReplayDataStore; direction: StepDirection) =
  ## Send a step command to the backend.
  ## Marks the debugger as stepping while the request is in flight.
  ##
  ## The direction is mapped to the correct DAP command string
  ## (e.g. sdForward → "next", sdStepIn → "stepIn") so that
  ## ``dapCommandToEventKind`` in dap.nim can resolve it without
  ## raising ``ValueError``.
  let key = "step"
  let dirStr = $direction
  let current = store.debugger.val
  let threadId =
    if current.threadId == 0'u32:
      1
    else:
      current.threadId.int
  let command = stepDirectionToDapCommand(direction)
  # THE KEY IS EVERY ARGUMENT (Pattern 5): the command, the direction and the
  # thread. A step on another thread is another request.
  let stepKey = command & "|" & dirStr & "|" & $threadId
  if store.requestTracker.isDuplicate(key, stepKey):
    return

  store.requestTracker.markPending(key, stepKey)

  # Update debugger status to stepping.
  # Construct a NEW object to avoid JS reference semantics bug.
  store.debugger.val = DebuggerState(
    rrTicks: current.rrTicks,
    location: current.location,
    status: dsStepping,
    threadId: current.threadId,
  )

  let wireDirection =
    case direction
    of sdStepIntoAsync: "forward"
    of sdReverseStepIntoAsync: "reverse"
    else: dirStr
  var args = %*{"direction": wireDirection, "threadId": threadId}
  let s = store
  if direction in {sdStepIntoAsync, sdReverseStepIntoAsync}:
    # Step Into Async answers with a body that says whether it moved: read
    # it, because a non-moving answer gets no complete-move event to return
    # the debugger to idle (`applyAsyncStepAnswer`).
    let reverse = direction == sdReverseStepIntoAsync
    args["reverse"] = %reverse
    let asyncFut = store.backend.send(command, args)
    async_compat.onComplete(asyncFut,
      onSuccess = proc(response: JsonNode) =
        s.requestTracker.markComplete(key, stepKey)
        s.applyAsyncStepAnswer(response, reverse),
      onError = proc(msg: string) =
        s.requestTracker.markComplete(key, stepKey)
        s.applyAsyncStepAnswer(%*{"success": false,
          "message": (if msg.len > 0: msg else: "transport error")}, reverse))
    return
  let fut = store.backend.send(command, args)

  fut.onComplete(
    onSuccess = proc() =
      s.requestTracker.markComplete(key, stepKey),
    onError = proc() =
      s.requestTracker.markComplete(key, stepKey)
      var dbg = s.debugger.val
      dbg.status = dsError
      s.debugger.val = dbg,
  )

proc requestRecordingHead*(store: ReplayDataStore) =
  ## Query the live MCR backend for the current recording head and mirror it
  ## into the session/timeline signals.
  let key = "mcr-recording-head"
  if store.requestTracker.isDuplicate(key, ""):
    return

  store.requestTracker.markPending(key, "")
  var session = store.session.val
  session.recordingHeadLoadingState = lsLoading
  store.session.val = session

  let fut = store.backend.send(LiveMcrGetRecordingHeadCommand, %*{})
  let s = store
  async_compat.onComplete(fut,
    onSuccess = proc(response: JsonNode) =
      s.requestTracker.markComplete(key, "")
      let head = response.readRRTicks(s.session.val.recordingHeadRRTicks)
      s.updateRecordingHead(head),
    onError = proc(msg: string) =
      s.requestTracker.markComplete(key, "")
      var failedSession = s.session.val
      failedSession.recordingHeadLoadingState = lsError
      s.session.val = failedSession,
  )

proc requestLiveToolbarAction*(store: ReplayDataStore; actionId: string) =
  ## Route a toolbar action to the fake/real live MCR command path instead of
  ## the completed-replay DAP step commands.
  let key = "mcr-live-step"
  let current = store.debugger.val
  let threadId =
    if current.threadId == 0'u32:
      1
    else:
      current.threadId.int
  # THE KEY IS EVERY ARGUMENT (Pattern 5): the live command, the action and
  # the thread.
  let actionKey = LiveMcrStepCommand & "|" & actionId & "|" & $threadId
  if store.requestTracker.isDuplicate(key, actionKey):
    return

  store.requestTracker.markPending(key, actionKey)
  let runningStatus =
    if actionId == "continue": dsRunning
    else: dsStepping
  store.setDebuggerSnapshot(current.rrTicks, runningStatus)

  let args = %*{"action": actionId, "threadId": threadId}
  let fut = store.backend.send(LiveMcrStepCommand, args)

  let s = store
  fut.onComplete(
    onSuccess = proc() =
      s.requestTracker.markComplete(key, actionKey)
      s.setDebuggerSnapshot(s.debugger.val.rrTicks, dsIdle),
    onError = proc() =
      s.requestTracker.markComplete(key, actionKey)
      var dbg = s.debugger.val
      dbg.status = dsError
      s.debugger.val = dbg,
  )

proc requestSeekToGeid*(store: ReplayDataStore; geid: uint64) =
  ## Ask the backend to move the source/debugger position to a graphics event.
  ## The follow-up complete-move event is expected to refresh debugger state.
  store.requestHistoricalNavigation(SeekToGeidCommand, %*{"geid": geid})

proc requestRestoreAt*(store: ReplayDataStore; rrTicks: uint64;
                       jumpToLive: bool = false) =
  ## Restore execution at a recorded MCR position. A regular restore puts the
  ## toolbar into historical replay mode; jump-to-live restores to the tracked
  ## head and switches controls back to live mode.
  let key = if jumpToLive: "mcr-jump-to-live" else: "mcr-restore-at"
  let argsStr = $rrTicks
  if store.requestTracker.isDuplicate(key, argsStr):
    return

  store.requestTracker.markPending(key, argsStr)
  store.setDebuggerSnapshot(store.debugger.val.rrTicks, dsStepping)

  let liveMode = store.session.val.rememberedLiveMode
  let restoreCommand =
    if liveMode == liveMaterialized: LiveRecordingRestoreAtCommand
    else: LiveMcrRestoreAtCommand
  let args = %*{"rrTicks": rrTicks, "jumpToLive": jumpToLive}
  let fut = store.backend.send(restoreCommand, args)
  let s = store
  fut.onComplete(
    onSuccess = proc() =
      s.requestTracker.markComplete(key, argsStr)

      var session = s.session.val
      if not jumpToLive and session.debugSessionMode in {liveMcr, liveMaterialized}:
        session.lastLiveDebugSessionMode = session.debugSessionMode
      session.debugSessionMode =
        if jumpToLive: session.rememberedLiveMode else: historicalFromLive
      if jumpToLive and session.recordingHeadRRTicks < rrTicks:
        session.recordingHeadRRTicks = rrTicks
      s.session.val = session

      var timeline = s.timeline.val
      timeline.currentRRTicks = rrTicks
      if rrTicks > timeline.maxRRTicks:
        timeline.maxRRTicks = rrTicks
      s.timeline.val = timeline
      s.setDebuggerSnapshot(rrTicks, dsIdle),
    onError = proc() =
      s.requestTracker.markComplete(key, argsStr)
      var dbg = s.debugger.val
      dbg.status = dsError
      s.debugger.val = dbg,
  )

proc jumpToLive*(store: ReplayDataStore) =
  ## Restore to the last known live recording head.
  store.requestRestoreAt(store.session.val.recordingHeadRRTicks,
                         jumpToLive = true)
