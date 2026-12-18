## LAYER RULE — `src/frontend/tui/host/` is the NATIVE HOST half of the TUI,
## and it is the ONLY part of the TUI outside the Embed SDK facade.
## See `host/native_host.nim`'s header for the full rule, and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that keeps
## `app/` on the other side of it.
##
## host/tui_session.nim — CTUI-11. A live debugging session behind the panes.
##
## ## Why this exists at all, and why it is here
##
## Every pane in this front-end is a pure function of a MODEL, and every model
## has a binding under `app/` that builds it out of a ViewModel: CTUI-5's
## `sourcePaneModelFor`, CTUI-6's `callStackModelFor`, CTUI-7's
## `variablesModelFor` and CTUI-8's `eventLogModelFor`.
## Until this milestone every one of those was called only from a test, because
## `main.nim` had no loop to call them in. This module is the thing that calls
## them on a real stop, and it is in `host/` for one reason: it owns a
## `HeadlessDebugSession`, which spawns `replay-server` and which the Embed SDK
## facade deliberately withholds from `app/`.
##
## ## THE PUMP, AND THE DEFECT IT IS WRITTEN AGAINST
##
## `app/runtime.handleToken` SENDS a navigation command through CTUI-10's
## dispatcher and answers `awaitsMove`. It cannot wait for the result:
## `ct/complete-move` arrives as an EVENT, the blocking read for it is
## `DapStdioBackend.waitForEvent`, and that is on this side of the facade.
##
## CTUI-5 measured what happens when nothing pumps it, and recorded it as a
## property of the headless host rather than of its own suite: the step is sent,
## the engine really moves, and every pane goes on reporting the old position
## for the rest of the session. `pumpMove` is what closes that, and
## `refresh` is what re-reads every pane afterwards.
##
## ## Everything here is read at the stop, and nothing is retained
##
## `refresh` rebuilds all five models from scratch on every move. That is the
## bindings' own contract — "everything is read at call time and nothing is
## retained, so two stops are two values and the difference between them is
## exactly the difference on screen" — and it is what makes a repaint a function
## of the engine's state rather than of the order the user pressed keys in.

when defined(js):
  {.error: "src/frontend/tui/host is native-only: it spawns replay-server.".}

import std/[algorithm, json, os, sets, strutils, tables]
when defined(posix):
  from std/posix import TFdSet, FD_ZERO, FD_SET, Timeval, select, Time,
    Suseconds

import codetracer_embed
import headless_session
from backend/stdio_backend import sendDapRequestNoResponse, drainEvents,
  waitForEvent, isClosed, moveInFlight, moveLanded, moveCommand, outputFd,
  pollMove, takeLandedMove, awaitMove, hasQueuedEvent, requestRefusalText,
  abandonMove, deferredInFlight, takeAnsweredDeferred, awaitDeferred,
  stopAnswersOwed, dropStopAnswers, DapLaunchRefusedError
import backend/backend_service as backend_service_module

# QUALIFIED, and the qualification is load-bearing: `EventLogRow` is declared
# TWICE in this module's scope — `viewmodel/store/types.EventLogRow` is the
# store's neutral row, and `tui/app/views/event_log.EventLogRow` is a rendered
# row of the PANE (a `kind` + an index + an `EventRow`). Naming it bare
# compiles in the files that import only one of the two and fails as
# "ambiguous identifier" in the ones that import both, which is the shape a
# reader meets as a compile error several modules away from either declaration.
import ../../viewmodel/store/types as store_types
import ../../viewmodel/viewmodels/inline_value_timeline
from ../../../common/value_visualisers import MaxComputedSummaries

import viewmodels/filesystem_vm   # the replay file tree the Files pane lists
import viewmodels/generated_code_presenter   # Generated-Code-Listing §13.4
from viewmodels/nim_c_producer import isGeneratedNimC, NimCTargetId   # `<trace>/nimcache/`
from ../../viewmodel/store/stop_timeline import stopIdentityOf
import viewmodels/calltrace_vm    # CALLTRACE_BUFFER, the desktop's pre-fetch
import ../../viewmodel/pane_viewport   # HSF-V2: the pane's cells as a Viewport
import viewmodels/scratchpad_vm   # PLAT-50: the scratchpad pane
import viewmodels/search_results_vm   # PLAT-57: Find in Files
from ../../viewmodel/host/find_in_files import FindInFilesScope, pump
from std/unicode import runeLen
import ../../viewmodel/host/terminal_output_source   # PLAT-52
import ../app/call_stack_binding
import ../app/frame_viewer_binding
import ../app/syntax/condition_ast
import ../app/runtime
import ../app/views/search_results_pane   # PLAT-57
import ../app/views/agent_activity_pane   # PLAT-54
import ../app/views/requests_pane   # PLAT-58
import ../app/views/shell_session_pane   # PLAT-61
import ../../viewmodel/host/native_terminal_groups_host   # PLAT-61: the Shell pane's session
from ../../../common/shell_session import pid   # CTFEAT-M1: a tab's OS process
import ../../viewmodel/host/native_requests_host   # PLAT-58: the Requests pane's host
import ../../viewmodel/host/native_visual_replay_host   # PLAT-59: the Visual Replay producer
from isonim/core/async_compat import drainPlatformCallbacks
import ../app/views/low_level_code_pane   # PLAT-60
import ../app/views/macro_expansion_pane   # Editor-Hosted-Front-Ends §E15
import viewmodels/macro_expansion_vm   # §E15: the open macro expansions
import headless_app/low_level_menu   # PLAT-60: the row menu (K62)
import ../../viewmodel/host/native_agent_host   # PLAT-54: Agent Activity's host
from ../app/edit_binding import EditBuffer, moveCaretTo, caretLine, caretColumn   # the read-only document a result opens in
import ../app/source_binding
import ../app/timeline_binding
import ../app/variables_binding
import ../app/syntax/highlighter   # lexerContexts: the window's entry state
import ../../host/native_host
from ../../viewmodel/sdk/stop_loader import reload, spLowLevelCode
import ../../host/project_definitions_host   # the checkout's .codetracer/, per session
import ../../host/session_driver
import ./collab_ws_client

export native_host, collab_ws_client

const
  SourceOverscan* = 6
    ## How many lines beyond the viewport `SourceVM` holds. CTUI-5's own
    ## number, kept so the shipped front-end fetches the window its Tier-1
    ## suites measured.
  EndedSessionNote* =
    "the debugging session has ended; open a recording to debug again"
    ## M76: what an entry point answers once *Stop* ended the session.
  CalltraceLevels* = 400
    ## `stackTrace`'s `levels`. The same number CTUI-6's suites ask for, so a
    ## deep recursion is as visible here as it is there.

type
  TuiSession* = ref object
    ## One open trace, its ViewModels and its source provider.
    session*: HeadlessDebugSession
    source*: SourceVM
    calltrace*: CalltraceVM
    state*: StateVM
    timeline*: TimelineVM
    events*: EventLogVM
    controls*: DebugControlsVM
    origin*: OriginChainVM
    frames*: FrameViewerVM
      ## PLAT-51: the frame viewer's ViewModel, when a producer opened one —
      ## the Visual Replay panes' (`visual`), nil for a recording that
      ## carries no graphics. The overlay's scrubber asks it for frames
      ## (`pcFrameSeek`).
    visual*: NativeVisualReplay
      ## PLAT-59: the recording's player and the client the Visual Replay
      ## panes ask through (`viewmodel/host/native_visual_replay_host`); nil
      ## when the recording carries no graphics.
    provider*: SourceProvider
    valueTimeline*: ValueTimeline
      ## CTUI-7's step-to-step diff. Carried across stops, because a diff is by
      ## definition a fact about two of them.
    entryFile*: string
    bounds*: TimelineBounds
    callBoundaries*: seq[uint64]
    mutations*: seq[uint64]
    maxRRTicks*: uint64
    originNav*: ref OriginNavigator
    callTraceStack*: seq[string]
      ## PLAT-47. The call stack's frame names at the current stop, innermost
      ## first — what marks the current call in a section loaded later, when
      ## the reader scrolls (`pageCallTrace`).
    callTraceAsked*: bool
      ## PLAT-47. `learnExtent` asked the backend for the call trace. With no
      ## rows arrived, the calltrace pane then says the recording has none.
    files*: FileTreeModel
      ## PLAT-47. The recording's source tree, as the Files pane lists it —
      ## read ONCE, at open (`learnExtent`), off the session's `FilesystemVM`,
      ## which `loadRecordingPanes` filled with the same tree the desktop's
      ## Files pane renders. Until PLAT-47 only `--headless` filled the pane;
      ## the interactive terminal showed an empty FILES pane on every replay.
    lexerContexts*: LexerContextCache
      ## PLAT-47 B4. The highlighter's state at the start of every line of the
      ## files this session has fetched windows of, derived from the whole file
      ## the provider sliced (`SourceFetch.fileLines`) and handed to
      ## `SourceVM` with each window, so a window that opens inside a
      ## docstring is coloured as the desktop colours it.
    valueGate*: InlineValueGate
    followedStop*: tuple[tick: uint64; path: string; line: int]
      ## M73 (#840): the stop whose execution line the source window last
      ## FOLLOWED (`serveSourceWindow`). A refresh at the same stop — a
      ## breakpoint set, a search run, a resize settled — serves the window
      ## where the user scrolled it instead of snapping it back to the
      ## pointer: following the pointer is what a STOP does (Monaco reveals
      ## the line on `ct/complete-move`, not on every repaint).
    followOwed*: bool
      ## The pane's height changed (`setViewportHeight`): the next refresh
      ## follows the pointer even at the same stop, as every refresh did
      ## before M73, so a shrunken pane does not leave it below the last row.
    tracepointsRun*: int
      ## PLAT-50: how many tracepoints `:tracepoint` swept (each its own id).
      ## PLAT-29. The inline values are drawn only when the locals they come
      ## from are about the stop the debugger is at — reconciled against the
      ## store's stop timeline (`viewmodels/inline_value_timeline`). Counts
      ## every draw; the store's `stops.report` counts every arrival.
    stopped: bool
      ## M76: *Stop* ended this session (`stop`) — its `replay-server` is
      ## gone and nothing here may ask it anything. Every entry point the
      ## host loop calls answers without touching the engine once this is
      ## set; the tab it was shown in survives as an edit tab.
    closed: bool
      ## `close` has run; a second call is a no-op.
    seekLanding: bool
      ## The move in flight is a seek (a timeline click): its landing says
      ## where it landed (`noteWhere`), as the synchronous click did.
    landing: bool
      ## A move has landed and its stop's panes were asked for
      ## (`askForStop`); the stop is drawn once they are all answered
      ## (`finishLanding`).
    agent*: NativeAgentHost
    definitions*: SessionDefinitions
      ## The open checkout's project definitions (Project-Definitions.md),
      ## read once the session has a project root (`wireDefinitions`) and
      ## re-read when the author saves one (`pumpDefinitions`). Nil until then.
    projectService*: ProjectDefinitionsService
      ## `:project`'s closures over THIS session's definitions, handed to the
      ## runtime whenever this session's panes are rebuilt (so the tab on
      ## screen is the one `:project` talks about).
    pinned*: Table[string, seq[PValue]]
      ## The VALUES behind the scratchpad's rows, by expression — the last two
      ## samples of each, captured from the stop's locals when the value was
      ## pinned — so a row re-renders through the checkout's visualisers (the
      ## authoring loop) and two samples can be compared the way the project
      ## says (`project_definitions_host.compare`).
    pluginVisualisers*: proc(): seq[Visualiser] {.closure.}
      ## The running plugins' per-type visualisers (PLAT-12's plugin tier),
      ## installed by the host loop when it starts the session's plugins.
    askPluginVisualisers*: proc(values: seq[PValue]) {.closure.}
      ## Hand the values on screen to the running plugins' COMPUTED
      ## visualisers (`supervisor.requestVisualisations`). Never waits: the
      ## answers arrive later, and the host loop renders the values again
      ## when they do (`renderValuesAgain`).
    shell*: NativeShell
      ## PLAT-61: the Shell pane's process side (`wireShell`): the session's
      ## `ShellVM` with its shell on a pty, nil until wired.
    extraShells*: seq[NativeShell]
      ## Additional interactive terminal tab PTYs owned by `TerminalGroupsVM`.
      ## PLAT-54: Agent Activity's host — the desktop's `AgentActivityVM`
      ## over this session's store (so a live agent's session is the one
      ## this session's tab reports), a recorded session it was handed, and
      ## the files and recordings its cards open.
    collab*: NativeCollabClient
      ## Cross-surface live collaboration room client (TUI, Neovim, Emacs).
    collabLastTick*: uint64
    collabLastLine*: int
    collabLastFile*: string
    collabLastBps*: HashSet[string]
    collabLastTps*: HashSet[string]
    collabLastWatches*: HashSet[string]
    collabPrimed*: bool

proc refused*(s: TuiSession): bool =
  ## The engine refused this session's recording, and it opened for its
  ## graphics (`native_host.openLocalTrace`). Nothing can write to its replay,
  ## so it is also `ended`; but no *Stop* ended it, and it stays a replay's tab:
  ## Debug mode, the Visual Replay panes alive.
  not s.isNil and not s.session.isNil and s.session.engineRefusal.len > 0

proc endedNote*(s: TuiSession): string =
  ## What an entry point answers once nothing may reach the engine (`ended`).
  ## A session the engine refused was never *Stop*ped (`refused`): it keeps
  ## saying why it has no debugger, in the words it opened with
  ## (`sessionRefusedWords`), rather than M76's "the session has ended", which
  ## would tell the user a Stop happened and to open the recording again.
  if s.refused: sessionRefusedWords(s.session.engineRefusal)
  else: EndedSessionNote

proc ended*(s: TuiSession): bool =
  ## M76: whether the session's replay has ended — by this host's *Stop*
  ## (`stop`), or by any other caller of the session's `DebugControlsVM`
  ## Stop (`invokeToolbarAction("stop")`, which `native_host` installs), whose
  ## closed channel is read here so no entry point writes to it afterwards.
  not s.isNil and (s.stopped or s.session.isNil or s.session.backend.isNil or
                   s.session.backend.isClosed)

proc moving*(s: TuiSession): bool
  ## A move this session's loop sent is in flight (defined below, with the
  ## rest of the move's life cycle).

proc tuiSessionOver(sess: HeadlessDebugSession; traceFolder: string;
                    viewportHeight: int): TuiSession

proc openTuiSession*(traceFolder: string; viewportHeight: int;
                     bound: DapReadBound = DapReadBound(interruptFd: -1)
                    ): TuiSession =
  ## Spawn `replay-server` on `traceFolder`, complete the DAP handshake and
  ## build the ViewModel graph the panes read.
  ##
  ## `allowWorkingTree = false` on the provider, for CTUI-5's reason restated as
  ## a product decision rather than a test one: a source pane that silently read
  ## the file off disk when the recording's payload was unopenable would show a
  ## user the code they have NOW for a recording made against the code they had
  ## THEN. §3.3.2's provenance marker exists to make that difference visible, and
  ## it cannot if the provider papers over it.
  ## `bound` is CTUI-14's per-message clock and its escape hatch; see
  ## `host/native_host.openLocalTrace`. It is carried rather than built here
  ## because the fd it watches is the DRIVER's input fd, and this module owns
  ## no terminal.
  ##
  ## Raises `EngineStalledAfterOpenError` (a `DapStalledError`) when the engine
  ## completes the handshake and then goes quiet on the session's first
  ## request; a stall in the handshake itself is a plain `DapStalledError`.
  tuiSessionOver(openLocalTrace(traceFolder, bound), traceFolder,
                 viewportHeight)

proc tuiSessionOver(sess: HeadlessDebugSession; traceFolder: string;
                    viewportHeight: int): TuiSession =
  ## The panes' ViewModels over an opened session (`openTuiSession`, and the
  ## open a loop drives, `finishOpenTuiSession`).
  # A STALL FROM HERE ON IS A STALL AFTER THE OPEN. `openLocalTrace` reached
  # the first stop (and raises `EngineStalledAfterOpenError` itself for the
  # requests it sends after it), so the engine read the recording; an engine
  # that goes quiet on what this builds — the flow overlay switched on below
  # — is reported in the same after-open terms, with its child closed here.
  try:
    let store = sess.session.store
    let src = createSourceVM(store, sess.session.editorVM)
    if not sess.session.editorVM.isNil:
      sess.session.editorVM.showFlowOverlay.val = FlowOverlayShownByDefault
    src.setOverscan(SourceOverscan)
    src.setViewport(src.viewport.withRows(max(1, viewportHeight)))
    var nav = new(OriginNavigator)
    nav[] = initOriginNavigator()
    # THE PANES READ THE SESSION'S VIEWMODELS — the ones
    # `initializePanelViewModels` built when the session attached — not a
    # second set over the same store (Shared-DOM-Front-Ends D1). A second
    # `StateVM` was what the inline values were drawn from while the stop
    # loader wrote the origin summaries into the session's. The origin chain is
    # not a panel VM; the session holds the one the host attaches.
    let panels = sess.session
    if panels.originChainVM.isNil:
      panels.attachOriginChainVM(createOriginChainVM(store))
    result = TuiSession(
      session: sess,
      source: src,
      calltrace: panels.calltraceVM,
      state: panels.stateVM,
      timeline: panels.timelineVM,
      events: panels.eventLogVM,
      controls: panels.debugControlsVM,
      origin: panels.originChainVM,
      provider: newCtfsSourceProvider(traceFolder, allowWorkingTree = false),
      lexerContexts: newLexerContextCache(),
      valueTimeline: initValueTimeline(),
      entryFile: sess.getCurrentFile(),
      bounds: TimelineBounds(),
      callBoundaries: @[],
      mutations: @[],
      maxRRTicks: 0'u64,
      originNav: nav,
      valueGate: InlineValueGate(),
      agent: newNativeAgentHost(store))
  except DapStalledError as e:
    sess.close()
    raise newException(EngineStalledAfterOpenError, e.msg, e)

proc beginOpenTuiSession*(traceFolder: string;
                          bound: DapReadBound = DapReadBound(interruptFd: -1)
                         ): OpeningLocalTrace =
  ## `openTuiSession`'s handshake, driven by the caller's loop
  ## (`native_host.advanceOpenLocalTrace`), so the terminal keeps answering
  ## while the engine reads the recording.
  beginOpenLocalTrace(traceFolder, bound)

proc finishOpenTuiSession*(o: OpeningLocalTrace; traceFolder: string;
                           viewportHeight: int;
                           refusal = ""): TuiSession =
  ## The session `openTuiSession` returns, once the handshake reached the
  ## first stop — or, given the engine's `refusal`, the refused recording's
  ## session for its graphics (raises `DapLaunchRefusedError` again when it
  ## has none).
  let sess =
    if refusal.len > 0:
      let refused = o.refusedLocalTrace(refusal)
      if refused.isNil:
        raise newException(DapLaunchRefusedError, refusal)
      refused
    else:
      o.finishOpenLocalTrace()
  tuiSessionOver(sess, traceFolder, viewportHeight)

proc close*(s: TuiSession) =
  ## Tear the session down. The source window is this host's; the panel
  ## ViewModels are the session's, and `session.close` disposes them with it.
  ##
  ## Idempotent: *Stop* closes a session that the loop's teardown closes
  ## again on the way out.
  if s.isNil or s.closed:
    return
  s.closed = true
  if not s.collab.isNil:
    s.collab.close()
    s.collab = nil
  s.agent.close()
  s.shell.closeNativeShell()
  for extra in s.extraShells:
    extra.closeNativeShell()
  s.extraShells.setLen(0)
  # PLAT-59: the player and its worker.
  if not s.visual.isNil:
    s.visual.close()
    s.visual = nil
  s.source.dispose()
  s.session.close()

