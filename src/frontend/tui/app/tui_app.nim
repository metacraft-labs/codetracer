## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
##
## A module here may import `codetracer_embed`, `headless_app`, `isonim`,
## `isonim_tui` and `std/*` modules that touch neither a process nor a
## terminal. Nothing else. In particular it may not import
## `backend/stdio_backend`, `viewmodel/headless_session`, `std/osproc` or
## `std/posix`: opening a local `.ct` means spawning `replay-server`, and the
## Embed SDK facade deliberately withholds that from consumers
## (CodeTracer-Embed-SDK.md §3.2). `src/frontend/tui/host/` is where that
## lives, and `src/frontend/tui/tests/test_tui_facade_boundary.nim` walks this
## directory's import graph on every run so the rule is a fact rather than a
## convention.
##
## app/tui_app.nim — the terminal application, minus the terminal.
##
## ## What this is
##
## The same argument `headless_app/headless_app.nim` makes for itself, one
## layer out: it composes a whole multi-session debugger shell out of
## `codetracer_embed` and nothing else, and this module composes a whole
## terminal front-end out of `headless_app` plus a renderer. Neither can reach
## a `std/osproc` from where it sits.
##
## `TuiApp` therefore owns
##
##   * the session set and which one is active — by delegation to
##     `HeadlessApp`, so the TUI and the desktop share one shell model rather
##     than growing a second one;
##   * how that state reads on screen — `statusLine`, a pure function, and
##     `renderShell`, which turns it into a `TerminalNode`.
##
## It does **not** own a `BackendService`. Like `HeadlessApp` and
## `DebuggerSession` it takes one by injection, which is precisely what keeps
## it on this side of the facade: a module that constructed one would have to
## spawn a process to do it.
##
## ## Why the render function lives here and not in `host/`
##
## Rendering is not a host capability. A `TerminalNode` tree is a value; it
## becomes bytes only when a driver writes it, and `isonim_tui`'s
## `TerminalTestHarness` can composite one with no terminal at all — which is
## what `test_tui_stack_compiles_and_renders.nim` does. Putting the view here
## is what makes the Tier-1 half of the campaign's testing architecture
## possible, and it is why `host/` stays as small as it does.

import std/[options, os, tables]

import codetracer_embed
import headless_app/headless_app
import ct_docking_layout/layout_interaction
import isonim_tui

import ./edit_binding
import ./views/terminal_info
import ./views/shell
# PLAT-48: the top bar's shared models come through `codetracer_embed`.
import headless_app/welcome_tabs   # exports `session_tabs`
import headless_app/sessions_bar_config   # `SessionsBarSetting`
import ./views/welcome_view
import headless_app/footer_info
import ./views/status_bar   # `productIndicator`, for the status row's room
import ./views/header       # `textCells`
import ./layout/binding     # `slotExtent`, `footerLeadCells`
import ./layout/cells       # `terminalPaneName`
import ./views/vcs_pane
import ./views/search_results_pane
import ./views/test_results_pane
import ./views/agent_activity_pane
import ./views/agent_session_view   # CTF-M3: an Agent Harbor session's tab
import ./agent_harbor_hooks
import ./views/problems_pane
import ./views/requests_pane
import ./views/low_level_code_pane
import ./views/macro_expansion_pane   # Editor-Hosted-Front-Ends §E15
import ./views/verification_pane   # PLAT-63
import ./views/constraints_pane
import ./views/shell_session_pane   # PLAT-61
import ./views/visual_replay_panes
import ./views/point_list

export headless_app
export shell

