## viewmodel/session_vm.nim
##
## SessionViewModel — top-level container that owns the shared
## ReplayDataStore and all panel ViewModels for a single replay session.
##
## The factory `createSessionVM` takes a BackendService (which may be
## backed by a real DapApi or a mock) and constructs the shared
## ReplayDataStore wired to that backend.
##
## This ensures that every panel sees the same reactive data and that
## commands sent through the store reach the real backend.
##
## The session_vm does NOT own or replace the legacy event-bus code.
## The existing UI still reads from legacy data structures.  The
## default `createSessionVM` constructor stays passive during startup:
## constructing it must not emit backend requests or mount any panel DOM.
##
## App-level owners that need a complete ViewModel graph call
## `initializePanelViewModels` explicitly after their backend and
## lifecycle wiring is ready.
##
## M29 §5.3 extends this module with multi-process state:
##  - `ProcessTreeEntry` / `ProcessTreeVM` mirror the
##    `ct/listProcesses` wire shape (per-recording row metadata).
##  - `SessionViewModel.activeProcessRecordingId` + `stateVMs`
##    scope per-recording `StateVM` instances so each recording
##    maintains its own per-step variable / watch / expansion
##    state (the per-process scoping test).
##  - `crossProcessSpans` is a derived `Memo` over
##    `OriginChainVM.activeChain.crossProcessSpans` so the Origin
##    Chain side panel renders per-process breadcrumb chips without
##    extra round-trips.
##  - `onSwitchProcess` rotates the active recording (and the
##    `stateVM` alias) and invokes the optional `onSwitchProcessProc`
##    host bridge that owns the actual `ct/goto-ticks` dispatch.

import std/[json, options, tables]

import isonim/core/[signals, computation, owner]
import isonim/viewmodel  # for ViewModel.dispose
import backend/backend_service
import collab/[projection, runtime_role, session_core]
import store/replay_data_store
import viewmodels/visual_replay_panes_vm
import viewmodels/[
  state_vm,
  calltrace_vm,
  event_log_vm,
  flow_vm,
  editor_vm,
  extensions_page_vm,
  timeline_vm,
  debug_controls_vm,
  search_vm,
  search_results_vm,
  point_list_vm,
  scratchpad_vm,
  shell_vm,
  filesystem_vm,
  origin_chain_vm,
  origin_chain_bridges,
  origin_chain_types,
  terminal_output_vm,
  build_vm,
  errors_vm,
  no_source_vm,
  step_list_vm,
  repl_vm,
  low_level_code_vm,
  macro_expansion_vm,
  generated_code_vm,
  request_panel_vm,
  trace_log_vm,
  command_palette_vm,
  sequence_diagram_vm,
]