proc stop*(s: TuiSession; rt: TuiRuntime): NativeStopOutcome =
  ## M76: THE TERMINAL'S STOP, the host half (Debugger-Controls.md § "Ending
  ## a session from inside it"). The runtime already put the workspace in
  ## Edit mode (requirement 1, `runtime.stopDebugging`); this ends the replay
  ## — the SDK session disposed, the `replay-server` child terminated
  ## (`native_host.stopThroughControls`: the session's `DebugControlsVM`
  ## Stop, shared with GPUI; requirement 2) —
  ## and makes the runtime forget the session, so the tab that showed it is
  ## an edit tab like one that never ran (requirement 3): no recording name,
  ## no engine behind the dispatcher, empty debugger panes. Opening a
  ## recording, or `Ctrl+F5` onto the empty debugger, is the ordinary route
  ## from there.
  if s.isNil:
    return NativeStopOutcome(pid: -1, message: "there is no debugging session")
  if s.stopped:
    return NativeStopOutcome(pid: s.session.replayPid(),
                             message: "the debugging session had already ended")
  s.stopped = true
  if not s.closed:
    s.closed = true
    s.source.dispose()
  result = s.session.stopThroughControls()
  rt.forgetSession()
  # Requirement 1 for every route here — the menu and the chord made the
  # switch already (`runtime.stopDebugging`); a caller of the ViewModel's
  # Stop did not.
  rt.enterProductMode(pmEdit)
  rt.app.notification = "stopped the debugging session" &
    " — the tab is in Edit mode; open a recording to debug again"

proc setViewportHeight*(s: TuiSession; height: int) =
  ## Tell `SourceVM` how many lines the source PANE actually has.
  ##
  ## Not a detail. `SourceVM.followExecutionPointer` scrolls the window it was
  ## told about, so a viewport taller than the pane's rectangle scrolls the
  ## execution line to a row the pane never draws — measured on `calc` at
  ## 120x40 with the viewport set from the terminal's height: the pointer was on
  ## line 55 and the pane was showing 23-51. The height therefore comes from the
  ## PROJECTION, once the shell has been laid out, and is re-set on every
  ## resize.
  if s.ended:
    return
  s.source.setOverscan(SourceOverscan)
  s.source.setViewport(s.source.viewport.withRows(max(1, height)))
  s.followOwed = true

proc pumpMove*(s: TuiSession) =
  ## Consume the `stopped` + `ct/complete-move` pair a navigation command
  ## produces, and push the new position into the store.
  ##
  ## TOTAL: never raises. `waitForEvent` raises `ValueError` when its message
  ## budget runs out, and a front-end that let that escape would drop the
  ## terminal it was restoring on a command the engine merely declined. The
  ## caller sees an unchanged position instead, which is what the screen would
  ## show anyway.
  if s.ended:
    return
  discard s.session.settleMove()

proc serveSourceRequests(s: TuiSession; requests: seq[SourceLineRequest]) =
  ## Serve `requests` — what `SourceVM` said its window lacks — through the
  ## real provider.
  for request in requests:
    var captured = SourceFetch(status: sfsProviderUnavailable,
                               detail: "the provider callback never ran")
    # SEEDED WITH A STATUS THAT CANNOT BE MISTAKEN FOR SUCCESS, and drained:
    # `async_compat.onComplete` defers a callback even on an already-complete
    # native future, and `SourceFetchStatus`'s zero value is `sfsAvailable`, so
    # a callback that never ran would read as an empty file rather than as a
    # failure. That is CTUI-4's trap, and it is repeated here because this is a
    # second call site rather than because it is likely.
    s.provider.fetch(request, proc(fetch: SourceFetch) = captured = fetch)
    drainSourceCallbacks()
    let contexts =
      if captured.fileLines.len > 0 and captured.lines.len > 0:
        s.lexerContexts.contextsFor(captured.revision.path, captured.fileLines,
                                    captured.firstLine,
                                    captured.firstLine + captured.lines.len - 1)
      else: @[]
    discard s.session.session.store.applySourceFetch(s.source, captured,
                                                      contexts)

proc serveSourceWindow(s: TuiSession; tick: uint64) =
  ## At a NEW stop (or after the pane's height changed), follow the execution
  ## pointer (`followAndRequest`: not at all while it is visible, centred when
  ## it is not); at the stop the window already followed, keep the window
  ## where it is. Then serve every line it lacks.
  ##
  ## M73 (#840): until M73 every refresh followed, which was harmless while
  ## nothing else could move the window. Now the user can, and a refresh that
  ## is not a move (a breakpoint toggled on a line the user scrolled to)
  ## snapped the window back to the pointer.
  let stop = (tick: tick, path: s.source.path.val,
              line: s.source.executionLine.val)
  if s.followOwed or stop != s.followedStop:
    s.followedStop = stop
    s.followOwed = false
    s.serveSourceRequests(s.source.followAndRequest())
  else:
    s.serveSourceRequests(s.source.requestMissing())

proc scrollSource*(s: TuiSession; rt: TuiRuntime; scroll: SourceScroll) =
  ## M73 (#840): what the user asked the source pane's window to do
  ## (`runtime.SourceScroll`), done to `SourceVM` — `scrollBy` / `scrollTo`,
  ## `centreOnExecutionPointer`, and the caret written into `EditorVM` and
  ## followed by `followCursor` — then the lines the window lacks served the
  ## way a stop's are (`requestMissing`, as `followAndRequest` ends), and the
  ## pane's model given the new window (`withSourceWindow`). The execution
  ## pointer is never touched.
  ##
  ## A FILE SHOWN WHOLE (PLAT-50's `viewedFile`: one opened from the Files
  ## pane or a Find in Files result) is not `SourceVM`'s: its model holds every
  ## line, so the same rules move its `viewportTop` directly.
  if scroll.kind == sskNone:
    return
  let rows = max(1, s.source.viewportHeight.val)
  if rt.app.viewedFile.len > 0:
    let m = rt.app.source
    rt.app.source.viewportTop =
      case scroll.kind
      of sskNone: m.viewportTop
      of sskBy: clampTop(m.viewportTop + scroll.delta, rows, m.totalLineCount)
      of sskTo: clampTop(scroll.top, rows, m.totalLineCount)
      of sskCentreOnPointer:
        topCentring(m.viewportTop, m.executionLine, rows, m.totalLineCount)
      of sskFollowCaret:
        topFollowingCursor(m.viewportTop, scroll.line, rows, m.totalLineCount)
    return
  # M76: after *Stop* the session's `SourceVM` is disposed and no engine
  # serves the lines it would request.
  if s.ended:
    return
  case scroll.kind
  of sskNone: discard
  of sskBy: s.source.scrollBy(scroll.delta)
  of sskTo: s.source.scrollTo(scroll.top)
  of sskCentreOnPointer: s.source.centreOnExecutionPointer()
  of sskFollowCaret:
    let editor = s.session.session.editorVM
    if editor.isNil:
      return
    editor.setCursor(scroll.line, scroll.column)
    s.source.followCursor()
  s.serveSourceRequests(s.source.requestMissing())
  rt.app.source = rt.app.source.withSourceWindow(s.source)

proc stackBody(s: TuiSession): JsonNode =
  let response = s.session.sendRawDapRequest("stackTrace", %*{
    "threadId": 1, "startFrame": 0, "levels": CalltraceLevels})
  discard s.session.drainEvents()
  response.getOrDefault("body")

func eventRowOf(row: store_types.EventLogRow): EventRow =
  ## One store row as the pane's row.
  ##
  ## THE TERMINAL'S ONLY CONVERSION, and it converts from the STORE's row
  ## rather than from the wire. What it adds is the one thing the store cannot
  ## hold: `category`, which is `app/views/event_log.categoryFor`'s
  ## classification of `(kindId, stdout)` into the five colours §3.3.5 names.
  ## Everything else is carried across unchanged, so a pane row and a store row
  ## cannot disagree about where an event was or what it said.
  EventRow(
    index: row.eventIndex,
    tick: row.rrTicks,
    file: row.file,
    line: row.line,
    content: row.value,
    category: categoryFor(row.kindId, row.stdout),
    kindId: row.kindId)

proc eventLogBodyRows(rt: TuiRuntime): int =
  ## HSF-V2: the rows the Event Log pane shows on the current screen (its
  ## layout rectangle, `paneBodyRows`), at least one.
  max(1, rt.paneBodyRows(paneEventLog))

proc eventLogPageRows(rt: TuiRuntime): int =
  ## HSF-V2: how many events one page of the pane holds — the window the
  ## shared policy asks for a pane of that height (`viewport.listWindow`:
  ## the rows shown and the lead below them), never a fixed number
  ## (UI-Data-Loading-Guidelines AP 6; it was 64).
  listWindow(Viewport(rows: rt.eventLogBodyRows)).count

proc loadedEventRows(s: TuiSession; offset, limit: int;
                     order = RecordedEventOrder): seq[EventRow] =
  ## The rows `[offset, offset + limit)` of the log in `order`, read OUT OF
  ## THE STORE after the pane's window is reported to the session's
  ## `EventLogVM` (`showEventLogWindow`, HSF-D6): the ViewModel asks for the
  ## window, naming the stop so the answer also says which row is "now", and
  ## the store holds the answer — the one place the rows live.
  s.session.showEventLogWindow(offset, limit, order)
  result = @[]
  let ev = s.session.session.store.eventLog
  let first = ev.loadedStart.val
  let held = ev.rows.val
  for i in offset ..< offset + limit:
    let at = i - first
    if at >= 0 and at < held.len:
      result.add eventRowOf(held[at])

proc fileTreeModelOf*(vm: FilesystemVM): FileTreeModel =
  ## The Files pane's rows for a replay: the `FilesystemVM`'s tree, root
  ## included, depth-first in the tree's own order — the rows the desktop's
  ## Files pane draws for the same VM content, with the same labels.
  ##
  ## PLAT-50: a folder's children are listed only while the VM has it
  ## EXPANDED (`FilesystemVM.isExpanded`), as the desktop's tree renders
  ## them — the VM's own smart expansion opens single-child chains and the
  ## active file's ancestors; a click toggles one (`toggleFolder`).
  var entries: seq[FileTreeEntry] = @[]
  proc walk(n: FilesystemEntryNode; depth: int) =
    if n.text.len == 0 and n.children.len == 0:
      return
    let open = not n.isFolder or vm.isExpanded(n.path)
    entries.add FileTreeEntry(text: n.text, depth: depth,
                              isFolder: n.isFolder, path: n.path,
                              expanded: n.isFolder and open)
    if open:
      for c in n.children:
        walk(c, depth + 1)
  if not vm.isNil:
    walk(vm.rootEntry.val, 0)
  initFileTreeModel(entries)

proc learnExtent*(s: TuiSession) =
  ## Read the recording's extent and its seek targets ONCE, at open.
  ##
  ## Separated from `refresh` because it is the expensive read and it does not
  ## change: `ct/event-load`'s `maxRRTicks` is a property of the recording, and
  ## re-asking for it after every step would put a whole-log request inside the
  ## step latency CTUI-14 measures.
  ##
  ## Raises `EngineStalledAfterOpenError` when the engine answers none of
  ## these requests for a whole budget: ONE budget, then the caller reports
  ## the stall in §8b's after-open terms. Until this raised, each request
  ## swallowed its own stall as a pane that did not load, so a silent engine
  ## cost one budget per request and was then reported, if at all, as a
  ## recording with empty panes.
  if s.ended:
    return
  # THE SHARED PRODUCERS (`native_host.loadRecordingPanes`) — the event log's
  # first window and the call trace, asked by the same call the GPUI front-end
  # makes, so neither front-end can be fed while the other is starved. Both
  # decode into the store; everything below reads the store.
  #
  # The call trace is the one PLAT-40 found starved: until the terminal asked
  # for it here, every caller of `requestAndLoadCalltrace` was under `tests/`,
  # `getCalltraceLines()` was empty on every real run, and `callBoundaries` was
  # silently `@[]` — "empty because nothing asked" and "empty because the
  # request failed" produced the same value. `PaneLoad` now says which.
  let loaded =
    try:
      s.session.loadRecordingPanes(raiseOnStall = true)
    except DapStalledError as e:
      raise newException(EngineStalledAfterOpenError, e.msg, e)
  # PLAT-52: the recorded program's terminal output — the Terminal Output
  # pane's lines and screen model (`terminal_output_source`, which GPUI asks
  # through too). A refusal leaves the pane in its loading state.
  # Its lines are asked for when the pane first reports what it shows
  # (`refreshTerminalOutput`): the window, not every write (Q3).
  s.session.openTerminalOutput()
  s.files = fileTreeModelOf(s.session.session.fileTreeVM)
  s.callTraceAsked = true
  var rows: seq[EventRow] = @[]
  for row in s.session.session.store.eventLog.rows.val:
    rows.add eventRowOf(row)
  # The extent comes off the STORE's own aggregate rather than by scanning
  # the rows again. `applyEventLogRows` raises `maxRRTicks` to the largest any
  # applied row reported and never lowers it, so a later page cannot shrink
  # the recording.
  if loaded.events:
    s.maxRRTicks = s.session.session.store.eventLog.maxRRTicks.val
  s.bounds = resolveBounds(s.timeline, rows, s.maxRRTicks)
  s.mutations = mutationTicks(rows)
  s.callBoundaries =
    if loaded.calltrace: boundariesFromCalltrace(s.session.getCalltraceLines())
    else: @[]

proc toggleBreakpoint*(s: TuiSession; path: string; line: int): bool =
  ## `:break` / `F9`: toggle through `HeadlessDebugSession.toggleBreakpoint`,
  ## THE producer of breakpoint rows both native front-ends share (PLAT-40).
  ## Until 2026-09-23 the terminal kept its own list here, and `:break`
  ## before that answered "no breakpoint service is wired".
  s.session.toggleBreakpoint(path, line)

proc points*(s: TuiSession): seq[SourcePoint] =
  ## The breakpoints and tracepoints the store holds, as the source pane's
  ## points — read from `store.pointList.rows`, which the shared producer
  ## writes, so the gutter shows what every other surface shows.
  sourcePointsOf(s.session.session.store.pointList.rows.val)

const
  CallTraceBuffer* = CALLTRACE_BUFFER
    ## Rows loaded above and below the ones the pane shows: the desktop's
    ## `CalltraceVM` pre-fetch (`calltrace_vm.CALLTRACE_BUFFER`), so a step of
    ## a line or a half page usually needs no request at all.

proc callTraceModelOf(s: TuiSession; rt: TuiRuntime): CallTraceModel =
  ## The pane's model over the section the store holds, at the current stop,
  ## keeping the reader's scroll position and whether the pane follows the
  ## current call.
  let store = s.session.session.store
  var rows: seq[CallTraceRow] = @[]
  # PLAT-49 part B: each row carries the ViewModel's `CallRow` — its
  # arguments and return value from the store's `calltrace.args`, which the
  # shared decoder fills (`replay_data_store.applyCalltraceResponse`).
  let args = store.calltrace.args.val
  for line in store.calltrace.lines.val:
    let a = if line.callKey.len > 0 and line.callKey in args:
              args[line.callKey]
            else: @[]
    rows.add CallTraceRow(
      index: line.index,
      name: (if line.displayName.len > 0: line.displayName else: line.name),
      depth: line.depth, rrTicks: line.rrTicks,
      call: callRowOf(line, a))
  result = initCallTraceModel(rows, s.session.getCurrentRRTicks(),
                              s.callTraceStack,
                              firstIndex = store.calltrace.startLineIndex.val,
                              total = int(store.calltrace.totalCallsCount.val),
                              scrollTop = rt.app.callTrace.scrollTop,
                              follow = not rt.app.callTraceScrolled,
                              # PLAT-51: where the debugger is in the WHOLE
                              # trace (the engine's): the scrubber's mark, and
                              # the check on a section's unprovable answer.
                              currentIndex =
                                int(store.calltrace.currentLineIndex.val))

proc pageCallTrace*(s: TuiSession; rt: TuiRuntime) =
  ## PLAT-47: **the call trace, a section at a time.** HSF-V2: the pane
  ## REPORTS what it shows — its body's rows, the row it is scrolled to, and
  ## the depth levels that fit across it (`pane_viewport.cellPaneViewport`) —
  ## and `CalltraceVM` asks for the window that viewport needs
  ## (`ct/load-calltrace-section`, the window policy every front-end shares),
  ## then the pane is built from the section the store holds.
  ##
  ## So there is no cap on the trace: the store holds one section, the title
  ## counts the whole trace (`totalCallsCount`), and scrolling past the
  ## section asks for the next. A row the store does not hold is drawn as
  ## loading, never as the end of the trace.
  if s.ended:
    return
  var model = s.callTraceModelOf(rt)
  rt.app.callTrace = model
  if s.calltrace.isNil:
    return
  if model.total == 0 and s.callTraceAsked:
    # The recording has no calls (`learnExtent` asked, the engine counted
    # none): the pane shows the call stack instead and has nothing to page
    # to, so it reports no window and the ViewModel asks for none.
    s.calltrace.setViewport(Viewport())
    return
  let body = rt.paneBodyRows(paneCalltrace)
  if body <= 0:
    return
  let top = model.visibleTop(body)
  let held = (model.firstIndex.int, model.rows.len)
  s.calltrace.setViewport(cellPaneViewport(
    body, rt.paneBodyCols(paneCalltrace), top,
    colsPerLevel = CallRowIndentCells))
  s.session.settle()
  let store = s.session.session.store
  if (store.calltrace.startLineIndex.val.int, store.calltrace.lines.val.len) ==
     held and model.total > 0:
    return
  inc rt.app.listScrubFetches
  rt.app.callTrace = s.callTraceModelOf(rt)
  if not rt.app.callTraceScrolled:
    return
  # The reader's position is kept exactly across the load — and a view the
  # scrubber put at the END stays at the end of the trace as re-counted.
  rt.app.callTrace.scrollTop =
    if rt.app.callTraceAtEnd: max(0, rt.app.callTrace.total - body)
    else: top

proc scratchpadModelOf*(vm: ScratchpadVM): ScratchpadPaneModel =
  ## PLAT-50: the Scratchpad ViewModel's rows as the pane's value.
  result = ScratchpadPaneModel(loaded: not vm.isNil)
  if vm.isNil:
    return
  for e in vm.entries.val:
    result.rows.add ScratchpadPaneRow(expression: e.expression,
                                      value: e.valueText)

proc onScreenValues(s: TuiSession): seq[PValue] =
  ## The values a surface is about to show: the stop's locals and their first
  ## level of members, the scratchpad's pinned values, and the values the
  ## flow recorded beside the lines of the shown file (the editor's inline
  ## values) — what a project's executable visualiser is run over
  ## (`project_definitions_host`), and what a plugin's computed visualiser
  ## is asked about.
  if not s.state.isNil:
    result = valuesOnScreen(s.state.currentVariables.val)
  for samples in s.pinned.values:
    if samples.len > 0: result.add samples[^1]
  let flow = s.session.session.flowVM
  if not flow.isNil:
    for st in flow.steps.val:
      if result.len >= MaxComputedSummaries: break
      let before = st.beforeRecordedOf
      if not before.isNil: result.add before
      let after = st.afterRecordedOf
      if not after.isNil: result.add after

proc visualisersOnScreen(s: TuiSession): seq[Visualiser] =
  ## The checkout's visualiser tier for the values on screen now, and the
  ## running plugins' (`ptPlugin`, Extensibility-Model.md §11): the presenter
  ## orders the tiers (§5.4), so a plugin's rule never outranks the
  ## project's.
  result = if s.definitions.isNil: @[]
           else: s.definitions.visualisersFor(s.onScreenValues())
  if not s.pluginVisualisers.isNil:
    result.add s.pluginVisualisers()

