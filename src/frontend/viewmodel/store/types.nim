## store/types.nim
##
## Data types for the ViewModel layer's ReplayDataStore.
##
## These are intentionally independent of the legacy frontend types to
## avoid circular imports and keep the ViewModel layer self-contained.
## They represent the "clean" domain model that panels and view-models
## consume via reactive signals.
##
## The ONE exception to "independent of the legacy frontend types" is
## `value_presentation`, imported below. It is not a legacy type and importing
## it introduces no cycle: the package depends on `std/strutils` and
## `std/unicode` and on nothing in this repository. It is here because
## `Variable.presented` carries a `PValue` — see that field.

import ../json_ints
import ../../../common/value_presentation
export value_presentation

# The agent activity and workspace data types (CTF-M1: they live in nim-agents).
import nim_agents/activity_model
export activity_model

# CodeTracer's agent-tab data (CTF-M1 slice 7).
import nim_agents/agent_tabs
export agent_tabs

const
  CodeStateLineSeparator* = " | "
    ## Joins the line number and the source in the State panel's
    ## "<line> | <source>" string (``ReplayDataStore.updateCodeStateLine``).
    ## The view splits on it again to style the two halves separately, and
    ## the GUI tests look for it in the element's text, so it is declared
    ## once here rather than spelled at each site.