type
  TerminalDragKind* = enum
    ## PLAT-52: whether a press is held on the Terminal Output screen's
    ## built-in scrubber (it previews, and its release moves the debugger).
    ## (The line view's scrollbar is every bar's since PLAT-70 Part H —
    ## `runtime.routeScrollbars`.)
    tdNone, tdScreen

  TuiApp* = ref object
    ## The terminal front-end's application state.
    ##
    ## Not reactive, for the reason `HeadlessApp` records about itself: every
    ## pane's state is already a signal, and the shell's own state is read once
    ## per redraw.
    sessionsBar*: SessionsBarSetting
      ## CTF-M3 4e: the sessions bar's setting (ACI-AREQ6), which the top
      ## bar's session tabs follow (`sessionsBarOverflow`); the host reads it
      ## from the configuration (`sessions_bar_config`), the default until
      ## then.
    shell*: HeadlessApp
      ## The session set, its active member, and each session's `LayoutNode`.
      ## Shared with the desktop by construction rather than by convention —
      ## CTUI-3 projects that same `LayoutNode` onto Yoga.
    title*: string
      ## What the header names this window. A field rather than a constant so a
      ## host embedding the TUI can say what it is.
    source*: SourcePaneModel
      ## CTUI-5's source pane, as a value, for the `editor` rectangle.
      ##
      ## A FIELD RATHER THAN A `SourceVM` HANDLE, and that is the same split
      ## `app/views/source_pane.nim` argues for at length: the view is a pure
      ## function of a value, `app/source_binding.nim` is the only thing that
      ## reads a ViewModel, and a host sets this once per frame from what the
      ## binding produced. Empty by default, in which case the shell paints the
      ## pane's generic title row exactly as it did before CTUI-5.
    highlighting*: HighlighterCache
      ## Parsed token spans, cached per `(path, generation, digest, window)`.
      ## Owned by the application rather than created per frame, which is
      ## CTUI-5's risk mitigation for tree-sitter cost; `nil` parses every
      ## frame.
    callStack*: CallStackModel
    callTrace*: CallTraceModel
      ## PLAT-47: the recording's call trace (see `views/call_trace.nim`).
    callTraceLoaded*: bool
      ## A session asked for the call trace; an empty `callTrace` then means
      ## the recording has none, and the pane says so.
    callTraceScrolled*: bool
      ## The reader scrolled the call trace away from the current call; the
      ## pane keeps its own position (`callTrace.scrollTop`) until `.` asks
      ## it to follow again.
    variables*: VariablesModel
    eventLog*: EventLogModel
    points*: PointListPaneModel
      ## PLAT-40. The Points pane's rows; empty until a session supplies them.
      ## CTUI-6, CTUI-7 and CTUI-8's panes, as values, on exactly the rule
      ## `source` above states: a host sets each one per frame from what the
      ## matching binding produced, and the view is a pure function of the
      ## value.
      ##
      ## CTUI-11 ADDED THESE, and until it did there was nothing that could
      ## have: every one of those panes was exercised only through a test that
      ## built its own model, because `main.nim` had no driver and therefore no
      ## frame to put one in. Their zero values are the EMPTY models
      ## `app/views/shell.nim` already documents as its default, so a `TuiApp`
      ## that never fills them paints exactly the screen it painted before.
    frameViewer*: FrameViewerModel
      ## PLAT-15's frame viewer, magnifier and pixel history, as a value, on
      ## exactly the rule `source` above states.
      ##
      ## CLOSED BY DEFAULT (`FrameViewerModel.open` is false), so a host that
      ## never fills it paints exactly the screen it painted before — which is
      ## what keeps every golden in this repository byte-identical. A host sets
      ## it once per frame from what `app/frame_viewer_binding.nim` produced.
    notification*: string
      ## §3.3.6's message line. Owned here rather than recomputed per frame so
      ## the answer to the last command survives until the next one.
    dividers*: DividerChoice
      ## PLAT-50: `--dividers` — the colour a pane divider is drawn in.
    focusHighlightOff*: bool
      ## PLAT-51 (Native-Front-End-Parity.md §2): the focus highlight is off
      ## (`--focus-highlight=off`, `:set focus-highlight off`, the remembered
      ## preference). The zero value is ON, the default.
    overflowMarkersOff*: bool
      ## PLAT-70 (Horizontal-Overflow.md §4.6, OQ-H1): the `‹` / `›` markers
      ## of the text panes are off (`--overflow-markers=off`, `:set
      ## overflow-markers off`, the palette's toggle, the remembered
      ## preference). The zero value is ON — the terminal's default.
    buildView*: BuildView
      ## PLAT-70: Build Output's horizontal view and the widest line measured
      ## so far of the build it shows.
    contextMenu*: ContextMenuState
      ## PLAT-50: the open right-click menu, if any.
    content*: ContentOverlay
      ## PLAT-50: a text shown over the body — an event's full content (a
      ## right-click on its row), a call argument's value (a click on it), a
      ## value's history, a changed file's diff.
    viewedFile*: string
      ## PLAT-50: a file the user opened from the Files pane, shown in the
      ## editor instead of the stop's file until the debugger next moves (the
      ## desktop opens it in a tab, and its editor follows the debugger back).
    scratchpad*: ScratchpadPaneModel
      ## PLAT-50: the values pinned to the scratchpad (`ScratchpadVM`'s rows).
    terminalOutput*: TerminalOutputPaneModel
      ## PLAT-52: the Terminal Output pane's model, built by the host from the
      ## session's `TerminalOutputVM`; its reading position (`scrollTop`,
      ## `follow`) and the screen scrubber's preview are the pane's own.
    terminalDrag*: TerminalDragKind
      ## PLAT-52: a press held on one of the pane's scrubbers.
    editorPointer*: EditorPointerState
      ## The editor's click count and the gesture a held press is making
      ## (Editor-Pane.md MC.1, MC.4).
    editorSettings*: EditorSettings
      ## The editor's settings (`viewmodels/editor_settings`): `word-separators`
      ## and the parameters every document takes from them, handed to each
      ## document a press lands on (`applyTo`).
    textDrag*: bool
      ## PLAT-68: a left press on the editor's text is held — the pointer's
      ## motion extends the selection from where it was pressed.
      ## PLAT-51: a press held on a list pane's scrollbar scrubber thumb (the
      ## Event Log's or the Call Trace's) — the motion that follows drags the
      ## VIEW (never the debugger) until the release.
    eventLogResize*: tuple[active: bool, column: EventLogColumn, startCol: int]
      ## PLAT-70 Part B: an Event Log column separator is held — the motion
      ## that follows sets the column's width until the release
      ## (Horizontal-Overflow.md §5.2).
    cellHover*: HoverClock
      ## PLAT-70 Part B: the truncated cell the pointer rests on (`?1003`
      ## motion), and since when (§5.3's 500 ms).
    cellHoverAnchor*: tuple[row, col, bodyRows: int]
      ## Where that cell was drawn, and its pane's body rows (the cap).
    cellTooltip*: CellTooltip
      ## The tooltip shown, once the clock is up.
    variablesResize*: tuple[active: bool, area: CellArea]
      ## PLAT-51: the Variables pane's name / value separator is held — the
      ## motion that follows resizes the name column (the desktop's column
      ## resize) until the release.
    openHistories*: Table[string, seq[HistoryEntry]]
      ## PLAT-51: the value histories open in the Variables pane, by path —
      ## kept across stops (a history is the recording's, not the stop's).
    openOrigins*: seq[string]
      ## PLAT-51: the variables whose origin chain is open in the pane; the
      ## chains are re-read at every stop (an origin is the current value's).
    variablesNameCells*: int
      ## PLAT-51: the name column's width the user dragged it to (0: the
      ## default share).
    callTraceAtEnd*: bool
      ## PLAT-51: the call trace's scrubber put the view at the END of the
      ## trace — kept there when the section it loads re-counts the trace
      ## (`totalCallsCount` moves with the expansion the load leaves).
    listScrubFetches*: int
      ## PLAT-51: the window fetches scrubbing has issued this session (the
      ## Event Log's pages asked for, the Call Trace's sections) — what a test
      ## bounds for a top-to-bottom drag.
    location*: string
      ## PLAT-50 (K37): where the debugger is, `path:line` — what a click on
      ## the status line copies (the desktop's status bar location and its
      ## copy button).
    clipboard*: string
      ## PLAT-50: text a click copied (Copy, the status bar's location),
      ## handed to the terminal's clipboard by the next frame (OSC 52) and
      ## cleared.
    pasteBuffer*: string
      ## PLAT-68: THE INTERNAL CLIPBOARD — the last text this session copied
      ## or cut (kept, unlike `clipboard`, which is the one-shot OSC 52
      ## write), and the text a terminal answered to an OSC 52 READ. `Ctrl+V`
      ## pastes it; a terminal's own paste (bracketed paste) still arrives
      ## as text.
    findOwner*: string
      ## PLAT-68: the scope element the open find widget belongs to — the
      ## editor or list it searches — named when `find.open` ran, so its
      ## pushed layer is active only while that element is on the scope
      ## path (Base-Keymaps §5.3).
    find*: FindVM
      ## PLAT-70 Part C (Find-And-Incremental-Search.md §3): the editor's
      ## find session — the shared ViewModel GPUI drives too. Its query is
      ## the editor document's `EditorState.search.pattern` (the one pattern
      ## store), so `F3` / `n` after it closes continue that pattern.
    caret*: tuple[path: string, line, column: int]
      ## PLAT-51: the read-only debugging editor's CARET (Editor-Pane.md, "The
      ## caret in a read-only editor") — placed by a click on the text, moved
      ## by the arrow keys while the source pane has the focus; Alt+T /
      ## Ctrl+Enter open the tracepoint editor on its line. Line 0: none.
    tracepointAt*: tuple[path: string, line: int]
      ## PLAT-50: the line the editor menu's "Add tracepoint" was chosen on;
      ## the next `:tracepoint` is placed there instead of at the stop.
    layoutBinding*: LayoutBinding
      ## PLAT-6's terminal layout binding: the committed `Layout` with its undo
      ## log, the gesture in flight, and the responsive-profile freeze.
      ##
      ## **`nil` BY DEFAULT, and that is what keeps CTUI-3's screens byte
      ## identical.** With no binding, `shellModel` carries the session's own
      ## `LayoutNode` and an empty `docked`, which is exactly the model CTUI-3
      ## built — so a host that never calls `enableLayoutBinding` paints the
      ## screen it painted before, and every golden written against it still
      ## reads.
      ##
      ## With one, the binding's `Layout` is what is drawn AND what gestures
      ## change, so a moved tab survives the next repaint rather than being
      ## re-derived from the profile.
    modes*: ModeRegister
      ## PLAT-16. WHICH PRODUCT MODE THIS FRONT-END IS IN, and each mode's
      ## arrangement as the user last left it in this session.
      ##
      ## `pmDebug` with two nil cells is the zero value, so an application
      ## nobody switched paints exactly the screen it painted before and
      ## `shellModel`'s layout rule below is untouched by this milestone until
      ## the first `Ctrl+F5`.
      ##
      ## It is a field of the APPLICATION rather than of `ShellModel`, and that
      ## matters: `shellModel` builds a fresh value every frame, so a register
      ## living there would be reset by the next repaint and the toggle would
      ## appear to work once per frame — which is precisely the "works once"
      ## failure Mode-Transitions.md §6 is written against, arriving through
      ## the lifetime of a local instead of through a slot.
    projectRoot*: string
      ## PLAT-16. The folder `ct edit --ui=tui <project>` opened, or "" in a
      ## Debug-only session. Every path the edit host reads or writes is
      ## resolved against it, which is what makes the containment check in
      ## `host/edit_host.nim` a check about something.
    fileTree*: FileTreeModel
      ## PLAT-16. `paneFileTree`'s model, as a value, filled by the host from
      ## `edit_host.listProjectFiles`.
    vcs*: VcsPaneModel
      ## PLAT-47 deliverable 4. `paneVcs`'s model, as a value, filled by the
      ## host (`host/vcs_source.nim`) from the shared `VCSVM`.
    search*: SearchResultsPaneModel
      ## PLAT-57. FIND IN FILES' model, as a value, filled by the host
      ## (`host/tui_session.searchModelOf`) from the session's
      ## `SearchResultsVM`; its
      ## `scrollTop` is the pane's own reading position.
    tests*: TestResultsPaneModel
      ## PLAT-53. The TEST RESULTS pane's model, as a value, filled by the
      ## host (`host/test_results_source.nim`) from the window's
      ## `TestResultsVM`; its `selected` and `scrollTop` are the pane's own.
      ## The window's, not a session's: every tab shares the project
      ## (`Test-Results-Pane.md` §8.2).
    agent*: AgentPaneModel
      ## PLAT-54. THE AGENT ACTIVITY pane's model, as a value, filled by the
      ## host (`host/tui_session.agentModelOf`) from the session's
      ## `AgentActivityVM` through the shared feed; its `scroll` is the
      ## pane's own reading position.
    lowLevel*: LowLevelPaneModel
    macroExpansion*: MacroExpansionPaneModel
      ## Editor-Hosted-Front-Ends §E15. THE MACRO EXPANSION pane's model, as a
      ## value, filled by the host (`tui_session.refreshMacroExpansion`) from
      ## the session's `MacroExpansionVM`; its `scrollTop` is the pane's own.
    ci*: CiPaneModel
      ## CTFEAT-M4 (CIP-AREQ3). Narrow-sidebar CodeTracer CI pane model.
    ciLogToolbars*: Table[string, seq[EditToolbarItem]]
      ## The toolbar of each CI log open in the editor, by its URI — the
      ## desktop's log tab toolbar (`isonim_ci_log_tab_view`), as values the
      ## host projects from the window's `EditorVM`
      ## (`ci_host_source.publishLogToolbars`). The edit pane draws the
      ## active buffer's (`editPaneModel`).
    pixelHistory*: PixelHistoryPaneModel
    shaderDebug*: ShaderDebugPaneModel
      ## PLAT-59: the Pixel History and Shader Debug panes, as values
      ## (`frame_viewer_binding.pixelHistoryPaneModelFor` /
      ## `shaderDebugPaneModelFor`). Unloaded until a session whose recording
      ## carries graphics fills them; the Video Player is `frameViewer`.
      ## PLAT-60. THE LOW LEVEL CODE pane's model, as a value, filled by the
      ## host (`host/tui_session.lowLevelModelOf`) from the session's
      ## `LowLevelCodeVM`; its `scrollTop` is the pane's own reading position.
    verification*: VerificationPaneModel
      ## PLAT-63. The VERIFICATION pane's model, as a value, filled by the
      ## host (`host/verification_source.nim`) from the window's
      ## `VerificationVM`; its `scrollTop` is the pane's own.
    problems*: ProblemsPaneModel
      ## PLAT-55. The PROBLEMS pane's model, as a value, filled by the host
      ## (`host/problems_source.nim`) from the window's `ErrorsVM`, which the
      ## window's builds feed; its `scrollTop` is the pane's own.
    shellPane*: ShellPaneModel
      ## PLAT-61. THE SHELL pane's model, as a value, filled by the host
      ## (`host/tui_session.shellModelOf`) from the session's `ShellVM`.
    requests*: RequestsPaneModel
      ## PLAT-58. THE REQUESTS pane's model, as a value, filled by the host
      ## (`host/tui_session.requestsModelOf`) from the session's
      ## `RequestPanelVM`; its `scrollTop` is the pane's own reading position.
    constraints*: ConstraintsPaneModel
      ## PLAT-62. THE CONSTRAINTS pane's model, as a value, filled by the host
      ## (`host/constraints_source.paneModelOf`) from the window's
      ## `ConstraintsVM`; its `scrollTop` is the pane's own reading position.
    build*: BuildSession
      ## PLAT-16. The build or run in flight, or the last one's verdict, or
      ## `nil` for a session that has never built. `nil` is a state the pane
      ## renders (`No build has run.`) rather than one it hides.
    buildPane*: BuildPaneModel
      ## PLAT-56. The BUILD OUTPUT pane's model, as a value, filled by the
      ## host (`host/build_output_source.nim`) from the window's `BuildVM` —
      ## the desktop's BUILD panel's ViewModel — which the window's builds
      ## feed; its `scrollTop` is the pane's own. Not loaded without a host:
      ## the pane then draws `build` itself (`buildPaneModelFor`).
    buildStatus*: string
      ## PLAT-56 (Build-Output-Pane.md §3.10): the status line's build
      ## indicator — the current build in the shared words, "" for none.
    buildStatusState*: BuildStatus
      ## Its verdict, for its colour.
    buildDiagnostics*: seq[BuildProblemLine]
      ## Build-Output-Pane.md §3.9: the Problems pane's rows (the window's
      ## `ErrorsVM`), which the Edit pane marks in the file it shows; filled
      ## by the host with the pane (`host/build_output_source`).
    buildDiagnosticsDir*: string
      ## The working directory of the build those rows came from, which a
      ## relative path resolves against (EMT-A36).
    buildPaneTouched*: bool
      ## §3.8 "pin on interaction": the user pressed or scrolled in the Build
      ## Output pane since the host last looked (the host clears it).
    buildCommand*: proc(kind: BuildPaneCommandKind;
                        index: int): string {.closure.}
      ## PLAT-56: the HOST's Build Output pane — run again, stop, clear,
      ## auto-scroll, the history picker, a located line opened. The words the
      ## status line shows, "" for none. Nil when no host fills the pane.
    editSession*: EditSession
      ## PLAT-16. The open buffers, their carets, their scroll positions and
      ## the project's points.
      ##
      ## `nil` until Edit mode is entered, and it SURVIVES every subsequent
      ## switch — which is the whole of Mode-Transitions.md §5's preservation
      ## table met by construction. See `app/edit_binding.EditSession`.
    traceName*: string
    tick*: int
    totalTicks*: int
    busyOperation*: string
      ## The move in flight, in the desktop's words (`runtime.operationWhileMoving`:
      ## `next`, `reverse-next`, …), or "" when the replay is idle. The status
      ## line draws it as the desktop's busy state, `stable: <operation>`, in
      ## the frame `main.nim` paints between sending the move and drawing its
      ## stop — so a long move visibly shows that it is in progress.
    menu*: MenuVM
      ## PLAT-48. The program menu — the shared tree, the shared state.
    omnibar*: OmnibarVM
      ## PLAT-48. The omnibar.
    icons*: IconsMode
      ## PLAT-48. How the debugger controls are drawn (`:icons`).
    iconsChosen*: bool
      ## Whether the user chose `icons` (stored or typed); when not, the
      ## default follows what the terminal was measured to draw.
    graphicsDrawn*: bool
      ## The terminal answered the kitty graphics query: it draws pictures.
    hoveredControl*: int
    hoveredStop*: bool
      ## M76: the pointer is on the top bar's Stop control.
    hoveredExtra*: TopBarHitKind
      ## Desktop parity: hovered extra toolbar control (`thHistoryBack`,
      ## `thHistoryForward`, `thResetOperation`, `thRunTests`), or `thNone`.
    hoveredTab*: int
      ## PLAT-49 part B: the session tab under the pointer, -1 for none.
    hoveredTabAdd*: bool
      ## PLAT-49 part B: the pointer is on the strip's "+".
    findInFiles*: proc(query: string): string {.closure.}
      ## PLAT-57: the HOST's Find in Files — run the search for `query` into
      ## the session's `SearchResultsVM` through the shared runner
      ## (`viewmodel/host/find_in_files`); "" when it started, else why not.
      ## Nil when no host searches (an in-process caller).
    openFindInFilesField*: proc(selection: string): string {.closure.}
      ## PLAT-70 Part D: the HOST's `SearchResultsVM.openField` — the seed
      ## Find in Files' field opens on for the editor's selection
      ## `selection` (`findInFilesSeed`: a one-line selection, else the
      ## pane's query). Nil when no host searches.
    toggleSearchOption*: proc(operation: string): string {.closure.}
      ## PLAT-57: the HOST's Find in Files toggle, by its operation
      ## (`search.toggle-case` / `-whole-word` / `-regex`): flipped, and a
      ## search that ran run again. The words the status line shows.
    visualAct*: proc(act: VisualAct): VisualActResult {.closure.}
      ## PLAT-59: the Visual Replay panes' acts (`VisualAct`), done by the
      ## host over the session's `VisualReplayPanesVM`
      ## (`tui_session.visualAct`), which refreshes the three panes. nil when
      ## the session has no graphics.
    lowLevelAct*: proc(act: LowLevelAct): LowLevelActResult {.closure.}
    toggleMacroExpansion*: proc(path: string; line: int):
        tuple[ok, opened: bool; detail: string] {.closure.}
      ## Editor-Hosted-Front-Ends §E15: Toggle Macro Expansion on the call at
      ## `path:line`, done by the host through the session's
      ## `MacroExpansionVM` (`tui_session.toggleMacroExpansion`), the pane's
      ## model refreshed. `opened`: an expansion is open afterwards, so the
      ## pane is to be shown. Nil when no replay session owns the window.
      ## PLAT-60: the HOST's answer to an act on the Low Level Code pane — a
      ## press, a menu built or chosen, a key, the sync toggle, a step —
      ## done through the session's `LowLevelCodeVM`, the pane's model
      ## refreshed. Nil when no host owns the pane.
    verificationAct*: proc(act: VerificationAct):
        VerificationActResult {.closure.}
      ## PLAT-63: the HOST's answer to an act on the Verification pane — a
      ## press, a menu built or chosen, a key, Run, Stop — done through the
      ## window's `VerificationVM`, the pane's model refreshed. Nil when no
      ## host owns the pane.
    problemsCommand*: proc(kind: ProblemsCommandKind;
                           index: int): string {.closure.}
      ## PLAT-55: the HOST's Problems pane — select diagnostic `index`, open
      ## it (its file at its line, K35), step to the next / previous error
      ## (EMT-D22), set a filter, toggle the grouping. The words the status
      ## line shows, "" for none. Nil when no host fills the pane.
    stepSearchResult*: proc(delta: int): string {.closure.}
      ## PLAT-57: the HOST's next (`1`) / previous (`-1`) result: selected and
      ## opened in the editor at its line. "" when one opened, else why not.
    agentPress*: proc(row, button: int): string {.closure.}
      ## PLAT-54: the HOST's answer to a press on Agent Activity row `row`
      ## (`button` -1: the row itself, else that button) — the feed's action
      ## run through the ViewModel (`native_agent_host.runFeed`). The words
      ## the status line shows, "" for none. Nil when no host owns the pane.
    agentPrompt*: proc(text: string): string {.closure.}
      ## PLAT-54: `/ai <text>` — the HOST sends the prompt to the agent,
      ## starting a session when there is none. "" when sent, else why not.
    agentStop*: proc(): string {.closure.}
      ## PLAT-54: the prompt's Stop control.
    agentAttach*: proc(context: string; mustExist: bool): string {.closure.}
      ## PLAT-54: the prompt's "add context" menu (DeepReview-GUI.md §2.2.7)
      ## — the HOST attaches a file, folder, recording or editor selection to
      ## the next prompt (`native_agent_host.attachContext`; an editor
      ## selection is attached as the editor names it, `mustExist` false).
      ## The words the status line shows.
    constraintsAct*: proc(act: ConstraintsAct): ConstraintsActResult {.closure.}
      ## PLAT-62: the HOST's answer to an act on the Constraints pane — a
      ## press, a menu built or chosen, a key — done through the window's
      ## `ConstraintsVM` (`constraints_source.act`), the pane's model
      ## refreshed. Nil when no host owns the pane.
    testsAct*: proc(act: TestsAct): TestsActResult {.closure.}
      ## CTFEAT-M3: the HOST's answer to Test Results row context menu and
      ## keyboard row operations, through the window's `TestResultsVM`.
    ciAct*: proc(act: CiAct): CiActResult {.closure.}
      ## CTFEAT-M4: the HOST's answer to a press or a key on the CI pane,
      ## through the window's `CiPanelVM` (`ci_host_source`). Nil when no
      ## host owns the pane.
    requestsAct*: proc(act: RequestsAct): RequestsActResult {.closure.}
    shellAct*: proc(act: ShellAct): ShellActResult {.closure.}
      ## PLAT-61: the HOST's answer to an act on the Shell pane — a key, a
      ## press on a recorded command, the scrollback, the pane's size — done
      ## through the session's `ShellVM` (`tui_session.shellAct`), the pane's
      ## model refreshed. Nil when no host owns the pane.
      ## PLAT-58: the HOST's answer to an act on the Requests pane — a press,
      ## a menu built or chosen, the URL search, a key — done through the
      ## session's `RequestPanelVM` (`tui_session.requestsAct`), the pane's
      ## model refreshed. Nil when no host owns the pane.
    recordingOpener*: proc(path: string): string {.closure.}
      ## PLAT-49 part B: the HOST's "open this recording in a new session
      ## tab" — "" when it opened, else why not. Nil when the host cannot
      ## (an in-process caller with no engine to spawn); the strip then
      ## draws no "+". It lives in `host/` because opening a recording
      ## spawns `replay-server`, which this layer cannot.
    sessionCloser*: proc(index: int): bool {.closure.}
      ## PLAT-49 part B: the host closes the session behind tab `index`
      ## (its engine too); nil means the shell's own `closeTab` does.
    pluginEntries*: seq[OmnibarEntry]
      ## Extensibility-Model.md §11: the plugins' palette entries — each
      ## contributed command and pane, and the plugin entries no plugin can
      ## shadow (§11.7.6) — as `CommandLineTargetPrefix` command lines.
    recordings*: seq[OmnibarEntry]
      ## PLAT-49 part B: the recordings the host can see (`omRecording`
      ## entries), what the "+"'s `:open ` lists.
    welcomeTabs*: WelcomeTabs
      ## PLAT-51 deliverable 8: the tabs the "+" opened that are not (yet)
      ## replay sessions — the Welcome Screen, or an Edit-mode folder.
    welcomes*: seq[NativeWelcome]
      ## Each welcome tab's screen (`viewmodels/native_welcome`), parallel to
      ## `welcomeTabs.tabs`.
    stoppedTabWelcome*: int
      ## M76: the serial of the welcome tab *File › Open Trace…* (or *Record
      ## New Trace…*) opened FROM a tab whose session *Stop* ended, -1 for
      ## none (`runtime.openWelcomeOption`). A recording opened from that
      ## welcome tab starts its session IN the stopped tab, taking its place
      ## (Debugger-Controls.md § "Ending a session from inside it",
      ## requirement 3). A recording opened any other way — *Open Trace in
      ## New Tab…*, the strip's "+", the omnibar — is a new tab, and the
      ## stopped tab stays, because *Stop* never closes a tab.
    recentFolders*: seq[string]
      ## PLAT-51: the folders opened in this process, newest first — the
      ## Welcome Screen's "Recent folders".
    welcomeHost*: proc(tab: int; intent: NativeWelcomeIntent): string {.closure.}
      ## PLAT-51: the HOST performs a welcome tab's choice — opens the
      ## recording in that tab, starts `ct record`, or roots Edit mode at the
      ## folder — "" when it did (or started to), else why not. Nil when the
      ## host cannot; the strip then draws no "+".
    agentHarbor*: AgentHarborHooks
      ## CTF-M3: the host's Agent Harbor source, installed by the host when it
      ## follows a server (`agent_harbor_hooks`); nil hooks when it follows
      ## none.
    agentHarborItem*: string
      ## CTF-M3: the top bar's Agent Harbor item, `[N Agent Harbor sessions]`,
      ## published by the host on every tick; "" draws nothing.
    agentHarborItemShort*: string
      ## Its short form (`[N AH]`), drawn when the full one has no room.
    agentHarborInbox*: TopBarInboxGroup
      ## CTF-M7 4b: the top bar's inbox group, published by the host on every
      ## tick; not `shown` while no Agent Harbor server is followed.
    hoveredInbox*: int
      ## CTF-M7 4b: the inbox group's part under the pointer (`TopBarModel`).
    inboxPopover*: tuple[open: bool, area: CellArea]
      ## CTF-M7 4b: the bell's popover (CTF-P1d step 8 D34), open under the
      ## bell at `area`.
    hoveredTooltip*: string
      ## PLAT-49: the hovered control's tooltip, from
      ## `debug_controls_vm.transportTooltip`.
    testsHover*: string
      ## Test-Results-Pane.md §9.6: the title of the Test Results control the
      ## pointer is over (the desktop's tooltip words), shown on the status
      ## line while it is there; "" otherwise.
    caretDrawn*: bool
      ## PLAT-49: the terminal is not known to honour caret shapes
      ## (DECSCUSR), so the omnibar's caret is drawn into its cell.
    editToolbarComposer*: proc(listing: seq[string]): seq[EditCommandView]
      ## Edit mode's toolbar buttons for a project listing — the host's
      ## (`host/edit_toolbar_host.composeEditCommands`, the shared Edit-mode
      ## toolbar model). Nil: Edit mode's bar has no buttons.
    editToolbarKey: string
    editToolbarShown: seq[EditCommandView]
      ## The last composition and the listing it was composed for.
    tabScroll*: int
    controls*: DebugControlsVM
      ## The session's transport ViewModel, for which controls are available.
    filesVM*: FilesystemVM
    editFilesVM*: FilesystemVM
      ## K19: Edit mode's Files model — the opened folder (`projectTreeOf`
      ## over the project walk), so the Files menu decides on it as the
      ## desktop's does; `nil` until Edit mode lists the project
      ## (`runtime.installProjectListing`).
    store*: ReplayDataStore
      ## What the omnibar's index is gathered from (`omnibar_sources`).
      ## The session a HOST opened: its name, the stop's tick and the
      ## recording's last tick. Not drawn as such since the session header
      ## went (2026-11-29): the tick is in the status line's location.
      ##
      ## SEPARATE FROM `shell.activeSlot()`, and that is the point rather than
      ## duplication. `HeadlessApp`'s slots are the DESKTOP's multi-session
      ## model — a tab strip, a persisted `LayoutNode` per session — and the
      ## terminal front-end opens one trace through `host/tui_session.nim`,
      ## which spawns `replay-server` and therefore cannot be an `app/` concern.