type
  ProcessTreeEntry* = object
    ## M29 §5.3 — one row in the multi-process session sidebar.
    ## Mirrors the wire shape produced by `ct/listProcesses`
    ## (`src/db-backend/src/dap_server.rs::build_ct_list_processes_response`).
    ## `recordingId` is the stable per-recording handle the rest of
    ## the ViewModel uses to scope state.
    recordingId*: string
    role*: string
    displayName*: string
    defaultThreadPrefix*: string
    threadCount*: uint32
    threadIds*: seq[int]
      ## Composed (`slot << 24 | inner`) DAP thread ids owned by this
      ## recording, in the order the backend reports them. This is the
      ## only handle the renderer has for routing a request to this
      ## recording: `dap_server.rs::handle_request_via_session` picks
      ## the serving trace from a request's `threadId` and nothing
      ## else. Empty only when the backend predates the field.

  ProcessTreeVM* = ref object of ViewModel
    ## Reactive holder for the multi-process tree (M29 §5.3). Owns
    ## the list of recordings; the active selection lives directly
    ## on `SessionViewModel.activeProcessRecordingId` so panes can
    ## subscribe to either independently.
    entries*: Signal[seq[ProcessTreeEntry]]

  SessionViewModel* = ref object
    ## Holds all ViewModel layer objects for a single replay session.
    ## Created once per session and shared across all panels.
    store*: ReplayDataStore
    backend*: BackendService
    collabCore*: CollaborativeSessionCore
    runtimeRole*: ViewModelRuntimeRole
    stateVM*: StateVM
      ## Single-process compatibility alias — points at the
      ## currently-active recording's per-recording StateVM. Pre-M29
      ## call sites that read `session.stateVM` continue to work; the
      ## alias is rotated by `onSwitchProcess`.
    calltraceVM*: CalltraceVM
    eventLogVM*: EventLogVM
    httpChronologyVM*: EventLogVM
      ## Lean `HTTP Requests` preset (`cpHttpRequests`) over the shared Chronology VM.
    typedChronologyVMs*: OrderedTable[string, EventLogVM]
      ## One lean Chronology VM for each typed table this program registered
      ## (`registerChronologyTable`), by the preset's name. Empty in a program
      ## that registered none.
    sequenceDiagramVM*: SequenceDiagramVM
      ## Strictly backend-windowed multi-process Sequence Diagram VM.
    flowVM*: FlowVM
    editorVM*: EditorVM
    extensionsPageVM*: ExtensionsPageVM
      ## Headless VM for the Extensions virtual page tab opened inside the
      ## main editor area (`ct-virtual://extensions`).
    timelineVM*: TimelineVM
    debugControlsVM*: DebugControlsVM
    debugCommands*: DebugCommands
      ## What the toolbar's actions do on this host, set by the host BEFORE
      ## `initializePanelViewModels` builds `debugControlsVM` with it (D6: no
      ## callback is assigned onto a VM afterwards). Left unset, the VM gets
      ## `defaultDebugCommands` over the session's backend.
    searchVM*: SearchVM
    searchResultsVM*: SearchResultsVM
      ## PLAT-57. The Find in Files pane's ViewModel on the native
      ## front-ends (`headless_app.paneViewModel(paneSearch)`); its searches
      ## run in the host's loop through `host/find_in_files`. The desktop
      ## keeps its own instance in `ui/search_results.nim`.
    pointListVM*: PointListVM
    scratchpadVM*: ScratchpadVM
    shellVM*: ShellVM
    fileTreeVM*: FilesystemVM
      ## PLAT-41. The REPLAY session's file tree: the recording's own source
      ## folders, as the desktop's Files pane shows them in replay — never the
      ## working tree, which an edit-mode session owns. Filled by the native
      ## hosts' `loadRecordingPanes` from the trace's `paths.json`.
    terminalOutputVM*: TerminalOutputVM
      ## PLAT-52. The Terminal Output pane's ViewModel — the recorded
      ## program's output as lines and as a screen. Filled by the native
      ## hosts' `loadRecordingPanes` (`ct/load-terminal`); the desktop keeps
      ## its own instance in `ui/terminal_output.nim`.
    buildVM*: BuildVM
    errorsVM*: ErrorsVM
    noSourceVM*: NoSourceVM
    stepListVM*: StepListVM
    replVM*: ReplVM
    lowLevelCodeVM*: LowLevelCodeVM
    macroExpansionVM*: MacroExpansionVM
      ## Toggle Macro Expansion's open expansions (Editor-Hosted-Front-Ends
      ## §E15), which the Macro Expansion pane draws.
    generatedCodeVM*: GeneratedCodeVM
      ## The Generated Code Listing operation's state (Generated-Code-Listing
      ## §7), for the listing the Low Level Code pane shows — the session's,
      ## so every host reaches it (`generated_code_presenter`).
    visualReplay*: VisualReplayPanesVM
      ## PLAT-59: the Visual Replay panes (Video Player, Pixel History, Shader
      ## Debug) over their player — nil until a native host's producer
      ## (`host/native_visual_replay_host`) finds graphics in the recording
      ## and attaches them. Not built by `initializePanelViewModels`: the
      ## panes' client is the player's, not the session's store.
    requestPanelVM*: RequestPanelVM
    traceLogVM*: TraceLogVM
    commandPaletteVM*: CommandPaletteVM
      ## The remaining panes' ViewModels, built with the others by
      ## `initializePanelViewModels` so every front-end reads one instance
      ## per session. None sends anything on construction. Not here: the
      ## visual-replay panes (frame viewer, pixel history, shader debugger,
      ## video player), built over their producer's `VisualReplayClient`
      ## rather than the session's store; and the agent activity and agent
      ## workspace panes, which keep one ViewModel per pane instance.
    originChainVM*: OriginChainVM
      ## Optional Value Origin Tracking VM. The host attaches it via
      ## `attachOriginChainVM` so the derived `crossProcessSpans`
      ## memo (M29 §5.3) sees the chain. Left nil in tests that
      ## don't exercise the cross-process surface.

    # -- M29 multi-process state (§5.3) ----------------------------------
    processTree*: ProcessTreeVM
      ## Sidebar list of recordings + thread metadata.
    activeProcessRecordingId*: Signal[string]
      ## Currently-active recording id. Empty string until the first
      ## `ct/listProcesses` reply lands or `setProcessTree` is called
      ## explicitly (tests).
    stateVMs*: Table[string, StateVM]
      ## Per-recording StateVM table — each entry owns independent
      ## `expandedPaths` / `selectedPath` / history signals so switching the
      ## active process does not corrupt the inactive recording's per-step
      ## view. The watch list is NOT per recording: every entry shares the
      ## session's (Variable-State-Pane.md § Decisions, 2026-10-24).
    crossProcessSpans*: Memo[seq[CrossProcessSpan]]
      ## Derived view of
      ## `originChainVM.activeChain.crossProcessSpans` (§5.3). Empty
      ## seq when no chain is active or the chain is single-process.
    onSwitchProcessProc*: proc(recordingId: string)
      ## Optional host bridge. The renderer installs this to wire
      ## the `ct/goto-ticks` switch into the existing replay-session
      ## pipeline (mirrors `EventLogVM.jumpToCounterpart`).
    skipRunToEntryOnSwitch*: bool
      ## True while `onSwitchProcess(..., runToEntry = false)` is executing
      ## so a correlation-chip jump can re-route DAP without firing a
      ## redundant `ct/run-to-entry` ahead of its `ct/goto-ticks`.

    # -- Bidirectional timeline synced scrolling (Sequence Diagram <-> Event Log)
    syncScrollTimeline*: Signal[bool]
      ## This person's own setting (not the session's) for synchronized
      ## chronological scrolling between Sequence Diagram and Event Log panes.
    syncScrollGuard: bool
      ## Re-entrancy guard preventing bidirectional scroll feedback loops.
    syncScrollWired: bool
      ## Idempotency latch for `wireTimelineScrollSync`.