type
  LoadingState* = enum
    ## Tracks the status of an async data-fetch operation.
    lsIdle      ## No request in flight
    lsLoading   ## Request sent, waiting for response
    lsError     ## Last request failed

  ConnectionStatus* = enum
    ## Backend connection lifecycle.
    csDisconnected  ## Not connected to a backend
    csConnecting    ## Connection attempt in progress
    csConnected     ## Connected and ready
    csError         ## Connection lost or failed

  DebuggerStatus* = enum
    ## Current state of the replay debugger.
    dsIdle      ## Waiting for a command
    dsStepping  ## Single-step in progress
    dsRunning   ## Continue / run in progress
    dsFinished  ## Execution reached the end of the recording
    dsError     ## Debugger hit an internal error

  StepDirection* = enum
    ## Direction argument for step/continue commands.
    sdForward
    sdBackward
    sdStepIn
    sdStepOut
    sdContinue
    sdReverseContinue
    sdReverseStepIn
    sdReverseStepOut
    sdStepIntoAsync
    sdReverseStepIntoAsync

  DebugSessionMode* = enum
    ## Whether the debugger controls target a finished replay or a live
    ## recording session. ``historicalFromLive`` means the user restored into
    ## already recorded history while the live recording head is still tracked.
    completedReplay
    liveMcr
    liveMaterialized
    historicalFromLive

  RecordHostPlatform* = enum
    ## Host platform used to decide which native replay recorder choices can
    ## be shown for new recordings.
    rhpLinux
    rhpMacos
    rhpWindows
    rhpOther

  RecordTargetKind* = enum
    ## Coarse target family selected or inferred on the new-record surface.
    recordTargetAuto
    recordTargetNative
    recordTargetMaterializedLive
    recordTargetMaterializedReplayOnly

  RecordBackendChoice* = enum
    ## Recorder/backend requested for a new recording.
    recordBackendMcr
    recordBackendRr
    recordBackendTtd
    recordBackendMaterialized

  RecordBackendOption* = object
    ## One selectable recorder/backend choice in the new-record UI.
    backend*: RecordBackendChoice
    label*: string
    description*: string

  RecordBackendAvailability* = object
    ## Capabilities supplied by the app shell. Native choices are shown only
    ## when the native backend is installed and the target is native.
    nativeBackendInstalled*: bool
    hostPlatform*: RecordHostPlatform

  Location* = object
    ## Source-code position.
    file*: string
    line*: int
    column*: int
    sourceGeneration*: int
      ## Source revision/generation for live-HCR and other workflows where
      ## one filesystem path has multiple recorded contents. Legacy traces
      ## leave this at 0.
    sourceDigest*: string
      ## Optional content digest for the source revision. Empty means the
      ## backend did not provide a stable digest and the UI falls back to
      ## path + generation.
    callstackDepth*: int
      ## Live RR traces use this frame depth when jumping from a calltrace row.
      ## Materialized traces can leave it at the default 0 because they jump by
      ## step/tick instead.
    replayPosition*: string
      ## A native call-stack row's exact stop, as the replay worker stamped it
      ## (the backend's `Location.replayPosition`): opaque here, and sent
      ## back unchanged with the row's `ct/calltrace-jump`
      ## (`calltrace_vm.calltraceJumpArgs`), so the worker can return to the
      ## stop the row was loaded at. The tick cannot: every stop between two
      ## MCR events shares one geid, and branch-free code shares one rr tick
      ## count (Click-Navigation.md §3.3). Empty for every other row.

  # -------------------------------------------------------------------
  # Aggregate state objects — one per logical domain
  # -------------------------------------------------------------------

  SessionState* = object
    ## Top-level session information.
    connectionStatus*: ConnectionStatus
    debugSessionMode*: DebugSessionMode
    lastLiveDebugSessionMode*: DebugSessionMode
    recordingHeadRRTicks*: uint64
    recordingHeadLoadingState*: LoadingState
    supportsStepBack*: bool
    supportsSteppingGranularity*: bool
      ## PLAT-60. The engine's DAP `supportsSteppingGranularity`: a step can
      ## be asked for by instruction (`granularity: "instruction"`). What the
      ## Low Level Code listing's steps do (`LowLevelCodeVM.steppingText`).

  ReplayDeploymentMode* = enum
    ## Where a replay session is hosted.
    ##
    ## The Playwright browser replay specs set ``deploymentMode: "web"``
    ## while the regular Electron trace specs use the native desktop path.
    ## Keeping this as ViewModel state lets headless tests exercise the
    ## same mode distinction without a browser or Electron process.
    rdmDesktop
    rdmWeb

  ReplayTraceKind* = enum
    ## Storage/execution family for the active replay.
    ##
    ## ``rtkMaterialized`` covers DB-backed traces such as Python
    ## materialized replay. ``rtkMcr`` covers rr/MCR-style traces such
    ## as the C browser replay path.
    rtkUnknown
    rtkMaterialized
    rtkMcr

  ReplayLifecycleStage* = enum
    ## Coarse lifecycle of a replay or streaming recording session.
    rlsIdle
    rlsLoadingTrace
    rlsBackendReady
    rlsStreaming
    rlsComplete
    rlsError

  StopLocation* = object
    ## The debugger's stop as an editor shows it: the move's whole location
    ## (the engine's `MoveState.location`), the C-level location a Nim
    ## recording also stops at (`cLocation`), and the instruction offset of
    ## the selected frame (`frameInfo`). `DebuggerState` carries the position
    ## every pane follows; this carries what only an editor needs to place
    ## the execution line in a source, a C source, a macro expansion, an
    ## instruction listing or a call's own function body.
    path*: string
    line*: int
    highLevelLine*: int
    functionName*: string
    key*: string
      ## The call the stop is in.
    functionFirst*: int
    functionLast*: int
      ## The first and last line of that call's function.
    asmName*: string
      ## The function's name in the instruction listing.
    isExpanded*: bool
    expansionFirstLine*: int
      ## A macro expansion's first line, when the stop is inside one.
    expansionLastLine*: int
      ## …and its last line: `path` (the compiler's `expanded.nim`) lines
      ## `expansionFirstLine .. expansionLastLine` are the expansion.
    expansionCallPath*: string
    expansionCallLine*: int
      ## The macro call the expansion is of (`expansionParents[0]`), when the
      ## stop is inside one: what a source shows while the stop is in the
      ## expansion (Editor-Hosted-Front-Ends §E15).
    rrTicks*: uint64
    cPath*: string
    cLine*: int
    cAsmName*: string
    cFunctionName*: string
    cKey*: string
      ## The C-level function and call a Nim recording's stop is in — what
      ## its low-level code is loaded for (`ReplayDataStore.asmFunction`).
    frameOffset*: int64
      ## The selected frame's instruction offset/PC, -1 for none. Keep its
      ## wire width on JS too: native addresses exceed JS backend `int`.

  DebuggerState* = object
    ## Snapshot of the debugger's position in the recording.
    location*: Location
    rrTicks*: uint64
    status*: DebuggerStatus
    threadId*: uint32

  TimelineState* = object
    ## The recording timeline's extent and current position.
    minRRTicks*: uint64
    maxRRTicks*: uint64
    currentRRTicks*: uint64

  # -------------------------------------------------------------------
  # Panel data rows — kept deliberately minimal; expanded as panels
  # are converted to the ViewModel architecture.
  # -------------------------------------------------------------------

  CallLine* = object
    ## One row in the calltrace panel.
    index*: int64
    name*: string
    displayName*: string
      ## Optional display label when two occurrences have the same source
      ## symbol but should render with generation context. Empty means use
      ## ``name``.
    depth*: int
    rrTicks*: uint64
    location*: Location
    codeGeneration*: int
      ## Executable-code generation for HCR-aware call occurrences. Defaults
      ## to 0 for legacy traces.
    hasChildren*: bool      ## Whether this call has children that can be expanded
    isExpanded*: bool       ## Whether children are currently shown (collapse toggle visible)
    callKey*: string        ## The call key used by the legacy expand/collapse system

  # -------------------------------------------------------------------
  # Async Continuations, Logical Call Trace & Fork-Join Parallelism
  # -------------------------------------------------------------------

  AsyncLinkType* = enum
    altAwait = "await"
    altCallback = "callback"
    altThen = "then"
    altSpawn = "spawn"
    altFork = "fork"

  AsyncLinkOutcome* = enum
    aloLinked = "linked"
    aloAmbiguous = "ambiguous"
    aloUnresolved = "unresolved"

  ConcurrencyModel* = enum
    cmOsThread = "os_thread"
    cmAsyncTask = "async_task"
    cmGoroutine = "goroutine"

  AsyncContinuationLink* = object
    ## Enriched async continuation link received from `ct/async-links`
    ## (HTTP-Request-Panel.md §3.2, Async-Continuation-Algorithms.md §5.1,
    ## async call-trace navigation).
    id*: uint64
    registrationStep*: int64
    continuationStep*: int64
    registrationCallKey*: string
    continuationCallKey*: string
    registrationFunction*: string
    continuationFunction*: string
    registrationPath*: string
    registrationLine*: int
    continuationPath*: string
    continuationLine*: int
    contextId*: string
    linkType*: AsyncLinkType
    outcome*: AsyncLinkOutcome
    asyncThreadId*: uint64
    pattern*: string
    label*: string
    concurrencyModel*: ConcurrencyModel
    forkGroupId*: string

  ForkJoinBranch* = object
    ## One concurrent branch inside a `ForkJoinGroup`.
    branchId*: string
    label*: string
    concurrencyModel*: ConcurrencyModel
    threadId*: uint64
    linkId*: uint64
    entryCallKey*: string
    entryFunction*: string
    entryStepId*: int64
    endStepId*: int64
    entryPath*: string
    entryLine*: int
    callKeys*: seq[string]
      ## The branch subtree's call keys, capped by the engine (see
      ## `callKeysTruncated`).
    callKeyCount*: int
      ## How many calls the branch's subtree holds in total.
    callKeysTruncated*: bool
      ## The engine sent only the first `callKeys.len` of `callKeyCount`
      ## keys, so a key missing from `callKeys` may still be in the branch.

  ForkJoinGroup* = object
    ## Unified logical fork-join parallelism group working across OS threads,
    ## async tasks (futures/promises), and Go goroutines.
    id*: string
    label*: string
    concurrencyModel*: ConcurrencyModel
    parentCallKey*: string
    parentFunction*: string
    forkStepId*: int64
    joinStepId*: int64
    joinCallKey*: string
    joinPath*: string
    joinLine*: int
    branches*: seq[ForkJoinBranch]

  AsyncStepNoticeKind* = enum
    ## Why the last Step Into Async (`ct/step-into-async`) did not move.
    asnNone = "none"              ## no notice (the last async step moved, or none was asked)
    asnNoLink = "no-link"         ## no async link at the requested execution point
    asnUnresolved = "unresolved"  ## the continuation was never resumed (cancelled / timed out)
    asnAmbiguous = "ambiguous"    ## several continuations match; `candidates` lists them
    asnFailed = "failed"          ## the request failed (transport / engine error)

  AsyncStepNotice* = object
    ## The answer to a Step Into Async that left the debugger where it was.
    ## The engine answers such a request without a `stopped` /
    ## `ct/complete-move` event, so this notice is the only thing that tells
    ## the user why nothing happened. Cleared by the next move.
    kind*: AsyncStepNoticeKind
    reason*: string
    reverse*: bool
    candidates*: seq[AsyncContinuationLink]
      ## The links the engine could not choose between (`asnAmbiguous`), or
      ## the unresolved link (`asnUnresolved`), in the engine's order.

  CallTraceViewMode* = enum
    ## Physical (recorded event-loop/CPU order) vs Logical (synchronous async
    ## reconstruction + fork-join parallelism) mode.
    ctmPhysical = "physical"
    ctmLogical = "logical"

  LogicalCallRowKind* = enum
    lcrCall = "call"
    lcrAsyncStitch = "async-stitch"
    lcrForkHeader = "fork-header"
    lcrForkBranch = "fork-branch"
    lcrJoinFooter = "join-footer"

  LogicalCallRow* = object
    ## One row in Logical Call Trace mode. Every call row
    ## retains its real `CallLine` (`callKey`, `rrTicks`, `location`) so clicks
    ## jump accurately to the recorded frame.
    kind*: LogicalCallRowKind
    line*: CallLine
    depth*: int
    stitchLabel*: string
    linkId*: uint64
    forkGroupId*: string
    branchIndex*: int
    branchLabel*: string
    branchCount*: int
    concurrencyModel*: ConcurrencyModel
    collapsed*: bool
    targetStepId*: int64
    targetCallKey*: string
    targetPath*: string
    targetLine*: int

  CallArg* = object
    ## One argument value attached to a call. Mirrors the legacy
    ## ``common_types/debugger_features/call.nim`` ``CallArg`` ref-object
    ## but in the simpler value-type shape the ViewModel layer uses.
    ##
    ## The ``text`` field holds the rendered text representation of the
    ## value at the moment the calltrace section was loaded, so the view
    ## layer can render it verbatim without re-evaluating the ``Value``
    ## type tree. This matches the ``arg.value.textRepr`` call the old
    ## Karax calltrace argument renderer used.
    name*: string
    text*: string
    tooltip*: string

  Variable* = object
    ## A local / global variable entry (recursive for compound types).
    name*: string
    value*: string
      ## the presenter's answer at the `tui-value` budget
      ## (`common/value_presentation/surfaces.tuiValueBudget`). Kept as a plain
      ## string because a great deal of this layer compares rows by their
      ## rendering — diff highlighting, inline annotations — and because a row
      ## that has been paged out of the store still has to say what it said.
    tooltip*: string
      ## Optional hover tooltip text (e.g. full 64-digit BN254 hex for Noir
      ## `Field` witnesses). Empty when no companion tooltip applies.
    presented*: PValue
      ## PLAT-2: THE VALUE ITSELF, normalised.
      ##
      ## `value` above is ONE rendering at ONE budget. A pane that knows its own
      ## width — the variables tree, whose value column is
      ## `tree_node.fieldWidths(width).value` cells wide — asks the presenter
      ## for a rendering that fits IT, from this field. Before PLAT-2 it could
      ## not: all it had was a string somebody else had already rendered, so
      ## the only thing it could do was clip, which is exactly the "each
      ## surface truncating" the milestone removes.
      ##
      ## Nil for a row that did not come from a recorded value (a synthetic
      ## scope header, a "… n more" marker). Every consumer therefore has to
      ## tolerate nil, and `presenter.present` does: it answers `nil`.
    typeName*: string
    hasChildren*: bool
    children*: seq[Variable]
    isWatch*: bool
      ## True when this row answers a user-entered watch expression rather
      ## than reporting a recorded local.
      ##
      ## Watch answers ride the `ct/load-locals` response — there is no
      ## separate `evaluate` route — so every host that reads that response
      ## has to split them out. Carrying the flag on the row is what lets
      ## `applyLocalsResponse` be the ONE place that does it, instead of
      ## each host reimplementing the split (which is how the headless
      ## surface came to ask for no watches at all while the GUI asked for
      ## them and threw the answers away).
    moreElements*: bool
      ## The locals budget cut this collection short: `children` holds its
      ## first elements and the rest are fetched on demand
      ## (`StateVM.loadMore`, `ct/load-value-elements`).
    elementsTotal*: int
      ## With `moreElements`: the collection's full length; 0 otherwise.

  EventImportance* = enum
    ## Semantic importance tier for unified chronology entries.
    ## Ordinal 0 (`eiDetail`) keeps legacy EventLogRow defaults unchanged.
    eiDetail = "detail"
    eiHighLevel = "high_level"

  ChronologyCategory* = enum
    ## High-level category chip / filter bucket for unified chronology entries.
    ccIo = "io"
    ccHttp = "http"
    ccTx = "tx"
    ccP2p = "p2p"
    ccError = "error"
    ccTrace = "trace"
    ccProcess = "process"
    ccCustom = "custom"

  EventLogRow* = object
    ## One row in the event-log panel.
    ##
    ## THE NEUTRAL SHAPE OF ONE RECORDED EVENT, and the only one any front-end
    ## should hold.
    ##
    ## ONE DECODER PER WIRE SHAPE. The backend answers the event log in TWO
    ## shapes, and one of them reaches a host in two representations, so there
    ## are three decoders — all of them in `store/replay_data_store.nim`, and
    ## none of them anywhere else:
    ##
    ##   * `eventLogRowFromJson` — the `ct/event-load` / `ct/updated-events`
    ##     shape as raw JSON, which is what a host reading the DAP channel
    ##     gets. `applyEventLogResponse` is its entry point.
    ##   * `eventLogRowFromProgramEvent` — the SAME shape after a typed event
    ##     bus has already deserialised it, which is what the renderer's
    ##     `EventLogComponent.onUpdatedEvents` is handed. The same mapping over
    ##     fields instead of over keys.
    ##   * `eventLogRowFromTableRow` — the `ct/update-table` shape, genuinely
    ##     different (pre-joined path, no index, no extent) and carrying the
    ##     same events, which is how a DataTables host pages.
    ##
    ## The first two are one mapping written twice, which is a real hazard —
    ## one gets edited, the other does not, and two hosts silently disagree
    ## about one recording. `tui/tests/test_event_log_table_route.nim` puts the
    ## same bytes through both and requires the rows to be EQUAL, so the
    ## duplication is checked rather than trusted.
    ##
    ## The rule that matters is the negative one: no FRONT-END converts a
    ## payload into this type. Before it held, the terminal, the desktop and the
    ## headless session each had their own conversion and could disagree about
    ## which key holds the line number.
    eventId*: uint64
    eventIndex*: int
    kindId*: int
    kind*: string
    file*: string
    line*: int
    value*: string
    rrTicks*: uint64
    noPosition*: bool
      ## The producer reported no position for this event (no
      ## `directLocationRRTicks`, or a negative one). `rrTicks` is then 0 and
      ## means nothing: the row is shown as recorded, but it is not a place to
      ## go, so no front-end may navigate to it. Kept as a fact, the way
      ## `ReplayDataStore.positionReported` keeps "no answer yet" apart from
      ## tick 0. False by default, so a row built anywhere else stays a
      ## navigable one.
    maxRRTicks*: uint64
    sourceGeneration*: int
    sourceDigest*: string
    stdout*: bool
      ## Whether the recorded write went to stdout rather than to a file or to
      ## program storage.
      ##
      ## `kindId` alone does not answer that: `ProgramEvent.kind` distinguishes
      ## `Write` from `WriteFile` but a `Write` is a print only when `stdout` is
      ## true, and the terminal's `categoryFor(kindId, stdout)` needs both. It
      ## was on the wire all along (`ProgramEvent.stdout`,
      ## `src/db-backend/src/task.rs`) and every consumer that needed it had to
      ## go back to the wire because this row did not carry it.
    # -- Unified Chronology / Typed Presets fields (all zero-defaulted) --
    importance*: EventImportance
      ## `eiHighLevel` for semantic milestones (HTTP requests, on-chain txs,
      ## P2P/gossipsub messages, runtime errors, custom blessed-HTML events);
      ## `eiDetail` for low-level I/O and raw trace lines.
    category*: ChronologyCategory
      ## High-level category bucket (`ccHttp`, `ccTx`, `ccP2p`, `ccError`,
      ## `ccTrace`, `ccProcess`, `ccCustom`, `ccIo`).
    schemaId*: string
      ## Typed schema identifier (`"http"`, `"tx"`, `"p2p"`, `"custom"`, or `""`).
    processName*: string
      ## Process / tier label for cross-process chronology streams.
    spanId*: uint64
      ## Originating span id when projected from a span stream (0 if none).
    durationMs*: int
      ## Optional span wall-clock duration in milliseconds.
    responseSize*: int
      ## Optional payload size in bytes (e.g. HTTP response body size).
    statusLabel*: string
      ## Compact status text (e.g. `"200"`, `"REVERTED"`, `"OK"`, `"ERROR"`).
    statusTone*: string
      ## Semantic tone (`"success"`, `"redirect"`, `"warning"`, `"error"`,
      ## `"info"`, `"neutral"`).
    fields*: seq[(string, string)]
      ## Ordered structured fields for typed columns and expandable drawers.
    customHtml*: string
      ## Optional bounded blessed-HTML snippet for custom/user-defined events.
    startGeid*: int64
      ## Global Event ID to seek to when activating span-backed rows.
    externalTracePath*: string
      ## Optional sibling container path for external spans.
    isOpen*: bool
      ## True while a live span row is still in flight.

  PointListEntry* = object
    ## One row in the point list (tracepoints / breakpoints).
    ##
    ## LIVES HERE RATHER THAN ON `PointListVM` because the store owns the rows
    ## and the ViewModel reads them, the same way `Variable` and `EventLogRow`
    ## do. `viewmodels/point_list_vm.nim` re-exports the type, so a consumer
    ## that only knows the ViewModel is unaffected.
    kind*: string
    label*: string
    path*: string
    line*: int
      ## Where the point is, 1-based. **0 when it could not be located** —
      ## see `resolution` below. A row with `line == 0` is a row a pane must
      ## not offer as a jump target.
    enabled*: bool
    column*: int
      ## PLAT-50: a breakpoint ANCHORED AT A COLUMN (1-based) — the desktop's
      ## Alt+click (`ui/editor.lineActionClickAt`, Column-Aware Navigation
      ## M6), which the replay stops at only on a step at that column. 0 (the
      ## zero value, every other producer) is a line breakpoint.
    condition*: string
      ## A breakpoint's CONDITION (Column-Aware Navigation M9): the engine
      ## stops only at a step where it holds. "" for an unconditional one.
    logMessage*: string
      ## A LOGPOINT's message (M10): passing the line logs it and does not
      ## stop. "" for a breakpoint that stops.

    # -- PLAT-11 -----------------------------------------------------------
    #
    # Three fields added on 2026-09-11, when project definitions became the
    # first producer of this signal. Every one of them has a zero value that
    # is the pre-existing behaviour, so the two existing constructors — the
    # storybook fixture and this file's own default — are unchanged.
    collection*: string
      ## The named collection (Project-Definitions.md §4) this point came
      ## from, or "" for a point the user created. Collections "may be
      ## enabled and disabled as a unit", which a pane cannot offer if the
      ## unit is not on the row.
    resolution*: string
      ## What became of the point's anchor: `resolved`, `moved`,
      ## `unresolvable`, `file absent` — `resolve.describe`'s own words, never
      ## a second spelling of them. A point that came from the ENGINE rather
      ## than from a definition carries `swept` or `swept, no hits`, which
      ## `ReplayDataStore.applyTracepointResults` is the one place that writes.
      ##
      ## §4: "**A point whose location no longer resolves is reported, not
      ## dropped.** A collection that silently loses half its points as a file
      ## evolves is worse than one that says so." An unresolvable point is
      ## therefore IN this list, with this field saying so, rather than
      ## filtered out of it.
    detail*: string
      ## Why, for a point that did not resolve cleanly. What the user needs in
      ## order to fix the definition; empty for `resolved`.
    expression*: string
      ## A TRACEPOINT's expression — what a sweep evaluates at every step of
      ## its line. Kept apart from `label`, which a definition may name
      ## differently, because the program menu's "Run All Tracepoints" sweeps
      ## the enabled rows AGAIN and must send what the user typed, not what
      ## the pane shows (`enabledTracepointSpecs`). "" for a breakpoint, and
      ## for a row no producer gave one.
    id*: string
      ## THE ROW'S STABLE IDENTITY, which a selection, an edit and a
      ## collaborator's operation name instead of a position in the list.
      ## Derived from what the point IS — its collection and anchor, or its
      ## kind and place — by `replay_data_store.pointRowId`, and written by the
      ## store on every write of the list, so no producer has to remember it.
      ## Two peers that hold the same points hold the same ids; a list
      ## re-sorted, or grown by a sweep, keeps every surviving row's id.
    anchor*: string
      ## PLAT-11: the anchor text a collection point was declared with — what
      ## its id is derived from, because a definition's point has no line until
      ## it is resolved and keeps its identity when an edit moves that line.
      ## "" for every other producer.

  TracepointSweepSpec* = object
    ## One tracepoint to run over the whole recording.
    ##
    ## Declared beside the store's other wire-shaped rows rather than in
    ## `headless_session` so that a host which is not that harness — the
    ## desktop, a VS Code surface, BlockTracer — can name a sweep without
    ## importing a process-spawning module. `headless_session` re-exports it.
    tracepointId*: int
    path*: string
    line*: int
    expression*: string
    # No ``lang`` field (LRS-1).  There used to be a ``lang: int`` here -- a
    # ``Lang`` ORDINAL, sent because the Rust ``Tracepoint`` required the key.
    # It was measured dead on ``calc`` (12 ``Python`` and 21 ``PythonDb``
    # answered identically; the engine takes the language from each stop's
    # path) and the Rust field is gone, so the request no longer spells one.
    # ``tracepointSweepRequest`` in ``replay_data_store.nim`` is the one place
    # the ``ct/run-tracepoints`` shape is written on this side.

  TracepointSweepHit* = object
    ## One ``Stop`` from a ``ct/tracepoint-results`` answer.
    tracepointId*: int
    rrTicks*: uint64
    path*: string
    line*: int
    values*: seq[(string, string)]
      ## The locals the expression named, as ``(name, rendered)`` — once
      ## ``valuesLoaded``.
    valuesLoaded*: bool
      ## ``values`` was read. A sweep answers each hit's tick and location;
      ## the locals of the hits a pane shows are read by window
      ## (Viewport-Driven-Loading, Decided Q4).
    errorMessage*: string

  TermColorKind* = enum
    ## How a recorded program named a colour (ANSI SGR).
    tckDefault   ## no colour: the surface's own foreground / background
    tckIndexed   ## a palette index, 0..255 (30-37, 90-97, `38;5;n`, ...)
    tckRgb       ## a direct colour (`38;2;r;g;b`)

  TermColor* = object
    ## One SGR colour, AS THE PROGRAM WROTE IT. Medium-neutral: each front-end
    ## resolves it (`terminal_output_model.termColorRgb`) onto its own medium.
    kind*: TermColorKind
    index*: int
      ## `tckIndexed`'s palette index.
    r*, g*, b*: int
      ## `tckRgb`'s components, 0..255.

  TermAttrs* = object
    ## The decoded SGR state a run of output was written in. The value the
    ## desktop's `ansi_up` used to turn into `<span style=...>` inside the
    ## ViewModel; now DATA, so the terminal and GPUI read the same attributes
    ## the desktop draws (PLAT-52, Terminal-Output-Pane.md §2).
    fg*: TermColor
    bg*: TermColor
    bold*: bool
    faint*: bool
    italic*: bool
    underline*: bool
    blink*: bool
    reverse*: bool
    hidden*: bool
    strike*: bool

  TerminalOutputEvent* = object
    ## One recorded write to the terminal, as `ct/loaded-terminal` delivers it
    ## (a `ProgramEvent` of kind `Write`), decoded: `content` is the text the
    ## program wrote (base64 already undone).
    content*: string
    rrTicks*: uint64
      ## `directLocationRRTicks`: the moment the write happened.
    eventIndex*: int
      ## The write's position in the terminal's own list (0-based).
    logIndex*: int
      ## The event log's index for it (`ProgramEvent.eventIndex`).
    path*: string
    line*: int
      ## Where it was written from (`highLevelPath` / `highLevelLine`).
    stdout*: bool

  TerminalEventFragment* = object
    ## One text fragment within a terminal-output line: one styled run of ONE
    ## write.
    ##
    ## PLAT-52: the fragment carries its TEXT and its decoded SGR ATTRIBUTES
    ## (`style`) as data. Until then it carried `htmlText` — the desktop's
    ## `ansi_up` rendering — which only a browser could draw; the desktop now
    ## builds its spans from these two fields in its view.
    ##
    ## ``eventIndex`` is the write's position in the terminal's list (the
    ## `TerminalOutputEvent` it came from), so a click can go to it.
    ## ``rrTicks`` is the write's `directLocationRRTicks` — the views compare
    ## it with the debugger's position to draw the fragment as past / active /
    ## future (`terminal_output_model.fragmentTense`).
    text*: string
    style*: TermAttrs
    eventIndex*: int
    rrTicks*: uint64

  TerminalLine* = object
    ## One rendered line of terminal output. Contains zero or more
    ## ``TerminalEventFragment`` entries (one per ANSI run within the
    ## line). The view emits a ``<div class="terminal-line"
    ## id="terminal-line-{lineIndex}">`` element with one child div per
    ## fragment.
    lineIndex*: int
    fragments*: seq[TerminalEventFragment]

  # -------------------------------------------------------------------
  # Build panel value types
  #
  # The Build panel renders three logical lists: stdout/stderr output
  # lines (with optional clickable source-location parsing), structured
  # build errors that a user can jump to, and severity-tagged problems
  # surfaced in the Problems panel.  The legacy ``Build`` object on
  # ``frontend/types.nim`` keeps tuple-shaped data; the ViewModel layer
  # uses these named value types so signals stay readable and the
  # headless view tests can assert against well-named fields.
  # -------------------------------------------------------------------

  BuildLineSeverity* = enum
    ## Severity tag attached to a parsed build line. Matches the
    ## ``BuildSeverity`` enum in ``frontend/ui/build_location_parser``;
    ## kept independent so the ViewModel layer does not depend on the
    ## legacy ui module.
    blsNone     ## No diagnostic — plain stdout / stderr line.
    blsError    ## Compiler error.
    blsWarning  ## Compiler warning.
    blsInfo     ## Informational note.

  BuildRun* = object
    ## One styled run of a build's output line: its TEXT and the SGR
    ## attributes it was written in, as DATA (PLAT-56, Build-Output-Pane.md
    ## §3.5) — the same `TermAttrs` the Terminal Output pane's fragments carry
    ## (PLAT-52), decoded by the same scanner. The desktop draws a run as a
    ## `<span>` with `terminal_output_model.cssOf`'s declarations (the ones
    ## `ansi_up` wrote), the terminal as cells, GPUI as text runs.
    text*: string
    style*: TermAttrs

  BuildOutputLine* = object
    ## One line of the Build panel's output stream, medium-neutral (PLAT-56).
    ##
    ## ``text`` is the line as a reader sees it: the compiler's bytes with
    ## every escape sequence decoded away and tabs expanded to the next
    ## multiple of eight. ``runs`` is the same text split where the SGR
    ## attributes change; their texts concatenated are ``text``. (Until
    ## PLAT-56 the line carried ``htmlText``, `ansi_up`'s HTML, which only a
    ## browser could draw.)
    ##
    ## ``isStdout`` is the stream: stderr is drawn as the desktop's
    ## ``.build-stderr`` (the error text colour, italic).
    ##
    ## ``severity`` is ``blsNone`` for a line that names no location;
    ## otherwise the diagnostic level the shared reader carried onto it
    ## (`build_diagnostics.feedBuildLine`), drawn as ``build-line-error`` /
    ## ``-warning`` / ``-info``. A line with a location is a jump target:
    ## ``locationPath`` (as the compiler wrote it, possibly relative),
    ## ``locationLine`` (1-based; 0 = none) and ``locationCol`` (1-based;
    ## 0 = none).
    text*: string
    runs*: seq[BuildRun]
    isStdout*: bool
    severity*: BuildLineSeverity
    locationPath*: string
    locationLine*: int
    locationCol*: int
    atMs*: float
      ## When the line arrived (ms since the epoch; 0 = not known). The BUILD
      ## pane's steps (D-71) time themselves from their header lines' times.

  BuildErrorLine* = object
    ## One row in the Problems / Errors view.  ``rawLocation`` is the
    ## ``"path(line, col)"``-style display string the legacy view
    ## emitted; ``other`` carries the diagnostic message text.  Click
    ## navigates to ``locationPath`` : ``locationLine``.
    locationPath*: string
    locationLine*: int
    rawLocation*: string
    other*: string

  BuildProblemLine* = object
    ## One BuildProblem row.  Mirrors the legacy ``BuildProblem`` object
    ## but with ``string`` instead of ``cstring`` so the value lives on
    ## both native and JS backends without conversion noise.
    severity*: BuildLineSeverity
    path*: string
    line*: int
    col*: int
    message*: string

  # -------------------------------------------------------------------
  # Errors / Problems panel value types
  #
  # The Errors panel renders the same ``BuildProblemLine`` rows the
  # Build panel produces, so it reuses ``BuildProblemLine`` directly.
  # Its panel-specific state is the active filter and the
  # group-by-file toggle, both captured below.
  # -------------------------------------------------------------------

  ProblemFilterTag* = enum
    ## Severity filter for the Problems panel.  Mirrors the legacy
    ## ``ProblemFilter`` enum in ``frontend/types.nim`` but lives in
    ## the platform-neutral viewmodel layer so it does not depend on
    ## the JS-only Karax types.
    pfAll       ## Show every problem regardless of severity.
    pfErrors    ## Show only ``blsError`` rows.
    pfWarnings  ## Show only ``blsWarning`` rows.

  # -------------------------------------------------------------------
  # Search results panel value types
  #
  # The Find in Files pane renders file/line/snippet rows produced by the
  # one search runner (``host/find_in_files``), on every front-end.
  # -------------------------------------------------------------------

  RecordedSymbol* = object
    ## One function the recording called (`ct/load-symbols`): what the
    ## omnibar's symbol search finds, and the tick of its first call, where
    ## choosing it goes.
    name*: string
    path*: string
    line*: int
    firstCallTicks*: int64

  SearchResultLine* = object
    ## One row of the Find in Files pane: the line ``line`` (1-based) of
    ## ``path``, whose text is ``text``. Plain ``string`` fields, so the
    ## same value is built by the runner and drawn by every front-end on
    ## both backends.
    ##
    ## ``path`` is the source path as the recording names it (the
    ## materialised ``files/`` prefix already removed), which is what a
    ## click opens.
    ##
    ## ``matchStart`` / ``matchLength`` are the line's FIRST match, as byte
    ## offsets into ``text`` — what the runner found, from ``rg --json``'s
    ## submatches or from the walker's matcher. A row with ``matchLength``
    ## 0 carries no match position.
    text*: string
    path*: string
    line*: int
    matchStart*: int
    matchLength*: int

  TextMatchOptions* = object
    ## Find in Files' toggles (Find-And-Incremental-Search.md §5.1), the
    ## pane's state and the runner's input. The zero value is the desktop's
    ## default: a literal, case-insensitive, any occurrence.
    caseSensitive*: bool
    wholeWord*: bool
    regex*: bool

  # -------------------------------------------------------------------
  # No-source panel value types
  #
  # The "no source" panel is shown inside the editor tab when the
  # debugger lands on a location whose source file cannot be opened
  # (no debug-info path, jumped into a stripped binary, etc.).  The
  # legacy Karax view in ``frontend/ui/no_source.nim`` rendered a
  # fixed "Whoops!" header followed by a free-form message, the
  # current high-level function/path/line trio, and — if jump history
  # was available — the previous location with a "Jump back" button.
  # The value types below mirror that UI contract as plain shared data,
  # keeping the view-model layer independent from JS-only component and
  # DOM implementation details.
  # -------------------------------------------------------------------

  NoSourceLocationInfo* = object
    ## High-level context the no-source panel renders below the
    ## "Whoops!" header.  Mirrors the legacy
    ## ``data.services.debugger.location`` lookup; using a value type
    ## keeps the panel tests from depending on the live debugger
    ## service.
    ##
    ## ``functionName`` is shown unconditionally (legacy view used
    ## ``- Function: '<name>'`` even when the name is empty).
    ## ``path`` and ``line`` are shown only when populated — empty
    ## strings / negative line numbers omit the row, matching the
    ## ``NO_PATH``/``NO_CODE`` guards in the legacy code.
    functionName*: string
    path*: string
    line*: int

  NoSourceHistoryInfo* = object
    ## Optional jump-history context the no-source panel shows when
    ## ``jumpHistory`` had at least two entries.  Mirrors the legacy
    ## render's ``history[^2].location`` + ``history[^1].lastOperation``
    ## fan-out.  The "Jump back" button is rendered only when
    ## ``hasHistory`` is true and ``action`` is non-empty (matching the
    ## legacy ``if hasHistory and action != ""`` guard).
    hasHistory*: bool
    previousPath*: string
    action*: string
    previousLine*: int
    previousRRTicks*: int
      ## THE DESTINATION, and the reason `jumpBack` can name one.
      ##
      ## `previousPath` is a caption — it is what the panel prints in
      ## "We were in '…'".  It is not a place the debugger can go: the
      ## backend navigates by ticks, not by path.  `jumpBack` used to send
      ## `{previousPath, action}` at `ct/history-jump`, a payload sharing no
      ## field name at all with the `task::Location` that command
      ## deserialises into, which defaulted to `rrTicks = 0` and jumped to
      ## the start of the recording (codetracer#698).  Carrying the previous
      ## entry's ticks alongside its path is what makes the button able to
      ## ask for the step it is describing.
      ##
      ## Zero when there is no history — `hasHistory` is what says whether
      ## these mean anything, and the backend refuses a jump payload whose
      ## `rrTicks` is absent, so an unpopulated one cannot silently seek.

  # -------------------------------------------------------------------
  # Step List panel value types
  #
  # The Step List panel renders a linear list of step lines around the
  # current debugger position.  Each entry has a relative ``delta``
  # offset from the current position, a source location, the source
  # text the step lands on, and zero or more ``StepLineFlowValue``
  # entries (the legacy view used these for inline expression / value
  # repr strings — for ``Line`` rows they are the captured flow values,
  # for ``Call`` rows the function arguments, for ``Return`` rows the
  # single returned expression).  The shape mirrors the legacy
  # ``LineStep`` record in ``common_types/debugger_features/stepping``
  # but uses ``string`` instead of ``langstring`` so the same value
  # works on both native and JS backends without conversion noise.
  # -------------------------------------------------------------------

  StepLineKind* = enum
    ## Mirrors ``LineStepKind`` from
    ## ``common_types/debugger_features/stepping.nim`` (Line / Call /
    ## Return).  Kept as a plain (non-pure) enum so the ``$`` produces
    ## the bare names the legacy CSS classes used (``step-line``,
    ## ``step-line-call``, ``step-line-return``).
    slkLine
    slkCall
    slkReturn

  StepLineFlowValue* = object
    ## One ``expression = repr`` pair attached to a step line.  The
    ## legacy view used ``stepFlowValue.expression`` and
    ## ``stepFlowValue.value.textRepr``; the VM caller pre-renders the
    ## value to text so the view layer does not depend on the JS-only
    ## ``Value`` type tree.
    expression*: string
    value*: string

  StepLineLocation* = object
    ## Minimal location info the Step List panel needs.  ``rrTicks``
    ## drives the active-step highlight (the legacy view compared the
    ## current debugger ``rrTicks`` + ``path`` + ``line`` against each
    ## row's location).  ``functionName`` feeds the ``filename:line[fn]``
    ## label rendered for ``Line`` rows.
    path*: string
    line*: int
    functionName*: string
    rrTicks*: Tick
      ## Whole past 2^31 on every backend (`json_ints.Tick`).

  StepLine* = object
    ## One row in the Step List panel.
    ##
    ## ``delta`` is the signed offset from the current debugger position
    ## (negative = backward, positive = forward).  It also drives the
    ## ``lineStepJump`` step request (``repeat = delta``,
    ## ``reverse = delta < 0``).
    ##
    ## ``sourceLine`` is the rendered source / description text the
    ## panel emits inside the ``<pre><code>`` block (Line rows) or the
    ## ``step-line-description`` span (Call / Return rows).
    ##
    ## ``values`` is the list of ``expression = repr`` pairs the legacy
    ## view rendered alongside the row.  ``Line`` rows render every
    ## entry inside ``.step-line-flow-value``; ``Call`` rows render
    ## every entry inside ``.step-line-args``; ``Return`` rows render
    ## only the first entry inside ``.step-line-return-value``.
    kind*: StepLineKind
    delta*: int
    location*: StepLineLocation
    sourceLine*: string
    values*: seq[StepLineFlowValue]

  # -------------------------------------------------------------------
  # Low Level Code panel — assembly / IR view.
  #
  # The engine's ``Instruction`` / ``Instructions`` (``task.rs``), decoded
  # straight from the ``ct/load-asm-function`` answer by
  # ``LowLevelCodeVM.instructionListOf`` with ``string`` fields, so the same
  # value works on the native and JS backends.
  # -------------------------------------------------------------------

  LowLevelInstruction* = object
    ## One row in the asm/bytecode listing.  ``offset`` is the
    ## program-counter offset / step id used to flag the active row
    ## (``LowLevelCodeVM.activeOffset`` matches this column for the
    ## ``active-instruction`` highlight).  ``highLevelPath`` /
    ## ``highLevelLine`` carry the back-pointer to the source line the
    ## instruction was generated from — the legacy view used these to
    ## populate Monaco view zones; the IsoNim view exposes them so the
    ## same source-line cross-reference can be rendered as a list.
    name*: string
    args*: string
    other*: string
    offset*: int64
      ## A native PC or recorded step/generated-row offset. Row indices and
      ## source lines stay `int`; this wire value must retain all address bits.
    highLevelPath*: string
    highLevelLine*: int

  LowLevelInstructionList* = object
    ## The full asm-load response payload.  ``address`` is the
    ## function's load address (rendered as the panel's
    ## "Originating address" hex string); ``error`` carries any
    ## backend-side load failure that should replace the listing.
    address*: int64
    instructions*: seq[LowLevelInstruction]
    error*: string

  AsmFunctionLocation* = object
    ## The function whose low-level code the debugger is in, as the move that
    ## reached the stop reported it — what `ct/load-asm-function` asks for
    ## (`FunctionLocation` in `src/db-backend/src/task.rs`) and the line the
    ## listing marks. For a Nim recording the assembly is the generated C's,
    ## so this is the stop's C-level location (`StopLocation.cPath` …), as
    ## the desktop's low-level pane chose it.
    path*: string
    name*: string
    key*: string
      ## The call's key; the engine resolves the listing from it.
    line*: int
      ## The line within `path` the debugger is at: the instructions generated
      ## from it are the active rows.
    forceReload*: bool
      ## A Noir recording asks again on every move (the engine's per-move
      ## listing).

  # -------------------------------------------------------------------
  # HTTP Request panel — captured HTTP request inspector.
  #
  # Mirrors the legacy ``HttpRequestEntry`` record in
  # ``frontend/types.nim`` but uses ``string`` instead of ``cstring``
  # so the same value works on both native and JS backends without
  # conversion noise.  Used by ``RequestPanelVM`` to drive the IsoNim
  # view that replaces the legacy Karax ``method render`` on
  # ``RequestPanelComponent``.
  # -------------------------------------------------------------------

  RequestRecord* = object
    ## One captured HTTP request displayed in the inspector table.
    ##
    ## ``id``           — sequential 1-based number assigned at
    ##                    capture time; rendered in the ``#`` column.
    ## ``httpMethod``   — request verb (``"GET"``, ``"POST"`` …).
    ##                    Drives both the column text and the method
    ##                    filter dropdown.
    ## ``url``          — request URL.  The free-text search filter
    ##                    matches case-insensitively on this field.
    ## ``statusCode``   — HTTP response status code.  The status
    ##                    bucket filter ("2xx", "3xx", "4xx", "5xx")
    ##                    classifies on this value, and the view
    ##                    derives the ``request-status-<bucket>`` CSS
    ##                    class from it.
    ## ``durationMs``   — wall-clock time spent serving the request,
    ##                    in milliseconds.  Rendered as ``"NNNms"`` /
    ##                    ``"N.Ns"`` in the duration column.
    ## ``responseSize`` — size of the response body in bytes.
    ##                    Rendered as ``"N B"`` / ``"N.N KB"`` /
    ##                    ``"N.N MB"`` in the size column.
    ## ``startGeid``    — Global Event ID at the handler entry point;
    ##                    used by ``jumpToHandler`` so the debugger
    ##                    can seek to the captured handler frame.
    ## ``isOpen``       — ``true`` while the request is still in
    ##                    flight: the recorder published an *open*
    ##                    record whose completion has not arrived yet.
    ##                    Such a row carries ``statusCode == 0`` and
    ##                    ``status == "unknown"``, and the view renders
    ##                    it distinctly (see the pane spec's "Live
    ##                    Sessions" section).  A later delta carrying
    ##                    the same ``id`` supersedes it in place — it
    ##                    never produces a second row.
    ## ``status``       — the span's own status byte as a wire string:
    ##                    ``"unknown"`` / ``"ok"`` / ``"error"``.  Not
    ##                    always derivable from ``statusCode``: an
    ##                    aborted request has neither a status code nor
    ##                    a duration, yet is definitely not in flight.
    ## ``externalTracePath``
    ##                  — absolute path of the container this request's
    ##                    execution lives in, when the span carries an
    ##                    external binding *and* the target container is
    ##                    present on disk.  Empty for the normal case
    ##                    (an inline span whose execution is in the
    ##                    container already open).  When set, activating
    ##                    the row opens that container instead of
    ##                    seeking inside the current one.
    ##
    ## The field set matches the backend's ``RequestRecord``
    ## (``src/db-backend/src/request_spans.rs``), which serialises
    ## camelCase and is the body of both the
    ## ``ct/load-request-spans-since`` response and the
    ## ``ct/updated-http-requests`` event.
    id*: int
    httpMethod*: string
    url*: string
    statusCode*: int
    durationMs*: int
    responseSize*: int
    startGeid*: int64
    isOpen*: bool
    status*: string
    externalTracePath*: string
    seekUnavailableReason*: string
      ## Nonempty when the recorder explicitly reports no handler source step.
      ## Empty for older recordings and requests with a usable handler entry.

  # -------------------------------------------------------------------
  # Welcome screen — recent traces, recent folders, start options,
  # edit-mode + launch-config state.
  #
  # Mirrors the legacy ``WelcomeScreenComponent`` (see
  # ``frontend/ui/welcome_screen.nim``) but with plain ``string`` value
  # types so the same data works on both native (``test-vm-native``)
  # and JS (``test-vm-js``) backends without ``cstring`` /
  # ``langstring`` conversion noise.  The Karax view keeps its own
  # ``Trace``/``RecentFolder``/``WelcomeScreenOption`` ref-objects in
  # ``frontend/types.nim``; the legacy bridge translates those into
  # the value types below before mirroring them into the VM signals.
  # -------------------------------------------------------------------

  RecentTraceRecord* = object
    ## One trace listed in the welcome-screen "RECENT TRACES" panel.
    ##
    ## ``recordingId`` — unique recording identifier (matches
    ##                ``Trace.recordingId`` on the legacy ref-object).
    ##                M-REC-3: UUIDv7 string.  Pre-M-REC-2 this was an
    ##                ``int`` named ``id``; M-REC-2 flipped the type
    ##                and M-REC-3 renamed it for the recording-id
    ##                semantic cleanup.
    ## ``program``  — captured program path / name; rendered in the
    ##                ``recent-trace-title-content`` span.
    ## ``args``     — command-line arguments captured for the recording.
    ##                Joined with spaces in the tooltip's ``Args`` line.
    ## ``workdir``  — working directory the recording ran from.
    ## ``date``     — recorded date string (``"yyyy/MM/dd"`` or
    ##                ``"yyyy/MM/dd HH:mm:ss"``).  ``formatTimeAgo`` in
    ##                the legacy view turns this into the
    ##                ``recent-trace-title-time`` "N minutes/hours/days
    ##                ago" string.
    ## ``duration`` — recorded duration string (free text, may be
    ##                empty).  Surfaced verbatim in the tooltip.
    recordingId*: string
    program*: string
    args*: seq[string]
    workdir*: string
    date*: string
    duration*: string

  RecentFolderRecord* = object
    ## One folder listed in the welcome-screen "RECENT FOLDERS" panel.
    ##
    ## ``id``   — unique identifier for the folder entry.
    ## ``name`` — display name (rendered in the
    ##            ``recent-folder-name`` div).
    ## ``path`` — absolute folder path; the legacy click handler
    ##            sends ``CODETRACER::load-recent-folder`` with this
    ##            path.
    id*: int
    name*: string
    path*: string

  WelcomeStartOptionRecord* = object
    ## One button in the start-options strip below the recent panels.
    ##
    ## Mirrors ``WelcomeScreenOption`` from ``frontend/types.nim`` but
    ## drops the per-render ``hovered`` flag — the IsoNim view derives
    ## the hover modifier from the VM's ``hoveredOption`` signal so
    ## the option records themselves stay immutable in the
    ## ``startOptions`` signal.
    ##
    ## ``key``      — stable identifier used in click dispatch and
    ##                CSS class derivation (e.g. ``"open-folder"``,
    ##                ``"record-new-trace"``).  The Karax view derives
    ##                this from ``toLowerAscii($name).split.join("-")``.
    ## ``name``     — visible label (e.g. ``"Open folder"``).
    ## ``inactive`` — when true, the button is rendered with the
    ##                ``inactive-start-option`` modifier and clicks
    ##                are no-ops.
    ## ``disabledReason`` — WHY the button is refused, in words the user
    ##                can read.  Non-empty exactly when ``inactive`` is
    ##                true (``welcomeStartOptionRecords`` in
    ##                ``viewmodels/welcome_screen_vm.nim`` is what
    ##                guarantees it), and rendered as the button's
    ##                ``title``.  Issue #734 was filed because four of
    ##                these five buttons were greyed out on the web with
    ##                no explanation anywhere, and a greyed control with
    ##                no reason is indistinguishable from a broken one.
    key*: string
    name*: string
    inactive*: bool
    disabledReason*: string

  WelcomeScreenMode* = enum
    ## Which top-level surface the welcome screen is rendering.
    ##
    ## Mirrors the three mutually-exclusive Karax flags
    ## (``welcomeScreen`` / ``newRecordScreen`` / ``openOnlineTrace``)
    ## as a single typed enum so the VM cannot fall into the
    ## "all three false" fallthrough state the Karax method
    ## allowed.
    wsmWelcome     ## "welcome-screen" surface (recent traces / folders / start options)
    wsmNewRecord   ## "new-record-screen" surface (record-form)
    wsmOnlineTrace ## "new-record-screen" surface (online-download form)
    wsmEdit        ## edit-mode (no welcome surface; main UI is shown)

  LaunchConfigEntry* = object
    ## One entry in the "Debug → Launch Configurations" submenu.
    ##
    ## Mirrors the entries the GUI ``launch_config.spec.ts`` asserts
    ## on (``.menu-element-python-fibonacci`` /
    ## ``.menu-element-ruby-fibonacci`` etc.).  ``slug`` is the kebab-
    ## case suffix the spec's locator uses; ``label`` is the rendered
    ## menu text; ``language`` is the preconfigured language tag
    ## (``"python"``, ``"ruby"`` …); ``program`` is the script the
    ## launch config will run.
    slug*: string
    label*: string
    language*: string
    program*: string
    enabled*: bool

  # -------------------------------------------------------------------
  # Trace Log panel — tabular tracepoint-result inspector.
  #
  # Mirrors the legacy ``Stop`` records from
  # ``common_types/debugger_features/tracepoints`` that the Karax
  # ``TraceLogComponent`` rendered in a DataTables grid (one row per
  # tracepoint hit).  Columns in the legacy view: rr-ticks, file:line,
  # function name, formatted locals.  ``TraceLogEntry`` collapses
  # those into plain ``string`` fields so the same value works on
  # both native (``test-vm-native``) and JS (``test-vm-js``) backends
  # without ``cstring`` / ``langstring`` conversion noise.
  # -------------------------------------------------------------------

  TraceLogEntry* = object
    ## One captured tracepoint stop displayed as a row in the trace
    ## log panel.
    ##
    ## ``rrTicks``       — replay timeline tick at the stop.  Used as
    ##                     the sort key (legacy view sorted ascending
    ##                     by this column) and to render the
    ##                     ``event-rr-ticks-line`` indicator.
    ## ``minRRTicks`` /
    ## ``maxRRTicks``    — recording timeline extent at capture time.
    ##                     The legacy renderer scaled the rr-ticks
    ##                     line position from this range; carrying
    ##                     them per-row keeps the value type stable
    ##                     even if the live timeline shifts later.
    ## ``path``          — full source path the tracepoint fired in.
    ## ``line``          — 1-based source line number.
    ## ``functionName``  — enclosing function.  Rendered verbatim in
    ##                     the function-name column.
    ## ``localsText``    — pre-formatted "name=repr name=repr ..."
    ##                     string mirroring the legacy column 4
    ##                     renderer (literal strings emit as bare
    ##                     text; error variables emit as
    ##                     ``name=<span class=error-trace>...</span>``
    ##                     in the legacy view; the IsoNim view emits
    ##                     a flat string and lets CSS style the row).
    ## ``eventId``       — rr event id used by the row click handler
    ##                     to dispatch ``ct/event-jump`` (matches the
    ##                     legacy ``CtEventJump`` event payload — the
    ##                     ``Stop`` cast to ``ProgramEvent`` carries
    ##                     the ``event`` field).
    ## ``tracepointId``  — owning tracepoint identifier; reserved for
    ##                     future per-tracepoint deletion / toggle
    ##                     wiring in the IsoNim view.
    rrTicks*: int
    minRRTicks*: int
    maxRRTicks*: int
    path*: string
    line*: int
    functionName*: string
    localsText*: string
    localsLoaded*: bool
      ## ``localsText`` was read. A sweep answers each hit's tick and
      ## location; the pane reads the locals of the rows it shows by window
      ## (Viewport-Driven-Loading, Decided Q4).
    eventId*: int
    tracepointId*: int

  # -------------------------------------------------------------------
  # Scratchpad panel — list of values pinned by the user.
  #
  # Mirrors the legacy ``ScratchpadComponent`` (``frontend/ui/scratchpad.nim``)
  # which kept a parallel ``programValues: seq[(cstring, Value)]`` and
  # ``values: seq[ValueComponent]``.  The Karax view rendered each
  # entry by delegating to the rich ``ValueComponent`` sub-tree.
  # ``ScratchpadValueEntry`` collapses just the data the IsoNim view
  # needs into plain ``string`` fields so the same value type works on
  # both ``test-vm-native`` and ``test-vm-js`` without ``cstring`` /
  # ``langstring`` conversion noise.
  #
  # NOTE: rich ``ValueComponent`` rendering (expandable trees, charts,
  # inline / verbose toggles) remains a follow-up.  The value is
  # carried as a pre-rendered ``valueText`` string so the IsoNim
  # renderer can paint it verbatim, mirroring what trace_log §1.69 did
  # with ``localsToText``.  The ``isError`` and ``isLiteral`` flags
  # are surfaced so future work can apply the legacy ``error-trace``
  # CSS rule and the literal-string display branch without re-fetching
  # the original ``Value`` tree.
  # -------------------------------------------------------------------

  ScratchpadValueEntry* = object
    ## One pinned value displayed in the Scratchpad panel.
    ##
    ## ``expression`` — the source-level expression / variable name the
    ##                  user sent to the scratchpad (e.g. ``"i"`` or
    ##                  ``"board[2][3]"``).  Rendered verbatim in the
    ##                  ``value-name`` label.
    ## ``valueText``  — pre-rendered text representation of the value
    ##                  at capture time, mirroring the legacy
    ##                  ``ValueComponent`` collapsed view.  The
    ##                  ``valueTextRepr`` helper (in ``ui/scratchpad.nim``)
    ##                  produces this string from a ``Value`` ref-object
    ##                  before it is mirrored into the VM.
    ## ``isError``    — true when the captured value was a
    ##                  ``types.Error``.  The IsoNim view colours these
    ##                  rows with the ``scratchpad-value-error`` CSS
    ##                  modifier (mirrors the ``error-trace`` rule on
    ##                  the legacy DOM).
    ## ``isLiteral``  — true when the captured value was a literal
    ##                  string (the legacy view rendered such values as
    ##                  bare text without the ``name=`` prefix); reserved
    ##                  for the rich-rendering follow-up.
    expression*: string
    valueText*: string
    isError*: bool
    isLiteral*: bool
    typeName*: string
    hasChildren*: bool
    children*: seq[Variable]

  LaunchConfigState* = object
    ## Reactive launch-config state.
    ##
    ## ``configs``        — full list of available launch
    ##                      configurations (typically populated from
    ##                      ``examples/launch.json`` or the IDE's
    ##                      ``.codetracer/launch.json``).
    ## ``selectedSlug``   — currently-selected launch config slug.
    ##                      Empty string means "no selection".
    ## ``editFolderPath`` — folder path the IDE is editing (mirrors
    ##                      the GUI spec's ``editFolderPath`` fixture
    ##                      param).  Empty string in welcome /
    ##                      record / online-trace mode.
    configs*: seq[LaunchConfigEntry]
    selectedSlug*: string
    editFolderPath*: string

  # -------------------------------------------------------------------
  # Filesystem panel — file-tree explorer.
  #
  # Mirrors the legacy ``FilesystemComponent`` (``frontend/ui/filesystem.nim``)
  # which used jstree for the in-Karax tree rendering plus a parallel
  # diff-files list when ``data.startOptions.diff`` was populated.
  # ``FilesystemEntryNode`` collapses just the data the IsoNim view
  # needs into plain ``string`` / ``bool`` / ``seq`` shapes so the same
  # value type works on both ``test-vm-native`` and ``test-vm-js``
  # without ``cstring`` / ``langstring`` conversion noise.
  #
  # NOTE: jstree's animated open/close, search plugin and drag-and-drop
  # have no IsoNim counterpart yet (the row context menu does: see
  # ``filesystem_vm.fileTreeMenu``).  The value carries enough state for the IsoNim view to render a
  # collapsible tree with one row per entry, optional devicon class,
  # and a diff-class modifier so the view can apply the legacy
  # ``diff-file-added`` / ``diff-file-changed`` / ``diff-file-deleted``
  # CSS modifiers without re-querying the legacy ``EditorService``.
  # -------------------------------------------------------------------

  FilesystemDiffClass* = enum
    ## Per-entry diff modifier the legacy view threaded through jstree
    ## via ``reapplyDiffClasses`` after every load / refresh / open
    ## event.  Captured as an enum here so the IsoNim view never has to
    ## re-derive it from the path comparison the legacy code did.
    fdcNone     ## No diff modifier (the default).
    fdcAdded    ## Maps to the legacy ``diff-file-added`` CSS class.
    fdcChanged  ## Maps to the legacy ``diff-file-changed`` CSS class.
    fdcDeleted  ## Maps to the legacy ``diff-file-deleted`` CSS class.

  FilesystemEntryNode* = object
    ## One node in the filesystem tree displayed by the panel.
    ##
    ## ``id``           — stable identifier matching the legacy
    ##                    ``"j{1}_{index}"`` jstree node id.  Empty
    ##                    string when not yet assigned (e.g. a synthetic
    ##                    placeholder root).  Carrying it explicitly
    ##                    keeps the IsoNim row's ``id`` attribute stable
    ##                    for any external CSS targeting the diff
    ##                    classes by ``#j…``.
    ## ``text``         — display label (bare basename).  Rendered
    ##                    inside the row's ``filesystem-entry-label``
    ##                    span.
    ## ``path``         — full path the entry resolves to (the legacy
    ##                    ``original.path``).  Click handlers use this
    ##                    to dispatch ``ViewSource`` opens through
    ##                    ``data.openTab``.
    ## ``icon``         — devicon CSS class (e.g.
    ##                    ``"devicon-python-plain"``).  Empty string
    ##                    falls back to the bundled folder icon in the
    ##                    view CSS.
    ## ``isFolder``     — true when the entry has children and should
    ##                    render the expand/collapse twisty.
    ## ``isExpanded``   — true when the children are currently visible.
    ##                    The view toggles a ``.expanded`` modifier on
    ##                    the row root from this signal so a second
    ##                    click on the twisty collapses the subtree.
    ## ``diffClass``    — optional diff modifier (see
    ##                    ``FilesystemDiffClass``).  The IsoNim view
    ##                    applies the corresponding ``diff-file-…``
    ##                    class on the row.
    ## ``children``     — recursive list of child entries (folders carry
    ##                    them; files leave the seq empty).
    id*: string
    text*: string
    path*: string
    icon*: string
    isFolder*: bool
    isExpanded*: bool
    diffClass*: FilesystemDiffClass
    children*: seq[FilesystemEntryNode]

  FilesystemDiffEntry* = object
    ## One row in the synthetic ``diff-files-list`` the legacy view
    ## rendered below the jstree when ``data.startOptions.diff`` was
    ## populated (e.g. a recorded session opened from a diff fixture).
    ##
    ## ``path``    — full source path the diff row links to.  Click
    ##               opens it via ``data.openTab`` exactly like the
    ##               legacy ``diffItem`` helper did.
    ## ``zebra``   — true for the legacy ``path-odd`` row, false for
    ##               ``path-even``.  Pushed in from the bridge so the
    ##               view does not need to re-derive the alternation.
    path*: string
    zebra*: bool