proc readSessionsBarSetting*(app: TuiApp) =
  ## CTF-M3 4e: the sessions bar's setting from the user's configuration
  ## (`sessions_bar_config`); a value it does not know is said on the status
  ## line, and leaves the default.
  let (setting, problems) = configuredSessionsBarSetting()
  app.sessionsBar = setting
  if problems.len > 0:
    app.notification = problems[0]

proc newTuiApp*(title: string = "CodeTracer TUI"): TuiApp =
  ## An application with no sessions. Constructing it sends nothing anywhere
  ## and opens nothing: creation is passive, exactly as `newHeadlessApp` and
  ## `newDebuggerSession` are.
  TuiApp(shell: newHeadlessApp(), title: title,
         editorSettings: defaultEditorSettings(),
         highlighting: newHighlighterCache(),
         modes: initModeRegister(),
         menu: newMenuVM(nativeFrontEndMenu("CodeTracer")),
         omnibar: newOmnibarVM(), icons: imUnicode, hoveredControl: -1,
         hoveredTab: -1, stoppedTabWelcome: -1,
         # The event log's default columns before any session (PLAT-49 part
         # B): `:column-*` acts on these when no log is open yet.
         eventLog: initEventLogModel(),
         terminalOutput: TerminalOutputPaneModel(follow: true,
                                                 shownWrite: -1,
                                                 currentLine: -1))