proc refreshScratchpad(s: TuiSession; rt: TuiRuntime) =
  rt.app.scratchpad = scratchpadModelOf(s.session.session.scratchpadVM)
  if s.pinned.len == 0:
    return
  # A PINNED VALUE IS RENDERED THROUGH THE CHECKOUT'S VISUALISERS, so editing
  # `.codetracer/visualisers.toml` re-renders it (`pumpDefinitions`) — the
  # authoring loop's live preview, against the recorded value itself. Two
  # samples of one expression are compared the way the project says.
  let vis = s.visualisersOnScreen()
  for row in rt.app.scratchpad.rows.mitems:
    if row.expression notin s.pinned: continue
    let samples = s.pinned[row.expression]
    if samples.len == 0: continue
    row.value = renderedWith(samples[^1], scratchpadBudget(), vis)
    if samples.len >= 2:
      row.value.add "  " &
        describeComparison(s.definitions.compare(samples[^2], samples[^1]))

proc pinValues(s: TuiSession; values: openArray[(string, string)]) =
  ## Keep the recorded VALUE behind each pinned expression that names one of
  ## the stop's locals (the last two samples).
  if s.state.isNil:
    return
  let locals = s.state.currentVariables.val
  for (name, _) in values:
    for v in locals:
      if v.name == name and not v.presented.isNil:
        var samples = s.pinned.getOrDefault(name)
        samples.add v.presented
        if samples.len > 2: samples.delete(0)
        s.pinned[name] = samples
        break

proc armCollectionBreakpoints(s: TuiSession) =
  ## A project collection's ENABLED breakpoints stop the replay, as the user's
  ## own do: every file one of them names is sent to the engine with its whole
  ## held set (DAP's `setBreakpoints` replaces a source's set), and the rows
  ## keep their collection (`applyVerifiedBreakpoints`).
  var paths: seq[string] = @[]
  for r in s.session.session.store.pointList.rows.val:
    if r.collection.len > 0 and r.kind == PointKindBreakpoint and r.enabled and
       r.line > 0 and r.path notin paths:
      paths.add r.path
  for p in paths:
    discard s.session.armHeldBreakpoints(p)

proc wireDefinitions*(s: TuiSession; rt: TuiRuntime) =
  ## Read the open checkout's project definitions, once per session, and give
  ## them to the panes: its collections into the session's point list (the
  ## Points pane, the gutter, and a collaborator's list), its visualisers to
  ## every value surface, and `:project` to the user. The checkout is the
  ## project root this front-end already edits (`rt.app.projectRoot`).
  if s.ended:
    return
  if not s.definitions.isNil:
    rt.projectDefinitions = s.projectService
    return
  s.definitions = openSessionDefinitions(rt.app.projectRoot, [s.entryFile])
  # §5.1 mechanism 1: the recorded program's own visualiser function, as the
  # recording remembers its calls — asked once, at the session's first stop,
  # and only for a checkout that carries a `.codetracer/`: the search walks
  # the recording's calls, which a session that declared nothing should not
  # pay for on every open.
  if s.definitions.defs.present:
    s.definitions.inProgram = s.session.loadInProgramVisualiser()
  s.definitions.applyPoints(s.session.session.pointListVM)
  s.armCollectionBreakpoints()
  let defs = s.definitions
  let sess = s
  s.projectService = ProjectDefinitionsService(
    report: proc(): string = defs.report(),
    review: proc(): tuple[ok: bool, text: string] = defs.review(),
    grant: proc(): string =
      result = defs.grant()
      defs.applyPoints(sess.session.session.pointListVM),
    revoke: proc(): string = defs.revoke(),
    reload: proc(): string =
      let changed = defs.reload()
      defs.applyPoints(sess.session.session.pointListVM)
      if changed: "re-read the project definitions"
      else: "the project definitions are unchanged on disk")
  rt.projectDefinitions = s.projectService
  let note = s.definitions.openingNotice()
  if note.len > 0:
    rt.app.notification = note

proc pumpDefinitions*(s: TuiSession; rt: TuiRuntime; nowMs: int64): bool =
  ## The idle tick: re-read the definitions when the author saved one, and
  ## re-render what reads them — the points, the variables, the scratchpad.
  if s.isNil or s.ended or s.definitions.isNil:
    return false
  if not s.definitions.pollChanged(nowMs):
    return false
  s.definitions.applyPoints(s.session.session.pointListVM)
  s.armCollectionBreakpoints()
  rt.app.points = pointListPaneModelOf(
    s.session.session.store.pointList.rows.val)
  rt.app.variables.visualisers = s.visualisersOnScreen()
  s.refreshScratchpad(rt)
  rt.app.notification = "project definitions re-read — " &
    s.definitions.openingNotice()
  true

proc terminalOutputModelOf*(vm: TerminalOutputVM; ticks: uint64;
                            prior: TerminalOutputPaneModel):
                            TerminalOutputPaneModel =
  ## PLAT-52: the Terminal Output ViewModel at the stop `ticks`, as the pane's
  ## value — the line view's lines and the screen model, both the shared
  ## model's (`terminal_output_model`). The reading position (`scrollTop`,
  ## `follow`) and a held screen scrubber are the pane's own and are carried
  ## across stops (a drag moves the debugger, so it crosses many).
  result = TerminalOutputPaneModel(loaded: not vm.isNil, follow: prior.follow,
                                   scrollTop: prior.scrollTop,
                                   shownWrite: -1, currentLine: -1,
                                   # A drag of the screen's scrubber moves
                                   # the debugger live: it is still held
                                   # across the refresh each move makes.
                                   previewing: prior.previewing,
                                   scrubSent: prior.scrubSent,
                                   # PLAT-70: the horizontal view and the
                                   # widest line measured so far are the
                                   # pane's own, carried too.
                                   hview: prior.hview, widths: prior.widths,
                                   overflowMarkers: prior.overflowMarkers)
  if vm.isNil:
    return
  result.loading = vm.initialLoad.val
  result.lines = vm.lines.val
  result.windowed = vm.windowed
  result.linesStart = vm.linesStart.val
  result.total = vm.lineCount
  result.screen = vm.screen
  result.offered = vm.screenOffered.val
  result.view = vm.view.val
  result.currentTicks = ticks
  result.currentLine =
    if result.windowed: vm.currentLine() else: lineOfTick(result.lines, ticks)
  if not vm.screen.isNil:
    result.shownWrite = vm.screen.writeAtTick(ticks)
  # The output's identity is its ViewModel: another session's (a tab
  # switch) is another output, and is measured from nothing.
  result.measureContent(cast[int](vm))

proc terminalLinesRefetch(s: TuiSession):
    proc(m: TerminalOutputPaneModel; rows: int): TerminalOutputPaneModel =
  ## The pane's `refetch`: report the rows the line view shows from `m`'s
  ## position and adopt the window the engine answers. A following view's
  ## position depends on the current line, which the first answer names, so
  ## it is reported again until it holds still (twice at most in practice).
  let sess = s
  result = proc(m: TerminalOutputPaneModel; rows: int): TerminalOutputPaneModel =
    let vm = sess.session.session.terminalOutputVM
    result = m
    if vm.isNil or rows <= 0:
      return
    var reported = -1
    for _ in 0 ..< 3:
      let top = result.visibleTop(rows)
      if top == reported:
        break
      reported = top
      vm.showTerminalLines(Viewport(rows: rows, firstRow: top))
      result = terminalOutputModelOf(vm, sess.session.getCurrentRRTicks(),
                                     result)
      result.refetch = m.refetch
      result.writeOf = m.writeOf

proc refreshTerminalOutput*(s: TuiSession; rt: TuiRuntime) =
  if s.ended:
    return
  rt.app.terminalOutput = terminalOutputModelOf(
    s.session.session.terminalOutputVM, s.session.getCurrentRRTicks(),
    rt.app.terminalOutput)
  rt.app.terminalOutput.refetch = s.terminalLinesRefetch()
  let vm = s.session.session.terminalOutputVM
  if not vm.isNil:
    rt.app.terminalOutput.writeOf = proc(write: int): TerminalOutputEvent =
      vm.eventOf(write)
  # The line view holds the lines the pane shows at this position.
  rt.app.terminalOutput.ensureShown(rt.terminalOutputRows())

proc showViewedFile(s: TuiSession; rt: TuiRuntime; force = false)

# ---------------------------------------------------------------------------
# PLAT-57: Find in Files
# ---------------------------------------------------------------------------

proc searchModelOf*(vm: SearchResultsVM;
                    prior: SearchResultsPaneModel): SearchResultsPaneModel =
  ## The session's `SearchResultsVM` as the pane's value: the field, the
  ## toggles, where the search is, and the groups flattened into rows — every
  ## caption, count and highlight split the ViewModel's own. The reading
  ## position (`scrollTop`) is the pane's, kept while the query is.
  result = SearchResultsPaneModel(loaded: not vm.isNil, selected: -1)
  if vm.isNil:
    return
  result.query = vm.query.val
  let o = vm.options.val
  for which in SearchOption:
    result.options.add SearchPaneOption(
      operation: SearchOptionOperations[which],
      label: SearchOptionLabels[which], on: o.isOn(which))
  result.summary = vm.summaryText()
  result.empty = vm.emptyText(NativeSearchPrompt)
  result.selected = vm.selected.val
  for d in vm.displayRows():
    result.rows.add SearchPaneRow(
      kind: (if d.kind == sdFile: spFile else: spMatch), path: d.path,
      caption: d.caption, count: d.count, index: d.index, line: d.line,
      before: d.before, hit: d.hit, after: d.after)
  result.scrollTop = if prior.query == result.query: prior.scrollTop else: 0

proc refreshSearch*(s: TuiSession; rt: TuiRuntime) =
  rt.app.search = searchModelOf(s.session.session.searchResultsVM,
                                rt.app.search)

proc wireFindInFiles*(s: TuiSession) =
  ## The session's Find in Files searches go to the shared runner, over this
  ## recording's scope (`native_host.recordingSearchScope`).
  let folder = s.session.tracePath
  wireFindInFiles(s.session.session.searchResultsVM,
                  proc(): FindInFilesScope = recordingSearchScope(folder))

proc openFindInFilesField*(s: TuiSession; rt: TuiRuntime;
                           selection: string): string =
  ## PLAT-70 Part D: `SearchResultsVM.openField` — the seed Find in Files'
  ## field opens on for the editor's `selection` (§5.2).
  if s.ended:
    return rt.app.search.query
  let vm = s.session.session.searchResultsVM
  if vm.isNil: rt.app.search.query else: vm.openField(selection)

proc findInFiles*(s: TuiSession; rt: TuiRuntime; query: string): string =
  ## `:grep <query>`: the session's search (`SearchResultsVM.search`, which
  ## hands it to the runner). "" when it started, else why not.
  if s.ended:
    return s.endedNote
  let vm = s.session.session.searchResultsVM
  if vm.isNil:
    return "this session has no Find in Files"
  vm.search(query)
  s.refreshSearch(rt)
  ""

# ---------------------------------------------------------------------------
# PLAT-58: the Requests pane
# ---------------------------------------------------------------------------

proc moved(s: TuiSession; rt: TuiRuntime)
  ## FORWARD-DECLARED: a press that went to a request's handler moved the
  ## debugger, and every pane follows (defined beside `applyPaneClick`).

proc requestsModelOf*(vm: RequestPanelVM;
                      prior: RequestsPaneModel): RequestsPaneModel =
  ## The session's `RequestPanelVM` as the pane's value: the filter bar's
  ## words, the refusal, the rows held (every cell the ViewModel's,
  ## `displayRows`), the selection and its detail. The reading position
  ## (`scrollTop`) is the pane's own, kept.
  result = RequestsPaneModel(loaded: not vm.isNil, selected: -1,
                             scrollTop: prior.scrollTop)
  if vm.isNil:
    return
  result.search = vm.searchText.val
  result.methodLabel = vm.methodPickerLabel
  result.statusLabel = vm.statusPickerLabel
  result.message = vm.navigationMessage.val
  result.total = vm.matchingCount
  for d in vm.displayRows():
    result.rows.add RequestsPaneRow(position: d.position, id: d.id,
      idText: d.idText, httpMethod: d.httpMethod, url: d.url,
      status: d.status, duration: d.duration, size: d.size,
      statusTone: d.statusTone, methodTone: d.methodTone, isOpen: d.isOpen)
    if d.selected:
      result.selected = d.position
  let (ok, req) = vm.selectedRequest()
  if ok:
    result.detail = RequestsPaneDetail(shown: true,
      httpMethod: req.httpMethod, url: req.url,
      status: (if req.isOpen: InFlightPlaceholder
               else: detailStatusText(req.statusCode)),
      methodTone: methodTone(req.httpMethod), statusTone: statusTone(req),
      refused: req.seekUnavailableReason)

proc refreshRequests*(s: TuiSession; rt: TuiRuntime) =
  ## The pane's value at this moment — and, when the pane is on screen, the
  ## rows it shows reported first (Viewport-Driven-Loading V1), so a completed
  ## recording's window is the one drawn.
  if s.ended:
    return
  # A filter changed since the last read asked the engine for its window at
  # once (the ViewModel's effect); its answer is applied when the platform's
  # callbacks run.
  drainPlatformCallbacks()
  let vm = s.session.requestsVM
  if not vm.isNil:
    let (_, screen) = rt.requestsPaneScreen()
    if screen.listRows > 0:
      let top = clampRequestsTop(vm.matchingCount, rt.app.requests.scrollTop,
                                 screen.listRows)
      let shown = vm.viewport.val
      if shown.rows != screen.listRows or shown.firstRow != top:
        s.session.showRequestWindow(screen.listRows, top)
  rt.app.requests = requestsModelOf(vm, rt.app.requests)

proc pumpRequests*(s: TuiSession; rt: TuiRuntime; nowMs: int64): bool =
  ## The idle tick (Request-Panel.md § N.2): the tail polled when due, and —
  ## once, the first time the recording's requests are known — the pane
  ## brought on screen. Whether the pane's value (or the layout) changed.
  if s.ended:
    return false
  let vm = s.session.requestsVM
  if vm.isNil:
    return false
  discard s.session.pollRequests(nowMs)
  var revealed = false
  if vm.takeReveal():
    revealed = rt.revealRequestsPane()
  let before = rt.app.requests
  s.refreshRequests(rt)
  revealed or rt.app.requests != before

proc requestsAct*(s: TuiSession; rt: TuiRuntime;
                  act: RequestsAct): RequestsActResult =
  ## The pane's act done through the session's `RequestPanelVM` (and, for a
  ## move, the engine), the panes refreshed.
  if s.ended:
    return RequestsActResult(note: s.endedNote)
  let vm = s.session.requestsVM
  if vm.isNil:
    return RequestsActResult(note: "this session has no requests")
  var host: RequestsHostResult
  case act.kind
  of rakPress:
    host = s.session.pressRequest(vm.heldIndexOf(act.position), act.nowMs)
  of rakGoToHandler:
    let i = vm.selectedIndex.val
    host = if i < 0: RequestsHostResult(note: "no request is selected")
           else: s.session.goToHandler(i)
  of rakRowMenu:
    let i = vm.heldIndexOf(act.position)
    if i >= 0:
      vm.selectRequest(i)
      result.menu = vm.requestRowContextMenuOf(i)
  of rakPickerMenu:
    result.menu = vm.requestPickerMenuOf(statusPicker = act.text == "status")
  of rakMenuChoice:
    host = s.session.runRequestMenu(act.action, act.target)
  of rakSearch:
    vm.setSearchText(act.text)
    host.note = if act.text.len == 0: "the URL search is cleared"
                else: "requests whose URL contains \"" & act.text & "\""
  of rakKey:
    if vm.moveSelection(act.operation, act.page) < 0 and
       vm.filteredRequests.val.len == 0:
      host.note = "the Requests pane lists no request"
  of rakCopy:
    let (ok, req) = vm.selectedRequest()
    host = if ok: RequestsHostResult(copied: req.url,
                                     note: "copied " & req.url)
           else: RequestsHostResult(note: "no request is selected")
  of rakClearSelection:
    vm.selectRequest(NO_SELECTED_INDEX)
  of rakShow:
    s.session.showRequestWindow(act.rows, act.position)
  if host.moved:
    s.moved(rt)
  s.refreshRequests(rt)
  result.note = host.note
  result.copied = host.copied
  result.moved = host.moved
  if host.moved and host.note.len > 0:
    rt.app.notification = host.note & " — " & rt.app.notification

# ---------------------------------------------------------------------------
# PLAT-60: the Low Level Code pane
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# PLAT-59: the Visual Replay panes — the producer and the panes' acts
# ---------------------------------------------------------------------------

proc visualPanes*(s: TuiSession): VisualReplayPanesVM =
  if s.isNil or s.session.isNil or s.session.session.isNil: nil
  else: s.session.session.visualReplay

proc refreshVisual*(s: TuiSession; rt: TuiRuntime) =
  ## The three panes' values at this moment, from the session's
  ## `VisualReplayPanesVM`; and whether the panes have work due soon.
  let panes = s.visualPanes
  if panes.isNil:
    rt.visualBusy = false
    return
  let (cols, rows) = rt.videoPictureSize()
  rt.app.frameViewer = videoPlayerModelFor(panes, rt.app.frameViewer,
    rt.imageCapability, initDegradedStateSnapshot(), cols, rows)
  rt.app.pixelHistory = pixelHistoryPaneModelFor(panes, rt.app.pixelHistory)
  rt.app.shaderDebug = shaderDebugPaneModelFor(panes)
  rt.visualBusy = panes.player.playState.val == Playing or
                  panes.player.frameScrub.held or
                  panes.player.drawScrub.held or s.visual.busy

proc refreshVisualIfShown*(s: TuiSession; rt: TuiRuntime): bool =
  ## Refresh the Visual Replay panes when the session has them. Whether it
  ## did.
  if s.isNil or s.visualPanes.isNil:
    return false
  s.refreshVisual(rt)
  true

proc attachVisualReplay*(s: TuiSession; rt: TuiRuntime; folder: string;
                         wakeWrite: cint = -1) =
  ## THE PRODUCER (Visual-Replay.md § Activation): a recording that carries
  ## graphics gets its player, the Visual Replay panes over it — the
  ## session's `VisualReplayPanesVM`, the one GPUI and the desktop draw too —
  ## and the three panes added to the layout as the desktop adds them; one
  ## that carries none has them removed. A player that cannot start still
  ## gets the panes, which say why.
  # A session the engine refused is `ended` from the start, and its graphics
  # are exactly what it still has to show.
  let refusal = s.session.engineRefusal
  if s.ended and not s.refused:
    return
  if refusal.len > 0:
    rt.noteEngineRefusal(sessionRefusedWords(refusal))
  let h = startVisualReplay(folder, wakeWrite)
  if h.isNil:
    return
  s.visual = h
  let panes = h.panesFor(s.session.session.store)
  # The terminal draws the framebuffer's own pixels: cells down-sample it
  # and §5's magnifier addresses its pixels 1:1.
  panes.frame.setFrameSize(0, 0)
  s.session.session.visualReplay = panes
  s.frames = panes.frame

proc syncVisualLayout*(s: TuiSession; rt: TuiRuntime) =
  ## The Visual Replay panes in the layout exactly when the shown session's
  ## recording carries graphics (Visual-Replay.md § Activation, steps 3 and
  ## 4), and their values read.
  discard rt.setVisualReplayPanes(not s.visualPanes.isNil)
  if s.visualPanes.isNil:
    rt.app.frameViewer = initFrameViewerModel()
    rt.app.pixelHistory = PixelHistoryPaneModel()
    rt.app.shaderDebug = ShaderDebugPaneModel()
    rt.visualBusy = false
  else:
    s.refreshVisual(rt)

var
  visualReloadLastPollMs: int64 = 0
  visualReloadLastToken: string = ""