# Explicit ``==`` overrides for the Filesystem panel value types so the
# IsoNim signal write path can compile under Nim's side-effect inference.
# The default structural ``==`` Nim derives for ``FilesystemEntryNode``
# walks a recursive ``seq[FilesystemEntryNode]``, and that recursion is
# inferred as side-effecting (the recursive call is treated as
# potentially side-effecting by ``system.==``).  Marking these
# operators ``{.noSideEffect.}`` and computing structural equality
# explicitly keeps the signal write path pure so
# ``writeSignal`` compiles for ``Signal[FilesystemEntryNode]`` /
# ``Signal[seq[FilesystemDiffEntry]]`` etc.

proc `==`*(a, b: FilesystemEntryNode): bool {.noSideEffect.} =
  if a.id != b.id: return false
  if a.text != b.text: return false
  if a.path != b.path: return false
  if a.icon != b.icon: return false
  if a.isFolder != b.isFolder: return false
  if a.isExpanded != b.isExpanded: return false
  if a.diffClass != b.diffClass: return false
  if a.children.len != b.children.len: return false
  for i in 0 ..< a.children.len:
    if a.children[i] != b.children[i]: return false
  true

proc `==`*(a, b: FilesystemDiffEntry): bool {.noSideEffect.} =
  a.path == b.path and a.zebra == b.zebra