proc hasDebugSession*(app: TuiApp): bool =
  ## M76: whether a replay session is behind the panes — the host pointed
  ## them at one (`tui_session.refresh` installs its store) and *Stop* has
  ## not made the runtime forget it (`runtime.forgetSession`). What the
  ## Stop control's enabled state and Stop itself read.
  not app.isNil and not app.store.isNil

proc controlsEnabledOf*(app: TuiApp): seq[bool] =
  ## Per `TransportControls`: whether the session's ViewModel offers it now
  ## (`debug_controls_vm.transportAvailable`, the desktop toolbar's rule).
  if app.isNil or app.controls.isNil:
    return
  for c in TransportControls:
    result.add app.controls.transportAvailable(c.id)

proc editCommandsOf*(app: TuiApp): seq[EditCommandView] =
  ## Edit mode's toolbar buttons for the project the Files pane lists,
  ## composed again only when the listing changed.
  if app.isNil or app.editToolbarComposer.isNil:
    return
  let files = app.fileTree.files
  var key = $files.len
  if files.len > 0:
    key.add "\n" & files[0] & "\n" & files[^1]
  if key != app.editToolbarKey:
    app.editToolbarShown = app.editToolbarComposer(files)
    app.editToolbarKey = key
  app.editToolbarShown

const CommandLineTargetPrefix* = "commandLine:"
  ## An omnibar entry whose target runs a command line as typed.