proc createProcessTreeVM*(): ProcessTreeVM =
  ## Construct an empty ProcessTreeVM owned by its own reactive root
  ## so the host can dispose it via `vm.dispose()`. Per M29 §5.3 the
  ## tree starts empty; rows arrive from the first
  ## `ct/listProcesses` reply.
  withViewModel proc(dispose: proc()): ProcessTreeVM =
    ProcessTreeVM(
      entries: createSignal(newSeq[ProcessTreeEntry]()),
      disposeProc: dispose,
    )

proc createSessionVM*(backend: BackendService;
                      runtimeRole = vrrStandalone): SessionViewModel =
  ## Create the shared ViewModel store for a replay session.
  ##
  ## The BackendService is typically created via `newRealBackendService`
  ## (from real_backend.nim) with adapter procs that bridge to DapApi.
  ## In tests, a MockBackendService can be passed instead.
  ##
  ## All panel VMs created later share the same ReplayDataStore, so a
  ## debugger position change propagates to every panel's reactive
  ## pipeline without running panel effects before middleware wiring is
  ## complete.
  let store = createReplayDataStore(backend)
  let core = createCollaborativeSessionCore(
    sessionId = "local-session-" & $store.storeId,
    localPrincipalId = "local-user",
    localActorId = "local-actor-" & $store.storeId,
    localReplicaId = "local-replica-" & $store.storeId,
    backendOwnerId = "local-user",
  )

  # M29 §5.3 — pre-build the empty multi-process containers so
  # callers that never extend to multi-process still see well-typed
  # signals. The reactive primitives live in their own VM root so
  # disposal is centralised in `SessionViewModel.dispose`.
  let tree = createProcessTreeVM()
  let activeRecording = createSignal("")
  let syncScrollTimeline = createSignal(true)
  let session = SessionViewModel(
    store: store,
    backend: backend,
    collabCore: core,
    runtimeRole: runtimeRole,
    processTree: tree,
    activeProcessRecordingId: activeRecording,
    stateVMs: initTable[string, StateVM](),
    syncScrollTimeline: syncScrollTimeline,
  )
  # `crossProcessSpans` reads through `session.originChainVM` at
  # compute time. Wiring the OriginChainVM later is a one-line
  # `attachOriginChainVM` assignment.
  session.crossProcessSpans =
    createMemo[seq[CrossProcessSpan]] proc(): seq[CrossProcessSpan] =
      if session.originChainVM.isNil:
        return newSeq[CrossProcessSpan]()
      let chain = session.originChainVM.activeChain.val
      if chain.isNone:
        return newSeq[CrossProcessSpan]()
      chain.get.crossProcessSpans
  session

proc setSyncScrollTimeline*(session: SessionViewModel; enabled: bool) =
  ## Enable or disable bidirectional chronological scroll synchronization
  ## between Sequence Diagram and Event Log.
  if session.isNil or session.syncScrollTimeline.isNil:
    return
  session.syncScrollTimeline.val = enabled