# -------------------------------------------------------------------
# Command Palette panel — Ctrl-P-style command + file + symbol search
# overlay.
#
# Mirrors the legacy ``CommandPaletteComponent`` (see
# ``frontend/ui/command.nim``) which used a Karax ``method render``
# to draw a fixed input field plus a dropdown of
# ``CommandPanelResult`` rows.  Section §1.72 (mission goal #3)
# replaces the Karax render with an IsoNim view; the rich
# ``commandResultView`` shapes (per-kind program-search HTML
# fragments, symbol-kind suffix, file-path tail truncation, agent-
# mode passthrough) remain a follow-up — the IsoNim view renders the
# common path (one row per result, with the result's display value
# verbatim) and lets the legacy interpreter handle the runQuery
# action when the user picks a row.
#
# ``CommandPaletteResultEntry`` carries just the data the IsoNim view
# needs as plain ``string`` / ``int`` / ``bool`` fields so the same
# value type works on both ``test-vm-native`` and ``test-vm-js``
# backends without ``cstring`` / ``langstring`` conversion noise.
# -------------------------------------------------------------------

type
  CommandPaletteResultKind* = enum
    ## Maps to the legacy ``QueryKind`` enum (``frontend/types.nim``)
    ## minus the JS-only Karax ref-object plumbing.  Carries enough
    ## per-kind context for the IsoNim view to apply the right CSS
    ## modifier and so future iterations can wire the rich render
    ## paths back in without re-fetching the original
    ## ``CommandPanelResult`` ref.
    cprkCommand
    cprkFile
    cprkProgram
    cprkTextSearch
    cprkSymbol
    cprkAgent
    cprkProjectAction
      ## A row the *project* declared, not one CodeTracer compiled in
      ## (Noir-Studio.md §9.3: "Actions are the project's, not ours").  It has
      ## no counterpart in the legacy ``QueryKind`` enum because the legacy
      ## palette's vocabulary is the closed ``ClientAction`` set; these rows
      ## come from a `tasks.json` or a `package.json` read at runtime, and the
      ## row's ``value`` is the label the developer wrote.

  CommandPaletteNotificationLevel* = enum
    ## Mirrors ``NotificationKind`` (``frontend/types.nim``) but only
    ## the subset the legacy ``commandResultView`` branched on.
    ## ``cpnlInfo`` is the standard "render the per-kind row"
    ## branch; the warn/error tags downgrade the row to the
    ## ``command-program-{warn,error}`` plain text branch the legacy
    ## view used for diagnostics.
    cpnlInfo
    cpnlWarning
    cpnlError
    cpnlSuccess

  CommandPaletteResultEntry* = object
    ## One row in the command-palette dropdown.
    ##
    ## ``value``           — display string the legacy
    ##                       ``commandResultView`` rendered as
    ##                       ``queryResult.value``.  For commands
    ##                       this is the command name (``open-file``);
    ##                       for files it is the file path; for
    ##                       text/symbol searches it is the matched
    ##                       text.  Rendered verbatim as the row's
    ##                       primary label.
    ## ``valueHighlighted`` — pre-rendered HTML/highlighted variant of
    ##                       ``value`` that the legacy view fed into
    ##                       ``verbatim()``.  The IsoNim view exposes
    ##                       this as a plain string so the rich
    ##                       highlighting follow-up can reuse it
    ##                       without re-fetching the original
    ##                       ``CommandPanelResult`` ref.
    ## ``kind``            — query kind (see ``CommandPaletteResultKind``).
    ## ``level``           — notification severity (see
    ##                       ``CommandPaletteNotificationLevel``).
    ## ``file``            — file path the row resolves to (file /
    ##                       text-search / symbol queries; empty
    ##                       otherwise).
    ## ``line``            — 1-based source line for program / text
    ##                       / symbol queries; 0 when not applicable.
    ## ``symbolKind``      — short label (``"function"``, ``"class"``)
    ##                       the symbol-search rows append after the
    ##                       value (``": function"``).  Empty for
    ##                       non-symbol rows.
    ## ``snippetSource``   — captured source-line text for program
    ##                       queries (the ``codeSnippet.source``
    ##                       field on the legacy ref).
    value*: string
    valueHighlighted*: string
    kind*: CommandPaletteResultKind
    level*: CommandPaletteNotificationLevel
    file*: string
    line*: int
    symbolKind*: string
    snippetSource*: string

  CommandPaletteMode* = enum
    ## Top-level mode the palette is operating in.  Mirrors the
    ## legacy ``CommandPaletteMode`` enum + the ``inAgentMode`` bool
    ## (``frontend/types.nim``) collapsed into a single typed enum.
    ## ``cpmNormal`` is the standard command/file/program/symbol
    ## search overlay; ``cpmAgent`` is the ``/ai`` passthrough that
    ## the legacy view delegated to ``AgentActivityComponent``.
    ##
    ## The legacy enum carried only ``CommandPaletteNormal`` because
    ## the agent path was tracked via ``inAgentMode``; the IsoNim
    ## migration keeps both branches as a single source of truth.
    cpmNormal
    cpmAgent