proc refreshOmnibarIndex*(app: TuiApp) =
  ## Rebuild what the omnibar can find from the session's ViewModels.
  if app.isNil or app.omnibar.isNil:
    return
  app.omnibar.setIndex(omnibarIndexOf(app.filesVM, app.store, app.menu) &
                       app.recordings & app.pluginEntries &
                       # PLAT-71: the terminal's own report (§10.1).
                       @[OmnibarEntry(kind: OmnibarMode.omCommand,
                                      label: TerminalInfoLabel,
                                      detail: ":terminal-info",
                                      target: TerminalInfoCommandTarget)])

proc openSession*(app: TuiApp; backend: BackendService;
                  title: string = ""): HeadlessSessionSlot =
  ## Add a session over `backend` and make it active.
  ##
  ## `backend` is injected. This layer cannot build one — see the layer rule
  ## above — so a host that wants a local trace hands in what
  ## `src/frontend/tui/host/` produced.
  app.shell.openSession(backend, title = title)

proc sessionCount*(app: TuiApp): int =
  ## How many sessions are open.
  app.shell.slotCount()

proc dispose*(app: TuiApp) =
  ## Tear the application down. Idempotent, because `HeadlessApp.dispose` is.
  if app.isNil:
    return
  app.shell.dispose()

proc statusLine*(app: TuiApp): string =
  ## The header line, as text.
  ##
  ## A pure function of the shell's state, separately from any rendering, for
  ## the same reason CTUI-3 asks profile selection to be one: a string can be
  ## asserted exactly, and a screen region can then be asserted to CONTAIN it,
  ## which localises a failure to either the model or the compositor instead of
  ## leaving it between them.
  if app.isNil:
    return ""
  let active =
    if app.shell.activeSessionId() == NoHeadlessSession: "-"
    else: $app.shell.activeSessionId()
  app.title & "  sessions:" & $app.shell.slotCount() & "  active:" & active