proc pumpVisual*(s: TuiSession; rt: TuiRuntime; nowMs: int64): bool =
  ## The idle tick: the player's answers applied, a held scrubber's
  ## coalesced frame asked for, playback advanced. Whether a pane changed.
  let panes = s.visualPanes
  if panes.isNil or (s.ended and not s.refused):
    return false
  var changed = s.visual.pump()
  # Live `reprobuild` visual hot-reload watcher: when `REPRO_VISUAL_RELOAD_FILE`
  # updates its generation token, re-fetch the current frame (and active pixel
  # history, if any) in-place with zero restart of the TUI process.
  let reloadPath = getEnv("REPRO_VISUAL_RELOAD_FILE", "")
  if reloadPath.len > 0 and (nowMs - visualReloadLastPollMs) >= 180:
    visualReloadLastPollMs = nowMs
    if fileExists(reloadPath):
      try:
        let tok = readFile(reloadPath).strip()
        if tok.len > 0 and tok != visualReloadLastToken:
          visualReloadLastToken = tok
          panes.frame.reloadCurrentFrame()
          if panes.history.selectedPixel.val.isSome:
            let px = panes.history.selectedPixel.val.get
            panes.history.loadPixelHistory(px.x, px.y, panes.frame.currentFrame.val)
          # Refresh Source pane text from disk so live edits in the outer IDE
          # reflect immediately inside the nested TUI Source view!
          s.source.discardHeldText()
          s.serveSourceRequests(s.source.requestMissing())
          changed = true
      except CatchableError:
        discard
  if panes.player.pumpScrub(float(nowMs)):
    changed = true
  if panes.player.playState.val == Playing:
    panes.player.tickPlayback(float(nowMs))
    changed = true
  drainPlatformCallbacks()
  if changed or rt.visualBusy:
    s.refreshVisual(rt)
  changed

proc visualMoved(s: TuiSession; rt: TuiRuntime): bool =
  ## A history row's navigation sent `ct/seek-to-geid`: when the engine
  ## answered with a move, every pane reads the new position.
  var stopped = false
  for e in s.session.backend.eventQueue:
    if e{"event"}.getStr("") == "stopped":
      stopped = true
  if not stopped:
    return false
  try:
    s.session.settleAfterSeek()
  except CatchableError:
    return false
  true

proc visualAct*(s: TuiSession; rt: TuiRuntime;
                act: VisualAct): VisualActResult =
  ## A Visual Replay pane's act, done through the session's
  ## `VisualReplayPanesVM`; the panes refreshed.
  let panes = s.visualPanes
  if panes.isNil:
    return VisualActResult(note: "this recording carries no graphics")
  result.changed = true
  case act.kind
  of vaPlayer:
    discard panes.player.dispatchVideoPlayerAction(act.action)
  of vaScrubBegin:
    panes.player.beginScrub(act.axis, act.position, act.nowMs)
  of vaScrubDrag:
    discard panes.player.dragScrub(act.axis, act.position, act.nowMs)
  of vaScrubRelease:
    panes.player.releaseScrub(act.axis, act.position, act.nowMs)
  of vaPickPixel:
    panes.player.exitPickerMode()
    panes.frame.selectPixel(act.x, act.y)
    rt.showVisualPane(panePixelHistory)
    result.note = "pixel " & $act.x & ", " & $act.y & " of frame " &
      $panes.frame.currentFrame.val & ": its history and its shader"
  of vaPickerState:
    if act.on:
      if panes.player.pickerState.val != PickerActive:
        panes.player.enterPickerMode()
    else:
      panes.player.cancelPicker()
  of vaHistorySelect:
    panes.selectHistoryEntry(act.index)
  of vaHistoryActivate:
    if not panes.activateHistoryEntry(act.index):
      result.note = "that draw call is no longer listed"
    else:
      let e = panes.history.entries.val[act.index]
      result.note = drawText(e) & " (" & geidText(e) & ")"
      if s.visualMoved(rt):
        result.moved = true
  of vaHistoryValueOrigin:
    # K76: the pixel's origin question, asked of the session's Origin Chain
    # model as the desktop asks it; the terminal draws no side panel, so its
    # answer (today the refusal by name) goes to the status line.
    let origin =
      if s.session.isNil or s.session.session.isNil: nil
      else: s.session.session.originChainVM
    result.note = panes.history.valueOriginWordsForEntry(act.index, origin)
  of vaShaderStep:
    case act.button
    of sbFirst: panes.shader.stepFirst()
    of sbBack: panes.shader.stepBackward()
    of sbStep: panes.shader.stepForward()
    of sbLast: panes.shader.stepLast()
  of vaTick:
    discard
  drainPlatformCallbacks()
  if not s.visual.isNil:
    discard s.visual.pump()
  if result.moved:
    s.moved(rt)
  s.refreshVisual(rt)

proc lowLevelModelOf*(vm: LowLevelCodeVM;
                      prior: LowLevelPaneModel): LowLevelPaneModel =
  ## The session's `LowLevelCodeVM` as the pane's value: the header's words
  ## and the listing's rows, every cell and mark the ViewModel's
  ## (`displayRows`). The reading position (`scrollTop`) is the pane's own,
  ## kept.
  result = LowLevelPaneModel(loaded: not vm.isNil, scrollTop: prior.scrollTop,
                             executionRow: -1, selectedRow: -1, linkedRow: -1,
                             activeRow: -1)
  if vm.isNil:
    return
  result.error = vm.errorMessage.val
  if vm.address.val > 0:
    result.address = addressText(vm.address.val)
  result.syncOn = vm.syncSettings.val.enabled
  result.syncLabel = syncToggleLabel(result.syncOn)
  result.stepping = vm.steppingText
  result.notice = vm.mappingNotice
  result.empty = vm.emptyText
  result.showsFidelity = vm.hasAnchors.val or vm.anchorsRejected.val
  let source = vm.crossRefSource
  result.crossRefPath = source.path
  result.crossRefLine = source.line
  for d in vm.displayRows():
    let at = result.rows.len
    case d.kind
    of lrkSource:
      result.rows.add LowLevelPaneRow(kind: lpSource, index: -1,
        path: d.path, line: d.line, text: d.text, active: d.active,
        linked: d.linked)
    of lrkInstruction:
      var instruction = d.name
      var tokens = d.nameTokens
      if d.args.len > 0:
        instruction.add " " & d.args
        tokens.add LowLevelTokenSpan(text: " ", cls: tcPlain)
        tokens.add d.argsTokens
      if d.other.len > 0:
        instruction.add " " & d.other
        tokens.add LowLevelTokenSpan(text: " ", cls: tcPlain)
        tokens.add d.otherTokens
      result.rows.add LowLevelPaneRow(kind: lpInstruction, index: d.index,
        offset: d.offsetText, instruction: instruction, tokens: tokens,
        crossRef: d.crossRef,
        fidelity: d.fidelityText, count: d.countText, active: d.active,
        linked: d.linked, executing: d.executing, selected: d.selected)
      if d.executing: result.executionRow = at
      if d.selected: result.selectedRow = at
      if d.linked and result.linkedRow < 0: result.linkedRow = at
      if d.active and result.activeRow < 0: result.activeRow = at

proc followStopWithGeneratedC(s: TuiSession; rt: TuiRuntime) =
  ## Generated-Code-Listing GCL-D28: a generated C listing follows the stop.
  ## At each new stop in a Nim source, the listing in the Low Level Code pane
  ## is shown again for the stop's line, its row marked, as the desktop's is
  ## (`ui/generated_code.followStopWithGeneratedC`). The stop loader asks for
  ## no machine code while a listing is in the pane
  ## (`LowLevelCodeVM.generatedAtStop`), so without this the listing kept the
  ## row of the line it was opened on while the debugger stepped on. View
  ## Disassembly clears the listing, and with it the reason to follow.
  if s.ended or rt.editServices.showGeneratedCode.isNil:
    return
  let core = s.session.session
  let vm = core.lowLevelCodeVM
  if vm.isNil or core.store.isNil:
    return
  let shownAt = vm.generatedAtStop.val
  if shownAt.len == 0 or shownAt == stopIdentityOf(core.store.debugger.val):
    return
  let stop = core.store.stop.val
  if not generated_code_presenter.isNimSource(stop.path) or stop.line <= 0:
    return
  discard rt.editServices.showGeneratedCode(NimCTargetId, stop.path,
                                            stop.line)

proc refreshLowLevel*(s: TuiSession; rt: TuiRuntime) =
  ## The pane's value at this moment. Whether the pane is on screen is told
  ## to the ViewModel first (`setShown`): the session's stop loader asks the
  ## engine for the listing only while it is, and asks at once when it
  ## becomes shown.
  if s.ended:
    return
  # EDIT MODE'S LISTING IS NOT THE REPLAY'S: it is the C the edited file
  # compiles to (`edit_services`, HSF-E11), held by the host's own
  # `LowLevelCodeVM`. A replay session toggled into Edit mode shows that
  # one, and the stop's listing again once it is back in Debug mode.
  if rt.app.modes.product == pmEdit and
     not rt.editServices.editLowLevelModel.isNil:
    rt.app.lowLevel = rt.editServices.editLowLevelModel(rt.app.lowLevel)
    return
  let vm = s.session.session.lowLevelCodeVM
  if vm.isNil:
    rt.app.lowLevel = LowLevelPaneModel()
    return
  let shown = rt.lowLevelPaneShown()
  if shown != vm.shown.val:
    vm.setShown(shown)
    if shown:
      discard s.session.loadStopPanes()
  rt.app.lowLevel = lowLevelModelOf(vm, rt.app.lowLevel)

# ---------------------------------------------------------------------------
# Editor-Hosted-Front-Ends §E15: the Macro Expansion pane
# ---------------------------------------------------------------------------

proc macroExpansionModelOf*(vm: MacroExpansionVM;
                            prior: MacroExpansionPaneModel):
    MacroExpansionPaneModel =
  ## The pane's value: the ViewModel's rows (`displayRows`), every word its
  ## own, with the pane's own scroll kept.
  result = MacroExpansionPaneModel(loaded: true, empty: NoExpansionOpenText,
                                   executionRow: -1,
                                   scrollTop: prior.scrollTop)
  if vm.isNil:
    return
  for r in vm.displayRows():
    if r.executing:
      result.executionRow = result.rows.len
    result.rows.add MacroExpansionPaneRow(
      kind: (case r.kind
             of merHeading: mpHeading
             of merLine: mpLine
             of merNotice: mpNotice),
      text: r.text, number: r.number, executing: r.executing,
      callPath: r.callPath, callLine: r.callLine)

proc refreshMacroExpansion*(s: TuiSession; rt: TuiRuntime) =
  ## The pane's value at this moment, and the pane brought beside the source
  ## when an expansion is open that the screen does not show: one a stop
  ## inside it opened (`MacroExpansionVM.adoptStop`), as well as one a toggle
  ## opened.
  if s.ended:
    return
  let vm = s.session.session.macroExpansionVM
  if vm.isNil:
    rt.app.macroExpansion = MacroExpansionPaneModel()
    return
  # A stop inside an expansion opened it (`adoptStop`) and asked for its
  # text, whose answer runs on a drain.
  drainPlatformCallbacks()
  let before = rt.app.macroExpansion.rows.len
  rt.app.macroExpansion = macroExpansionModelOf(vm, rt.app.macroExpansion)
  if before == 0 and rt.app.macroExpansion.rows.len > 0:
    let why = rt.showMacroExpansionPane()
    if why.len > 0:
      rt.app.notification = why
  if rt.app.macroExpansion.executionRow >= 0:
    let (_, screen) = rt.macroExpansionPaneScreen()
    let rows = if screen.listRows > 0: screen.listRows
               else: max(1, rt.hostedRows.getOrDefault(paneMacroExpansion, 0) - 1)
    rt.app.macroExpansion.scrollTop = rt.app.macroExpansion.revealMacroRow(
      rows, rt.app.macroExpansion.executionRow)

proc toggleMacroExpansion*(s: TuiSession; rt: TuiRuntime; path: string;
                           line: int): tuple[ok, opened: bool; detail: string] =
  ## Toggle Macro Expansion on the call at `path:line` through the session's
  ## `MacroExpansionVM` — the replay's answer, and the expansion's text, are
  ## delivered here: `stdio_backend`'s send reads the reply at once, and its
  ## future's callbacks run on the next drain, which this does — and the pane
  ## refreshed. The
  ## replay's expansion level for the call moved: from the next move on, a
  ## stop inside the expansion is shown in it (or back on the call). The stop
  ## the debugger is at now keeps the place it was reported at.
  if s.ended:
    return (false, false, s.endedNote)
  let vm = s.session.session.macroExpansionVM
  if vm.isNil:
    return (false, false, "this session has no macro expansions")
  # Until the replay answers (synchronously on this host), what the status
  # line says.
  var answer = (ok: true, detail: "Toggle Macro Expansion: asking the replay")
  vm.toggle(path, line, proc(ok: bool; detail: string) =
    answer = (ok, detail))
  # The answer's callback, then the text fetch it starts.
  drainPlatformCallbacks()
  drainPlatformCallbacks()
  result = (answer.ok, vm.expansions.val.len > 0, answer.detail)
  s.refreshMacroExpansion(rt)

proc actOnListing*(vm: LowLevelCodeVM; act: LowLevelAct;
                   answer: var LowLevelActResult): SourceLineRef =
  ## The ViewModel half of the pane's `act` — select, menu, a key, the sync
  ## toggle, the editor's caret — shared by a replay session (`lowLevelAct`)
  ## and Edit mode's listing of the compiled C (`edit_services`, which has
  ## no replay). Answers the source line a press, Enter or Go to Source Line
  ## goes to (`line` 0 for none); what "go" means is the caller's (a replay
  ## moves the debugger, Edit mode moves the editor's caret), and so is a
  ## step (`llaStep`), which only a replay can take. Its words, menu and
  ## copied text go to `answer`.
  var jump = SourceLineRef()
  case act.kind
  of llaPress:
    vm.selectInstruction(act.index)
    jump = vm.jumpTargetOf(act.index)
    if jump.line <= 0:
      answer.note = NoSourceLineReason
  of llaActivate:
    jump = vm.jumpTargetOf(vm.selected.val)
    if vm.selected.val < 0:
      answer.note = "no instruction is selected"
    elif jump.line <= 0:
      answer.note = NoSourceLineReason
  of llaRowMenu:
    vm.selectInstruction(act.index)
    answer.menu = vm.lowLevelRowContextMenuOf(act.index)
  of llaMenuChoice:
    let (isLowLevel, wanted) = lowLevelMenuActionOf(act.action)
    if isLowLevel:
      let index = int(act.target.index)
      let rows = vm.instructions.val
      if index < 0 or index >= rows.len or
         rows[index].offset != act.target.line:
        answer.note = "that instruction is no longer listed"
      else:
        let outcome = vm.runRowMenu(index, wanted, send = false)
        answer.note = outcome.note
        answer.copied = outcome.copied
        jump = outcome.jumpTo
  of llaKey:
    if vm.moveSelection(act.operation, act.page) < 0:
      answer.note = "the listing has no instruction"
  of llaToggleSync:
    vm.setSyncEnabled(not vm.syncSettings.val.enabled)
    answer.note = "source syncing is " &
      (if vm.syncSettings.val.enabled: "on" else: "off")
  of llaClearSelection:
    vm.selectInstruction(NoSelectedInstruction)
  of llaSourceCursor:
    vm.setSourceCursor(act.path, act.line)
  of llaStep:
    discard
  jump

proc lowLevelAct*(s: TuiSession; rt: TuiRuntime;
                  act: LowLevelAct): LowLevelActResult =
  ## The pane's act done through the session's `LowLevelCodeVM` (and, for a
  ## move, the engine — `sourceLineJump`, the move the desktop's click asks
  ## for), the panes refreshed.
  if s.ended:
    return LowLevelActResult(note: s.endedNote)
  let vm = s.session.session.lowLevelCodeVM
  if vm.isNil:
    return LowLevelActResult(note: "this session has no low-level code")
  let jump = actOnListing(vm, act, result)
  if act.kind == llaStep:
    let request = vm.instructionStepRequest(act.operation)
    if request.offered:
      try:
        s.session.stepByInstruction(request.command, request.args)
        result.handled = true
        result.moved = true
      except CatchableError as e:
        result.note = "the step by instruction failed: " & e.msg
    else:
      result.note = request.note
  if jump.line > 0:
    try:
      s.session.sourceLineJump(jump.path, jump.line)
      result.moved = true
    except CatchableError as e:
      result.note = "could not go to " & jump.path & ":" & $jump.line &
                    ": " & e.msg
  if result.moved:
    s.moved(rt)
  else:
    s.refreshLowLevel(rt)
  if result.moved and result.note.len > 0:
    rt.app.notification = result.note & " — " & rt.app.notification

# ---------------------------------------------------------------------------
# PLAT-61: the Shell pane (CodeTracer-Shell.md §7)
# ---------------------------------------------------------------------------

proc shellVM*(s: TuiSession): ShellVM =
  if s.isNil or s.session.isNil or s.session.session.isNil: nil
  else: s.session.session.shellVM

proc terminalGroupsVM*(s: TuiSession): TerminalGroupsVM =
  if s.isNil or s.session.isNil or s.session.session.isNil: nil
  else: s.session.session.terminalGroupsVM

proc wireShell*(s: TuiSession; openFolder: proc(path: string): string) =
  ## Give the session's `ShellVM` and `TerminalGroupsVM` their process side
  ## (`native_shell_host`): started the first time each pane is on screen, at
  ## its size; a press on a recorded command opens the recording through
  ## `openFolder` (a new session tab).
  let vm = s.shellVM
  if vm.isNil or not s.shell.isNil:
    return
  s.shell = wireNativeShell(vm, openFolder)
  let tgvm = s.terminalGroupsVM
  if not tgvm.isNil:
    let sess = s
    tgvm.openRecording = vm.openRecording
    tgvm.hostFactory = proc(tab: TerminalTab): ShellHost =
      let n = wireNativeTerminalTab(tab, openFolder)
      sess.extraShells.add n
      tab.shellVM.host

proc shellModelOf*(vm: ShellVM; height: int;
                   groups: TerminalGroupsVM = nil): ShellPaneModel =
  ## The session's `ShellVM` (and active `TerminalGroupsVM` group) as the
  ## pane's value: its words, tabs, profile menu, and rows.
  if vm.isNil:
    return
  result = ShellPaneModel(loaded: true, state: vm.state.val,
                          words: vm.statusWords, note: vm.note.val,
                          lineCount: vm.lineCount,
                          top: vm.visibleTop(max(1, height)),
                          cols: vm.screen.cols, height: vm.screen.rows)
  if not groups.isNil:
    let gid = groups.activeGroupId.val
    result.groupId = gid
    result.activeTabId = groups.activeTabId.val
    result.profileMenu = groups.profileMenuItems(gid)
    let grp = groups.groupById(gid)
    if not grp.isNil:
      for tid in grp.tabIds:
        let t = groups.tabById(tid)
        if not t.isNil:
          result.tabs.add ShellPaneTab(
            tabId: t.tabId,
            title: t.title,
            active: t.tabId == grp.activeTabId,
            isCtShell: t.isCtShell,
          )
  for a in vm.actions:
    result.summaries.add a.actionSummary
  for r in vm.shellRows(max(1, height)):
    result.rows.add ShellPaneRow(line: r.line, mark: r.mark, tone: r.tone,
                                 action: (if r.mark == srmNone: -1
                                          else: r.action),
                                 runs: r.runs, cursorCol: r.cursorCol,
                                 text: r.text)