proc `==`*(a, b: CommandPaletteResultEntry): bool {.noSideEffect.} =
  ## Explicit equality so ``Signal[seq[CommandPaletteResultEntry]]``
  ## compiles under Nim's side-effect inference.  Mirrors the
  ## ``FilesystemDiffEntry`` / ``ScratchpadValueEntry`` overrides
  ## above (same root cause: the structural ``==`` for objects
  ## carrying ``string`` fields is inferred as side-effecting).
  a.value == b.value and
    a.valueHighlighted == b.valueHighlighted and
    a.kind == b.kind and
    a.level == b.level and
    a.file == b.file and
    a.line == b.line and
    a.symbolKind == b.symbolKind and
    a.snippetSource == b.snippetSource

# -------------------------------------------------------------------
# Agent Activity panel — ACP conversation stream.
#
# Mirrors the legacy ``AgentActivityComponent`` (see
# ``frontend/ui/agent_activity.nim``) which used a Karax
# ``method render`` to draw the agent conversation, terminal shells,
# permission/password prompts, and prompt input controls.  The VM
# stores the renderable, platform-neutral snapshot; the legacy
# component remains the ACP/IPC state carrier and mirrors into these
# values after each state mutation.
#
# The message, segment, tool-call, diff, terminal and Agent Workspace row
# types moved to nim-agents (`nim_agents/activity_model`, re-exported above).
# -------------------------------------------------------------------