proc sourceWithCaret*(app: TuiApp): SourcePaneModel =
  ## The source pane's model with the caret on it, when the caret is in the
  ## file the pane shows.
  result = app.source
  if app.caret.line > 0 and app.caret.path == result.path:
    result.caretLine = app.caret.line
    result.caretColumn = app.caret.column

proc shownWelcome*(app: TuiApp): NativeWelcome =
  ## PLAT-51: the Welcome Screen being shown — the shown tab is a welcome
  ## tab that has not become a session — or nil.
  let w = app.welcomeTabs
  if not w.welcomeShown or w.shownTab.kind != wtkWelcome or
     w.active >= app.welcomes.len:
    return nil
  app.welcomes[w.active]

proc editorTabTitle*(app: TuiApp): string =
  ## D91: the editor's tab in the strip, in Edit mode: the open file's name,
  ## else "Editor". "" outside Edit mode (the strip draws no editor tab).
  if app.modes.product != pmEdit: return ""
  if not app.editSession.isNil and not app.editSession.activeBuffer().isNil:
    let name = app.editSession.activeBuffer().path.extractFilename
    if name.len > 0: return name
  "Editor"

proc agentSessionViewOf*(app: TuiApp): AgentSessionView =
  ## CTF-M3: the shown tab is an Agent Harbor session's: what it shows.
  let w = app.welcomeTabs
  if not w.welcomeShown or w.shownTab.kind != wtkAgentSession or
     app.agentHarbor.view.isNil:
    return AgentSessionView(shown: false)
  result = app.agentHarbor.view(w.shownTab.agentSessionId)
  result.shown = true

proc agentSessionActivityOf*(app: TuiApp): proc(width, height: int): StyledGrid =
  ## CTF-M3: the shown Agent Harbor session's activity, as the host draws it;
  ## nil when the shown tab is not a session's or the host draws none.
  let w = app.welcomeTabs
  if not w.welcomeShown or w.shownTab.kind != wtkAgentSession or
     app.agentHarbor.activity.isNil:
    return nil
  let id = w.shownTab.agentSessionId
  let draw = app.agentHarbor.activity
  result = proc(width, height: int): StyledGrid = draw(id, width, height)

proc welcomeViewOf*(app: TuiApp): WelcomeView =
  let w = app.shownWelcome()
  if w.isNil:
    return WelcomeView(shown: false)
  WelcomeView(shown: true, rows: w.rowsOf(), focus: w.focus, form: w.form,
              input: w.input, placeholder: w.placeholder,
              message: w.message)

proc editPaneModel*(app: TuiApp): EditPaneModel =
  ## The Edit pane's value: the active buffer's, with the build's
  ## diagnostics in it (§3.9).
  if app.editSession.isNil:
    return initEditPaneModel()
  let buf = app.editSession.activeBuffer()
  result = editPaneModelFor(app.editSession, buf)
  # A CI log's toolbar, over its lines (the desktop's log tab).
  if not buf.isNil and buf.readOnly:
    result.toolbar = app.ciLogToolbars.getOrDefault(buf.path)
  # The project folder (a session started on one names none: its builds run
  # in it, so the build's directory stands in).
  result.attachDiagnostics(app.buildDiagnostics, app.buildDiagnosticsDir,
                           (if app.projectRoot.len > 0: app.projectRoot
                            else: app.buildDiagnosticsDir))