proc refreshShell*(s: TuiSession; rt: TuiRuntime) =
  ## The pane's value now — and the shell started, or resized, to the pane's
  ## text area when the pane is on screen (§7.2: it runs at the pane's size).
  let vm = s.shellVM
  if s.ended or vm.isNil:
    rt.app.shellPane = ShellPaneModel()
    return
  let area = rt.shellPaneArea()
  if area.width > 0 and area.height > 1:
    let (cols, rows) = shellPaneSize(area)
    if vm.state.val == sssIdle:
      vm.startShell(cols, rows)
    elif vm.state.val == sssRunning:
      vm.resizeShell(cols, rows)
  rt.app.shellPane = shellModelOf(vm, vm.screen.rows, groups = s.terminalGroupsVM)

proc shellPidOf*(s: TuiSession; vm: ShellVM): int =
  ## The OS process of the shell `vm` shows (the session's own or a terminal
  ## tab's), -1 when none runs for it.
  if s.isNil or vm.isNil: return -1
  if not s.shell.isNil and s.shell.vm == vm and not s.shell.session.isNil:
    return s.shell.session.pid
  for extra in s.extraShells:
    if extra.vm == vm and not extra.session.isNil:
      return extra.session.pid
  -1

proc pumpShell*(s: TuiSession; rt: TuiRuntime): bool =
  ## The idle tick: what every shell wrote and reported since the last tick,
  ## into its model; whether the active pane changed.
  if s.ended or s.shell.isNil:
    return false
  let activeVm = s.shellVM
  let before = if activeVm.isNil: 0 else: activeVm.revision.val
  discard s.shell.pumpShell(0)
  for extra in s.extraShells:
    discard extra.pumpShell(0)
  if not activeVm.isNil and activeVm.revision.val != before:
    s.refreshShell(rt)
    return true
  # The pane may have come on screen (or moved) since the last tick.
  let area = rt.shellPaneArea()
  if area.width > 0 and not activeVm.isNil and activeVm.state.val == sssIdle:
    s.refreshShell(rt)
    return true
  false

proc shellAct*(s: TuiSession; rt: TuiRuntime; act: ShellAct): ShellActResult =
  ## The pane's act done through the session's `ShellVM` / `TerminalGroupsVM`,
  ## the pane refreshed.
  if s.ended:
    return ShellActResult(note: s.endedNote)
  let vm = s.shellVM
  if vm.isNil:
    return ShellActResult(note: "this session has no shell")
  case act.kind
  of shaKey:
    let route = vm.pressKey(shellKeyOfChord(act.chord))
    result.toApp = route.kind == skrApp
    if route.kind == skrConsumed:
      result.note = vm.note.val
  of shaText:
    vm.sendInput(act.text)
  of shaPress:
    result.note = vm.activateAction(act.action)
  of shaScroll:
    vm.scrollShell(act.delta, vm.screen.rows)
  of shaScrollTo:
    vm.scrollShellTo(act.top, vm.screen.rows)
  of shaFit:
    if vm.state.val == sssIdle: vm.startShell(act.cols, act.rows)
    else: vm.resizeShell(act.cols, act.rows)
  of shaNewTab:
    let tgvm = s.terminalGroupsVM
    if not tgvm.isNil:
      let tab = tgvm.createTerminal(profileId = act.text)
      if not tab.isNil:
        result.note = "opened terminal: " & tab.title
  of shaActivateTab:
    let tgvm = s.terminalGroupsVM
    if not tgvm.isNil:
      discard tgvm.activateTab(act.action)
  of shaCloseTab:
    let tgvm = s.terminalGroupsVM
    if not tgvm.isNil:
      let tab = tgvm.tabById(act.action)
      let closedVm = if tab.isNil: nil else: tab.shellVM
      let title = if tab.isNil: "" else: tab.title
      if tgvm.closeTab(act.action):
        # The tab's PTY is gone (`closeTab` stopped it): its process side
        # leaves the pump too.
        var kept: seq[NativeShell] = @[]
        for extra in s.extraShells:
          if extra.vm == closedVm: extra.closeNativeShell()
          else: kept.add extra
        s.extraShells = kept
        result.note = "closed terminal: " & title
  of shaConfigureProfiles:
    let tgvm = s.terminalGroupsVM
    if not tgvm.isNil:
      let why = tgvm.triggerConfigureProfiles()
      result.note = if why.len > 0: why else: "terminal profile settings opened"
  # The shell's echo of a key arrives a moment later; take what is there.
  discard s.shell.pumpShell(0)
  for extra in s.extraShells:
    discard extra.pumpShell(0)
  s.refreshShell(rt)

# ---------------------------------------------------------------------------
# PLAT-54: Agent Activity
# ---------------------------------------------------------------------------

proc agentModelOf*(host: NativeAgentHost;
                   prior: AgentPaneModel): AgentPaneModel =
  ## The session's `AgentActivityVM` as the pane's value: the shared feed's
  ## rows, the prompt (typed, or the desktop's placeholder), Send or Stop.
  ## The reading position (`scroll`) is the pane's own, kept.
  result = AgentPaneModel(loaded: not host.isNil, scroll: prior.scroll)
  if host.isNil:
    return
  result.rows = host.feedRows()
  let typed = host.vm.inputValue.val
  result.promptIsPlaceholder = typed.len == 0
  result.prompt = if typed.len > 0: typed else: promptPlaceholder(host.vm)
  result.working = host.vm.isLoading.val
  if not prior.loaded:
    result.scroll = initFeedScroll()

proc refreshAgent*(s: TuiSession; rt: TuiRuntime) =
  rt.app.agent = agentModelOf(s.agent, rt.app.agent)

proc pumpAgent*(s: TuiSession; rt: TuiRuntime): bool =
  ## Apply what a live agent sent since the last tick (the loop calls this
  ## on its idle tick); whether the pane's value changed.
  if s.isNil or s.agent.isNil:
    return false
  let polled = s.agent.poll()
  if not polled and not s.agent.changed:
    return false
  s.agent.changed = false
  let before = rt.app.agent
  s.refreshAgent(rt)
  if s.agent.message.len > 0:
    rt.app.notification = s.agent.message
    s.agent.message = ""
  rt.app.agent != before

proc agentPress*(s: TuiSession; rt: TuiRuntime; row, button: int): string =
  ## A press on Agent Activity row `row` (`button` -1 for the row itself).
  if s.isNil or s.agent.isNil:
    return "this session has no Agent Activity"
  let rows = rt.app.agent.rows
  if row < 0 or row >= rows.len:
    return ""
  let r = rows[row]
  let action = if button < 0: r.press
               elif button < r.buttons.len: r.buttons[button]
               else: AgentFeedAction()
  if action.kind == faNone:
    return ""
  # The host, held: `[Open recording]` can replace this session, and the
  # host then moves onto the session that replaced it (`rehome`), leaving
  # `s.agent` nil.
  let host = s.agent
  discard host.runFeed(r, action)
  host.changed = false
  rt.app.agent = agentModelOf(host, rt.app.agent)
  result = host.message
  host.message = ""

proc agentPrompt*(s: TuiSession; rt: TuiRuntime; text: string): string =
  if s.isNil or s.agent.isNil:
    return "this session has no Agent Activity"
  result = s.agent.sendPrompt(text)
  s.refreshAgent(rt)

proc agentAttach*(s: TuiSession; rt: TuiRuntime; context: string;
                  mustExist = true): string =
  ## The prompt's "add context" menu: `context` attached to the next prompt
  ## (`native_agent_host.attachContext`). The status line's words.
  if s.isNil or s.agent.isNil:
    return "this session has no Agent Activity"
  discard s.agent.attachContext(context, mustExist)
  s.agent.changed = false
  s.refreshAgent(rt)
  result = s.agent.message
  s.agent.message = ""

proc agentStop*(s: TuiSession; rt: TuiRuntime): string =
  if s.isNil or s.agent.isNil:
    return ""
  s.agent.stopAgent()
  "the agent stops after its current turn"

proc pumpFindInFiles*(s: TuiSession; rt: TuiRuntime): bool =
  ## Advance the search in flight (the loop calls this on its idle tick);
  ## whether the pane's value changed.
  if s.ended:
    return false
  discard nativeFindInFiles.pump()
  let before = rt.app.search
  s.refreshSearch(rt)
  rt.app.search != before

proc showSearchResult*(s: TuiSession; rt: TuiRuntime; index: int): string =
  ## PLAT-57 (K35, `search.next-result`): result `index` selected and its file
  ## shown in the editor at its line, the match selected and the caret on it
  ## — read from the recording, as a file opened from the Files pane is; the
  ## recording position does not move (Editor-Pane.md: a Find-in-Files row
  ## click deliberately does not). "" when it opened, else why not.
  if s.ended:
    return s.endedNote
  let vm = s.session.session.searchResultsVM
  if vm.isNil:
    return "there are no search results"
  let rows = vm.results.val
  if index < 0 or index >= rows.len:
    return "there is no such search result"
  vm.selectResult(index)
  let row = rows[index]
  rt.app.viewedFile = row.path
  s.showViewedFile(rt, force = true)
  if rt.app.viewedFile.len == 0:
    s.refreshSearch(rt)
    return rt.app.notification
  let paneRows = max(1, rt.sourcePaneRows())
  rt.app.source.viewportTop = max(1, row.line - paneRows div 3)
  let column = if row.matchStart > 0 and row.matchStart <= row.text.len:
                 row.text[0 ..< row.matchStart].runeLen
               else: 0
  let buf = rt.debugBuffer()
  if not buf.isNil and buf.path == row.path:
    buf.moveCaretTo(row.line - 1, column)
    if row.matchLength > 0:
      let width = row.text[row.matchStart ..<
                           min(row.text.len,
                               row.matchStart + row.matchLength)].runeLen
      buf.doc.extendSelectionTo(row.line - 1, column + width)
    rt.app.caret = (buf.path, buf.caretLine, buf.caretColumn + 1)
  else:
    rt.app.caret = (row.path, row.line, column + 1)
  s.refreshSearch(rt)
  # The list keeps the selected row in view.
  let at = rt.app.search.rowOfResult(index)
  if at >= 0:
    let under = rt.paneBodyRows(paneSearch)
    rt.app.search.scrollTop = rt.app.search.revealRow(at, max(1, under - 3))
  rt.app.notification = "opened " & row.path & ":" & $row.line
  ""

proc showFileAt*(s: TuiSession; rt: TuiRuntime; path: string;
                 line, col: int): string =
  ## PLAT-55 (K35) in a replay's Debug mode: a Problems row's file shown in
  ## the editor at its line, the caret there — read from the recording, as a
  ## Find in Files result is (`showSearchResult`); the recording position
  ## does not move. "" when it opened, else why not.
  if s.ended:
    return s.endedNote
  rt.app.viewedFile = path
  s.showViewedFile(rt, force = true)
  if rt.app.viewedFile.len == 0:
    return if rt.app.notification.len > 0: rt.app.notification
           else: path & " is not in this recording"
  let paneRows = max(1, rt.sourcePaneRows())
  rt.app.source.viewportTop = max(1, line - paneRows div 3)
  let column = max(1, col) - 1
  let buf = rt.debugBuffer()
  if not buf.isNil and buf.path == path:
    buf.moveCaretTo(line - 1, column)
    rt.app.caret = (buf.path, buf.caretLine, buf.caretColumn + 1)
  else:
    rt.app.caret = (path, line, column + 1)
  ""

proc toggleSearchOption*(s: TuiSession; rt: TuiRuntime;
                         operation: string): string =
  ## One of Find in Files' toggles flipped by its operation
  ## (`search.toggle-case`, `-whole-word`, `-regex`) — a press on it, or its
  ## key in the field — and a search that ran runs again with it (the
  ## ViewModel's rule). The words the status line shows.
  if s.ended:
    return s.endedNote
  let vm = s.session.session.searchResultsVM
  if vm.isNil:
    return "this session has no Find in Files"
  let (known, which) = searchOptionOf(operation)
  if not known:
    return "`" & operation & "` is no Find in Files option"
  vm.toggleOption(which)
  s.refreshSearch(rt)
  SearchOptionTitles[which] & (if vm.options.val.isOn(which): " on" else: " off")

proc stepSearchResult*(s: TuiSession; rt: TuiRuntime; delta: int): string =
  ## `search.next-result` / `search.previous-result`: the next / previous
  ## result, wrapping (`SearchResultsVM.stepResult`), shown.
  if s.ended:
    return s.endedNote
  let vm = s.session.session.searchResultsVM
  if vm.isNil or vm.results.val.len == 0:
    return "there are no search results"
  s.showSearchResult(rt, vm.stepResult(delta))

proc refreshOrigins(s: TuiSession; rt: TuiRuntime) =
  ## PLAT-51: the origin chains open in the Variables pane, read at THIS stop
  ## (an origin is the current value's), one line per hop.
  var origins = initTable[string, seq[OriginHopRow]]()
  for path in rt.app.openOrigins:
    let name = variablePathOf(path)
    try:
      origins[path] = s.session.loadValueOrigin(name).originHopRows
    except CatchableError:
      origins[path] = @[]
  rt.app.variables.origins = origins
  # PLAT-70 Part E: a cursor on a hop the chain read at THIS stop no longer
  # has (a closed chain, a shorter one) goes to the last hop, or to the
  # variable.
  let v = rt.app.variables
  if v.selectedHop >= 0:
    let hops = origins.getOrDefault(v.selected).len
    rt.app.variables.selectedHop = min(v.selectedHop, hops - 1)

proc refresh*(s: TuiSession; rt: TuiRuntime)
proc emitCollabDelta*(s: TuiSession)

proc showTracepointHits(s: TuiSession; rt: TuiRuntime;
                        hits: seq[TracepointSweepHit]; title: string) =
  ## A sweep's hits over the body, as the desktop's tracepoint editor lists
  ## them under the line — one `:tracepoint`'s, or the program menu's "Run
  ## All Tracepoints" (M76). The values of the hits the overlay shows are read
  ## as it scrolls (Q4).
  let sess = s.session
  var held = hits
  let text = sess.tracepointHitsText(held, 0)
  rt.app.content = ContentOverlay(
    refill: proc(top: int): string = sess.tracepointHitsText(held, top),
    open: true,
    title: title,
    text: (if text.len > 0: text else: "the line never ran"))
  if hits.len == 0:
    rt.app.content.refill = nil

proc runTracepointSweep(s: TuiSession; rt: TuiRuntime;
                        request: TracepointRequest): int =
  ## PLAT-50: one tracepoint swept over the recording; its hits shown, the
  ## panes refreshed (the point list and the gutter carry it). Answers how
  ## many hits.
  ##
  ## A sweep the engine REFUSED raises `TracepointRefusedError` with the
  ## engine's sentence, which the interpreter reports as the command's
  ## outcome on the notification line. The panes are refreshed first: the
  ## session goes on, and the screen shows it at the stop it is at.
  inc s.tracepointsRun
  var hits: seq[TracepointSweepHit] = @[]
  try:
    hits = s.session.runTracepoints(@[TracepointSweepSpec(
      tracepointId: s.tracepointsRun - 1, path: request.path,
      line: request.line, expression: request.expression)])
  except DapRequestRefusedError as e:
    s.refresh(rt)
    raise newException(TracepointRefusedError, tracepointRefusalText(e.msg))
  s.showTracepointHits(rt, hits,
    "tracepoint `" & request.expression & "` at " &
    request.path.extractFilename & ":" & $request.line & " — " &
    $hits.len & " hit(s)")
  s.refresh(rt)
  hits.len

proc buildSourceModel(s: TuiSession; rt: TuiRuntime; tick: uint64) =
  ## The source pane's model at the stop: its lines, the flow's dimming, and
  ## the values beside the lines — rendered through the running plugins'
  ## visualisers (their summaries and computed answers), so a value a plugin
  ## renders reads alike here and in the Variables pane. The checkout's tier
  ## is NOT applied beside the lines: GPUI's editor does not apply it either,
  ## and the two native editors must draw the same values at a stop
  ## (`test_plat42_inline_values_terminal`).
  let vis = if s.pluginVisualisers.isNil: newSeq[Visualiser]()
            else: s.pluginVisualisers()
  let editorVM = s.session.session.editorVM
  let flowVM = s.session.session.flowVM
  # PLAT-29: the locals were requested at a stop, and are drawn beside the
  # source only while the debugger is still at it — reconciled against the
  # store's stop timeline on the way to the pane. `loadStopPanes` above is
  # synchronous, so on this host the answer is always current by now; the
  # withheld arm is observed by `test_plat29_inline_values.nim`.
  let values = s.valueGate.installable(
    s.session.session.store,
    inlineValuesOf(s.state, tuiRowBudget(max(1, rt.width), false), vis))
  let notTaken =
    if editorVM.isNil or flowVM.isNil or not editorVM.showFlowOverlay.val: @[]
    else: notTakenLinesOf(flowVM.styledLines.val)
  # THE FLOW'S VALUES ON EVERY LINE IT REACHED — the one rule GPUI's editor
  # draws too (`editor_surface.flowValuesByLine`), with the overlay.
  # Only the band the pane draws, and one screen either side, is presented
  # (Omniscience-Flow.md "A flow value is presented when it is drawn").
  let screen = max(1, s.source.viewportHeight.val)
  let top = max(1, s.source.viewportTop.val)
  let flowVisible = not editorVM.isNil and editorVM.showFlowOverlay.val
  let flowValues = flowValuesByLine(
    flowVM, s.source.path.val, int(tick),
    flowVisible, vis,
    firstLine = top - screen, lastLine = top + 2 * screen)
  # Install bundled tree-sitter AST condition extraction on the native TUI
  # host and project per-condition highlights from the shared FlowVM window.
  installTreeSitterConditionExtractor()
  let condSpans = flowConditionHighlights(
    flowVM, s.source.path.val, s.source.heldLines.val, int(tick),
    visible = flowVisible, firstLine = s.source.heldFirstLine.val)
  rt.app.source = sourcePaneModelFor(
    s.source, s.session.session.store.degraded.sourceAvailability.val,
    points = s.points,
    notTakenLines = notTaken,
    inlineValues = values,
    lineValues = flowValues,
    conditionSpans = condSpans)

proc askPlugins(s: TuiSession) =
  ## The values on screen, to the plugins' computed visualisers.
  if not s.askPluginVisualisers.isNil:
    s.askPluginVisualisers(s.onScreenValues())

proc renderValuesAgain*(s: TuiSession; rt: TuiRuntime) =
  ## A plugin's visualisers changed (new rows, or a computed visualiser's
  ## answers for the values on screen arrived): every surface that renders
  ## values through them is rendered again — the Variables pane, the
  ## scratchpad and the editor's values — without asking the replay for
  ## anything. A file opened from the Files pane keeps the editor.
  if s.isNil or s.ended or s.pluginVisualisers.isNil:
    return
  rt.app.variables.visualisers = s.visualisersOnScreen()
  s.refreshScratchpad(rt)
  if rt.app.viewedFile.len == 0:
    s.buildSourceModel(rt, s.session.getCurrentRRTicks())
  s.askPlugins()