proc toggleSyncScrollTimeline*(session: SessionViewModel) =
  if session.isNil or session.syncScrollTimeline.isNil:
    return
  session.syncScrollTimeline.val = not session.syncScrollTimeline.val

proc onSwitchProcess*(session: SessionViewModel; recordingId: string;
                      runToEntry: bool = true)

proc syncCalltraceProcessPicker*(session: SessionViewModel) =
  ## Project `session.processTree` and `session.activeProcessRecordingId` into
  ## `session.calltraceVM` so the Call Trace panel header's Process Picker stays
  ## in lockstep across all surfaces.
  if session.isNil or session.calltraceVM.isNil or session.processTree.isNil:
    return
  var pickerEntries = newSeq[CalltraceProcessEntry]()
  for e in session.processTree.entries.val:
    pickerEntries.add(CalltraceProcessEntry(
      recordingId: e.recordingId,
      role: e.role,
      displayName: e.displayName,
      language: inferProcessLanguage(e.role, e.displayName),
      threadCount: int(e.threadCount),
    ))
  session.calltraceVM.setProcessList(
    pickerEntries,
    activeId = session.activeProcessRecordingId.val,
  )
  if session.calltraceVM.onSwitchProcessProc.isNil:
    let s = session
    session.calltraceVM.onSwitchProcessProc = proc(recordingId: string) =
      s.onSwitchProcess(recordingId)

proc wireTimelineScrollSync*(session: SessionViewModel) =
  ## Connect `session.sequenceDiagramVM` <-> `session.eventLogVM` for
  ## loop-guarded bidirectional chronological scroll synchronization.
  if session.isNil or session.syncScrollWired:
    return
  if session.sequenceDiagramVM.isNil or session.eventLogVM.isNil:
    return
  session.syncScrollWired = true
  let s = session
  let seqVm = session.sequenceDiagramVM
  let evVm = session.eventLogVM

  # Share the session's `syncScrollTimeline` signal across both panes so
  # toggling in either toolbar updates both immediately.
  seqVm.syncScrollEnabled = session.syncScrollTimeline
  evVm.syncScrollEnabled = session.syncScrollTimeline
  seqVm.syncScrollAvailable.val = true
  evVm.syncScrollAvailable.val = true

  seqVm.onToggleSyncScrollProc = proc() =
    s.toggleSyncScrollTimeline()
  evVm.onToggleSyncScrollProc = proc() =
    s.toggleSyncScrollTimeline()

  # Sequence Diagram scrolled -> align Event Log without loop feedback.
  seqVm.onVisibleAnchorChangedProc = proc(anchor: SequenceVisibleAnchor) =
    if s.syncScrollGuard or not s.syncScrollTimeline.val:
      return
    s.syncScrollGuard = true
    try:
      if anchor.tick >= 0:
        discard evVm.scrollToChronologicalAnchor(uint64(anchor.tick))
    finally:
      s.syncScrollGuard = false

  # Event Log scrolled -> align Sequence Diagram without loop feedback.
  evVm.onVisibleAnchorChangedProc = proc(anchor: EventLogVisibleAnchor) =
    if s.syncScrollGuard or not s.syncScrollTimeline.val:
      return
    s.syncScrollGuard = true
    try:
      seqVm.scrollToChronologicalPoint(
        tick = int64(anchor.tick),
        processId = anchor.processName,
      )
    finally:
      s.syncScrollGuard = false