type
  # The agent-tab types (`AgentServiceBackend` .. `AgentSessionsState`) live in
  # nim-agents (`nim_agents/agent_tabs`, re-exported above; CTF-M1 slice 7).

  DeepReviewPanelViewMode* = enum
    drpvmFullFiles
    drpvmUnified

  DeepReviewTraceContextEntry* = object
    id*: int
    label*: string
    recordingId*: string
      ## Mirrors ``DeepReviewTraceContext.recordingId``.  ``""`` when the
      ## source did not carry an id (native exporter or synthesised fallback).

  DeepReviewFileEntry* = object
    path*: string
    diffStatus*: string
    linesAdded*: int
    linesRemoved*: int
    coverageText*: string
    hasCoverage*: bool
    hasFlow*: bool

  DeepReviewFlowValueEntry* = object
    name*: string
    value*: string
    truncated*: bool

  DeepReviewDiffLineEntry* = object
    lineType*: string
    content*: string
    oldLine*: int
    newLine*: int
    values*: seq[DeepReviewFlowValueEntry]

  DeepReviewHunkEntry* = object
    oldStart*: int
    oldCount*: int
    newStart*: int
    newCount*: int
    lines*: seq[DeepReviewDiffLineEntry]
    ## Context-expansion: extra source lines revealed by clicking the
    ## "Expand N lines" rows that bracket the hunk.  ``expandedAbove``
    ## holds lines immediately above ``newStart`` (in file order) and
    ## ``expandedBelow`` lines immediately after the hunk's last line.
    ## ``canExpandAbove`` / ``canExpandBelow`` indicate whether any more
    ## source lines remain to be revealed in that direction.
    expandedAbove*: seq[DeepReviewDiffLineEntry]
    expandedBelow*: seq[DeepReviewDiffLineEntry]
    canExpandAbove*: bool
    canExpandBelow*: bool

  DeepReviewUnifiedFileEntry* = object
    fileIndex*: int
    path*: string
    diffStatus*: string
    linesAdded*: int
    linesRemoved*: int
    hunks*: seq[DeepReviewHunkEntry]

  DeepReviewCallNodeEntry* = object
    name*: string
    executionCount*: int
    depth*: int