proc refresh*(s: TuiSession; rt: TuiRuntime) =
  ## Rebuild every pane's model from the CURRENT stop, and re-point the
  ## dispatcher and the command context at it.
  ##
  ## One function rather than five, called from exactly two places (after the
  ## open and after each pumped move), which is what makes "the panes agree with
  ## each other" a property of the code rather than of the caller remembering
  ## the order.
  if s.ended:
    return
  # The checkout's project definitions, read on the session's first refresh.
  s.wireDefinitions(rt)
  let tick = s.session.getCurrentRRTicks()

  serveSourceWindow(s, tick)
  # The flow overlay reads the SAME facts GPUI's `editorSurfaceFor` reads —
  # `FlowVM.styledLines`, through `notTakenLinesOf` — and honours the same
  # `EditorVM.showFlowOverlay` toggle.
  let frames = framesFromStackTrace(s.stackBody())
  rt.app.callStack = callStackModelFor(frames, s.entryFile)
  # PLAT-47: THE CALL TRACE — the section of it the store holds, which the
  # pane pages through as the reader scrolls (`pageCallTrace`).
  s.callTraceStack = @[]
  for f in frames:
    s.callTraceStack.add f.name
  s.pageCallTrace(rt)
  rt.app.callTraceLoaded = s.callTraceAsked
  # PLAT-47: the replay's Files pane. Only when the pane holds nothing else —
  # Edit mode fills it with the project walk (`runtime.enterEdit…`), and a
  # stop must not replace that with the recording's tree.
  if rt.app.fileTree.isEmpty:
    rt.app.fileTree = s.files

  # THE LOCALS ARE LOADED BEFORE THE SOURCE MODEL IS BUILT, because the source
  # pane's inline values are read from them. Until 2026-09-23 the model was
  # built first and passed no values at all, so the shipped terminal drew no
  # inline value on any line (PLAT22-PG3's re-measurement found it).
  # PLAT-60: the Low Level Code listing is asked for at this stop only while
  # the pane is on screen.
  let lowLevel = s.session.session.lowLevelCodeVM
  if not lowLevel.isNil:
    lowLevel.setShown(rt.lowLevelPaneShown())
  discard s.session.loadStopPanes()

  # The flow overlay reads the SAME facts GPUI's `editorSurfaceFor` reads —
  # `FlowVM.styledLines`, through `notTakenLinesOf` — and honours the same
  # `EditorVM.showFlowOverlay` toggle. The inline values come from the SAME
  # producer GPUI's editor uses — `editor_surface.inlineValuesOf` over
  # `StateVM`, presented at this medium's row budget — so the two native
  # editors cannot show two different sets of values for one stop. A running
  # plugin's visualisers apply to them as they apply to the Variables pane.
  s.buildSourceModel(rt, tick)
  let vis = s.visualisersOnScreen()
  # PLAT-50: A FILE OPENED FROM THE FILES PANE stays in the editor until the
  # debugger moves (`applyOutcome` clears `viewedFile` on every move).
  if rt.app.viewedFile.len > 0:
    s.showViewedFile(rt)

  # PLAT-40. The Points pane reads the same points the gutter just drew.
  rt.app.points = pointListPaneModelOf(
    s.session.session.store.pointList.rows.val)
  # PLAT-57: Find in Files, this session's.
  s.refreshSearch(rt)
  # PLAT-58: the Requests pane, this session's.
  s.refreshRequests(rt)
  # PLAT-60: the Low Level Code pane, this session's.
  s.followStopWithGeneratedC(rt)
  s.refreshLowLevel(rt)
  s.refreshMacroExpansion(rt)
  # PLAT-61: the Shell pane, this session's.
  s.refreshShell(rt)

  let locals = s.session.getLocals()
  s.valueTimeline.observeStop(tick, locals)
  # M71 (#838): the pane's reading position is the reader's too — a click on
  # a history entry moves the debugger, and the reader stays where they were
  # in the history (the painter clamps it to the new stop's rows).
  # HSF-V2: the Variables pane REPORTS what it shows (its layout rectangle's
  # rows and columns, scrolled to the reader's row); the stop loader sizes the
  # locals it asks for at the next stop from it.
  if not s.state.isNil:
    s.state.setViewport(cellPaneViewport(
      rt.paneBodyRows(paneState), rt.paneBodyCols(paneState),
      rt.app.variables.scrollTop))
  # PLAT-70 Part E: THE CURSOR IS THE READER'S TOO — a seek from a hop
  # (`Enter`) is a stop, and the cursor must still be on that hop after it,
  # so `Escape` closes the chain it is in. The pane's cursor and the shown
  # operands go into the shared StateVM, which the model below is read from.
  if not s.state.isNil:
    publishSelection(s.state, rt.app.variables)
    s.state.selectedHop.val = rt.app.variables.selectedHop
    s.state.openOperands.val = rt.app.variables.openOperands.toHashSet
  rt.app.variables = variablesModelFor(s.state, s.valueTimeline, tick,
                                       tickLabel = "tick " & $tick,
                                       scrollTop = rt.app.variables.scrollTop)
  # THE CHECKOUT'S VISUALISERS, on the pane every recorded value reaches.
  rt.app.variables.visualisers = vis
  # And the stop's values, to the plugins' computed visualisers: their
  # answers arrive later and the values are rendered again then.
  s.askPlugins()
  if not s.state.isNil:
    rt.app.variables.selectedHop =
      if rt.app.variables.selected.len > 0: s.state.selectedHop.val else: -1
    for key in s.state.openOperands.val: rt.app.variables.openOperands.add key
  # PLAT-51: the pane's open histories and origins, its watches and the
  # name column's width — the user's, carried across stops.
  rt.app.variables.histories = rt.app.openHistories
  rt.app.variables.watches =
    if s.state.isNil: @[] else: s.state.watchExpressions.val
  rt.app.variables.nameCells = rt.app.variablesNameCells
  s.refreshOrigins(rt)

  # The stop's tick (the status line's location, `path:line#tick`) and the
  # recording's last one. `int` rather than `uint64`: a recording long enough
  # to overflow it would have overflowed the scrubber's column mapping first.
  rt.app.tick = int(tick)
  rt.app.totalTicks = int(s.bounds.maxTick)
  let sess = s
  # PLAT-49 part B: THE COLUMNS ARE THE USER'S, not the stop's — the model is
  # rebuilt at every stop, and the columns shown, hidden and reordered
  # (`:column-*`, the omnibar's column commands) are carried across.
  let keptColumns = rt.app.eventLog.columns
  # PLAT-50: and so is the ORDER a header click chose — the pages are asked
  # for in it (read when a page is fetched, so a reorder applies at once).
  let keptOrder = rt.app.eventLog.order
  # PLAT-51: and so is WHERE THE READER IS in the log — the scrubber moves the
  # view, a row click moves the debugger, and the view must not jump back to
  # the top because the debugger moved.
  let keptScroll = rt.app.eventLog.scrollTop
  let keptSelected = rt.app.eventLog.selected
  let runtime = rt
  rt.app.eventLog = eventLogModelFor(
    proc(offset, limit: int): EventPage =
      var rows: seq[EventRow] = @[]
      try:
        # PLAT-51: naming the stop's tick, so the answer also says which row
        # of the whole log is "now" — the scrubber's mark.
        rows = sess.loadedEventRows(offset, limit, runtime.app.eventLog.order)
      except CatchableError:
        discard
      let ev = sess.session.session.store.eventLog
      EventPage(rows: rows, atEnd: rows.len < limit,
                total: (if ev.totalReported.val: ev.recordsTotal.val
                        else: -1)),
    currentTick = tick, pageSize = rt.eventLogPageRows)
  if keptColumns.order.len > 0:
    rt.app.eventLog.columns = keptColumns
  rt.app.eventLog.order = keptOrder
  s.refreshScratchpad(rt)
  s.refreshTerminalOutput(rt)
  rt.app.location = s.session.getCurrentFile() & ":" &
                    $s.session.getCurrentLine()
  # THE PANE DOES NOT FETCH WHILE IT PAINTS — `app/views/event_log.nim`'s
  # header states that as the rule that keeps painting a pure function of what
  # is held — so a caller that wants rows asks for them. A caller that forgets
  # gets `elrPending` rows, which is exactly what the first run of this loop
  # showed: five `…` lines under a `TRACEPOINTS loading` title.
  rt.app.eventLog.ensureWindow(0, rt.eventLogBodyRows)
  rt.app.eventLog.current = s.session.session.store.eventLog.currentIndex.val
  if keptScroll > 0:
    rt.app.eventLog.scrollTop = event_log.clampScrollTop(
      keptScroll, rt.app.eventLog.knownTotal, rt.eventLogBodyRows)
    rt.app.eventLog.ensureWindow(rt.app.eventLog.scrollTop, rt.eventLogBodyRows)
  rt.app.eventLog.selected = keptSelected

  # PLAT-48: the top bar reads the transport ViewModel for which controls
  # are available, and the omnibar searches the session's files and the
  # call trace section the store now holds.
  rt.app.controls = s.controls
  rt.app.filesVM = s.session.session.fileTreeVM
  rt.app.store = s.session.session.store
  rt.app.refreshOmnibarIndex()

  rt.dispatcher = Dispatcher(
    controls: s.controls,
    timeline: s.timeline,
    calltrace: s.calltrace,
    state: s.state,
    origin: s.origin,
    originNav: s.originNav,
    services: CommandServices(
      setBreakpoint: proc(path: string; line: int): bool =
        sess.toggleBreakpoint(path, line),
      # PLAT-50: `:tracepoint <expr>` RUNS — the sweep over the whole
      # recording (`ct/run-tracepoints`), its hits shown over the body as the
      # desktop's tracepoint editor lists them under the line, the point on
      # the point list and in the gutter. Until now the shipped terminal
      # composed the request and said no sweep service was wired.
      runTracepoint: proc(request: TracepointRequest): int =
        sess.runTracepointSweep(runtime, request),
      setTheme: rt.themeService))
  rt.context = CommandContext(
    file: s.session.getCurrentFile(),
    line: s.session.getCurrentLine(),
    tick: tick,
    frameCount: frames.len,
    targets: targetsFor(s.bounds, s.callBoundaries, s.mutations),
    # A move rebuilds the Variables model with nothing selected; a click on
    # a row sets this (`runtime.routePaneClick`).
    selectedVariable: "",
    functions: @[])
  s.emitCollabDelta()

proc followPaneViewport*(s: TuiSession; rt: TuiRuntime; pane: PaneKind) =
  ## `pane`'s rectangle changed size at the SAME stop: the pane reports its
  ## new viewport and holds what that viewport shows (Viewport-Driven-Loading
  ## V1), without rebuilding every pane from the stop as `refresh` does. That
  ## rebuild re-asks the engine for the stack, every variable's origin and
  ## the event log's first page; repeated for every frame of a dragged split,
  ## it is what the editor-hosted front-ends waited on.
  ##
  ## A pane not listed here draws what it holds at any size.
  if s.ended:
    return
  case pane
  of paneCalltrace:
    s.pageCallTrace(rt)
  of paneState:
    # The stop loader sizes the NEXT stop's locals from it (HSF-V2).
    if not s.state.isNil:
      s.state.setViewport(cellPaneViewport(
        rt.paneBodyRows(paneState), rt.paneBodyCols(paneState),
        rt.app.variables.scrollTop))
  of paneEventLog:
    rt.app.eventLog.ensureWindow(rt.app.eventLog.scrollTop,
                                 rt.eventLogBodyRows)
  of paneTerminalOutput:
    rt.app.terminalOutput.ensureShown(rt.terminalOutputRows())
  else:
    discard

proc recordedSourceText*(s: TuiSession; path: string):
    tuple[ok: bool, text, message: string] =
  ## PLAT-68: a file of the RECORDING, whole — the source provider's
  ## generation 0, what the Debug-mode editor shows — for the read-only
  ## document its keys act on (`runtime.debugBuffer`). The same fetch
  ## `showViewedFile` makes for a clicked file.
  var fetched = SourceFetch(status: sfsProviderUnavailable,
                            detail: "the provider callback never ran")
  s.provider.fetch(SourceLineRequest(path: path, sourceGeneration: 0,
                                     sourceDigest: "", firstLine: 1,
                                     lastLine: high(int32)),
                   proc(f: SourceFetch) = fetched = f)
  drainSourceCallbacks()
  let lines = if fetched.fileLines.len > 0: fetched.fileLines
              else: fetched.lines
  if lines.len == 0:
    return (false, "", "could not read " & path & ": " & fetched.detail)
  (true, lines.join("\n") & "\n", "")

proc showViewedFile(s: TuiSession; rt: TuiRuntime; force = false) =
  ## PLAT-50 (K17): the editor shows `rt.app.viewedFile` — a file the user
  ## clicked in the Files pane — read whole from the recording through the
  ## same source provider the stop's file comes from (generation 0, the
  ## recorded one), with its breakpoints in the gutter. The execution
  ## pointer is drawn only when the debugger is IN that file. The desktop
  ## opens such a file in a tab of its own (`FilesystemVM.openFile` →
  ## `openTab`); this editor has one tab, so the file takes it until the
  ## debugger next moves, as the desktop's editor then switches back to the
  ## location's file.
  let path = rt.app.viewedFile
  # The stop's own file is the editor's already — unless a caller FORCES the
  # whole file (a Find in Files result, PLAT-57, shown at a line the stop's
  # window may not hold), with the execution pointer where it is.
  let stopFile = path == s.source.path.val
  if stopFile and not force:
    rt.app.viewedFile = ""
    return
  let executionLine = if stopFile: s.source.executionLine.val else: 0
  var fetched = SourceFetch(status: sfsProviderUnavailable,
                            detail: "the provider callback never ran")
  s.provider.fetch(SourceLineRequest(path: path, sourceGeneration: 0,
                                     sourceDigest: "", firstLine: 1,
                                     lastLine: high(int32)),
                   proc(f: SourceFetch) = fetched = f)
  drainSourceCallbacks()
  if fetched.fileLines.len == 0 and fetched.lines.len == 0:
    rt.app.notification = "could not open " & path & ": " & fetched.detail
    rt.app.viewedFile = ""
    return
  let lines = if fetched.fileLines.len > 0: fetched.fileLines
              else: fetched.lines
  let top = if rt.app.source.path == path: max(1, rt.app.source.viewportTop)
            else: 1
  rt.app.source = initSourcePaneModel(
    path = path,
    revisionLabel = "@0",
    provenance = provenanceFor(savVerified),
    firstHeldLine = 1,
    heldLines = lines,
    totalLineCount = lines.len,
    viewportTop = top,
    executionLine = executionLine,
    marks = marksForFile(s.points, path),
    columnMarks = columnMarksForFile(s.points, path))
  rt.app.fileTree.openPath = path

proc setFlowOverlay*(s: TuiSession; shown: bool) =
  ## Show or hide the flow overlay for this session — `EditorVM`'s own toggle,
  ## the one the GPUI front-end's `--no-flow-overlay` sets too.
  if not s.session.session.editorVM.isNil:
    s.session.session.editorVM.showFlowOverlay.val = shown

proc toggleCallChildren*(s: TuiSession; rt: TuiRuntime; index: int64) =
  ## PLAT-49 part B: expand or collapse the children of the call at trace
  ## `index` (`session_driver.toggleCallChildren`, the desktop's toggle) and
  ## redraw the pane from the section the pane shows, read again.
  if s.ended:
    return
  let why = s.session.toggleCallChildren(index)
  if why.len > 0:
    rt.app.notification = why
    return
  rt.app.callTrace = s.callTraceModelOf(rt)

proc describe*(s: TuiSession): string

proc noteWhere(s: TuiSession; rt: TuiRuntime) =
  ## PLAT-50: after a click moved the debugger, the status line says where it
  ## landed — as a step names what it did — instead of keeping the note of
  ## whatever happened before (it kept the startup's `main.py:1 tick 0`).
  if not s.collab.isNil and s.collab.connected:
    rt.app.notification = s.collab.statusText()
  else:
    rt.app.notification = s.describe()

proc moved(s: TuiSession; rt: TuiRuntime) =
  ## A click moved the debugger: the panes follow it, and the status line
  ## says where it landed.
  rt.app.viewedFile = ""
  s.refresh(rt)
  s.noteWhere(rt)