proc initializePanelViewModels*(session: SessionViewModel) =
  ## Create the standard panel ViewModels for a SessionViewModel.
  ##
  ## This is intentionally separate from `createSessionVM`: several panel
  ## VMs own reactive effects that may issue backend requests, so the
  ## production startup sequence must opt in only after middleware and bridge
  ## callbacks are ready. Headless app tests use this proc to instantiate the
  ## same app-level ViewModel graph without involving DOM or legacy modules.
  if session.isNil or session.store.isNil:
    return

  if session.stateVM.isNil:
    session.stateVM = createStateVM(
      session.store, session.collabCore, session.runtimeRole)
    installStateProjection(session.collabCore, session.stateVM)
  if session.calltraceVM.isNil:
    session.calltraceVM = createCalltraceVM(
      session.store, session.collabCore, session.runtimeRole)
    installCalltraceProjection(session.collabCore, session.calltraceVM)
  if session.eventLogVM.isNil:
    session.eventLogVM = createEventLogVM(session.store)
  if session.httpChronologyVM.isNil:
    session.httpChronologyVM = createHttpRequestsChronologyVM(session.store)
  for table in chronologyTables():
    if $table.preset notin session.typedChronologyVMs:
      session.typedChronologyVMs[$table.preset] = createChronologyVM(
        session.store, preset = table.preset, initialImportance = ifAll)
  if session.sequenceDiagramVM.isNil:
    session.sequenceDiagramVM = createSequenceDiagramVM(session.store)
  if session.flowVM.isNil:
    session.flowVM = createFlowVM(session.store)
  if session.editorVM.isNil:
    session.editorVM = createEditorVM(session.store)
  if session.timelineVM.isNil:
    session.timelineVM = createTimelineVM(session.store)
  if session.debugControlsVM.isNil:
    # WITH NO OWNER: the toolbar's ViewModel lives as long as the session,
    # not as long as whatever owner is current here. Created under an owner
    # it does not outlive (a pane's root), its memos would end with that
    # owner and `topbarSurface` would stop following `toolbarMode`
    # (`mountTopbar`). So whoever ends the session ends it explicitly:
    # `dispose` below, and `MirrorSession.dispose`, whose root ends the
    # other panel ViewModels.
    runWithOwner(nil, proc() =
      session.debugControlsVM = createDebugControlsVM(session.store,
        if session.debugCommands.step.isNil:
          defaultDebugCommands(session.store)
        else:
          session.debugCommands))
  if session.searchVM.isNil:
    session.searchVM = createSearchVM(session.store)
  if session.searchResultsVM.isNil:
    session.searchResultsVM = createSearchResultsVM(session.store)
  if session.pointListVM.isNil:
    session.pointListVM = createPointListVM(session.store)
  if session.scratchpadVM.isNil:
    session.scratchpadVM = createScratchpadVM(session.store)
  if session.shellVM.isNil:
    session.shellVM = createShellVM(session.store)
  if session.fileTreeVM.isNil:
    session.fileTreeVM = createFilesystemVM(session.store)
  if session.terminalOutputVM.isNil:
    session.terminalOutputVM = createTerminalOutputVM(session.store)
  if session.buildVM.isNil:
    session.buildVM = createBuildVM(session.store)
  if session.errorsVM.isNil:
    session.errorsVM = createErrorsVM(session.store)
  if session.noSourceVM.isNil:
    session.noSourceVM = createNoSourceVM(session.store)
  if session.stepListVM.isNil:
    session.stepListVM = createStepListVM(session.store)
  if session.replVM.isNil:
    session.replVM = createReplVM(session.store)
  if session.lowLevelCodeVM.isNil:
    session.lowLevelCodeVM = createLowLevelCodeVM(session.store)
  if session.macroExpansionVM.isNil:
    session.macroExpansionVM = createMacroExpansionVM(session.store)
  if session.generatedCodeVM.isNil:
    session.generatedCodeVM = createGeneratedCodeVM()
  if session.requestPanelVM.isNil:
    session.requestPanelVM = createRequestPanelVM(session.store)
  if session.traceLogVM.isNil:
    session.traceLogVM = createTraceLogVM(session.store)
  if session.commandPaletteVM.isNil:
    session.commandPaletteVM = createCommandPaletteVM(session.store)
  if session.extensionsPageVM.isNil:
    session.extensionsPageVM = createExtensionsPageVM(session.editorVM)
  session.syncCalltraceProcessPicker()
  session.wireTimelineScrollSync()

# ---------------------------------------------------------------------------
# M29 §5.3 — multi-process session management
# ---------------------------------------------------------------------------

proc wireOriginBridgesOf(session: SessionViewModel; vm: StateVM) =
  ## Give `vm`, one of the session's per-recording StateVMs, the session's
  ## value-origin bridges (`origin_chain_bridges.wireOriginChainBridges`),
  ## when the session has an OriginChainVM and `vm` has none yet.
  ##
  ## After a process switch (`onSwitchProcess`) `session.stateVM` is the
  ## switched-to recording's VM, and the hosts reach the origin through it:
  ## the WebAssembly core's "Show in side panel" arrives at the page as
  ## `session.stateVM.onShowOriginProc` (`ui/panel_host`). A per-recording VM
  ## built without the bridges left that proc nil, so after switching to a
  ## second recording the side panel never opened. One OriginChainVM serves
  ## them all: it asks through the session's store, which routes each
  ## request to the active recording.
  if session.originChainVM.isNil or vm.isNil or
      not vm.onShowOriginProc.isNil:
    return
  let s = session
  wireOriginChainBridges(vm, session.originChainVM,
    proc(): ScratchpadVM = s.scratchpadVM)