proc `==`*(a, b: AgentActivityDiffEntry): bool {.noSideEffect.} =
  a.id == b.id and
    a.path == b.path and
    a.original == b.original and
    a.modified == b.modified

proc `==`*(a, b: AgentActivityToolCallEntry): bool {.noSideEffect.} =
  a.toolCallId == b.toolCallId and
    a.name == b.name and
    a.status == b.status

proc `==`*(a, b: AgentActivitySegment): bool {.noSideEffect.} =
  a.isToolCall == b.isToolCall and
    a.content == b.content and
    a.toolCallId == b.toolCallId and
    a.toolName == b.toolName and
    a.toolStatus == b.toolStatus

proc `==`*(a, b: AgentActivityMessageEntry): bool {.noSideEffect.} =
  a.id == b.id and
    a.content == b.content and
    a.role == b.role and
    a.canceled == b.canceled and
    a.isLoading == b.isLoading and
    a.diffs == b.diffs and
    a.toolCalls == b.toolCalls and
    a.segments == b.segments and
    a.thinkingEndedAt == b.thinkingEndedAt and
    a.toolName == b.toolName and
    a.toolCallId == b.toolCallId and
    a.status == b.status and
    # The messages signal notifies only on a difference under this `==`, so
    # a finished turn that turns failed (#862) must compare unequal.
    a.failed == b.failed and
    a.errorMessage == b.errorMessage