proc currentBuildPane*(app: TuiApp): BuildPaneModel =
  ## PLAT-56: the Build Output pane's value — the host's, from the window's
  ## `BuildVM`, or (no host) the runner's session drawn directly.
  if app.buildPane.loaded: app.buildPane
  else: buildPaneModelFor(app.build)

proc shellModel*(app: TuiApp; width, height: int): ShellModel =
  ## The CTUI-3 screen model for this application at this terminal size.
  ##
  ## THE LAYOUT TREE IS THE SESSION'S OWN. When a session is open, the model
  ## carries `slot.layout`'s tree — the very `LayoutNode` `HeadlessApp` created
  ## for it, the one `saveLayouts` persists and the one a desktop tab click would
  ## `activate`. Copying it, or building a fresh one from the profile, would
  ## give the terminal a second layout that looked identical until the first
  ## `Alt+1`, which is exactly the divergence CTUI-3 exists to prevent.
  ##
  ## With no session open there is nothing to carry, so the profile's default
  ## tree is used.
  let selected = selectProfile(width, height)
  let active = app.shell.activeSlot()
  # PLAT-6: when a layout binding is enabled it is the authority on the
  # arrangement — the session's tree is what it was CREATED from, and letting
  # the session's node win here would throw away every gesture on the next
  # repaint, which is the same divergence CTUI-3 refused for `activate`.
  let bound = not app.layoutBinding.isNil
  # PLAT-51: the arrangement DRAWN — during a tab drag without the dragged
  # pane (GoldenLayout's drag proxy), during a live divider drag with the
  # proposed weights (Layout-ViewModel §4.3a) — `binding.presentedLayout`.
  let boundLayout = if bound: app.layoutBinding.presentedLayout
                    else: initLayout(nil)
  # PLAT-16: WITHOUT A BINDING, THE REGISTER WINS WHEN IT HOLDS A TREE FOR THE
  # CURRENT MODE.
  #
  # It holds one only after a `Ctrl+F5` has been made, and what it holds for
  # Debug mode is the session's own node rather than a copy of it (see
  # `shell.ModeRegister`), so this is not a second layout authority: in Debug
  # mode with no switch ever made, and in Debug mode after a round trip, the
  # tree is the same object either way. In Edit mode entered by a switch the
  # register is the only authority there is — a session's `LayoutNode` is a
  # REPLAY arrangement and `HeadlessApp` has no edit slot to hold a second
  # one.
  #
  # WITH A BINDING, THE BINDING WINS, ALWAYS. It is what a click is hit-tested
  # against, so anything else drawn here would put the screen and the hit-test
  # on two trees. A bound `Ctrl+F5` swaps the binding's arrangement with the
  # register's cell for the entering mode (`runtime`'s `kaToggleProductMode`,
  # `shell.switchBound`), so the binding already holds the current mode's
  # arrangement; the register's `bound` cells are storage for the mode that is
  # not on screen and are never drawn. Before codetracer-pm issue 2026-10-21's
  # fix the register won here even when bound: the replay loop toggled into
  # Edit mode drew Edit's tree and hit-tested Debug's, and after a round trip
  # the frame drew a snapshot while every gesture moved only the hit-test.
  let registered = app.modes.activeLayout()
  # PLAT-49 part B: the status bar's file info — the file the editor shows
  # (the Edit buffer's in Edit mode) — and the width it takes before the
  # bottom labels, which the binding's hit-test reads.
  let infoPath =
    if app.modes.product == pmEdit and not app.editSession.isNil and
       not app.editSession.activeBuffer().isNil:
      app.editSession.activeBuffer().path
    else: app.source.path
  let fullInfo = footerFileInfoText(infoPath)
  # PLAT-70: the output panes' horizontal views and the markers setting.
  var terminalOutput = app.terminalOutput
  terminalOutput.overflowMarkers = not app.overflowMarkersOff
  var build = app.currentBuildPane()
  build.hview = app.buildView.hview
  build.overflowMarkers = not app.overflowMarkersOff
  result = ShellModel(
    dividers: app.dividers,
    focusHighlightOff: app.focusHighlightOff,
    tabPlaceholder: (if bound: app.layoutBinding.placeholderOf()
                     else: (false, "", -1, 0)),
    contextMenu: app.contextMenu,
    inboxPopoverArea: (if app.inboxPopover.open and not app.agentHarbor.inboxPanel.isNil:
                         app.inboxPopover.area else: CellArea()),
    inboxPopoverGrid: (if app.inboxPopover.open and not app.agentHarbor.inboxPanel.isNil:
                         app.agentHarbor.inboxPanel(app.inboxPopover.area.width,
                                                    app.inboxPopover.area.height)
                       else: StyledGrid()),
    content: app.content,
    cellTooltip: app.cellTooltip,
    topBar: TopBarModel(menu: app.menu, omnibar: app.omnibar,
                        icons: app.icons, graphicsDrawn: app.graphicsDrawn,
                        controlsEnabled: app.controlsEnabledOf(),
                        # Edit mode's own toolbar, as the desktop's
                        # (Edit-Mode-Toolbar.md §7.3): no debugger controls.
                        editSurface: app.modes.product == pmEdit,
                        editCommands: (if app.modes.product == pmEdit:
                                         app.editCommandsOf()
                                       else: @[]),
                        hideControls: not app.shownWelcome().isNil,
                        hoveredControl: app.hoveredControl,
                        stopEnabled: app.hasDebugSession,
                        hoveredStop: app.hoveredStop,
                        historyBackEnabled: (not app.controls.isNil and
                                             app.controls.canGoBack.val),
                        historyForwardEnabled: (not app.controls.isNil and
                                                app.controls.canGoForward.val),
                        resetOperationEnabled: app.hasDebugSession,
                        runTestsEnabled: (app.hasDebugSession and
                                          not app.controls.isNil and
                                          not app.controls.runTestsPending.val),
                        hoveredExtra: app.hoveredExtra,
                        hoverTooltip: app.hoveredTooltip,
                        hoveredTab: app.hoveredTab,
                        canAddTab: not app.welcomeHost.isNil or
                                   not app.recordingOpener.isNil,
                        hoveredTabAdd: app.hoveredTabAdd,
                        stripOverflow: app.sessionsBar.overflow,
                        tabs: app.shell.stripTabsOf(app.welcomeTabs,
                                                    app.editorTabTitle),
                        tabScroll: app.tabScroll,
                        agentHarborItem: app.agentHarborItem,
                        agentHarborItemShort: app.agentHarborItemShort,
                        inboxGroup: app.agentHarborInbox,
                        hoveredInbox: app.hoveredInbox,
                        caretDrawn: app.caretDrawn),
    status: initStatusBarModel(mode = umNormal, profile = selected,
                               notification = app.notification,
                               build = app.buildStatus,
                               buildState = app.buildStatusState,
                               product = app.modes.product,
                               # PLAT-45: say so when the screen is the shared
                               # default FOLDED — and only then. An arrangement
                               # the user made is theirs, not a fold.
                               fold = (if bound and
                                          app.layoutBinding.userModified: ""
                                       else: foldNote(app.modes.product,
                                                      selected))),
    layout: (if bound: boundLayout.tree
             elif not registered.isNil: registered
             elif active.isNil: layoutForMode(app.modes.product, selected)
             else: active.layout.tree),
    docked: (if bound: boundLayout.docked
             elif not registered.isNil: @[]
             elif active.isNil: dockedForMode(app.modes.product)
             else: active.layout.docked),
    interaction: (if bound: app.layoutBinding.interaction
                  else: noInteraction()),
    dragPointer: (if bound and app.layoutBinding.pointerRow >= 0 and
                     app.layoutBinding.interaction.kind == ikDraggingTab:
                    some((app.layoutBinding.pointerRow,
                          app.layoutBinding.pointerCol))
                  else: none((int, int))),
    profile: selected,
    welcome: app.welcomeViewOf(),
    agentSession: app.agentSessionViewOf(),
    agentActivity: app.agentSessionActivityOf(),
    source: app.sourceWithCaret(),
    highlighting: app.highlighting,
    callStack: app.callStack,
    callTrace: app.callTrace,
    callTraceLoaded: app.callTraceLoaded,
    variables: app.variables,
    eventLog: app.eventLog,
    points: app.points,
    scratchpad: app.scratchpad,
    terminalOutput: terminalOutput,
    frameViewer: app.frameViewer,
    fileTree: app.fileTree,
    vcs: app.vcs,
    search: app.search,
    tests: app.tests,
    agent: app.agent,
    problems: app.problems,
    requests: app.requests,
    lowLevel: app.lowLevel,
    macroExpansion: app.macroExpansion,
    ci: app.ci,
    verification: app.verification,
    constraints: app.constraints,
    shellPane: app.shellPane,
    pixelHistory: app.pixelHistory,
    shaderDebug: app.shaderDebug,
    build: build,
    product: app.modes.product,
    edit: app.editPaneModel())
  # THE DESKTOP'S BUSY STATE AND LOCATION (`views/status_bar`): both are a
  # replay's, so Edit mode shows neither.
  if app.modes.product == pmDebug:
    result.status.busy = app.busyOperation
    if app.location.len > 0:
      result.status.location = app.location & "#" & $app.tick
  # THE FILE INFO YIELDS TO A NOTE. The status row carries the file info, the
  # bottom labels, the mode indicators and the notification; where they do
  # not all fit, the file info is the one left out — a message the user
  # cannot read is the failure this row exists to prevent (`statusBarText`),
  # and the language of the file on screen is the least urgent fact on it.
  # The note is measured at the fewest cells it can be READ in
  # (`noteMinCells`): a note naming an absolute path — the startup's
  # `describe` — is drawn with that path's directories given way
  # (`fitNoteCells`), so its full length depends on where the checkout lives,
  # and measured whole it took the file info away on a long checkout path.
  # It is counted with the gap `statusBarText` keeps after the indicators
  # (`noteRowCells`), or the few widths just past the yield point would keep
  # the file info and cut the note's last facts instead.
  var labelsW = 0
  for d in result.docked:
    if d.edge == leBottom:
      labelsW += slotExtent(leBottom, (if d.title.len > 0: d.title
                                       else: terminalPaneName(d.pane)))
  let modeW = textCells("COMMAND " & productIndicator(result.product) &
                        (if result.status.fold.len > 0: " " & result.status.fold
                         else: "") &
                        (if app.buildStatus.len > 0: "  " & app.buildStatus
                         else: "") &
                        (if result.status.busy.len > 0:
                           "  " & busyText(result.status.busy)
                         else: ""))
  let noteW = noteRowCells(app.notification)
  let fileInfo =
    if footerLeadCells(fullInfo) + labelsW + 1 + modeW + noteW <= width:
      fullInfo
    else: ""
  result.fileInfo = fileInfo
  if bound:
    app.layoutBinding.footerLead = footerLeadCells(fileInfo)