proc ensureStateVM*(session: SessionViewModel;
                    recordingId: string): StateVM =
  ## Return the per-recording StateVM, creating it lazily on first
  ## access. Each recording owns an independent set of signals so
  ## switching the active process does not corrupt the inactive
  ## recording's per-step view.
  ##
  ## THE WATCH LIST IS THE SESSION'S (Variable-State-Pane.md § Decisions,
  ## 2026-10-24): every per-recording VM shares the session's primary StateVM's
  ## `watchExpressions` / `watchOrigins` signals and edits them through it
  ## (`watchOwner`), so a watch survives a process switch and remembers the
  ## recording it was added in.
  ##
  ## Note: per-recording StateVMs are built WITHOUT a CollaborativeSessionCore
  ## reference — `toggleExpand` / `addWatch` go through
  ## `collabCore.dispatchLocalViewOp` (a single shared CRDT document
  ## state) which would otherwise mirror every mutation across every
  ## recording's VM via the same `statePane.*` slot. Local signal
  ## writes give the per-recording isolation guarantee the spec §5.3
  ## demands. The active-recording's StateVM (rotated by
  ## `onSwitchProcess`) is the one the collab projection bridge
  ## targets via the legacy single-VM path — out of scope for M29's
  ## ship-core deliverable, in scope for the collab follow-on. The one
  ## exception is the recording the first `setProcessTree` selects: it is
  ## given the session's existing `stateVM`, collaboration core and all,
  ## because that is the VM the host already shows (see `setProcessTree`).
  if session.stateVMs.hasKey(recordingId):
    return session.stateVMs[recordingId]
  # The owner is the session's StateVM; before it has one (a process tree
  # seeded without `initializePanelViewModels`), the first per-recording VM.
  var anchor = session.stateVM
  if anchor.isNil:
    for existing in session.stateVMs.values:
      anchor = existing
      break
  let owner =
    if anchor.isNil: nil
    elif anchor.watchOwner.isNil: anchor
    else: anchor.watchOwner
  let vm = createStateVM(session.store, nil, session.runtimeRole,
                         watchOwner = owner, recordingId = recordingId)
  session.stateVMs[recordingId] = vm
  session.wireOriginBridgesOf(vm)
  vm

proc setProcessTree*(session: SessionViewModel;
                     entries: openArray[ProcessTreeEntry]) =
  ## Replace the process tree wholesale. Eagerly materialises a
  ## per-recording StateVM for every entry so a subsequent
  ## `onSwitchProcess` finds the VM ready (no race with the first
  ## panel render). When the active recording is empty (first reply)
  ## the first entry is selected automatically.
  ##
  ## THE FIRST REPLY NAMES THE STATEVM THE SESSION ALREADY HAS. The engine
  ## sends `ct/listProcesses` on every launch, a single-trace one included
  ## (`dap_server.rs::dispatch_session_load_event`), so in an ordinary session
  ## this runs once, after `initializePanelViewModels` built `stateVM` and the
  ## host bound its views, its watch input and the collaboration projection to
  ## it. That VM is the recording being viewed, and it is registered as the
  ## entry about to be selected rather than replaced by a fresh one. Replacing
  ## it left two StateVMs: the one the user edits, and the one the stop loader
  ## reads the watch list from (`stop_loader.watchList`), which held none — so
  ## a move asked for no watches and emptied the Watches tab, and only a watch
  ## edit on a VM still subscribed asked with the list again (#855).
  if session.activeProcessRecordingId.val.len == 0 and entries.len > 0 and
     not session.stateVM.isNil and
     not session.stateVMs.hasKey(entries[0].recordingId):
    var registered = false
    for vm in session.stateVMs.values:
      if vm == session.stateVM:
        registered = true
        break
    if not registered:
      session.stateVMs[entries[0].recordingId] = session.stateVM
      session.stateVM.recordingId = entries[0].recordingId
  var seqEntries = newSeq[ProcessTreeEntry](entries.len)
  for i, e in entries:
    seqEntries[i] = e
    discard session.ensureStateVM(e.recordingId)
  session.processTree.entries.val = seqEntries
  if session.activeProcessRecordingId.val.len == 0 and seqEntries.len > 0:
    let first = seqEntries[0].recordingId
    session.activeProcessRecordingId.val = first
    if session.stateVMs.hasKey(first):
      session.stateVM = session.stateVMs[first]
  session.syncCalltraceProcessPicker()