proc `==`*(a, b: AgentActivityTerminalEntry): bool {.noSideEffect.} =
  a.id == b.id and a.shellId == b.shellId

proc `==`*(a, b: AgentWorkspaceFileEntry): bool {.noSideEffect.} =
  a.path == b.path and
    a.coveredLines == b.coveredLines and
    a.totalLines == b.totalLines and
    a.hasFlow == b.hasFlow

proc `==`*(a, b: AgentWorkspaceSummary): bool {.noSideEffect.} =
  a.totalLinesCovered == b.totalLinesCovered and
    a.totalLinesUncovered == b.totalLinesUncovered and
    a.coveragePercent == b.coveragePercent and
    a.testsRun == b.testsRun and
    a.testsPassed == b.testsPassed and
    a.testsFailed == b.testsFailed and
    a.functionsTraced == b.functionsTraced

proc `==`*(a, b: AgentServiceEventEntry): bool {.noSideEffect.} =
  a.id == b.id and
    a.kind == b.kind and
    a.text == b.text and
    a.status == b.status and
    a.toolName == b.toolName and
    a.toolCallId == b.toolCallId and
    a.filePath == b.filePath and
    a.diff == b.diff and
    a.milestoneCompleted == b.milestoneCompleted and
    a.milestoneTotal == b.milestoneTotal

proc `==`*(a, b: AgentServiceEvidenceFileEntry): bool {.noSideEffect.} =
  a.path == b.path and
    a.status == b.status and
    a.linesAdded == b.linesAdded and
    a.linesRemoved == b.linesRemoved and
    a.diff == b.diff

proc `==`*(a, b: AgentServiceEvidenceEntry): bool {.noSideEffect.} =
  a.traceId == b.traceId and
    a.tracePath == b.tracePath and
    a.testName == b.testName and
    a.testCommand == b.testCommand and
    a.workspacePath == b.workspacePath and
    a.state == b.state and
    a.statusMessage == b.statusMessage and
    a.files == b.files

proc `==`*(a, b: AgentServiceSessionEntry): bool {.noSideEffect.} =
  if a.tabId != b.tabId: return false
  if a.sessionId != b.sessionId: return false
  if a.taskId != b.taskId: return false
  if a.backend != b.backend: return false
  if a.lifecycle != b.lifecycle: return false
  if a.title != b.title: return false
  if a.prompt != b.prompt: return false
  if a.evidenceCommand != b.evidenceCommand: return false
  if a.workspacePath != b.workspacePath: return false
  if a.workingCopyMode != b.workingCopyMode: return false
  if a.milestonesCompleted != b.milestonesCompleted: return false
  if a.milestonesTotal != b.milestonesTotal: return false
  if a.events.len != b.events.len: return false
  for i in 0 ..< a.events.len:
    if a.events[i] != b.events[i]: return false
  if a.evidence != b.evidence: return false
  true

proc `==`*(a, b: AgentSessionsState): bool {.noSideEffect.} =
  if a.activeTabId != b.activeTabId: return false
  if a.sessions.len != b.sessions.len: return false
  for i in 0 ..< a.sessions.len:
    if a.sessions[i] != b.sessions[i]: return false
  true

proc `==`*(a, b: DeepReviewTraceContextEntry): bool {.noSideEffect.} =
  a.id == b.id and a.label == b.label and a.recordingId == b.recordingId

proc `==`*(a, b: DeepReviewFileEntry): bool {.noSideEffect.} =
  a.path == b.path and
    a.diffStatus == b.diffStatus and
    a.linesAdded == b.linesAdded and
    a.linesRemoved == b.linesRemoved and
    a.coverageText == b.coverageText and
    a.hasCoverage == b.hasCoverage and
    a.hasFlow == b.hasFlow

proc `==`*(a, b: DeepReviewFlowValueEntry): bool {.noSideEffect.} =
  a.name == b.name and a.value == b.value and a.truncated == b.truncated

proc `==`*(a, b: DeepReviewDiffLineEntry): bool {.noSideEffect.} =
  a.lineType == b.lineType and
    a.content == b.content and
    a.oldLine == b.oldLine and
    a.newLine == b.newLine and
    a.values == b.values

proc `==`*(a, b: DeepReviewHunkEntry): bool {.noSideEffect.} =
  a.oldStart == b.oldStart and
    a.oldCount == b.oldCount and
    a.newStart == b.newStart and
    a.newCount == b.newCount and
    a.lines == b.lines and
    a.expandedAbove == b.expandedAbove and
    a.expandedBelow == b.expandedBelow and
    a.canExpandAbove == b.canExpandAbove and
    a.canExpandBelow == b.canExpandBelow

proc `==`*(a, b: DeepReviewUnifiedFileEntry): bool {.noSideEffect.} =
  a.fileIndex == b.fileIndex and
    a.path == b.path and
    a.diffStatus == b.diffStatus and
    a.linesAdded == b.linesAdded and
    a.linesRemoved == b.linesRemoved and
    a.hunks == b.hunks

proc `==`*(a, b: DeepReviewCallNodeEntry): bool {.noSideEffect.} =
  a.name == b.name and
    a.executionCount == b.executionCount and
    a.depth == b.depth

const
  PointKindBreakpoint* = "breakpoint"
  PointKindTracepoint* = "tracepoint"
    ## `PointListEntry.kind`'s two values, spelled ONCE. They are
    ## `project_definitions.PointKind`'s own strings (`$pkBreakpoint`,
    ## `$pkTracepoint`), which is what the definition-side producer writes;
    ## the engine-sweep producer wrote `"pkTracepoint"` — the enum member's
    ## NAME — until 2026-09-23, so a consumer filtering on the kind saw two
    ## spellings of one thing.