proc enableLayoutBinding*(app: TuiApp; width, height: int): LayoutBinding =
  ## Give this application a layout the user can rearrange (PLAT-6).
  ##
  ## Seeded from the ACTIVE SESSION's own `Layout` — tree AND docked panes,
  ## since `HeadlessSessionSlot.layout` holds the whole value — when there is
  ## one, so enabling
  ## the binding changes nothing on screen at the moment it is enabled: the
  ## first frame after this call is the frame that would have been painted
  ## without it. With no session open it starts from the CURRENT PRODUCT
  ## MODE'S default (`layoutValueForMode`), which is what `shellModel` would
  ## have drawn anyway.
  ##
  ## THE MODE MATTERS SINCE `ct edit` ENABLES ONE TOO (codetracer-pm issue
  ## 2026-10-21). `main.editInteractive` sets `modes` to Edit before the
  ## runtime exists and has no session; seeding from Debug's default there —
  ## what this did while only the replay loop called it — would have painted
  ## the call trace, the event log and the footer strip on the first frame of
  ## an editor. A session's tree is a REPLAY arrangement (`HeadlessApp` has no
  ## edit slot), so it seeds only a Debug-mode binding; the binding remembers
  ## its mode (`LayoutBinding.product`) so a resize and `:reset-layout` return
  ## to the same mode's default rather than to Debug's.
  ##
  ## Explicit rather than automatic in `newTuiApp`, because a host that has not
  ## wired the gesture surface would otherwise gain a layout nothing can drive
  ## and, with it, a second thing that decides what the screen shows.
  let selected = selectProfile(width, height)
  let active = app.shell.activeSlot()
  let product = app.modes.product
  let seed =
    if product != pmDebug or active.isNil or active.layout.tree.isNil:
      layoutValueForMode(product, selected)
    else: active.layout
  app.layoutBinding = newLayoutBinding(seed, selected, product = product)
  app.layoutBinding

proc renderScreen*(app: TuiApp; r: TerminalRenderer;
                   width, height: int): TerminalNode =
  ## The whole CTUI-3 shell as a component tree. `renderShell` below is CTUI-0's
  ## one-row probe and is kept because its test asserts a property this does not
  ## — that a `TuiApp` composites at all with no size negotiated.
  renderShellTree(app.shellModel(width, height), r, width, height)

proc renderShell*(app: TuiApp; r: TerminalRenderer): TerminalNode =
  ## Build the application's component tree.
  ##
  ## CTUI-0's shell is one header row: the milestone's subject is that the
  ## renderer and the ViewModel graph co-compile and co-render in one process,
  ## and a single row proves that as completely as twenty would while leaving
  ## CTUI-3 free to specify the real layout. The tree is deliberately built
  ## through the renderer's own element API rather than the `ui` DSL, so this
  ## milestone's compile does not yet depend on `isonim`'s tailwind style map
  ## being generated.
  let root = r.createElement("div")
  let header = r.createElement("div")
  r.appendChild(header, r.createTextNode(app.statusLine()))
  r.appendChild(root, header)
  root