proc applyListProcessesResponse*(session: SessionViewModel;
                                 body: JsonNode) =
  ## Decode a `ct/listProcesses` response body (the JSON shape
  ## emitted by `build_ct_list_processes_response` on the db-backend)
  ## and populate the process tree. Tolerates wire drift by skipping
  ## entries with a missing `recordingId`.
  if body.isNil or body.kind != JObject:
    return
  let processes = body{"processes"}
  if processes.isNil or processes.kind != JArray:
    return
  var entries = newSeq[ProcessTreeEntry]()
  for n in processes:
    if n.kind != JObject:
      continue
    let recordingId = n{"recordingId"}.getStr("")
    if recordingId.len == 0:
      continue
    var threadIds = newSeq[int]()
    let rawThreadIds = n{"threadIds"}
    if not rawThreadIds.isNil and rawThreadIds.kind == JArray:
      for t in rawThreadIds:
        if t.kind == JInt:
          threadIds.add(int(t.getBiggestInt(0)))
    entries.add(ProcessTreeEntry(
      recordingId: recordingId,
      role: n{"role"}.getStr(""),
      displayName: n{"displayName"}.getStr(""),
      defaultThreadPrefix: n{"defaultThreadPrefix"}.getStr(""),
      threadCount: uint32(n{"threadCount"}.getInt(0)),
      threadIds: threadIds,
    ))
  session.setProcessTree(entries)

proc entryForRecording*(session: SessionViewModel;
                        recordingId: string): Option[ProcessTreeEntry] =
  ## Look up a process-tree row by recording id. Returns `none` when
  ## the tree has not been populated yet or the id is unknown, so
  ## callers can degrade gracefully rather than index out of range.
  if session.isNil or session.processTree.isNil:
    return none(ProcessTreeEntry)
  for entry in session.processTree.entries.val:
    if entry.recordingId == recordingId:
      return some(entry)
  none(ProcessTreeEntry)

proc routingThreadId*(entry: ProcessTreeEntry): int =
  ## The composed DAP thread id requests must carry to be served by
  ## `entry`'s recording. Uses the first thread the backend reported;
  ## `0` (meaning "leave routing at its default") when the backend
  ## reported none.
  if entry.threadIds.len == 0:
    return 0
  entry.threadIds[0]

proc onSwitchProcess*(session: SessionViewModel; recordingId: string;
                      runToEntry: bool = true) =
  ## Switch the active recording to `recordingId`. No-op when the
  ## recording is already active so a redundant click does not fire
  ## the host bridge twice.
  ##
  ## Side effects (per M29 §5.3):
  ##   1. `activeProcessRecordingId` flips (signal fan-out
  ##      re-renders dependent panes),
  ##   2. the `stateVM` alias rotates so legacy call sites that
  ##      read `session.stateVM.*` see the right per-step state,
  ##   3. the optional `onSwitchProcessProc` host bridge fires so
  ##      the renderer can re-route DAP requests (and optionally
  ##      dispatch `ct/run-to-entry` when `runToEntry` is true).
  if recordingId.len == 0:
    return
  if session.activeProcessRecordingId.val == recordingId:
    return
  let vm = session.ensureStateVM(recordingId)
  session.activeProcessRecordingId.val = recordingId
  session.stateVM = vm
  if not session.calltraceVM.isNil:
    session.calltraceVM.setActiveProcess(recordingId)
  let prevSkip = session.skipRunToEntryOnSwitch
  session.skipRunToEntryOnSwitch = not runToEntry
  try:
    if not session.onSwitchProcessProc.isNil:
      session.onSwitchProcessProc(recordingId)
  finally:
    session.skipRunToEntryOnSwitch = prevSkip

proc activeStateVM*(session: SessionViewModel): StateVM =
  ## Convenience read accessor for the StateVM bound to the
  ## currently-active recording. Falls back to the legacy `stateVM`
  ## handle when no per-recording VM has been registered yet, so
  ## single-process call sites keep working unchanged.
  let id = session.activeProcessRecordingId.val
  if id.len > 0 and session.stateVMs.hasKey(id):
    return session.stateVMs[id]
  session.stateVM

proc attachOriginChainVM*(session: SessionViewModel;
                         originVM: OriginChainVM) =
  ## Bind the OriginChainVM whose `activeChain` powers the derived
  ## `crossProcessSpans` memo. The memo is rebuilt at attach time so
  ## the underlying `Signal[Option[OriginChain]]` registers as a
  ## reactive dependency (a Memo built before the OriginChainVM
  ## existed would have observed no signals and would not recompute
  ## when `activeChain` later changed).
  session.originChainVM = originVM
  for vm in session.stateVMs.values:
    session.wireOriginBridgesOf(vm)
  session.crossProcessSpans =
    createMemo[seq[CrossProcessSpan]] proc(): seq[CrossProcessSpan] =
      let chain = originVM.activeChain.val
      if chain.isNone:
        return newSeq[CrossProcessSpan]()
      chain.get.crossProcessSpans
  # M29 §14.8 — install the chain-panel → SessionVM breadcrumb-chip
  # bridge so clicking a chip rotates the active recording (and the
  # `stateVM` alias + the host `ct/goto-ticks` bridge) atomically.
  # Preserve any bridge a caller installed explicitly first.
  if originVM.onSwitchProcessProc.isNil:
    originVM.onSwitchProcessProc = proc(recordingId: string) =
      session.onSwitchProcess(recordingId)