proc applyPaneClick(s: TuiSession; rt: TuiRuntime; c: PaneClickRequest) =
  ## PLAT-50: a click in a pane that needs the session — the shared
  ## operations of `headless_app/pane_clicks.ClickInventory`.
  let session = s.session
  case c.kind
  of pcNone: discard
  of pcVcsDiff, pcVcsCommit:
    discard   # the VCS source's (`vcs_source.applyClick`)
  of pcTestsRun, pcTestsRefresh, pcTestsOpen, pcTestsOpenIn, pcTestsRunIn,
     pcRunProgramIn:
    discard   # the Test Results source's (`test_results_source.applyClick`)
  of pcFrameSeek:
    # PLAT-51: the frame viewer's own scrubber (CodeTracer-TUI-Graphics.md
    # §4, Visual-Replay.md's Scrub Slider): the frame under the pointer,
    # requested while held (the ViewModel's request serial drops a stale
    # answer) and settled where it is released.
    applyFrameSeek(s.frames, rt.app.frameViewer, int(c.index))
  of pcTerminalView:
    # PLAT-52: the Terminal Output's view toggle — the ViewModel's choice,
    # remembered for this recording (`native_host.loadRecordingPanes` wires
    # the memory).
    let vm = session.session.terminalOutputVM
    if not vm.isNil:
      vm.setView(if c.text == $tvScreen: tvScreen else: tvLines)
      if vm.view.val == tvLines and c.text == $tvScreen:
        rt.app.notification = "this recording's output drives no screen"
    s.refreshTerminalOutput(rt)
  of pcToggleInlineBreakpoint:
    # Shift+F9 and the menu's entry (Editor-Pane.md § Inline breakpoints). Clamped
    # to the line's last column by the one rule; column 1 is a line breakpoint.
    if session.toggleInlineBreakpoint(c.path, c.line, c.column, c.lastColumn):
      rt.app.notification = "inline breakpoint toggled at line " & $c.line &
                            ", column " & $c.column
    else:
      rt.app.notification = "the engine refused a breakpoint at " & c.path &
                            ":" & $c.line & ":" & $c.column
    s.refresh(rt)
  of pcCallJump:
    # K15 / the editor menu's call jumps (`ct/source-call-jump`).
    try:
      session.sourceCallJump(c.path, c.line, c.text, c.behaviour)
    except CatchableError as e:
      # The engine may have reached the line before finding no call there:
      # the panes follow wherever it is, then say why.
      rt.app.viewedFile = ""
      s.refresh(rt)
      rt.app.notification = "could not go to the call of " & c.text & ": " &
                            e.msg
      return
    s.moved(rt)
  of pcEventOrder:
    # K26: the engine orders the log (`ct/event-load`'s `sortKey`); the pane
    # pages through it in that order from the top.
    rt.app.eventLog.reorder(c.order)
    rt.app.eventLog.ensureWindow(0, rt.eventLogBodyRows)
    rt.app.notification =
      if c.order == RecordedEventOrder: "event log in recorded order"
      else: "event log ordered by " & eventLogColumnTitle(c.order.column) &
            (if c.order.ascending: ", ascending" else: ", descending")
  of pcScratchpadAdd:
    # K23 / K36: "Add value to scratchpad" / Ctrl+click / "Add all values".
    for (name, value) in c.values:
      session.addToScratchpad(name, value)
    s.pinValues(c.values)
    s.refreshScratchpad(rt)
    rt.app.notification =
      if c.values.len == 1: "added " & c.values[0].name & " to the scratchpad"
      else: "added " & $c.values.len & " values to the scratchpad"
  of pcScratchpadRemove:
    # K33: the scratchpad's close button.
    let vm = session.session.scratchpadVM
    if not vm.isNil:
      vm.removeValue(int(c.index))
    s.refreshScratchpad(rt)
  of pcValueHistory:
    # K28 / K40 (PLAT-51): "Toggle value history" and the row's history
    # button — the history OPENS IN THE PANE, under the row, as the
    # desktop's does (`div.ct-history-inline-container`); a second toggle
    # closes it. Its entries are navigation rows (a click goes to the tick).
    if rt.app.openHistories.hasKey(c.path):
      rt.app.openHistories.del(c.path)
    else:
      let name = variablePathOf(c.path)
      try:
        var entries: seq[HistoryEntry] = @[]
        for r in session.loadValueHistory(name):
          entries.add HistoryEntry(ticks: uint64(max(0'i64, r.locationTicks)),
                                   value: r.valueText)
        rt.app.openHistories[c.path] = entries
      except CatchableError as e:
        rt.app.notification = "no history for " & name & ": " & e.msg
    rt.app.variables.histories = rt.app.openHistories
  of pcValueOrigin:
    # K28 / K41 (PLAT-51): "Show value origin" and the row's origin badge —
    # the chain OPENS IN THE PANE under the row (the desktop's
    # `div.ct-origin-inline-chain`), re-read at every stop.
    let at = rt.app.openOrigins.find(c.path)
    if at >= 0:
      rt.app.openOrigins.delete(at)
      # PLAT-70 Part E: a closed chain takes the cursor off its hops.
      if rt.app.variables.selected == c.path:
        rt.app.variables.selectedHop = -1
    else:
      rt.app.openOrigins.add c.path
    s.refreshOrigins(rt)
  of pcWatch:
    # PLAT-51: a watch added, removed or edited (the desktop's watch field
    # and row controls), on the session's StateVM: the Variables pane reads
    # it, and the stop loader sends its list with `ct/load-locals`, so the
    # engine evaluates the watch in the next locals load and the pane
    # re-reads the stop.
    let vm = s.state
    if not vm.isNil:
      case c.behaviour
      of "remove": vm.removeWatch(c.path)
      of "edit": vm.editWatch(c.path, c.text)
      else: vm.addWatch(c.text)
    s.refresh(rt)
  of pcSearchResult:
    # PLAT-57 (K35): the result opens at its line; the debugger stays.
    let why = s.showSearchResult(rt, int(c.index))
    if why.len > 0:
      rt.app.notification = why
  of pcSearchOption:
    # PLAT-57: a toggle flips (and a search that ran runs again with it —
    # the ViewModel's rule).
    rt.app.notification = s.toggleSearchOption(rt, c.text)
  of pcOpenFile:
    # K17: the desktop's `FilesystemVM.openFile`.
    rt.app.viewedFile = c.path
    s.showViewedFile(rt)
    if rt.app.viewedFile.len > 0:
      # M102 (#877): file loaded from the recording — bring the editor forward.
      rt.revealEditor()
      rt.app.notification = "opened " & c.path
    elif c.path == s.source.path.val:
      # M102 (#877): clicked the stop's own file — showViewedFile returned early
      # because the source pane already shows it. Focus the editor without
      # reloading the content.
      rt.revealEditor()
  of pcToggleFolder:
    # K18: the desktop's `FilesystemVM.toggleExpanded`.
    let vm = session.session.fileTreeVM
    if not vm.isNil:
      vm.toggleExpanded(c.path)
      let open = rt.app.fileTree.openPath
      let top = rt.app.fileTree.scrollTop
      s.files = fileTreeModelOf(vm)
      rt.app.fileTree = s.files
      rt.app.fileTree.openPath = open
      # M71 (#838): a folder opened or closed keeps the reader's place.
      rt.app.fileTree.scrollTop = top
  of pcToggleBreakpoint:
    # K10: the desktop's gutter click (`lineActionClick` → `toggleBreakpoint`).
    if not s.toggleBreakpoint(c.path, c.line):
      rt.app.notification = "the engine refused a breakpoint at " & c.path &
                            ":" & $c.line
    s.refresh(rt)
  of pcSetBreakpointEnabled:
    # K11: the desktop's gutter right-click (`enable` / `disable`).
    if session.setBreakpointEnabled(c.path, c.line, c.enabled):
      rt.app.notification = (if c.enabled: "enabled" else: "disabled") &
                            " the breakpoint at line " & $c.line
    s.refresh(rt)
  of pcLineJump:
    # K12 / K13: "Jump to line" / "Run to Cursor" / "Jump backward to line".
    try:
      session.sourceLineJump(c.path, c.line, c.behaviour)
    except CatchableError as e:
      rt.app.notification = "could not go to line " & $c.line & ": " & e.msg
      return
    s.moved(rt)
  of pcEventJump:
    # K24: the desktop's event-log row click (`ct/event-jump`).
    try:
      session.eventJump(EventLogEntry(content: c.text, rrTicks: c.tick,
                                      line: c.line, file: c.path,
                                      eventIndex: int(c.index)))
    except CatchableError as e:
      rt.app.notification = "could not go to the event: " & e.msg
      return
    rt.app.viewedFile = ""
    s.refresh(rt)
    s.noteWhere(rt)
  of pcDeleteBreakpoints:
    # K13's "Delete breakpoints in file" / "Delete ALL breakpoints".
    discard session.clearAllBreakpoints(c.path)
    rt.app.notification = "deleted the breakpoints " &
      (if c.path.len == 0: "in every file" else: "in " & c.path)
    s.refresh(rt)
  of pcPointMenu:
    # M76 (codetracer#843): the program menu's breakpoint and tracepoint
    # items, at the editor caret's line — the performer GPUI's menu calls
    # too (`session_driver.performPointMenuOp`).
    let op = pointMenuOpOf(c.text)
    var nextId = s.tracepointsRun
    let done = session.performPointMenuOp(op, c.path, c.line, nextId)
    s.tracepointsRun = nextId
    if op == pmoRunAllTracepoints and done.performed:
      s.showTracepointHits(rt, done.swept,
        "tracepoints: " & $done.sweptSpecs & " run — " & $done.swept.len &
        " hit(s)")
    s.refresh(rt)
    rt.app.notification = done.message
  of pcSeek:
    # K30: the timeline's click (`TimelineVM.seek` → `ct/timeline-seek`,
    # the handler `ct/goto-ticks` reaches).
    if session.backend.deferMoves and not s.timeline.isNil:
      # LEFT IN FLIGHT, as a step is: the loop lands it (`landMove`).
      s.timeline.seek(c.tick)
      if s.moving:
        s.seekLanding = true
        return
    try:
      session.gotoTick(c.tick)
    except CatchableError as e:
      rt.app.notification = "could not go to tick " & $c.tick & ": " & e.msg
      return
    rt.app.viewedFile = ""
    s.refresh(rt)
    s.noteWhere(rt)

proc testStopDelayMs(): int =
  ## TEST-ONLY: how long to hold a move's answer before drawing its stop —
  ## `CODETRACER_TEST_DELAY_STOP_MS`, read only when `CODETRACER_IN_UI_TEST`
  ## is set, so no user's session ever waits on it. The scenario pack sets
  ## it (stage `delay-stop-drawing`) to widen the window between "the
  ## replay answered" and "the window shows the stop" from one frame to a
  ## measurable one: a sync condition that fires early (`replay-idle`
  ## before the stop is drawn) is then observable instead of hidden in that
  ## frame. The window keeps showing the move in flight meanwhile.
  if getEnv("CODETRACER_IN_UI_TEST").len == 0:
    return 0
  try: max(0, parseInt(getEnv("CODETRACER_TEST_DELAY_STOP_MS", "0")))
  except ValueError: 0

proc applyOutcome*(s: TuiSession; rt: TuiRuntime; outcome: RuntimeOutcome) =
  ## What the host does with one token's outcome. The session-level half —
  ## settling a move, going to a call, toggling its children, waiting for an
  ## origin chain — is `session_driver`'s, shared with GPUI and the pane
  ## server; this proc adds the terminal's half: the notification line, the
  ## viewed file and the panes rebuilt from the session. A change to what the
  ## session holds without a move (a breakpoint) is refreshed and NOT pumped —
  ## a pump there would wait on a `stopped` event no engine sends.
  ##
  ## M76: *Stop* (`outcome.stopsSession`) ends the session here (`stop`).
  ## Once it has, nothing below may reach the engine: a request that would
  ## need it is answered on the status line instead.
  if outcome.stopsSession:
    discard s.stop(rt)
    return
  # M73 (#840): the user moved the source window (the wheel over the editor,
  # its scroll keys, its vertical bar, or a caret that left the screen).
  # Never a move, so nothing else here is owed for it.
  if outcome.sourceScroll.kind != sskNone:
    s.scrollSource(rt, outcome.sourceScroll)
  if s.ended:
    if outcome.paneClick.kind != pcNone or outcome.jumpsToCall or
       outcome.togglesCall or outcome.awaitsOrigin or outcome.awaitsMove or
       outcome.refreshesSession:
      rt.app.notification = s.endedNote
    return
  if outcome.paneClick.kind != pcNone:
    s.applyPaneClick(rt, outcome.paneClick)
  elif outcome.jumpsToCall:
    # PLAT-49 part B: a click on a call-trace row goes to that call, as the
    # desktop's click does.
    let why = s.session.jumpToCall(outcome.callIndex)
    if why.len > 0:
      rt.app.notification = why
    rt.app.viewedFile = ""
    s.refresh(rt)
    s.noteWhere(rt)
  elif outcome.togglesCall:
    s.toggleCallChildren(rt, outcome.callIndex)
  elif outcome.awaitsOrigin:
    # PLAT-50: the chain `o` / `:origin` asked for — its event taken into
    # the Origin ViewModel, then the action run again to walk it. Bounded:
    # an engine that never answers leaves the note saying it is querying.
    let event = s.session.awaitOriginEvent()
    if event.isNil or applyOriginEvents(s.origin, @[event]) == 0:
      rt.app.notification = "no origin arrived for the query"
      return
    let again = rt.retryOrigin(outcome.originRetry)
    if not again.awaitsOrigin:
      s.applyOutcome(rt, again)
  elif outcome.awaitsMove and s.moving:
    # THE MOVE IS IN FLIGHT (`startingMoves`): the loop draws its stop when
    # it lands (`landMove`), and goes back to the keyboard meanwhile.
    discard
  elif outcome.awaitsMove:
    s.pumpMove()
    let held = testStopDelayMs()
    if held > 0:
      os.sleep(held)
    rt.app.viewedFile = ""
    s.refresh(rt)
    if not s.collab.isNil and s.collab.connected:
      rt.app.notification = s.collab.statusText()
  elif outcome.refreshesSession:
    s.refresh(rt)
  elif outcome.pagesCallTrace:
    s.pageCallTrace(rt)
  # THE LINE VIEW HOLDS WHAT THE PANE SHOWS after whatever this token did to
  # the layout — a tab switch that reveals it, a resize, a maximise. A no-op
  # while the window it shows is held (Viewport-Driven-Loading Q3).
  rt.app.terminalOutput.ensureShown(rt.terminalOutputRows())

# ---------------------------------------------------------------------------
# A move in flight: sent from the loop, landed as an event
# ---------------------------------------------------------------------------

proc moving*(s: TuiSession): bool =
  ## A move this session's loop sent is in flight, or has landed and its
  ## stop's panes are still being answered (`landMove`): its stop has not
  ## been drawn yet, and the loop holds keys until it is.
  not s.isNil and not s.ended and
    (s.session.backend.moveInFlight or s.landing)

proc movingCommand*(s: TuiSession): string =
  ## The DAP command of the move in flight ("" for none).
  if s.moving: s.session.backend.moveCommand else: ""

proc startingMoves*(s: TuiSession; on: bool) =
  ## Whether a move sent from now on is LEFT IN FLIGHT (`on`) or read to its
  ## answer before `send` returns. The loop turns it on only around the calls
  ## that start a move from its input — a key, a plugin's relayed move, a
  ## timeline click — so nothing that waits for a move's events itself (a
  ## startup seek, a step by instruction) ever meets one in flight.
  if s.isNil or s.ended:
    return
  s.session.backend.deferMoves = on

proc answersOwed*(s: TuiSession): bool =
  ## A move, a landed stop's panes or a deferred request is in flight.
  not s.isNil and not s.ended and
    (s.moving or s.session.backend.deferredInFlight > 0)

proc moveWakeFds*(s: TuiSession): seq[cint] =
  ## The engine's output while an answer is owed, for the loop's wait: its
  ## answer wakes the loop at once. Empty otherwise, so an unsolicited event
  ## between moves cannot make the wait spin on an fd nobody reads.
  if s.answersOwed:
    let fd = s.session.backend.outputFd
    if fd >= 0:
      result.add fd

proc waitMove*(s: TuiSession; timeoutMs: int): bool =
  ## Wait up to `timeoutMs` for the engine to say something about the move in
  ## flight (true: its output is readable). For a loop that reads no keyboard
  ## meanwhile — a replayed journal — so it does not spin.
  let fds = s.moveWakeFds()
  if fds.len == 0:
    return false
  when defined(posix):
    var rs: TFdSet
    FD_ZERO(rs)
    FD_SET(fds[0], rs)
    var tv: Timeval
    tv.tv_sec = posix.Time(timeoutMs div 1000)
    tv.tv_usec = Suseconds((timeoutMs mod 1000) * 1000)
    posix.select(fds[0] + 1, addr rs, nil, nil, addr tv) > 0
  else:
    os.sleep(timeoutMs)
    true

proc moveLandedNow*(s: TuiSession; rt: TuiRuntime): bool =
  ## Read what the engine has sent, without waiting, and say whether the move
  ## in flight has landed. TOTAL: an engine that died or broke the channel
  ## mid-move ends the move here, with the reason on the status line, rather
  ## than leaving the loop waiting for an answer that cannot come.
  if not s.answersOwed:
    return false
  try:
    s.session.backend.pollMove()
  except CatchableError as e:
    s.session.backend.abandonMove()
    s.landing = false
    s.session.backend.dropStopAnswers()
    rt.app.notification = "the replay engine stopped answering the " &
      "move: " & e.msg.splitLines()[0]
    false

proc cancelMove*(s: TuiSession): bool =
  ## Ask the engine to stop the move in flight where it has got to (DAP
  ## `pause`, which the engine answers at once rather than queue behind the
  ## move); the move then lands as moves do, at the position it reached.
  ## False when no move is in flight (its stop's panes may still be loading:
  ## those are answered quickly and are not cancelled).
  if s.isNil or s.ended or not s.session.backend.moveInFlight or
     s.session.backend.moveLanded:
    return false
  try:
    discard s.session.backend.sendDapRequestNoResponse("pause")
    true
  except CatchableError:
    false

proc redrawCallTrace(s: TuiSession; rt: TuiRuntime) =
  ## The call-trace pane over the section the store now holds, the reader's
  ## position kept — `pageCallTrace`'s rule for a section that arrived.
  let before = rt.app.callTrace
  rt.app.callTrace = s.callTraceModelOf(rt)
  if not rt.app.callTraceScrolled:
    return
  let body = rt.paneBodyRows(paneCalltrace)
  rt.app.callTrace.scrollTop =
    if rt.app.callTraceAtEnd: max(0, rt.app.callTrace.total - body)
    else: before.scrollTop

proc drawDeferredAnswers*(s: TuiSession; rt: TuiRuntime): bool =
  ## Apply the deferred answers read since the last call (the stop's flow
  ## window, a call-trace section the pane asked for) and rebuild what reads
  ## them — the editor's flow overlay and values, the call-trace pane with the
  ## reader's position kept — without asking the engine for anything. True
  ## when something arrived, so the loop paints. Not while a move is in
  ## flight or its stop is being answered: drawing that stop rebuilds
  ## everything.
  if s.isNil or s.ended or s.session.backend.takeAnsweredDeferred() == 0:
    return false
  pumpCallbacks()
  if s.moving:
    return false
  if rt.app.viewedFile.len == 0:
    s.buildSourceModel(rt, s.session.getCurrentRRTicks())
  s.redrawCallTrace(rt)
  true

proc finishDeferred*(s: TuiSession; rt: TuiRuntime) =
  ## Wait for every deferred answer and draw them: the synchronous fallback
  ## for a replayed journal at its end.
  if s.isNil or s.ended or s.session.backend.deferredInFlight == 0:
    return
  try:
    s.session.backend.awaitDeferred()
  except CatchableError:
    return
  discard s.drawDeferredAnswers(rt)

proc deferSlowAnswers*(s: TuiSession) =
  ## Leave the stop's flow window and the call-trace sections in flight
  ## (`DapStdioBackend.deferredRequests`): the engine can take seconds to
  ## compute either on a large recording — the section is asked for before
  ## every step, too, as the store marks the debugger stepping — and the loop
  ## draws each when it arrives (`drawDeferredAnswers`), as the desktop draws
  ## a flow that arrives after its stop. Interactive sessions only.
  if s.isNil or s.ended:
    return
  s.session.backend.deferredRequests = @["ct/load-flow",
                                         "ct/load-calltrace-section"]

proc askForStop(s: TuiSession; rt: TuiRuntime) =
  ## Everything a landed stop's panes ask the engine for, ASKED AHEAD and
  ## not waited for (`DapStdioBackend.prefetching`): the move's events
  ## settled (their handlers ask for the call-trace section and the event-log
  ## window), the stack, and the stop loader's locals (and flow). `refresh`
  ## then finds every answer kept (`finishLanding`).
  let backend = s.session.backend
  backend.dropStopAnswers()
  backend.prefetching = true
  try:
    if backend.hasQueuedEvent("ct/complete-move"):
      s.pumpMove()
    discard s.stackBody()
    let lowLevel = s.session.session.lowLevelCodeVM
    if not lowLevel.isNil:
      lowLevel.setShown(rt.lowLevelPaneShown())
    discard s.session.loadStopPanes()
  finally:
    backend.prefetching = false

proc landMove*(s: TuiSession; rt: TuiRuntime) =
  ## The move has landed: ask for its stop's panes (`askForStop`) and draw
  ## them once every answer is in (`finishLanding`), with the loop free
  ## meanwhile. Its events (already read, queued in order before its answer)
  ## settle the position first.
  ##
  ## A REFUSED move (`success: false`) sends no `stopped`, so nothing is
  ## waited for: the engine's sentence goes on the status line and the stop
  ## is the one already drawn.
  let backend = s.session.backend
  if not backend.moveLanded:
    return
  let response = backend.takeLandedMove()
  pumpCallbacks()
  if not responseSucceeded(response):
    s.seekLanding = false
    rt.app.notification = requestRefusalText(response)
    s.refresh(rt)
    return
  s.landing = true
  s.askForStop(rt)

proc finishLanding*(s: TuiSession; rt: TuiRuntime): bool =
  ## Draw the landed stop once every answer its panes asked for is in: every
  ## pane rebuilt by `refresh`, which finds those answers kept and asks the
  ## engine for nothing it already answered. True when the stop was drawn.
  if s.isNil or not s.landing or s.session.backend.stopAnswersOwed > 0:
    return false
  pumpCallbacks()
  let held = testStopDelayMs()
  if held > 0:
    os.sleep(held)
  rt.app.viewedFile = ""
  s.refresh(rt)
  s.session.backend.dropStopAnswers()
  s.landing = false
  if s.seekLanding:
    s.seekLanding = false
    s.noteWhere(rt)
  elif not s.collab.isNil and s.collab.connected:
    rt.app.notification = s.collab.statusText()
  true

proc finishMove*(s: TuiSession; rt: TuiRuntime) =
  ## Wait for the move in flight and draw it: the synchronous fallback, for a
  ## caller that cannot return to the loop (a teardown, a replayed journal at
  ## its end).
  if not s.moving:
    return
  try:
    if s.session.backend.moveInFlight:
      discard s.session.backend.awaitMove()
      s.landMove(rt)
    s.session.backend.awaitDeferred()
  except CatchableError as e:
    s.session.backend.abandonMove()
    s.landing = false
    rt.app.notification = "the replay engine stopped answering the " &
      "move: " & e.msg.splitLines()[0]
    return
  discard s.finishLanding(rt)

proc disarmHandshakeInterrupt*(s: TuiSession) =
  ## Take the ESCAPE HATCH off the DAP channel now that the session is open,
  ## and leave the CLOCK on.
  ##
  ## The two halves of `DapReadBound` have different lifetimes and this is the
  ## line between them. Abandoning a read leaves the stream part way through a
  ## framed message, which `stdio_backend.DapStdioBackend.broken` turns into a
  ## declared death — correct during the handshake, where the next thing that
  ## happens is that the whole session is thrown away, and WRONG afterwards,
  ## where a keystroke would kill a working channel. Measured rather than
  ## reasoned about: with the hatch left armed, typing `nnq` at a live session
  ## consumed the `n` and the `q` inside `pumpMove`'s read, aborted it
  ## mid-message and left the front-end unable to answer anything.
  ##
  ## The clock stays because a mid-session stall would otherwise hang the loop
  ## with no input running at all — the very shape CTUI-14 exists to remove.
  ## When it fires the channel is declared dead, every later read fails fast,
  ## and the user keeps a terminal that answers `q`. It stays on ORDINARY
  ## requests: the operations that are silent by design until they finish (a
  ## tracepoint sweep, a step or `continue`) are a slow engine, not a stopped
  ## one, and `allowSlowOperations` exempts them.
  if s.isNil or s.session.isNil or s.session.backend.isNil:
    return
  s.session.backend.bound.interruptFd = -1
  s.session.backend.bound.onInterrupt = nil

proc allowSlowOperations*(s: TuiSession) =
  ## Let the engine operations that are silent BY DESIGN take as long as they
  ## take, now that somebody is watching this session.
  ##
  ## The clock stays on every ordinary request (`disarmHandshakeInterrupt`
  ## says why), so a mid-session stall on one still fails by name and the
  ## terminal still answers `q`. But some operations send nothing until they
  ## are finished: a tracepoint sweep sends nothing until the whole recording
  ## is swept, and a step or `continue` is answered only once the move lands.
  ## Over a large recording either can be silent for longer than any budget,
  ## and that engine is SLOW, not stopped. Under the clock such a sweep was
  ## reported as a failure, and its answer — which still arrived — was then
  ## read as the answer to the next sweep. So those reads are untimed here
  ## (`DapReadBound.untimedOperations`); an engine that exits still ends them.
  ##
  ## Called on the INTERACTIVE paths only — the tty session, each session a
  ## "+" opens, the editor's pane server — and not by `--headless`, which
  ## nobody watches: there a silent operation stays a stall, and the channel
  ## is then declared dead so its late answer is never misread
  ## (codetracer-pm `spec/CLI/ct/ui-selection.md` §8b).
  if s.isNil or s.session.isNil or s.session.backend.isNil:
    return
  s.session.backend.bound.untimedOperations = true

proc seekToStartupTick*(s: TuiSession; rt: TuiRuntime; tick: int64): string =
  ## §6.2's `--goto=<tick>`, applied ONCE before the first debugger frame.
  ##
  ## CTUI-14 owns the flag and CTUI-8 owns the seek, and this is the whole of
  ## the difference: it dispatches `kaSeekToTick` — the SAME action `:goto`
  ## resolves to and the same one `t <tick> Enter` reaches — through the same
  ## `dispatchAction`, so the flag cannot seek differently from the command.
  ## `interpreter.seekWithin` remains the only call site of
  ## `timeline_binding.seekTo`, which is what keeps "exactly one goto per
  ## action" a property a test can count.
  ##
  ## Returns the dispatcher's own detail line, which `main.nim` puts on the
  ## status bar: a clamp against the recording's bounds is reported there
  ## ("goto to tick 900 (clamped from 99999)") rather than silently obeyed.
  if s.ended:
    return s.endedNote
  let outcome = dispatchAction(rt.dispatcher, rt.context, kaSeekToTick, $tick)
  if outcome.status == drDone:
    s.pumpMove()
    s.refresh(rt)
  outcome.detail

proc anyGeneratedNimC(files: openArray[string]): bool =
  for f in files:
    if isGeneratedNimC(f):
      return true

proc recordingNimcacheFiles*(tracePath: string): seq[string] =
  ## The generated C files of a recording's `nimcache/` folder (absolute,
  ## sorted): where `ct record` keeps a Nim program's C and source maps.
  let dir = tracePath / "nimcache"
  if not dirExists(dir):
    return
  for kind, f in walkDir(dir):
    if kind in {pcFile, pcLinkToFile} and isGeneratedNimC(f):
      result.add f
  result.sort()

proc readInsideTrace*(tracePath, path: string;
                      fallback: tuple[ok: bool, text, message: string]):
    tuple[ok: bool, text, message: string] =
  ## `path` read from disk when it lies inside the recording's folder
  ## (resolved, so `..` cannot leave it), else `fallback` — what the source
  ## provider answered.
  let root = absolutePath(tracePath).normalizedPath
  let full = absolutePath(path).normalizedPath
  if not full.startsWith(root & DirSep) or not fileExists(full):
    return fallback
  try:
    (true, readFile(full), "")
  except IOError, OSError:
    fallback

proc header*(s: TuiSession; rt: TuiRuntime) =
  ## Point the runtime at this session — the one shown: the trace's NAME
  ## (the window's title and what says a recording is open), and (PLAT-68) the reader the Debug-mode
  ## editor opens its read-only documents with, from THIS recording. Separate
  ## from `refresh` because neither changes and `refresh` runs on every step.
  if s.ended:
    return
  let name = extractFilename(s.session.tracePath.strip(chars = {'/'}))
  rt.app.title = name
  rt.app.traceName = name
  rt.editServices.readSource = proc(path: string): EditReadResult =
    let read = s.recordedSourceText(path)
    EditReadResult(ok: read.ok, text: read.text, message: read.message)
  # Generated-Code-Listing §13.4: "View Generated C Source" — the listing
  # built by the shared presenter from THIS recording's files, read as the
  # Debug-mode editor reads them, and shown in the Low Level Code pane.
  let owner = s
  rt.editServices.showDisassembly = proc() =
    let vm = owner.session.session.lowLevelCodeVM
    if not vm.isNil and vm.generatedAtStop.val.len > 0:
      vm.clearInstructions()
      # The stop loader had already loaded this stop's machine code before
      # the C listing replaced it, so at the same stop it would ask nothing
      # and the pane would say "No low-level code at this position": it is
      # told to load the listing again.
      owner.session.sdk.stops.reload(spLowLevelCode)
      discard owner.session.loadStopPanes()
      owner.refreshLowLevel(rt)
  rt.editServices.showGeneratedCode = proc(targetId, path: string;
                                           line: int): string =
    let core = owner.session.session
    var files: seq[string] = @[]
    if not core.fileTreeVM.isNil:
      recordedPathsOf(core.fileTreeVM.rootEntry.val, files)
    # A recording `ct record` made of a Nim program keeps its generated C
    # (and the `.c.map` beside each file) in `<trace>/nimcache/`
    # (`recorder_dispatch.nimNativeCompileArgs`), which the recording's
    # file tree does not list: offered from there when the tree has none.
    let nimcache = recordingNimcacheFiles(owner.session.tracePath)
    if not files.anyGeneratedNimC:
      files.add nimcache
    # The terminal's provider answers at once, so the listing is in the pane
    # (and the pane's model rebuilt from it) before this returns.
    var failure = ""
    let refused = showGeneratedCode(core.generatedCodeVM, core.lowLevelCodeVM,
      targetId, path, line, core.store.stop.val, files,
      proc(p: string; done: proc(r: RecordedText)) =
        # Through the source provider, as the Debug-mode editor reads; a
        # file of the trace folder the provider does not serve (the
        # nimcache's C and maps) from disk — and nothing outside the folder.
        let read = owner.recordedSourceText(p)
        if read.ok:
          done(read)
        else:
          done(readInsideTrace(owner.session.tracePath, p, read)),
      proc(why: string) =
        failure = why
        owner.refreshLowLevel(rt))
    if refused.len > 0: refused else: failure
  # M76: the session's `DebugControlsVM` Stop (installed by `native_host`)
  # does this terminal's half too — Edit mode, the runtime forgetting the
  # session — whichever caller reaches it, so a Stop from anywhere leaves
  # no part of the front end pointing at the ended engine. `stop` is
  # re-entrant-safe: it marks the session stopped before it ends the replay.
  let sess = s
  s.session.installNativeStop(proc() = discard sess.stop(rt))

proc describe*(s: TuiSession): string =
  ## For a diagnostic: where the engine is and what the recording's extent is.
  if s.ended:
    return s.endedNote
  s.session.getCurrentFile() & ":" & $s.session.getCurrentLine() &
    "  tick " & $s.session.getCurrentRRTicks() &
    "  extent " & (if s.bounds.known: $s.bounds.minTick & ".." & $s.bounds.maxTick
                   else: "unknown")

# ---------------------------------------------------------------------------
# Cross-surface collaborative debugging (`collab_ws_client`)
# ---------------------------------------------------------------------------

proc collabBaseName(p: string): string =
  let norm = p.replace('\\', '/')
  let idx = norm.rfind('/')
  if idx >= 0 and idx + 1 < norm.len: norm[idx + 1 .. ^1]
  else: norm

proc collabPointKey(path: string; line: int): string =
  path & ":" & $line

proc splitCollabPointKey(k: string): tuple[path: string, line: int] =
  let idx = k.rfind(':')
  if idx > 0 and idx + 1 < k.len:
    try:
      return (k[0 ..< idx], parseInt(k[idx + 1 .. ^1]))
    except ValueError:
      discard
  ("", 0)

proc resolveCollabPath(s: TuiSession; remotePath: string): string =
  if remotePath.len == 0 or s.isNil or s.session.isNil:
    return remotePath
  let targetBase = collabBaseName(remotePath)
  let curFile = s.session.getCurrentFile()
  if curFile.len > 0 and (curFile == remotePath or collabBaseName(curFile) == targetBase):
    return curFile
  if s.entryFile.len > 0 and (s.entryFile == remotePath or collabBaseName(s.entryFile) == targetBase):
    return s.entryFile
  if not s.session.session.isNil and not s.session.session.fileTreeVM.isNil:
    var allFiles: seq[string] = @[]
    recordedPathsOf(s.session.session.fileTreeVM.rootEntry.val, allFiles)
    for f in allFiles:
      if f == remotePath:
        return f
    for f in allFiles:
      if collabBaseName(f) == targetBase:
        return f
  for p in s.points():
    if p.path.len > 0 and (p.path == remotePath or collabBaseName(p.path) == targetBase):
      return p.path
  remotePath

proc snapshotCollabSets(s: TuiSession): tuple[bps, tps, watches: HashSet[string]] =
  result.bps = initHashSet[string]()
  result.tps = initHashSet[string]()
  result.watches = initHashSet[string]()
  if s.isNil or s.ended:
    return
  for p in s.points():
    if p.path.len == 0 or p.line <= 0:
      continue
    let k = collabPointKey(p.path, p.line)
    if p.kind == sptBreakpoint:
      result.bps.incl k
    else:
      result.tps.incl k
  if not s.state.isNil:
    for w in s.state.watchExpressions.val:
      let trimmed = w.strip()
      if trimmed.len > 0:
        result.watches.incl trimmed

proc primeCollabTracking(s: TuiSession) =
  if s.isNil or s.ended:
    return
  s.collabLastTick = s.session.getCurrentRRTicks()
  s.collabLastFile = s.session.getCurrentFile()
  s.collabLastLine = s.session.getCurrentLine()
  let sets = s.snapshotCollabSets()
  s.collabLastBps = sets.bps
  s.collabLastTps = sets.tps
  s.collabLastWatches = sets.watches
  s.collabPrimed = true

proc emitCollabDelta*(s: TuiSession) =
  if s.isNil or s.ended or s.collab.isNil or not s.collab.connected:
    return
  let tick = s.session.getCurrentRRTicks()
  let file = s.session.getCurrentFile()
  let line = s.session.getCurrentLine()
  let sets = s.snapshotCollabSets()
  if not s.collabPrimed or s.collab.applyingRemote:
    s.collabLastTick = tick
    s.collabLastFile = file
    s.collabLastLine = line
    s.collabLastBps = sets.bps
    s.collabLastTps = sets.tps
    s.collabLastWatches = sets.watches
    s.collabPrimed = true
    return

  if tick != s.collabLastTick or line != s.collabLastLine or file != s.collabLastFile:
    let fnName = if s.callTraceStack.len > 0: s.callTraceStack[0] else: ""
    discard s.collab.emitPosition(tick, file, line, fnName)
    s.collabLastTick = tick
    s.collabLastFile = file
    s.collabLastLine = line

  for k in sets.bps:
    if k notin s.collabLastBps:
      let (p, l) = splitCollabPointKey(k)
      discard s.collab.emitBreakpoint(p, l, true)
  for k in s.collabLastBps:
    if k notin sets.bps:
      let (p, l) = splitCollabPointKey(k)
      discard s.collab.emitBreakpoint(p, l, false)

  for k in sets.tps:
    if k notin s.collabLastTps:
      let (p, l) = splitCollabPointKey(k)
      discard s.collab.emitTracepoint(p, l, true)
  for k in s.collabLastTps:
    if k notin sets.tps:
      let (p, l) = splitCollabPointKey(k)
      discard s.collab.emitTracepoint(p, l, false)

  for w in sets.watches:
    if w notin s.collabLastWatches:
      discard s.collab.emitWatch(w, true)
  for w in s.collabLastWatches:
    if w notin sets.watches:
      discard s.collab.emitWatch(w, false)

  s.collabLastBps = sets.bps
  s.collabLastTps = sets.tps
  s.collabLastWatches = sets.watches

proc applyRemoteBreakpoint(s: TuiSession; file: string; line: int; present: bool): bool =
  if s.isNil or s.ended or line <= 0 or file.len == 0:
    return false
  let resolved = s.resolveCollabPath(file)
  if resolved.len == 0:
    return false
  var exists = false
  for p in s.points():
    if p.kind == sptBreakpoint and p.line == line and
       (p.path == resolved or collabBaseName(p.path) == collabBaseName(resolved)):
      exists = true
      break
  if present != exists:
    discard s.toggleBreakpoint(resolved, line)
    return true
  false

proc applyRemoteWatch(s: TuiSession; expr: string; present: bool): bool =
  if s.isNil or s.state.isNil:
    return false
  let trimmed = expr.strip()
  if trimmed.len == 0:
    return false
  let cur = s.state.watchExpressions.val
  let hasIt = trimmed in cur
  if present and not hasIt:
    s.state.addWatch(trimmed)
    return true
  elif (not present) and hasIt:
    s.state.removeWatch(trimmed)
    return true
  false

proc applyRemotePosition(s: TuiSession; rt: TuiRuntime; pos: CollabPosition): bool =
  if s.isNil or s.ended or s.collab.isNil:
    return false
  s.collab.latestSharedPosition = some(pos)
  if not s.collab.following:
    s.collab.statusDirty = true
    return false
  let curTick = s.session.getCurrentRRTicks()
  if pos.rrTicks == curTick and pos.rrTicks > 0'u64:
    return false
  s.collab.lastRemoteTick = int64(pos.rrTicks)
  s.collab.lastRemoteAtMs = collabNowMs()
  discard s.seekToStartupTick(rt, int64(pos.rrTicks))
  true

proc pumpCollab*(s: TuiSession; rt: TuiRuntime): bool =
  ## Poll the live collaboration room socket without blocking, applying any
  ## incoming snapshot, remote step, breakpoint, tracepoint, watch, or
  ## participant presence update. Returns true if the screen/panes changed.
  if s.isNil or s.ended or s.collab.isNil:
    return false
  let msgs = s.collab.pollMessages()
  var stateChanged = false
  if msgs.len > 0:
    s.collab.applyingRemote = true
    defer:
      s.collab.applyingRemote = false
      s.primeCollabTracking()
    for msg in msgs:
      let msgType = msg{"type"}.getStr("")
      if msgType == "presence":
        stateChanged = true
      elif msgType == "snapshot":
        stateChanged = true
        let st = msg{"state"}
        if not st.isNil and st.kind == JObject:
          var needRefresh = false
          let bps = st{"breakpoints"}
          if not bps.isNil and bps.kind == JArray:
            for bp in bps:
              if s.applyRemoteBreakpoint(bp{"file"}.getStr(""), bp{"line"}.getInt(0),
                                         bp{"enabled"}.getBool(true)):
                needRefresh = true
          let watches = st{"watches"}
          if not watches.isNil and watches.kind == JArray:
            for w in watches:
              if s.applyRemoteWatch(w.getStr(""), true):
                needRefresh = true
          if needRefresh:
            s.refresh(rt)
          let posOpt = parsePosition(st{"position"})
          if posOpt.isSome:
            if s.applyRemotePosition(rt, posOpt.get):
              stateChanged = true
          else:
            # First peer in fresh room: announce initial stop after snapshot.
            let tick = s.session.getCurrentRRTicks()
            let file = s.session.getCurrentFile()
            let line = s.session.getCurrentLine()
            if line > 0 or tick > 0'u64:
              s.collab.applyingRemote = false
              let fnName = if s.callTraceStack.len > 0: s.callTraceStack[0] else: ""
              discard s.collab.emitPosition(tick, file, line, fnName)
              s.collab.applyingRemote = true
      elif msgType == "op":
        let actorId = msg{"actorId"}.getStr("")
        if actorId.len > 0 and actorId == s.collab.clientId:
          continue
        let opId = msg{"opId"}.getStr("")
        if opId.len > 0 and not s.collab.markSeenOp(opId):
          continue
        s.collab.revision = msg{"revision"}.getInt(s.collab.revision)
        let kind = msg{"kind"}.getStr("")
        let p = msg{"payload"}
        if p.isNil or p.kind != JObject:
          continue
        case kind
        of "position":
          let posOpt = parsePosition(p)
          if posOpt.isSome and s.applyRemotePosition(rt, posOpt.get):
            stateChanged = true
        of "breakpoint_set":
          if s.applyRemoteBreakpoint(p{"file"}.getStr(""), p{"line"}.getInt(0), true):
            s.refresh(rt)
            stateChanged = true
        of "breakpoint_remove":
          if s.applyRemoteBreakpoint(p{"file"}.getStr(""), p{"line"}.getInt(0), false):
            s.refresh(rt)
            stateChanged = true
        of "watch_add":
          if s.applyRemoteWatch(p{"expression"}.getStr(""), true):
            s.refresh(rt)
            stateChanged = true
        of "watch_remove":
          if s.applyRemoteWatch(p{"expression"}.getStr(""), false):
            s.refresh(rt)
            stateChanged = true
        else:
          discard

  if s.collab.statusDirty:
    s.collab.statusDirty = false
    if not rt.isNil and not rt.app.isNil:
      let note = s.collab.statusText()
      if note.len > 0:
        rt.app.notification = note
    stateChanged = true

  stateChanged

proc joinCollab*(s: TuiSession; rt: TuiRuntime; url: string;
                 surface = "tui"; displayName = ""): string =
  ## Connect `s` to a live cross-surface collaboration room and apply its
  ## initial snapshot immediately.
  if s.isNil or s.ended:
    return EndedSessionNote
  if not s.collab.isNil:
    s.collab.close()
  let tracePath = if not s.session.isNil: s.session.tracePath else: ""
  s.collab = connectCollabRoom(url, surface = surface, displayName = displayName,
                               tracePath = tracePath)
  s.primeCollabTracking()
  if not s.collab.connected:
    result = s.collab.statusText()
    if not rt.isNil and not rt.app.isNil:
      rt.app.notification = result
    return
  # Wait briefly (up to 150ms) for the hub's immediate `snapshot` frame so
  # late-joining TUI/Neovim/Emacs snaps before the first paint.
  for _ in 0 ..< 15:
    if s.pumpCollab(rt) and s.collab.participants.len > 0:
      break
    sleep(10)
  result = s.collab.statusText()
  if not rt.isNil and not rt.app.isNil and result.len > 0:
    rt.app.notification = result

proc setCollabFollow*(s: TuiSession; rt: TuiRuntime; follow: bool): string =
  if s.isNil or s.collab.isNil:
    return "Not connected to a collaboration room"
  s.collab.setFollowing(follow)
  if follow and s.collab.latestSharedPosition.isSome:
    s.collab.applyingRemote = true
    defer:
      s.collab.applyingRemote = false
      s.primeCollabTracking()
    discard s.applyRemotePosition(rt, s.collab.latestSharedPosition.get)
  result = s.collab.statusText()
  if not rt.isNil and not rt.app.isNil and result.len > 0:
    rt.app.notification = result