proc dispose*(session: SessionViewModel; disconnectBackend: bool = true) =
  ## Tear down all reactive roots.  Call this when the replay session
  ## ends to free signal graph resources.
  ##
  ## Each ViewModel's dispose proc cleans up its own reactive root.
  ## The store's dispose is called last since VMs hold references to it.
  ##
  ## `disconnectBackend = false` is for a host that owns the transport's
  ## lifetime itself, and it has to be threaded all the way down here rather
  ## than handled one layer up.  `sdk.DebuggerSession.dispose` accepts the
  ## same flag and documents that it exists so the native harness does not
  ## close its `replay-server` pipe twice — but until this parameter existed
  ## that promise was false: `DebuggerSession.dispose` called
  ## `AppViewModel.dispose`, which called this proc, which disconnected
  ## unconditionally before the flag was ever consulted.  So
  ## `HeadlessDebugSession.close`, whose whole comment is about avoiding a
  ## double `DapStdioBackend.close`, performed exactly that double close.
  ## The default stays `true` so every existing call site keeps the
  ## behaviour it was written against.
  # Dispose per-recording StateVMs first. The legacy `stateVM` alias
  # always points at one of the entries in this table once
  # `setProcessTree` / `onSwitchProcess` has run; only fall back to
  # the alias when no per-recording VM has been registered.
  var aliasDisposed = false
  for id, vm in session.stateVMs.pairs:
    if vm.isNil:
      continue
    if vm == session.stateVM:
      aliasDisposed = true
    vm.dispose()
  if not session.stateVM.isNil and not aliasDisposed:
    session.stateVM.dispose()
  if not session.calltraceVM.isNil:
    session.calltraceVM.dispose()
  if not session.eventLogVM.isNil:
    session.eventLogVM.dispose()
  if not session.httpChronologyVM.isNil:
    session.httpChronologyVM.dispose()
  for typedVM in session.typedChronologyVMs.values:
    typedVM.dispose()
  if not session.sequenceDiagramVM.isNil:
    session.sequenceDiagramVM.dispose()
  if not session.flowVM.isNil:
    session.flowVM.dispose()
  if not session.editorVM.isNil:
    session.editorVM.dispose()
  if not session.timelineVM.isNil:
    session.timelineVM.dispose()
  if not session.debugControlsVM.isNil:
    session.debugControlsVM.dispose()
  if not session.searchVM.isNil:
    session.searchVM.dispose()
  if not session.searchResultsVM.isNil:
    session.searchResultsVM.dispose()
  if not session.pointListVM.isNil:
    session.pointListVM.dispose()
  if not session.scratchpadVM.isNil:
    session.scratchpadVM.dispose()
  if not session.shellVM.isNil:
    session.shellVM.dispose()
  if not session.fileTreeVM.isNil:
    session.fileTreeVM.dispose()
  if not session.terminalOutputVM.isNil:
    session.terminalOutputVM.dispose()
  if not session.buildVM.isNil:
    session.buildVM.dispose()
  if not session.errorsVM.isNil:
    session.errorsVM.dispose()
  if not session.noSourceVM.isNil:
    session.noSourceVM.dispose()
  if not session.stepListVM.isNil:
    session.stepListVM.dispose()
  if not session.replVM.isNil:
    session.replVM.dispose()
  if not session.lowLevelCodeVM.isNil:
    session.lowLevelCodeVM.dispose()
  if not session.macroExpansionVM.isNil:
    session.macroExpansionVM.dispose()
  if not session.generatedCodeVM.isNil:
    session.generatedCodeVM.dispose()
  if not session.requestPanelVM.isNil:
    session.requestPanelVM.dispose()
  if not session.traceLogVM.isNil:
    session.traceLogVM.dispose()
  if not session.commandPaletteVM.isNil:
    session.commandPaletteVM.dispose()
  if not session.extensionsPageVM.isNil:
    session.extensionsPageVM.dispose()
  if not session.processTree.isNil:
    session.processTree.dispose()
  if not session.store.isNil:
    session.store.dispose()
  if disconnectBackend and not session.backend.isNil:
    session.backend.disconnect()
