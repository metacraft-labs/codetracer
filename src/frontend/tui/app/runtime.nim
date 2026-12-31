## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/runtime.nim — CTUI-11. What one input token DOES to a running
## debugger, as a function of a value.
##
## ## Why this is not in `main.nim`, and not in `host/`
##
## `main.nim` says of itself that it "wires `host/` to `app/` and nothing else"
## and that "the moment a decision here needs state it belongs in `app/`". An
## input loop is nothing but state: a modal mode, a pending chord prefix, a pane
## focus, a prompt buffer, a notification. All of it is here, and `main.nim` is
## the four lines that read a token off a terminal and hand it over.
##
## `host/` is wrong for the same reason from the other side: none of this needs
## a file descriptor. `handleToken` is a pure function of
## `(runtime, token, nowMs)` — the clock is passed in exactly as
## `keymap.resolve` takes it, so a bounded chord timeout is drivable without a
## sleep — and everything it can decide is reported in the returned
## `RuntimeOutcome` rather than done.
##
## ## THE HOST STILL OWNS THE BACKEND, AND THAT SPLIT IS LOAD-BEARING
##
## CTUI-10's `app/commands/interpreter.dispatchAction` is "THE ONE DISPATCH":
## every §4.2 binding and every §4.3 command reaches the debugger through it,
## and it is the only proc under `app/` that names a `DebugControlsVM` action.
## Calling it SENDS a DAP request through the store's injected `BackendService`.
## It does not, and cannot, wait for the answer — `ct/complete-move` arrives on
## an event and the blocking pump for it is `viewmodel/headless_session`, which
## `app/` may not import.
##
## So `RuntimeOutcome.awaitsMove` is how this layer says "a navigation command
## is in flight; pump it". CTUI-5 measured the consequence of getting this
## wrong and recorded it: with nothing pumping the event, a step is sent, the
## engine moves, and every pane keeps reporting the old position forever.

import std/[math, monotimes, options, os, strutils, tables]

import codetracer_embed   # PLAT-43: `BaseKeymap`, `selectKeymap`
import ct_docking_layout/auto_hide_hover
import headless_app/codetracer_panes
import headless_app/file_tree_menu   # K19: the Files pane's menu
import headless_app/layout_arrange_mode   # Layout-Gestures §5.3
import headless_app/layout_focus_history  # `layout.focus-last`, MRU ties
import headless_app/layout_gesture_ops    # Layout-Gestures §5.2
import headless_app/nested_tiling   # Nested-Tiling-Protocol §6 (PLAT-98): the decisions; the socket is the host's
import ct_docking_layout/layout_gestures   # `Direction`, `NestedOp`, `edgeQuery`

import ./commands/interpreter
import ./edit_binding
import ./input/keymap
import ./input/motions
import ./input/operation_dispatch
import ./input/key_check
import ./clipboard_read
import ./layout/persistence
import ./layout/project
import ./layout/tab_strip   # the zoomed strip's tab under a press
import ./theme/degradation
import ./tui_app
import ./agent_harbor_hooks   # CTF-M3: the host's Agent Harbor source
import ./views/command_line
import ./views/shell
import ./views/focus_locator
import ./views/welcome_view
import ./views/wrap_rows   # soft word wrap (`word_wrap_setting`)
import headless_app/welcome_tabs
import ./views/event_log
import ./views/vcs_pane
import ./views/search_results_pane
import ./views/terminal_info
import ./theme/terminal_report
import ./views/test_results_pane
import ./views/agent_activity_pane
import ./views/problems_pane
import ./views/requests_pane   # PLAT-58
import ./views/low_level_code_pane   # PLAT-60
import ./views/macro_expansion_pane   # Editor-Hosted-Front-Ends §E15
import ../sequence_diagram_view   # the multi-process Sequence Diagram
import headless_app/sequence_diagram_binding   # …bound to the session when it opens
import ./views/verification_pane     # PLAT-63
import ./views/constraints_pane   # PLAT-62
import ./views/shell_session_pane   # PLAT-61
import ./frame_viewer_binding   # PLAT-59: the Visual Replay panes

export interpreter, keymap, motions, command_line, tui_app, degradation
export focus_locator
export persistence

type
  EditReadResult* = object
    ## What a host's file reader answered.
    ##
    ## AN OBJECT AND NOT A TUPLE, and the reason is measured rather than
    ## stylistic: Nim 2.2.8 miscompiles a CLOSURE FIELD whose return type is a
    ## tuple — the generated call passes the first argument where the hidden
    ## result pointer belongs, and gcc rejects it
    ## (`expected 'tyTuple…*' but argument is of type 'NimStringV2'`). The
    ## whole `tui` lane went red on it. A named object also makes the call
    ## sites read as `answer.message` rather than `answer[2]`.
    ok*: bool
    text*: string
    message*: string
      ## What the user is shown on failure, so a refusal names the file and the
      ## reason rather than being a bare false.

  EditWriteResult* = object
    ok*: bool
    message*: string

  BuildStartResult* = object
    ok*: bool
    message*: string

  EditListResult* = object
    ## What a host's project walk found. Mirrors
    ## `host/edit_host.ProjectListing`, spelled here because `app/` may not
    ## import `host/`.
    files*: seq[string]
    truncated*: bool
      ## Whether the walk hit its cap. REPORTED rather than silent, for
      ## `edit_host.listProjectFiles`' own reason: a file tree missing files
      ## without saying so is a file tree a user concludes does not contain
      ## them.

  EditServices* = object
    ## PLAT-16's host seam. See `TuiRuntime.editServices`.
    readFile*: proc(relative: string): EditReadResult {.closure.}
    writeFile*: proc(relative, text: string): EditWriteResult {.closure.}
    listFiles*: proc(): EditListResult {.closure.}
      ## The project's files, for the file tree and for the buffer Edit mode
      ## opens on arrival.
      ##
      ## A CLOSURE AND NOT A VALUE, because the two loops that enter Edit mode
      ## learn the listing at different times. `main.editInteractive` takes it
      ## BEFORE the terminal is claimed — an unbounded walk behind a claimed
      ## alternate screen is what `host/edit_host.nim`'s header is written
      ## against — and hands back a closure over the value it already has.
      ## `main.interactive` cannot: a replay session may never press `Ctrl+F5`,
      ## and walking a project on every `ct replay` would put a filesystem walk
      ## inside CTUI-11's cold-start budget for a feature the session does not
      ## use. So its closure walks LAZILY, on the first switch. One consumer
      ## (`ensureEditWorkspace`), two suppliers, no branch in the consumer.
    startBuild*: proc(kind: BuildKind; command: string): BuildStartResult
      {.closure.}
    startTask*: proc(command, workingDir, taskName,
                     problemMatcher: string): BuildStartResult {.closure.}
      ## Build-Output-Pane.md §3.6: start a build TASK — its command in its
      ## working directory, named, read by its problem matcher.
    projectDir*: proc(): string {.closure.}
      ## The folder Edit mode opened: where `.codetracer/build.yaml` is read
      ## from and where a task runs.
    submitFileJob*: proc(job: FileJob) {.closure.}
      ## PLAT-29. Hand a read (`:e!`) or a write (`:w`) to the host's file
      ## worker (`host/file_worker`), which answers through `deliverFileJob`.
      ## Nil in a session with no host thread: the job then runs inline
      ## through `readFile` / `writeFile` and is delivered at once, down the
      ## same reconciliation.
    requestHighlight*: proc(req: HighlightRequest) {.closure.}
      ## PLAT-29. Hand a parse to the host's worker thread
      ## (`host/highlight_worker`), which answers through `deliverHighlight`.
      ## Nil in a session with no host thread — the suites — where the SAME
      ## `computeHighlight` runs inline, so both routes classify identically.
    readConfig*: proc(spelled: string): EditReadResult {.closure.}
      ## PLAT-36. Read a user's Vim configuration for `:source`: `~`
      ## expanded, relative paths against the project. Unlike `readFile` it
      ## may reach outside the project — see `host/edit_host
      ## .readUserConfigFile`. Nil in a session with no host filesystem.
    saveKeymap*: proc(model: BaseKeymap): string {.closure.}
      ## PLAT-43. Remember the chosen keymap model for the next session; ""
      ## on success, else a one-line message naming the path. Nil in a session
      ## whose host keeps no state — the choice then holds for this session
      ## only, and `:keymap` says so.
      ## Starts a build and takes ownership of the process. The SESSION it
      ## reports into is `TuiApp.build`, which the host fills, because the poll
      ## loop that advances it is the host's too.
    showDisassembly*: proc() {.closure.}
      ## Generated-Code-Listing §13.4, "View Disassembly": the Low Level Code
      ## pane back to the stop's machine code when it shows a generated C
      ## listing — the listing the stop loader leaves alone
      ## (`LowLevelCodeVM.generatedAtStop`) cleared, so the loader asks for
      ## the machine code again, as the desktop's `showDisassembly` does. Nil
      ## in a session with no replay.
    showGeneratedCode*: proc(targetId, path: string; line: int): string {.closure.}
      ## The Generated Code Listing operation (Generated-Code-Listing §7,
      ## §13.4) for `path:line`: the host builds the listing from the
      ## session's recording and shows it in the Low Level Code pane
      ## (`generated_code_presenter.showGeneratedCode`). "" when shown, else
      ## why not. Nil in a window with no session.
    compileGeneratedCode*: proc(targetId, path: string; line: int): string {.closure.}
      ## HSF-E11, Edit mode's half of the same operation: Edit mode means the
      ## EDITED source, so its C is compiled now, from the saved file
      ## (`host/native_nim_c_compiler`, Generated-Code-Listing §13.4 "Where
      ## the C comes from") — asynchronously: this starts the compile and
      ## puts "compiling" in the Low Level Code pane, and the host's loop
      ## polls it and shows the listing when it settles
      ## (`edit_services.advanceGeneratedC`). "" when it started, else why
      ## not. Nil in a window with no compiler service.
    editLowLevelModel*: proc(prior: LowLevelPaneModel): LowLevelPaneModel {.closure.}
      ## The Low Level Code pane's value in Edit mode — the compiled C's
      ## listing, from the host's own `LowLevelCodeVM` (there may be no
      ## replay) — for a host that rebuilds the pane from a replay session
      ## (`tui_session.refreshLowLevel`) and must not show the stop's listing
      ## while the user edits. Nil with no compiler service.
    readSource*: proc(path: string): EditReadResult {.closure.}
      ## PLAT-68: the whole text of a file of the RECORDING (the source
      ## provider's, generation 0 — what the Debug-mode editor shows), for
      ## the read-only document the Debug-mode editor's keys act on
      ## (selection, copy, find, the tracepoint line). Nil in a session with
      ## no recording; the editor then has no document and its facts are
      ## `sourceViewFacts`.
    startNimTrace*: proc(request: NimTraceRequest;
                         lines: seq[string]): string {.closure.}
      ## Nim's compile-time tracing (`codetracer_embed.nim_tracing_vm`):
      ## start tracing `request` over the document's `lines` — nimsuggest or
      ## `nim e`, run by the host (`host/native_nim_tracer`), which polls it
      ## and opens the recording in a new session tab. Answers what the status
      ## line says now: the trace's progress, or why it did not start. Nil in
      ## a host that runs no compiler.
    reloadKeybindings*: proc(): string {.closure.}
      ## PLAT-68: re-read the user's `keybindings.json` and lay it over the
      ## base (`:keys reload`); answers the load summary. Nil in a host that
      ## keeps no configuration.
    wireFileTree*: proc(vm: FilesystemVM; openedFolder: proc(): string;
                        done: proc(r: FileTreeOperationResult)) {.closure.}
      ## K19: make Edit mode's Files model (`TuiApp.editFilesVM`) act on the
      ## disk — the host's `native_file_tree.wireNativeFileOperations`, which
      ## `app/` may not import. Nil in a session with no host filesystem: the
      ## menu then disables Create, Rename and Delete ("This front end cannot
      ## change files").

  PaneClickKind* = enum
    ## PLAT-50: what a click in a pane asks the HOST to do — the operations
    ## that need the session (`headless_app/pane_clicks`' shared ops). The
    ## ones the runtime can do on its own models (a variable expanded, a
    ## menu opened, a point selected) never reach the host.
    pcNone
    pcOpenFile
      ## Files: a file — show it in the editor (`path`).
    pcToggleFolder
      ## Files: a folder — expand or collapse it (`path`).
    pcToggleBreakpoint
      ## The editor's gutter: a breakpoint on `path:line`, or none.
    pcSetBreakpointEnabled
      ## The editor's gutter, right-click: `enabled` for `path:line`'s.
    pcLineJump
      ## The editor's text, Ctrl / middle click or the menu: go to
      ## `path:line` (`behaviour`: smart, forward, backward).
    pcEventJump
      ## The event log: go to the event whose log index is `index`.
    pcSeek
      ## A seek: go to `tick`.
    pcDeleteBreakpoints
      ## The editor's menu: delete every breakpoint of `path` ("Delete
      ## breakpoints in file"), or of every file when `path` is "" ("Delete
      ## ALL breakpoints").
    pcToggleInlineBreakpoint
      ## The editor's text, Alt+click: a breakpoint on `path:line` anchored
      ## at `column`.
    pcCallJump
      ## Ctrl+Alt+click on a call, or the menu's call jumps: go to the call
      ## of `text` (the word) on `path:line` (`behaviour`).
    pcEventOrder
      ## The event log's header: order the log by `order`.
    pcScratchpadAdd
      ## Pin `values` to the scratchpad.
    pcScratchpadRemove
      ## The scratchpad's close button: remove the value at `index`.
    pcValueHistory
      ## The Variables menu's "Toggle value history" on the variable at
      ## `path`.
    pcValueOrigin
      ## The Variables menu's "Show value origin" on the variable at `path`.
    pcWatch
      ## PLAT-51: a watch expression edited — `text` added (`behaviour` ""),
      ## `path` removed (`behaviour` "remove"), or `path` replaced by `text`
      ## (`behaviour` "edit").
    pcVcsDiff
      ## The VCS pane: show the diff of `path` (`text` its state letter) —
      ## the working tree's, or commit `behaviour`'s when it names one.
    pcVcsCommit
      ## The VCS pane: open or close commit `index`.
    pcTerminalView
      ## PLAT-52: the Terminal Output pane's toggle — show the view named by
      ## `text` (`lines` / `screen`), remembered for this recording.
    pcSearchResult
      ## PLAT-57 (K35): Find in Files' result `index` — selected and opened
      ## in the editor at its line, the match selected; the recording
      ## position does not move.
    pcSearchOption
      ## PLAT-57: Find in Files' toggle whose operation is `text`
      ## (`search.toggle-case` / `-whole-word` / `-regex`) flipped, and the
      ## search run again.
    pcTestsRun
      ## PLAT-53: the Test Results pane's ▶ — the project's suite run
      ## (`TestResultsVM.startRun`).
    pcTestsRefresh
      ## PLAT-53: a Test Results row's `⟳` on the test `text` names (its
      ## id): record it again and stay (`TestResultsVM.triggerRefresh`).
    pcTestsOpen
      ## PLAT-53: a Test Results row's `⏵` on the test `text` names: open its
      ## recording where Test-Results-Pane.md §9 places it, recording it first
      ## when it has none (`TestResultsVM.triggerOpen`); `behaviour`
      ## `TestsRedirectBehaviour` when the press carried Ctrl (§9.3: the
      ## destination inverted for that press).
    pcTestsOpenIn
      ## §9.3: the palette's **Tests: Open Recordings in …** — the project's
      ## `replay-open-in` set to the policy `text` names.
    pcTestsRunIn
      ## §9.3: the palette's **Tests: Run** / **Tests: Run in Current Tab** —
      ## record the selected test (`path`: its id, "" for none) and open it
      ## at the destination `text` names (`TestResultsVM.runTestIn`).
    pcRunProgramIn
      ## Edit-Mode-Toolbar.md §9.4: the palette's **Project: Run** /
      ## **Project: Run in Current Tab** — the project's program recorded and
      ## opened at the destination `text` names, by the Test Results pane's
      ## host (`NativeTestHost.runProgramIn`). The modified buffers are
      ## written first (EMT-D17, `writeBuffersForRun`).
    pcFrameSeek
      ## PLAT-51: the frame viewer's own scrubber — show frame `index`
      ## (`behaviour` "drag" while held, "release" where it is let go:
      ## Visual-Replay.md's Scrub Slider, whose release settles there).
    pcCallMenu
      ## D-117: a call-trace row menu's entry that needs the session — Jump
      ## to Definition (`path:line` shown, the debugger stays), Jump to Call
      ## Site, Expand All Children and Collapse on the call at `index`;
      ## `text` is the entry's `ContextAction` name.
    pcPointMenu
      ## M76: the program menu's breakpoint or tracepoint item whose
      ## `ClientAction` is `text` (`point_menu_ops`), at `path:line` — the
      ## editor caret's line (the desktop's `pointsOperationsSetup`).

  PaneClickRequest* = object
    kind*: PaneClickKind
    path*: string
    line*: int
    column*: int
    lastColumn*: int
      ## `pcToggleInlineBreakpoint`: the line's last column, the clamp.
    index*: int64
    tick*: uint64
    enabled*: bool
    behaviour*: string
    text*: string
      ## An event's content (`pcEventJump`), the word a call jump names.
    values*: seq[NamedValue]
      ## The (expression, value) pairs `pcScratchpadAdd` pins.
    order*: EventLogOrder
      ## `pcEventOrder`'s order.

  SourceScrollKind* = enum
    ## M73 (#840): what the user asked the Debug-mode source pane's WINDOW to
    ## do. The pane draws `SourceVM`'s window, which the HOST owns
    ## (`host/tui_session`), so this layer says what was asked and the host
    ## moves the window and serves the lines it then lacks — the same split as
    ## `awaitsMove`. Until M73 nothing the user did reached that window: only
    ## a stop's `followExecutionPointer` moved it.
    sskNone
    sskBy
      ## Scroll by `delta` lines, down positive: the wheel over the editor
      ## (CodeTracer-TUI.md §4.4), `j` / `k` and `Ctrl+d` / `Ctrl+u` while it
      ## is focused (§4.2 Source Navigation). The execution pointer and the
      ## caret stay where they are.
    sskTo
      ## Put line `top` at the top: the vertical bar's track or thumb
      ## (Scrollbar-Scrubbers.md §3.2, §3.3).
    sskCentreOnPointer
      ## `.`: "Reset source scroll so the current execution pointer is
      ## centered" (§4.2).
    sskFollowCaret
      ## The read-only caret moved to `line`:`column`: the smallest scroll
      ## that keeps it on screen (Editor-Pane.md § The caret in a read-only
      ## editor).

  SourceScroll* = object
    ## M73 (#840): one request for the source window. See `SourceScrollKind`.
    kind*: SourceScrollKind
    delta*: int
    top*: int
      ## 1-based.
    line*: int
    column*: int
      ## 1-based, both.

  RuntimeOutcome* = object
    ## Everything one token decided, as a value the host acts on.
    ##
    ## A VALUE RATHER THAN FOUR CALLBACKS, and the reason is the same one
    ## `app/cli.nim` gives for `TuiCommand`: the whole dispatch becomes
    ## assertable without a terminal, a process or a backend.
    repaint*: bool
      ## Whether anything the user can see changed.
    quit*: bool
      ## §4.2's `q` / `Ctrl+c`.
    awaitsMove*: bool
      ## A navigation command was SENT and the host must consume the
      ## `stopped` + `ct/complete-move` pair it will produce. See the module
      ## header.
    awaitsOrigin*: bool
      ## `o` / `:origin` ASKED for a chain (`ct/originChain`) rather than
      ## moving: no `stopped` comes, so the host must not pump a move. It
      ## takes the `ct/updated-origin-chain` answer into the Origin ViewModel
      ## and runs the action again (`retryOrigin`), which then walks the
      ## chain — `interpreter.dispatchOrigin`'s arm 2. Until this, the host
      ## pumped a move here and the terminal froze waiting for one.
    originRetry*: string
      ## The command line to run again (`:origin X`), or "" for the key.
    refreshesSession*: bool
      ## The engine's state changed WITHOUT a move — a breakpoint was set or
      ## cleared — so the host rebuilds the panes from the session, but must
      ## not pump for a `stopped` event that is not coming.
    pagesCallTrace*: bool
    jumpsToCall*: bool
      ## PLAT-49 part B: a click on a call-trace row — the host goes to that
      ## call (`ct/calltrace-jump`, the desktop's click) and refreshes.
    togglesCall*: bool
      ## PLAT-49 part B: a click on a row's toggle — the host expands or
      ## collapses that call's children (`ct/expand-calls` /
      ## `ct/collapse-calls`) and reloads the section.
    callIndex*: int64
      ## The trace index `jumpsToCall` / `togglesCall` act on.
    stopsSession*: bool
      ## M76: *Stop* (the Debug menu, CUA's `Shift+F5`): the workspace is in
      ## Edit mode already (`stopDebugging`), and the host ends the session
      ## behind the tab — its replay backend terminated — and makes the
      ## runtime forget it (`tui_session.stop`).
    paneClick*: PaneClickRequest
      ## PLAT-50: a click in a pane that the host carries out.
      ## PLAT-47. The reader scrolled the call trace: the host loads the
      ## section of the trace the pane now shows, if it does not hold it
      ## (`tui_session.pageCallTrace`), and nothing else — no pump, no
      ## rebuild of the other panes.
    sourceScroll*: SourceScroll
      ## M73 (#840): the source window moved by the user — the host applies
      ## it to `SourceVM` and serves the lines it then lacks
      ## (`tui_session.scrollSource`). `sskNone` for every other token.
    action*: KeyAction
      ## What fired, for the status line and for a test that wants to assert
      ## the binding rather than its effect.
    detail*: string
      ## The dispatch's own message. Copied into the notification, and kept
      ## here too so a caller can tell "nothing happened" from "the engine
      ## refused".
    refused*: string
      ## Why the operation did not run: it is disabled now, or this front-end
      ## does not perform it (`runOperation`'s `oiDisabled` / `oiAbsent`).
      ## Empty when it ran. An editor's `operation/run` answers `ok: false`
      ## with it (Editor-Hosted-Front-Ends §E9).

  BarGrab* = object
    ## PLAT-70 Part H: a thumb held (§7.4) — the bar, and the point of the
    ## thumb the pointer took (`scrollbar_interaction.grabOffset`).
    active*: bool
    pane*: PaneKind
    axis*: BarAxis
    offset*: float

  BarHold* = object
    ## A paging press held on a track: the bar, and when it pages again.
    pane*: PaneKind
    axis*: BarAxis
    hold*: TrackHold

  ScrollbarRuntime* = object
    ## PLAT-70 Part H (Scrollbar-Scrubbers.md §7): the scrollbars' medium
    ## state — the options, what the pointer is doing to which bar, the held
    ## thumb or paging press, each pane's fade, and what each bar showed the
    ## last time a frame was painted (a scroll wakes its pane's bars).
    options*: ScrollbarOptions
    pointer*: BarPointer
    grab*: BarGrab
    paging*: BarHold
    fades*: array[PaneKind, FadeState]
    started*: bool
      ## The fades were given the clock (the first tick).
    pointerPane*: tuple[found: bool, pane: PaneKind]
      ## The pane the pointer was last in: entering one wakes its bars.
    shownTops*: array[PaneKind, array[BarAxis, int]]
      ## Each bar's first visible row / column as last painted, -1 for none.
    present*: array[PaneKind, array[BarAxis, bool]]
      ## Which bars the last frame painted: a table pane's horizontal bar
      ## that APPEARS (its columns grew past the pane) wakes its pane.
    painted*: seq[BarSpot]
      ## The bars of the last frame painted — what a passing pointer is
      ## hit-tested against (a press reads the bars afresh).
    paintedValid*: bool
    clockMs*: int64
      ## The latest time the runtime was told (a token, a tick).

  ProjectDefinitionsService* = ref object
    ## What only the host can do about the open checkout's project
    ## definitions (Project-Definitions.md): it read them off the disk when
    ## the session opened, it holds the trust ledger, and it is the one half
    ## that may read an executable definition's bytes — to digest them for a
    ## review, never to run them. `:project` reaches each closure; every one
    ## answers the text the user is shown.
    report*: proc(): string {.closure.}
      ## `:project` — what loaded, what is in force, what did not run.
    review*: proc(): tuple[ok: bool, text: string] {.closure.}
      ## `:project review` — the trust disclosure for the code the project
      ## ships that has not been granted.
    grant*: proc(): string {.closure.}
      ## `:project grant` — grant exactly what the last review showed.
    revoke*: proc(): string {.closure.}
      ## `:project revoke` — withdraw this checkout's grants.
    reload*: proc(): string {.closure.}
      ## `:project reload` — read the definitions again now.

  PluginRoute* = tuple[consumed: bool, note: string]

  PluginsService* = ref object
    ## Extensibility-Model.md §11: what only the host can do about plugins —
    ## it owns their processes (`host/plugin_processes`). Every closure
    ## answers from data the plugins pushed earlier; none waits for one.
    control*: proc(words: seq[string]): tuple[title, body: string] {.closure.}
      ## `:plugins …`: a title and body for the content overlay, or an empty
      ## title and a one-line note.
    statusText*: proc(): string {.closure.}
      ## The plugins' status items and the top plugin layer's label.
    takeNote*: proc(): string {.closure.}
      ## A sentence for the status line the host has not shown yet (a key a
      ## plugin dropped, a refusal, a fault), or "".
    observeEscape*: proc(arrivedMs: int64): bool {.closure.}
      ## §11.7.6: called for EVERY `Escape` before resolution, with when it
      ## arrived (-1: now); true on the third within a second (the recovery
      ## chord).
    routeLayerKey*: proc(key: string): PluginRoute {.closure.}
      ## §11.7.3: the plugin layers' answer, top first.
    routeStaticKey*: proc(key: string): PluginRoute {.closure.}
      ## §11.7.2: the plugin pass, between the user's bindings and the base.
    claimsKey*: proc(key: string): bool {.closure.}
      ## Whether a plugin layer or binding would take `key` (its canonical
      ## name), asked without routing it: an Alt chord the terminal does not
      ## bind is read as the bare key unless a plugin binds the chord.
    layerLabel*: proc(): string {.closure.}
      ## §11.7.3: `FLAME MODE (acme-tools.flame)` while a plugin layer is the
      ## top layer, so a user can always see who holds the keyboard.
    busy*: proc(): bool {.closure.}
      ## Something is in flight (a key's deadline, a process starting): the
      ## loop polls on `PluginPollMs` instead of its idle interval.
    panes*: proc(): seq[tuple[id, title: string; running: bool]] {.closure.}
      ## Every pane an installed plugin contributes, and whether its plugin is
      ## running. An id a saved layout names that is NOT in this list is a
      ## pane from an extension that is not loaded (`prUnloadedExtension`).
    paneView*: proc(id: string):
      tuple[lines: seq[string]; cursor: int; stale: bool] {.closure.}
      ## A plugin pane's rows, from the tree its plugin last pushed, and the
      ## row the reader's attention is on (-1 for none).
    paneKey*: proc(id, key: string): bool {.closure.}
      ## A key on the focused plugin pane: true when the pane's view took it
      ## (and its plugin was sent the `view-event`).
    paneClick*: proc(id: string; row: int): bool {.closure.}
      ## A click on content row `row` of a plugin pane (`view-event`).
    decorations*: proc(document: string):
      seq[tuple[line: int; glyph, text, plugin: string]] {.closure.}
      ## The plugins' editor decorations for a document nobody edited
      ## (§11.4.4): a set computed against any other version is not drawn.
    decorationsIn*: proc(document: string; timeline: var VersionedDocument):
      seq[tuple[line: int; glyph, text, plugin: string]] {.closure.}
      ## The same for a document being edited (§11.4.5): each set reconciled
      ## through the edits since its version — moved, or dropped when an edit
      ## fell inside it. It also tells the plugins the document's version.
    markers*: proc(document: string):
      seq[tuple[line: int; glyph, text, plugin: string]] {.closure.}
      ## The plugins' declared `marker` surfaces for a document: gutter
      ## marks, from the rows each plugin pushed for its marker surface.
    closedPanes*: proc(): seq[string] {.closure.}
      ## The plugin panes the user closed, remembered across sessions.
    setPaneClosed*: proc(id: string; closed: bool) {.closure.}
      ## Remember (or forget) that the user closed plugin pane `id`.

  TerminalService* = ref object
    ## PLAT-71 (Terminal-Adaptation §5, §10): what only the host can do
    ## about the terminal — it holds the start-up negotiation.
    setChoice*: proc(which: LayoutSetting; value: string): string {.closure.}
      ## `:set <terminal setting> <value>` (rank 1): re-resolve the profile
      ## with it, adopt it, remember it. Answers the status line's text.
    setForThisTerminal*: proc(which: LayoutSetting;
                              value: string): string {.closure.}
      ## The glyph test card's `y` / `n`: the setting for THIS terminal only
      ## (a `[terminal "<name>"]` section, OQ-T6).
    rerun*: proc(): string {.closure.}
      ## Ask the terminal again (`:terminal-info`'s `r`).
    dismissHints*: proc(): string {.closure.}
      ## `:terminal-info dismiss`: no start-up hint ever again (§10.2).

  TerminalCall* = OperationCall[ContextTarget]
  TerminalAction = OperationAction[ContextTarget, RuntimeOutcome]

  TuiRuntime* = ref object
    escapeCounted*: bool
      ## The `Esc` being handled was already counted towards the recovery
      ## chord when it was pressed: the loop held it behind a move in flight
      ## and counted it then (`observeEscapePress`), so replaying it through
      ## `handleToken` must not count it a second time.
    keyArrivedMs*: int64
      ## When the token being handled was READ from the terminal
      ## (`terminal_driver.TerminalDriver.lastByteMs`), set by the loop around
      ## `handleToken`; 0 for a token that did not come from the terminal
      ## (a replayed journal, a test). The recovery chord is timed on it
      ## (Extensibility-Model §11.7.6), so three Escapes the user pressed
      ## together are the chord however slowly the loop handles them.
    ## The running front-end's state, minus the terminal and minus the process.
    app*: TuiApp
    moveStarting*: proc(action: KeyAction) {.closure.}
      ## Called just before a move is sent to the replay (the host paints the
      ## move in flight: `TuiApp.busyOperation`); nil for none.
    imageCapability*: ImageCapability
      ## PLAT-59: the image decision for this terminal
      ## (`image_capability.resolveImageCapability`), resolved by the host —
      ## the tier the Video Player draws its frame at.
    visualBusy*: bool
      ## PLAT-59: the Visual Replay panes have work due soon — playback
      ## running, a held scrubber's coalesced frame, a request in flight —
      ## so the loop wakes on the panes' clock (`VisualTickMs`).
    extensionsVM*: ExtensionsPageVM
      ## EXT-AREQ1: shared headless Extensions Marketplace ViewModel for the
      ## editor-area virtual tab (`ct-virtual://extensions`).
    operations: OperationHub[ContextTarget, RuntimeOutcome]
      ## The tables `runOperation` dispatches through (`buildOperationTables`).
    lowLevelCursor*: (string, int)
      ## PLAT-60: the editor caret's line last told to the Low Level Code
      ## listing (`syncLowLevelCursor`), so it is told once per move.
    dockKeys*: PaneKind
    hasDockKeys*: bool
      ## PLAT-55: the docked pane a left press last landed in while it was
      ## shown (docked open, or revealed). The focus ring holds only the
      ## arrangement's regions, so a docked pane never has the focus; this is
      ## how a press on the docked Problems pane gives it the list keys (Build-
      ## Output-Pane.md §3.3: arrow keys move, Enter jumps), as a click on the
      ## desktop's docked panel does. Cleared by a press anywhere else, and
      ## when a row opens the editor.
    scrollbars*: ScrollbarRuntime
      ## PLAT-70 Part H: the scrollbars' options, pointer, grab, paging and
      ## fades (§7).
    terminalInfo*: TerminalInfoView
      ## PLAT-71: `:terminal-info` — the live report and the glyph test card.
    caps*: TerminalCapabilities
      ## Handed in by `host/capabilities.negotiateCapabilities` before this
      ## object exists, for CTUI-11's "resolved before first paint".
    router*: KeymapRouter
      ## PLAT-68: THE ONE ROUTE FROM A KEY TO AN OPERATION — the active base,
      ## the user's `keybindings.json` over it, the pushed layers and the
      ## pending prefix (`viewmodel/keymap/keymap_router`, shared with GPUI
      ## and the desktop). This runtime supplies the scope path
      ## (`scopePath`), the ViewModels' facts (`sessionFacts`) and the
      ## dispatch (`runResolution`).
    modal*: ModalState
    focus*: PaneFocus
    zoom*: LayoutZoom
      ## `layout.zoom`'s state while no layout binding drives the
      ## arrangement; with one, the binding's layout holds it (`shownZoom`).
    arrange*: ArrangeMode
      ## The arrange mode (Layout-Gestures §5.3); its layers follow it in
      ## `syncOverlayLayers`.
    focusHistory*: FocusHistory
    dividerClicks*: ClickCounter
    resizeStepPercent*: int
      ## `resize-step` (Layout-Gestures §5.5, D11): a keyboard resize step.
    nestedPass*: proc(op: NestedOp; dir: Direction): bool
      ## Nested-Tiling-Protocol §6.2 `pass`: set while a window manager's
      ## socket is connected (`main.nim`). The terminal's own chord that is
      ## at the layout's edge is handed to it; true when it was sent.
    modifierDrag*: bool
      ## `modifier-drag` (§5.5, D5): `Ctrl+Alt` + drag in a pane's body.
    tabStripWheel*: bool
      ## `tab-strip-wheel` (§5.5, D10): the wheel over a tab strip.
    modifierResizing*: bool
      ## A `Ctrl+Alt` right-drag is holding the divider nearest the pointer:
      ## its motion and release are the divider's (`modifier-drag`).
    zoomedTabPress*: Option[PaneId]
      ## The tab of a zoomed strip a left press is holding: a drag from it
      ## leaves the zoom and becomes the tab drag (Layout-Gestures §6.4
      ## rule 4); a release is just the tab switch.
      ## Layout-Gestures §5.5: a double-click on a divider equalizes its
      ## container (the same counter the editor's multi-click uses).
      ## The panes that had the focus, most recent first: `layout.focus-last`
      ## and the directional gestures' tie-break.
    hostingPane*: bool
    focusSpot*: FocusSpot
      ## The screen-reader mode (Terminal-Adaptation §9.4): the focused
      ## element the last frame showed (`followFocus`).
    eventWroteNote*: bool
      ## The token just handled wrote a status-line message of its own, which
      ## the focus announcement must not replace (SR-D7).
    paneNamed*: bool
      ## The focused pane has been announced by name with a row that said
      ## something: until it has (a pane still opening, its row blank), the
      ## next announcement names it again.
      ## `hostedPaneRows` is painting one pane for the pane server: the pane
      ## `zoom` names is drawn alone, whatever the screen-reader mode says.
    prompt*: CommandLineModel
      ## §3.3.6's `:` / `/` / `?` line. One model rather than three, and the
      ## kind on it says which sigil is showing — `command_line.open` is what
      ## resets the buffer between kinds.
    dispatcher*: Dispatcher
      ## CTUI-10's ViewModel bundle. Filled by the host, because every field is
      ## a ViewModel constructed over a store the host owns.
    context*: CommandContext
      ## Where the debugger IS, refreshed by the host after every move.
    lastToken*: string
    lastKey*: string
      ## For the status line and for a failure message: the exact bytes that
      ## arrived and the canonical name they resolved to.
    width*: int
    height*: int
    layoutDocuments*: array[ProductMode, string]
      ## PLAT-6's persistence, KEYED BY THE MODE (Mode-Transitions.md §4b's
      ## store tier): where THIS session saves and restores each mode's
      ## arrangement. `layoutDocument` below is the session's own mode's.
      ##
      ## **`""` WHENEVER PERSISTENCE IS OFF FOR THAT MODE**: every session
      ## without a binding, every host that never named a document, and a mode
      ## this session has not entered yet (a replay's Edit document is bound on
      ## the first switch into Edit mode, `modeDocumentWanted`). The paths are
      ## held here rather than recomputed at exit because the two ends of a save
      ## must be the same file. `host/layout_store.nim` is what fills them, and
      ## it is the only thing in this front-end that touches a file for this
      ## purpose.
    layoutHome*: ProductMode
      ## The mode the session bound its own document in
      ## (`bindLayoutDocument`): Debug for a replay, Edit for `ct edit`. The
      ## single-document accessors (`layoutDocument`,
      ## `layoutDocumentQuarantined`, `layoutPersistPlanOf(rt)`) answer for it.
    modeDocumentWanted*: proc(rt: TuiRuntime; mode: ProductMode): string {.closure.}
      ## The HOST's tier-2 read (Mode-Transitions.md §4.1 obligation 1:
      ## register, then the mode's store, then its default), called on the
      ## first switch into a mode whose register cell is empty and whose
      ## document is not bound yet. `host/layout_store.stageLayoutForMode` is
      ## what it runs in a shipped binary; nil in a host that does not
      ## persist, where the mode's default is entered. A hook for the same
      ## reason `layoutCommitted` is one: `app/` may not open a file. It
      ## answers the message to show for a document it could not read (§4c:
      ## a real loss is announced), "" otherwise.
    stagedLayoutNotice: string
      ## That message, carried from the switch to the switch's own notice so
      ## the "switched to" line does not overwrite it.
    eraseByte*: char
      ## PLAT-68. The byte this terminal sends for Backspace (termios
      ## `VERASE`, read by the host's driver); the other of `0x7f` / `0x08` is
      ## Ctrl+Backspace. Every token is named through `keyOf`, which reads it.
    tabMovesFocus*: bool
      ## PLAT-68: VS Code's `Ctrl+M` mode (`editor.toggle-tab-moves-focus`):
      ## while on, `Tab` in a buffer is not indentation. The `tabMovesFocus`
      ## context key reads it.
    wordWrap*: WordWrapState
      ## Soft word wrap (codetracer-pm GUI/Editor-Word-Wrap.md): the
      ## configuration's default and the files toggled this session (or
      ## remembered, when persistent). The host loads it
      ## (`host/word_wrap_preference.loadWordWrapState`); a runtime built
      ## without one runs the default, off.
    aboutNotices*: proc(): Notices {.closure.}
      ## The host's reader of the About dialog's license notices
      ## (`host/about_host.wireAbout`, over
      ## `viewmodel/host/native_notices.loadNotices`): `app/` reads no file,
      ## so the host hands it in. Asked each time the dialog opens. Nil: the
      ## Licenses section says no reader was given.
    wordWrapSaver*: proc(state: WordWrapState): string
      ## The host's writer of the remembered toggles (`saveWordWrapState`),
      ## called after every toggle; "" or why it could not save. Nil: nothing
      ## is remembered.
    editorSettingsSaver*: proc(key, value: string): string
      ## Persists one `editor:` key to the configuration file (the host's,
      ## through the configuration writer); "" when saved, else why not.
      ## Nil: the session keeps its settings without saving them.
    keyCheck*: KeyCheck
      ## PLAT-68: `:keys check` (Help: Check Key Delivery) while it runs.
    clipboardRead*: ClipboardRead
      ## PLAT-68: a paste asks the terminal for its clipboard (OSC 52) and is
      ## held for the answer; `clipboard_read` has the conversation.
    keymapNotice*: string
      ## PLAT-43. A stored keymap preference the host REFUSED, by name, to be
      ## shown when Edit mode is furnished — where it wins the status line over
      ## `editing … — N file(s)`, which would otherwise overwrite it within the
      ## same frame (measured by the pty suite's first run). Shown once.
    editServices*: EditServices
    filesReprompt*: string
      ## K19: the command line to open again after the one just submitted —
      ## a Files name the model refused (`commitNameEdit`), whose field stays
      ## open with its reason.
      ## PLAT-16. The HOST's three filesystem/process capabilities, injected.
      ##
      ## THE SAME CATEGORY AS CTUI-8's `EventPages` SEAM AND CTUI-10's
      ## `CommandServices`, and not a mock: `app/` may not open a file or spawn
      ## a process, so the only way `:w` can write is for the host to hand in
      ## the writer. In a shipped binary these are `host/edit_host.nim` and
      ## `host/build_runner.nim`; in a Tier-1 suite they are the suite, and what
      ## is asserted is what the runtime ASKED FOR rather than what a fake
      ## returned.
      ##
      ## A nil field is a reportable state and not a crash: `:w` in a session
      ## with no writer says so, which is the state a Debug-only session is in.
    themeService*: proc(name: string): bool {.closure.}
      ## The HOST's live mode switch behind §4.3's `:theme <dark|light>`: it
      ## re-resolves the terminal capabilities with the named design-system
      ## mode pinned, adopts them on the driver (so the next frame is a full
      ## repaint) and updates `caps`. Nil in a host that cannot repaint, where
      ## `:theme` answers `unsupported` by name. The host installs it into
      ## `dispatcher.services.setTheme` wherever it builds the dispatcher.
    layoutCommitted*: proc(rt: TuiRuntime) {.closure.}
      ## PLAT-45 deliverable 8: the HOST's write-through, called after every
      ## layout command or gesture that COMMITTED a change (`lasApplied`), so
      ## a crash loses nothing. `host/layout_store.nim` is what it runs in a
      ## shipped binary; nil in a host that does not persist, where nothing
      ## happens. A hook rather than a call, because `app/` may not open a
      ## file.
    layoutCommits*: int
      ## PLAT-51: how many layout changes have committed. The host compares
      ## it across a token to know a committed arrangement may have resized
      ## a pane — the ONE moment a pane fetches for its new size (Layout-
      ## ViewModel §4.3a: never mid-drag).
    pointerClockMs*: int64
      ## When the report being handled was decoded: the time a press is counted
      ## by (Editor-Pane.md MC.1).
    multiClickIntervalMs*: int
      ## `multi-click-interval`; zero is the default.
    savePreference*: proc(name, value: string): string {.closure.}
      ## PLAT-51: the HOST's write of a layout preference (`:set
      ## focus-highlight off`, `:set scrollbar-thickness thin`), "" on
      ## success, else why not. Nil in a host that keeps no state.
    projectDefinitions*: ProjectDefinitionsService
      ## The HOST's half of `:project` (see the type). Nil until a session
      ## opened a checkout.
    plugins*: PluginsService
      ## The HOST's half of `:plugins` (Extensibility-Model.md §11). Nil in a
      ## host that runs no plugins.
    closedPanesLoaded*: bool
    closedPanesPersisted*: seq[string]
      ## The plugin panes the user closed, as the host remembers them: read
      ## into the binding once, and every new `:close-pane` of a plugin pane
      ## written back, so placement on first activation does not put a pane
      ## back that the user removed in an earlier session.
    terminalService*: TerminalService
      ## PLAT-71: the HOST's half of the terminal settings and the report —
      ## re-resolving the capability profile when `:set` changes one (rank 1
      ## of Terminal-Adaptation §5.2), the scoped `y` / `n` of the glyph test
      ## card, and `:terminal-info`'s report. Nil in a host with no terminal.
    saveIcons*: proc(mode: IconsMode): string {.closure.}
      ## PLAT-48: the HOST's write of the `icons` setting (`:icons`), "" on
      ## success. Nil in a host that keeps no state.
    saveColumnWidths*: proc(table: string;
                            entries: seq[ColumnWidthEntry]): string {.closure.}
      ## PLAT-70 Part B: the HOST's write of a table's column widths
      ## (`host/table_column_widths`, the one document every front-end reads),
      ## "" on success. Nil in a host that keeps no state.
    saveEventLogLayout*: proc(): string {.closure.}
      ## Issue #854: the HOST's write of the event log column layout (order +
      ## hidden), "" on success. Nil in a host that keeps no state.
    autoHide*: AutoHideHover
      ## PLAT-49 part B (finding 9): the pointer's timing over the auto-hide
      ## labels — the desktop's hover preview and leave dismissal
      ## (`headless_app/auto_hide_hover`). Medium state, held here, never in
      ## the layout.
    topBarPressConsumed*: bool
    topRows*: int
      ## CTF-M3 4e: the rows of session tabs above the top bar in the last
      ## frame (`TopBarLayout.barRow`); the body starts below them.
      ## PLAT-48: the top bar (or an open menu / omnibar) took the last
      ## press, so its release is not a layout gesture.
    labelAction: LayoutAction
      ## What a docked pane's label press did to the layout, when its
      ## operation (`layout.toggle-docked-pane`) ran: `routeLayoutMouse`
      ## reports it as the gesture's own action.
    layoutQuarantined*: array[ProductMode, bool]
      ## Per mode: whether this session read that mode's document and could
      ## NOT read it.
      ##
      ## Carried across the whole session for one reason, and it is the
      ## expensive case the schema chain exists for: a document written by a
      ## NEWER build decodes as `ldeUnknownVersion` here, and a build that
      ## answered by overwriting it on exit would destroy a user's arrangement
      ## because they opened an older binary once. See
      ## `app/layout/persistence.LayoutPersistIntent`.
    hostedRows*: Table[PaneKind, int]
      ## HSF-E1: THE PANE SERVER'S PANES, each sized by the editor window it
      ## is shown in (Editor-Hosted-Front-Ends §E5). Empty in the terminal.
      ## When any pane is hosted, a pane's content rows are its window's
      ## (`paneBodyRows`, `sourcePaneRows`) and not a rectangle of this
      ## runtime's own screen — so every viewport the session sets from them
      ## follows the editor's windows, and a pane the editor does not show
      ## has none.
    hostedCols*: Table[PaneKind, int]
      ## HSF-V2: the same windows' widths, in cells (`paneBodyCols`).
    macroExpansionWanted*: bool
      ## §E15: an expansion opened in a HOSTED session, whose layout is the
      ## pane server's: the server places the Macro Expansion pane beside the
      ## source on its next publish and clears this.
    sequenceDiagram*: SequenceDiagramPaneBinding
      ## The multi-process Sequence Diagram's binding to the active session
      ## (`mountSequenceDiagramPane`), made the first time the pane is on
      ## screen and again when the session's ViewModel is another one; nil
      ## before. The pane draws its `vm` (`sequenceDiagramLines`).
    sequenceView*: TuiSequenceViewState
      ## The Sequence Diagram's own viewport: its first message, and how
      ## many the last frame showed.

const
  QuitDetail* = "quit"

proc sourcePaneRows*(rt: TuiRuntime): int
  ## FORWARD-DECLARED. `runPromptLine`'s `:e` arm and `routeTokenToEditor` both
  ## need the editor rectangle's height — the first to size a new buffer's
  ## viewport, the second to follow the caret — and the definition sits with
  ## the other screen readers at the end of this module, where every reader of
  ## the projection is together.

proc paneBodyRows*(rt: TuiRuntime; pane: PaneKind): int
  ## FORWARD-DECLARED for the call trace's scroll keys; defined beside
  ## `sourcePaneRows`.

proc sourcePaneRowsFor(rt: TuiRuntime; path: string): int
  ## FORWARD-DECLARED for `placeReadOnlyCaret`; defined beside
  ## `sourcePaneRows`.

proc showPane(rt: TuiRuntime; pane: PaneKind; outcome: var RuntimeOutcome)
proc revealEditor*(rt: TuiRuntime)
  ## M102 (#877): FORWARD-DECLARED for the Files pane's open paths; defined
  ## beside `showPane`, whose rule it uses.
proc openOmnibar*(rt: TuiRuntime; query = "")
  ## PLAT-54: FORWARD-DECLARED for Agent Activity's prompt row and `/ai`.
proc openFindInFiles(rt: TuiRuntime; outcome: var RuntimeOutcome)
proc runFindInFiles(rt: TuiRuntime; pattern: string;
                    outcome: var RuntimeOutcome)
proc stepFindInFiles(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome)
  ## PLAT-57: FORWARD-DECLARED for the command line's `:grep`, `:cnext` and
  ## `:cprev`; defined beside `showPane`, whose rule they use.
proc openRequestsField(rt: TuiRuntime; outcome: var RuntimeOutcome)
proc actOnRequests*(rt: TuiRuntime; act: RequestsAct;
                    outcome: var RuntimeOutcome): RequestsActResult
  ## PLAT-58: FORWARD-DECLARED for the command line's `:requests`; defined
  ## beside the Requests pane's other helpers.
proc actOnVerification*(rt: TuiRuntime; act: VerificationAct;
                        outcome: var RuntimeOutcome): VerificationActResult
  ## PLAT-63: FORWARD-DECLARED for the command line's `:verify`; defined
  ## beside the Verification pane's other helpers.

proc editorCaretLine(rt: TuiRuntime): int
  ## Forward-declared for the Nim trace operations; defined beside
  ## `editorBuffer`.
proc runFileJob(rt: TuiRuntime; job: FileJob)
proc deliverFileJob*(rt: TuiRuntime; res: FileJobResult): bool
  ## Forward-declared for `writeBuffersForRun`; defined beside `runFileJob`.
proc writeBuffers(rt: TuiRuntime; verb: string; all = false)
proc sessionFacts*(rt: TuiRuntime): SessionFacts
proc debugBuffer*(rt: TuiRuntime): EditBuffer
proc editorBuffer(rt: TuiRuntime): EditBuffer
  ## Forward-declared for PLAT-70's horizontal views; defined below.
proc openFindSession(rt: TuiRuntime; backward: bool; symbol: bool;
                     outcome: var RuntimeOutcome; replace = false)
  ## Forward-declared for `applyLocalAction`'s `/` / `?` (PLAT-70 Part C);
  ## defined with the find session's section.
proc cancelFind(rt: TuiRuntime; outcome: var RuntimeOutcome)
  ## Forward-declared for the palette's **Find: Cancel and Return**.
proc revealFind(rt: TuiRuntime; buf: EditBuffer; reveal: FindReveal;
                outcome: var RuntimeOutcome)
  ## Forward-declared for `runPromptLine`'s committed find field.
proc syncCaretFrom(rt: TuiRuntime; buf: EditBuffer)
proc scopePath*(rt: TuiRuntime): ScopePath
proc shownAgentSession(rt: TuiRuntime): string
proc navMode(rt: TuiRuntime): NavigationMode
proc unmountGoneOwners(rt: TuiRuntime)
proc showShortcutReference(rt: TuiRuntime; outcome: var RuntimeOutcome)
  ## FORWARD-DECLARED (PLAT-68) for `:keys reference`; defined beside
  ## `syncOverlayLayers`, whose stack it reads.
  ## FORWARD-DECLARED (PLAT-68) for the chord displays and the focus ring;
  ## defined with the router's section beside `handleToken`.
  ## FORWARD-DECLARED for the `:w` and `:e!` arms of `runPromptLine`; defined
  ## beside `deliverFileJob`, the answer it hands a job to.

proc initScrollbarRuntime*(options = DefaultScrollbarOptions):
    ScrollbarRuntime =
  ## Every bar drawn and resting; the fades take the clock at the first tick.
  result = ScrollbarRuntime(options: options)
  for pane in PaneKind:
    result.fades[pane] = initFade(0)
    for axis in BarAxis:
      result.shownTops[pane][axis] = -1

proc newTuiRuntime*(app: TuiApp; caps: TerminalCapabilities;
                    width, height: int): TuiRuntime =
  ## A runtime over an application and a negotiated terminal.
  ##
  ## The FOCUS is seeded from the layout's own projection at this size rather
  ## than from a constant, so `Tab` cycles the panes that are actually on
  ## screen — CTUI-9's `newPaneFocus` takes a `Projection` for exactly that
  ## reason, and a Compact profile has fewer panes than an Ultra-wide one.
  let model = app.shellModel(width, height)
  let projection = projectLayout(model.layout, bodyArea(width, height))
  result = TuiRuntime(
    app: app, caps: caps,
    # The base an edit session was opened under, else the product default
    # until the host's `selectBase` (the flag, the stored preference).
    router: initKeymapRouter(
      (if app.editSession.isNil: bkCua else: app.editSession.model),
      KeyDelivery(frontEnd: feTerminal, platform: hostPlatform(),
                  keyProtocol: caps.keyProtocol)),
    modal: initModalState(),
    focus: newPaneFocus(projection),
    zoom: initZoomState(),
    arrange: initArrangeMode(),
    focusHistory: initFocusHistory(),
    resizeStepPercent: DefaultResizeStep,
    prompt: initCommandLineModel(),
    dispatcher: Dispatcher(),
    context: CommandContext(),
    lastToken: "", lastKey: "",
    width: width, height: height,
    autoHide: initCodeTracerAutoHide(),
    scrollbars: initScrollbarRuntime(),
    eraseByte: '\x7f')
  # PLAT-71: the options the profile owns (`adoptProfileOptions`).
  result.scrollbars.options.modernUnicode = caps.modernUnicode
  result.scrollbars.options.reduceMotion = caps.reduceMotion

proc keyOf*(rt: TuiRuntime; token: string): string =
  ## The canonical name of an input token on THIS terminal — `keyName` with the
  ## terminal's own erase byte. Every token the runtime names goes through it.
  keyName(token, rt.eraseByte)

proc keyDelivery*(rt: TuiRuntime): KeyDelivery =
  ## Base-Keymaps-And-Layer-Stack.md §4.2's three keys this front-end
  ## supplies: the terminal, the host's platform, and the key protocol the
  ## driver negotiated. Derived from `caps` — never stored beside it.
  KeyDelivery(frontEnd: feTerminal, platform: hostPlatform(),
              keyProtocol: rt.caps.keyProtocol)

proc openTerminalInfo*(rt: TuiRuntime) =
  ## PLAT-71: `:terminal-info` / **Terminal: Show Capabilities**.
  rt.terminalInfo = TerminalInfoView(open: true)

proc adoptProfileOptions(rt: TuiRuntime) =
  ## PLAT-71: the scrollbar options the terminal's profile owns —
  ## `modern-unicode` for all chrome (OQ-T9) and `reduce-motion` (or a
  ## conservative link, §4.6), which makes the fade jump to its end state.
  rt.scrollbars.options.modernUnicode = rt.caps.modernUnicode
  rt.scrollbars.options.reduceMotion = rt.caps.reduceMotion

proc adoptCaps*(rt: TuiRuntime; caps: TerminalCapabilities) =
  ## The host re-negotiated (a late reply, `:theme`): take the new
  ## capabilities, and hand an open edit session the key protocol they carry.
  rt.caps = caps
  rt.adoptProfileOptions()
  if not rt.app.editSession.isNil:
    rt.app.editSession.adoptDelivery(rt.keyDelivery)
  # The user's rows are judged again: a chord a legacy terminal could not
  # deliver loads once the Kitty protocol is on (§7.4).
  rt.router.delivery = rt.keyDelivery
  rt.router.applyUserKeymap(rt.router.userKeymap)

proc keymapModel*(rt: TuiRuntime): BaseKeymap =
  ## The active base keymap (Base-Keymaps-And-Layer-Stack.md §3.1).
  rt.router.base

proc selectBase*(rt: TuiRuntime; base: BaseKeymap; source: BaseSource) =
  ## Make `base` the active base, for the router and for every open buffer
  ## (`--keymap`, the stored preference, `:keymap`, the palette's Select
  ## Base Keymap all arrive here).
  rt.router.switchBase(base, source)
  if not rt.app.editSession.isNil:
    rt.app.editSession.selectModel(base)

proc applyUserKeymap*(rt: TuiRuntime; uk: UserKeymap): string =
  ## Lay the user's `keybindings.json` over the base; answers the load
  ## summary for the status line (`keymap_router.loadSummary`).
  rt.router.applyUserKeymap(uk)
  rt.router.loadSummary

proc layoutBindingEnabled*(rt: TuiRuntime): bool =
  ## Whether PLAT-6's layout binding is driving this runtime's arrangement.
  ##
  ## **OFF BY DEFAULT, AND EVERYTHING BELOW IS GUARDED BY IT.** With no binding
  ## the model `tui_app.shellModel` builds is the one CTUI-3 built — the
  ## session's own `LayoutNode`, an empty `docked`, no `Interaction` — so the
  ## screen is byte-identical and `:move-tab` is the unknown command it has
  ## always been. That is not a temporary state: see `enableLayoutBinding` for
  ## what would have to change before the default could flip.
  not rt.isNil and not rt.app.isNil and not rt.app.layoutBinding.isNil

proc shownZoom*(rt: TuiRuntime): LayoutZoom =
  ## The zoom the screen SHOWS (Layout-Gestures §6):
  ##
  ##   * the binding's layout's when a binding drives the arrangement, else
  ##     `rt.zoom`;
  ##   * following focus (§6.4 rule 2): focusing another pane while zoomed
  ##     shows THAT pane's region — the focus ring is built from the whole
  ##     arrangement (`rebuildFocus`), so every focus key reaches every pane;
  ##   * in the screen-reader mode (Terminal-Adaptation §9.4 SR-D6) the
  ##     focused pane's region always, so no terminal line holds two panes'
  ##     rows.
  let held = if rt.layoutBindingEnabled(): rt.app.layoutBinding.layout.zoom
             else: rt.zoom
  if rt.hostingPane:
    return rt.zoom
  let (had, focused) = rt.focus.focusedPane()
  if rt.caps.screenReader and had:
    return LayoutZoom(mode: (if held.active: held.mode else: zmRegion),
                      pane: toPaneId(focused))
  if held.active and had:
    return LayoutZoom(mode: held.mode, pane: toPaneId(focused))
  held

proc zoomedTreeOf*(rt: TuiRuntime; base: LayoutNode): LayoutNode =
  ## The tree the frame projects for `base` (the arrangement `shellModel`
  ## carries): `base` unzoomed; the zoomed pane's region while zoomed; the
  ## hosted pane alone, with no strip, for the pane server.
  if rt.hostingPane:
    return maximizedLayout(rt.zoom.zoomedPane)
  zoomedTree(rt.shownZoom, base)

proc zoomedDocked*(rt: TuiRuntime; docked: seq[DockedPane]): seq[DockedPane] =
  ## The docked panes drawn beside the tree: all of them, except under
  ## `zmWindow`, which hides the strips (Layout-Gestures §6.3).
  if rt.shownZoom.mode == zmWindow: @[] else: docked

proc arrangeEvent*(rt: TuiRuntime; ev: ArrangeEvent)
  ## Forward-declared: a click ends the arrange mode (`routeMouseReport`).

proc toggleLayoutZoom*(rt: TuiRuntime; focused: PaneKind;
                       mode: ZoomMode): string =
  ## `layout.zoom` (`zmRegion`) / `layout.zoom-window` (`zmWindow`) on the
  ## focused pane, answering the status-line note. With a binding the zoom
  ## is the binding's layout's (`lcSetZoom`, never in the undo log); without
  ## one it is `rt.zoom`.
  var z = rt.shownZoom
  let on = z.toggleZoom(focused, mode)
  if rt.layoutBindingEnabled():
    let act = rt.app.layoutBinding.dispatch(
      cmdSetZoom(toPaneId(focused), if on: mode else: zmOff))
    if act.status == lasRefused:
      return $focused & " cannot be zoomed: " & act.message
  else:
    rt.zoom = z
  result = if on: "maximized " & $focused else: "restored the layout"

proc layoutGeometry*(rt: TuiRuntime): LayoutGeometry

proc contributedFocus*(rt: TuiRuntime): string
  ## Forward-declared: the key router and the frame read it; defined with
  ## the plugin pane model before `shellScreenOf`.
proc showContributedPane(rt: TuiRuntime; id: string): bool

proc rebuildFocus(rt: TuiRuntime) =
  ## Re-derive focus from the visible layout, or the committed tree during
  ## a tab lift, carrying its owner while that tree still owns it.
  ##
  ## Called after a resize AND after a layout command, because both can change
  ## which panes have a rectangle: `:dock left` takes one off the screen
  ## entirely, and a focus ring built before it would hand `Tab` a pane that is
  ## no longer projected.
  let (had, focused) = rt.focus.focusedPane()
  let model = rt.app.shellModel(rt.width, rt.height)
  # Lifting a tab changes the pointer's preview, not pane ownership. Derive
  # keyboard focus from the committed tree during that preview, so a resize
  # still updates geometry without retiring the dragged pane's scope.
  let focusTree =
    if rt.layoutBindingEnabled() and
       rt.app.layoutBinding.interaction.kind == ikDraggingTab:
      rt.app.layoutBinding.layout.tree
    else: model.layout
  let projection = projectLayout(focusTree, bodyArea(rt.width, rt.height, rt.topRows))
  var docked: seq[PaneRegion] = @[]
  if rt.layoutBindingEnabled():
    let geometry = rt.layoutGeometry()
    # An extension's pane shown open is not a built-in focus region (its
    # `openDockPane` is the enum's zero value); it takes the keys through
    # `contributedFocus`.
    if not geometry.openDock.isEmptyArea and
       geometry.openDockContributed.len == 0:
      docked.add PaneRegion(pane: geometry.openDockPane,
                            area: geometry.openDock, activeTab: -1)
  rt.focus = newPaneFocus(projection,
                         tabId = "tab:" & $(rt.app.shell.activeTabIndex() + 1),
                         docked = docked)
  if had:
    discard rt.focus.focusPaneKind(focused)
  # PLAT-68: a pane gone from the screen takes its pushed layers with it.
  rt.unmountGoneOwners()

proc layoutGeometry*(rt: TuiRuntime): LayoutGeometry =
  ## The binding's geometry at this terminal size — the dock strips, the inner
  ## area and the pane-to-path resolution the next frame will be painted from.
  ##
  ## An empty geometry when no binding is enabled, so a caller cannot use this
  ## to conjure one.
  if not rt.layoutBindingEnabled():
    return LayoutGeometry()
  rt.app.layoutBinding.geometry(bodyArea(rt.width, rt.height, rt.topRows))

proc paintedGeometry*(rt: TuiRuntime): LayoutGeometry =
  ## THE ARRANGEMENT ON SCREEN, which is what a press is hit-tested against
  ## (CodeTracer-TUI.md §4.4). The binding's own geometry, except while
  ## zoomed (`layout.zoom`): the frame then paints the zoomed region
  ## (`zoomedTreeOf`) beside the docked panes the mode keeps, and a press
  ## read against the binding's tree landed on whichever pane holds that
  ## cell in the UN-zoomed arrangement (codetracer-pm issue
  ## 2026-10-24-tui-maximized-pane-receives-no-pane-clicks). Composed exactly
  ## as `shell.shellScreen` composes the frame.
  if not rt.shownZoom.active or not rt.layoutBindingEnabled():
    return rt.layoutGeometry()
  let model = rt.app.shellModel(rt.width, rt.height)
  geometryOf(initLayout(rt.zoomedTreeOf(model.layout), rt.zoomedDocked(model.docked)),
             bodyArea(rt.width, rt.height, rt.topRows), model.interaction,
             DefaultProjectionPolicy, footerLeadCells(model.fileInfo))

proc enableLayoutBinding*(rt: TuiRuntime): LayoutBinding =
  ## **THE OPT-IN.** Give this running front-end a layout the user can
  ## rearrange, and route `:`'s layout verbs into it (PLAT-6).
  ##
  ## OPT-IN RATHER THAN THE DEFAULT, and the reason is one level below this
  ## module. `headless_app.HeadlessSessionSlot.layout` is a `LayoutNode`;
  ## a `LayoutBinding` holds a `Layout` whose tree is a CLONE
  ## (`newLayoutHistory` copies), so with a binding enabled the terminal draws
  ## the binding's tree and the session's own node is no longer what is on
  ## screen. Today nothing performs the operation that would make that visible —
  ## `headless_app.activatePane` has no production caller in this repository,
  ## its five call sites are all in `test_headless_app_entrypoint.nim`, and no
  ## key handler here reaches it — so the divergence is LATENT rather than
  ## current, which is exactly what makes an opt-in the right shape: it buys the
  ## gesture surface without creating the second authority for anybody who did
  ## not ask.
  ##
  ## **What would have to be true to flip the default:** `HeadlessSessionSlot`
  ## would have to hold a `Layout` rather than a `LayoutNode`, so that the
  ## session's arrangement and the binding's are one value and `activate` and a
  ## gesture cannot disagree. That is a change to the shared shell model — the
  ## one the desktop persists — and it is PLAT-4-level work rather than a
  ## binding's to make.
  ##
  ## The binding is seeded from the ACTIVE SESSION's own tree in Debug mode,
  ## and from the current product mode's default otherwise (an Edit-mode
  ## runtime — `ct edit` — has no session), so the first frame after this call
  ## is the frame that would have been painted without it.
  result = rt.app.enableLayoutBinding(rt.width, rt.height)
  # THE FOCUSED PANE IS THE RUNTIME'S, not a second one. `LayoutBinding.focus`
  # is what `:dock`, `:move-tab` and `:resize` act on, and `Tab` / `Ctrl+w` are
  # what a user moves it with — so the two are synchronised here and again
  # before every layout command.
  let (had, focused) = rt.focus.focusedPane()
  if had:
    result.focus = focused

# ---------------------------------------------------------------------------
# PLAT-6's persistence. THE DECISIONS ARE `app/layout/persistence.nim`'s and
# the file itself is `host/layout_store.nim`'s; what is here is the SESSION —
# which document this runtime is bound to, and what adopting one does to the
# rest of the runtime's state.
# ---------------------------------------------------------------------------

proc layoutDocument*(rt: TuiRuntime): string =
  ## The document of the session's own mode (`layoutHome`).
  rt.layoutDocuments[rt.layoutHome]

proc layoutDocumentQuarantined*(rt: TuiRuntime): bool =
  ## Whether the session's own mode's document could not be read.
  rt.layoutQuarantined[rt.layoutHome]

proc layoutPersistenceEnabled*(rt: TuiRuntime; mode: ProductMode): bool =
  ## Whether this session saves `mode`'s arrangement: a binding, and a
  ## document bound for that mode.
  rt.layoutBindingEnabled() and rt.layoutDocuments[mode].len > 0

proc layoutPersistenceEnabled*(rt: TuiRuntime): bool =
  ## Whether this session saves and restores its arrangement.
  ##
  ## **BOTH HALVES ARE REQUIRED**, and the first is the one that matters: with
  ## no binding there is no arrangement to save, so `--layout-binding` gates
  ## persistence exactly as it gates the gestures. A host that enabled the
  ## binding and named no document gets the behaviour PLAT-6 shipped — a
  ## rearrangeable session that forgets.
  rt.layoutPersistenceEnabled(rt.layoutHome)

proc currentLayoutMode(rt: TuiRuntime): ProductMode =
  ## The mode whose arrangement is on screen: the binding's, or the mode
  ## register's when no binding is enabled.
  if rt.layoutBindingEnabled(): rt.app.layoutBinding.product
  else: rt.app.modes.product

proc bindLayoutDocument*(rt: TuiRuntime; mode: ProductMode; path: string) =
  ## Name the file `mode`'s arrangement is saved to and restored from.
  rt.layoutDocuments[mode] = path
  rt.layoutQuarantined[mode] = false

proc bindLayoutDocument*(rt: TuiRuntime; path: string) =
  ## Name the file this session's arrangement is saved to and restored from,
  ## for the mode the session is in now, which becomes its `layoutHome`.
  ##
  ## Naming it does not read it: `host/layout_store.nim` does that and hands
  ## the bytes to `adoptLayoutDocument` below, which is the split
  ## `host/capabilities` -> `app/theme/capabilities` already uses.
  rt.layoutHome = rt.currentLayoutMode()
  rt.bindLayoutDocument(rt.layoutHome, path)

proc adoptLayoutDocument*(rt: TuiRuntime; path, text: string):
    LayoutRestoreReport =
  ## Adopt one saved document into THIS session, and put the runtime back into
  ## a consistent state around it.
  ##
  ## Three things happen here that `persistence.adoptLayoutDocument` cannot do
  ## from where it sits, and each of them is a defect if it is left out:
  ##
  ##   * **the focus ring is rebuilt**, because a restored arrangement may have
  ##     docked away the pane the ring was seeded with — the same reason
  ##     `runPromptLine` and `routeMouseReport` rebuild it after a gesture. A
  ##     ring built from the profile default would hand `Tab` a pane that is
  ##     not on screen;
  ##   * **the binding's focus is synchronised to the ring**, so the first
  ##     typed verb of the session acts on the pane the user can see is
  ##     focused;
  ##   * **an unreadable document is remembered**, so exiting leaves it alone.
  result = rt.app.layoutBinding.adoptLayoutDocument(path, text)
  rt.layoutQuarantined[rt.app.layoutBinding.product] =
    result.status == lrsUnreadable
  if result.status != lrsRestored:
    return
  rt.rebuildFocus()
  let (had, focused) = rt.focus.focusedPane()
  if had:
    rt.app.layoutBinding.focus = focused

proc markLayoutDocumentUnreadable*(rt: TuiRuntime) =
  ## Record a failure that happened BEFORE the bytes reached the decoder — a
  ## file that could not be opened at all. `host/layout_store.nim` is the only
  ## caller, because only it can meet that failure, and the consequence is the
  ## same one `adoptLayoutDocument` sets: the document is left alone on the way
  ## out.
  rt.layoutQuarantined[rt.layoutHome] = true

proc markLayoutDocumentUnreadable*(rt: TuiRuntime; mode: ProductMode) =
  ## The same record for a mode's document read by `stageLayoutDocument`'s
  ## host, which meets the same open failure.
  rt.layoutQuarantined[mode] = true

proc stageLayoutDocument*(rt: TuiRuntime; mode: ProductMode;
                          path, text: string): LayoutRestoreReport =
  ## Adopt `mode`'s saved document into the MODE REGISTER, for a mode that is
  ## not on screen, so the next switch into it enters the user's arrangement
  ## rather than the mode's default (§4.1 obligation 1, the store tier). The
  ## document is decoded by a scratch binding of that mode, through the same
  ## `adoptLayoutDocument` the session's own document goes through, so the
  ## two stores' documents have one reader and one set of failure reports.
  ##
  ## A readable document fills the cell as a user's arrangement (a restore
  ## is a user modification); an unreadable one leaves the cell empty, so
  ## the mode's default is entered, and quarantines the file so no exit
  ## writes over it.
  let profile = selectProfile(rt.width, rt.height)
  let scratch = newLayoutBinding(layoutValueForMode(mode, profile), profile,
                                 product = mode)
  result = scratch.adoptLayoutDocument(path, text)
  rt.layoutQuarantined[mode] = result.status == lrsUnreadable
  if result.status == lrsRestored:
    rt.app.modes.bound[mode] = BoundCell(stored: true,
                                         layout: scratch.layout.clone(),
                                         userModified: true,
                                         profile: scratch.profile)

proc layoutPersistPlanOf*(rt: TuiRuntime; mode: ProductMode):
    LayoutPersistPlan =
  ## What exiting should do with `mode`'s document.
  ##
  ## `lpiQuarantine` for a mode with persistence switched off as well as for
  ## one whose document could not be read, and that is deliberate rather than
  ## a coincidence of spelling: **quarantine is the intent that touches
  ## nothing**, which is exactly the answer "the flag is off" needs. A host
  ## that called this without checking would still write no file.
  ##
  ## **EACH DOCUMENT HOLDS ITS OWN MODE'S ARRANGEMENT**, in whichever mode
  ## the session exits (Mode-Transitions.md §4b, a store keyed by the mode).
  ## The arrangement is the binding's while it holds that mode, and the mode
  ## register's cell otherwise (`shell.switchBound`): a user who rearranged
  ## Debug mode and quit from Edit mode keeps that arrangement, and one who
  ## never touched Debug mode gets the untouched answer (remove). A register
  ## with no cell for the mode — the mode was neither entered nor restored in
  ## this session — answers the intent that touches nothing, so a file this
  ## session never read is never written.
  if not rt.layoutPersistenceEnabled(mode):
    return LayoutPersistPlan(intent: lpiQuarantine, text: "")
  let b = rt.app.layoutBinding
  if b.product == mode:
    return layoutPersistPlan(b, rt.layoutQuarantined[mode])
  let cell = rt.app.modes.bound[mode]
  if not cell.stored:
    return LayoutPersistPlan(intent: lpiQuarantine, text: "")
  layoutPersistPlan(cell.layout, cell.userModified, rt.layoutQuarantined[mode])

proc layoutPersistPlanOf*(rt: TuiRuntime): LayoutPersistPlan =
  ## The plan for the session's own mode's document (`layoutHome`).
  rt.layoutPersistPlanOf(rt.layoutHome)

proc debugArrangementOf*(rt: TuiRuntime): Layout =
  ## The DEBUG arrangement of a bound runtime, in whichever mode is on screen:
  ## the binding's own while it holds Debug mode, the mode register's Debug
  ## cell while it holds Edit mode (`toggleBoundArrangement`). This is what a
  ## host writes onto a replay session's slot — when it leaves a tab, when it
  ## opens a new one — because a slot's `Layout` is a REPLAY arrangement
  ## (`HeadlessApp` has no edit slot), so writing the binding there while it
  ## holds Edit mode's panes would put them into the session's replay
  ## arrangement. A Debug cell never stored — Edit mode entered without ever
  ## leaving Debug mode, which the replay loop cannot do — answers Debug
  ## mode's default at the current size. Precondition: the binding is enabled.
  let b = rt.app.layoutBinding
  if b.product == pmDebug:
    return b.layout
  let debug = rt.app.modes.bound[pmDebug]
  if debug.stored: debug.layout
  else: layoutValueForMode(pmDebug, selectProfile(rt.width, rt.height))

proc afterLayoutCommit(rt: TuiRuntime) =
  ## A layout command or gesture committed a change. Two consequences, both
  ## PLAT-45 deliverable 8 (and the half PLAT-4 handed forward):
  ##
  ##   * **the session's own slot is told**, when there is one, so the
  ##     arrangement a `HeadlessApp.saveLayouts` would write is the one on
  ##     screen — the binding and the session no longer diverge after the
  ##     first gesture;
  ##   * **the host writes it through** (`layoutCommitted`), so the terminal's
  ##     remembered arrangement is current after every change rather than only
  ##     after a clean exit.
  ##
  ## **THE SLOT IS DEBUG MODE'S ONLY; THE WRITE-THROUGH IS EACH MODE'S
  ## OWN.** The slot's `Layout` is the session's REPLAY arrangement
  ## (`HeadlessApp` has no edit slot), so a commit made while the binding
  ## holds Edit mode's arrangement — a VCS tab clicked in a replay toggled
  ## into Edit mode — is never written onto it: that would put Edit's panes
  ## into the session's replay arrangement. It IS written through, to Edit
  ## mode's own document (`layoutPersistPlanOf(rt, mode)`), since each mode
  ## has a store of its own and Debug's document never receives an Edit
  ## arrangement. The commit is COUNTED in either mode: the host's
  ## `layoutCommits` watch re-measures the source pane after any arrangement
  ## change.
  if not rt.layoutBindingEnabled():
    return
  inc rt.layoutCommits
  if rt.app.layoutBinding.product == pmDebug:
    let slot = rt.app.shell.activeSlot()
    if not slot.isNil:
      slot.layout = rt.app.layoutBinding.layout.clone()
  if not rt.layoutCommitted.isNil:
    rt.layoutCommitted(rt)

proc toggleBoundArrangement(rt: TuiRuntime; profile: LayoutProfile): bool =
  ## `Ctrl+F5` WITH A LAYOUT BINDING: swap the binding's arrangement with the
  ## mode register's cell for the entering mode (Mode-Transitions.md §4.6, "a
  ## switch carries the gestures with it"). Returns whether the mode changed.
  ##
  ## The binding is the only arrangement a bound runtime draws and the one a
  ## click is hit-tested against, so it must hold the CURRENT mode's
  ## arrangement in both modes. Before codetracer-pm issue 2026-10-21's fix the
  ## toggle moved only the register's trees and `shellModel` drew those over
  ## the binding: the replay loop toggled into Edit mode drew Edit's tree and
  ## hit-tested Debug's, and after one round trip in either loop the frame
  ## drew a snapshot while every gesture moved only the hit-test.
  ##
  ##   * the LEAVING arrangement is stored whole — tree, docked panes, whether
  ##     it is the user's, the size it was left at — in its mode's cell (§4
  ##     requirement 2);
  ##   * the ENTERING mode's cell is loaded into the binding, or the mode's
  ##     default on a first visit (§4 requirement 1, §4c obligation 3: a first
  ##     visit is not a degradation and says nothing);
  ##   * mode and arrangement change in one call (§4 requirement 4);
  ##   * the entering arrangement starts a NEW undo history
  ##     (`binding.adoptModeArrangement`): an undo never crosses a switch.
  ##
  ## Debug mode's cell keeps the session slot's relationship: every Debug
  ## commit is written onto the slot (`afterLayoutCommit`), so the cell stored
  ## on the way out is the slot's arrangement, and nothing written in Edit mode
  ## reaches the slot.
  let b = rt.app.layoutBinding
  let target = toggled(rt.app.modes.product)
  let leaving = BoundCell(stored: true, layout: b.layout.clone(),
                          userModified: b.userModified, profile: b.profile)
  # §4.1 obligation 1's second tier: a mode with no cell in this session's
  # register is read from its store before it is entered, once.
  if not rt.app.modes.bound[target].stored and
      rt.layoutPersistenceEnabled() and
      rt.layoutDocuments[target].len == 0 and
      not rt.modeDocumentWanted.isNil and target != rt.app.modes.product:
    rt.stagedLayoutNotice = rt.modeDocumentWanted(rt, target)
  let (changed, entering) = rt.app.modes.switchBound(leaving, target)
  if not changed:
    return false
  if entering.stored:
    b.adoptModeArrangement(entering.layout, target, entering.profile,
                           entering.userModified, rt.width, rt.height)
  else:
    b.adoptModeArrangement(layoutValueForMode(target, profile), target,
                           profile, false, rt.width, rt.height)
  true

proc resize*(rt: TuiRuntime; width, height: int) =
  ## Adopt a new terminal geometry, re-deriving the focus ring from the layout
  ## the new size projects to.
  ##
  ## The focus ring is REBUILT and the focused pane is CARRIED, which is the
  ## same guard `shell.reprofile` states for the active tab: a resize inside one
  ## profile's band must not silently move the user's focus, and a resize that
  ## crosses a band may legitimately remove the pane they were on.
  rt.width = width
  rt.height = height
  # PLAT-6's responsive-profile decision, when a binding is enabled: the
  # profile always tracks the size, and the TREE is re-flowed only while the
  # user has not modified it. Before the model is read, so the focus ring below
  # is built from the arrangement the next frame will paint.
  if rt.layoutBindingEnabled():
    discard rt.app.layoutBinding.resize(width, height)
  rt.rebuildFocus()

proc note*(rt: TuiRuntime; message: string) =
  rt.app.notification = message

const NoWrapFileReason* = "no file is shown"
  ## View > Word Wrap with no file in the editor pane.

proc wrapKey*(rt: TuiRuntime; path: string): string =
  ## The name a file's wrap is kept under: its ABSOLUTE path, so the Edit
  ## pane's project-relative buffer and the Debug pane's recorded path name
  ## one file, and the remembered document matches the desktop's and GPUI's.
  if path.len == 0 or path.isAbsolute: return path
  let dir = if not rt.editServices.projectDir.isNil: rt.editServices.projectDir()
            else: rt.app.projectRoot
  try:
    normalizedPath(if dir.len > 0: dir / path else: absolutePath(path))
  except OSError:
    path

proc wordWrapPath*(rt: TuiRuntime): string =
  ## The file a toggle acts on: the Edit pane's buffer in Edit mode, else the
  ## Debug-mode pane's source (Editor-Word-Wrap.md §3: per file), named by
  ## `wrapKey`.
  if rt.app.modes.product == pmEdit:
    if rt.app.editSession.isNil: return ""
    let buf = rt.app.editSession.activeBuffer()
    return (if buf.isNil: "" else: rt.wrapKey(buf.path))
  rt.wrapKey(rt.app.source.path)

proc newEditSessionHere(rt: TuiRuntime; model: BaseKeymap): EditSession =
  ## An Edit session under this runtime's key delivery and editor settings.
  result = newEditSession(model, rt.keyDelivery)
  result.editorSettings = rt.app.editorSettings

proc syncEditorMenuChecks*(rt: TuiRuntime) =
  ## The editor settings' menu ticks (`editor_menu`).
  if rt.isNil or rt.app.isNil or rt.app.menu.isNil: return
  for a in EditorMenuAction:
    rt.app.menu.setChecked($a, rt.app.editorSettings.isChecked(a))

proc editorSettingsChanged*(rt: TuiRuntime;
                            outcomes: openArray[EditorSetOutcome];
                            persist = true): string =
  ## The editor settings changed (a menu item, a `:set` line, a sourced
  ## vimrc): every open buffer takes them, the menu re-ticks, and — with
  ## `persist`, a menu item's or a `:set` line's — each changed key is
  ## persisted (`editorSettingsSaver`). A sourced vimrc's options last for
  ## the session, as in Vim: the vimrc stays where they are set. Answers the
  ## status line.
  if not rt.app.editSession.isNil:
    rt.app.editSession.editorSettings = rt.app.editorSettings
    rt.app.editSession.reconfigure()
  rt.syncEditorMenuChecks()
  result = describe(outcomes)
  if persist and not rt.editorSettingsSaver.isNil:
    for o in outcomes:
      if o.ok and o.key.len > 0:
        let failure = rt.editorSettingsSaver(o.key, o.value)
        if failure.len > 0:
          result.add " (" & failure & ")"
          break

proc syncWordWrapCheck*(rt: TuiRuntime) =
  ## View > Word Wrap's checkmark: the shown file's wrap.
  if rt.isNil or rt.app.isNil or rt.app.menu.isNil: return
  let path = rt.wordWrapPath()
  rt.app.menu.setChecked(ToggleWordWrapAction,
                         path.len > 0 and rt.wordWrap.wrapsFor(path))

proc toggleWordWrap*(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `editor.toggle-word-wrap`: the shown file wraps, or stops wrapping
  ## (`WordWrapState.toggle`, VS Code's direction), the menu's check follows,
  ## and a persistent session remembers it.
  let path = rt.wordWrapPath()
  outcome.repaint = true
  if path.len == 0:
    rt.note("Toggle Word Wrap: " & NoWrapFileReason)
    return
  let mode = rt.wordWrap.toggle(path)
  rt.syncWordWrapCheck()
  var failure = ""
  if not rt.wordWrapSaver.isNil:
    failure = rt.wordWrapSaver(rt.wordWrap)
  if failure.len > 0:
    rt.note(failure)
  else:
    rt.note("word wrap " & (if mode.wraps: "on" else: "off") & ": " &
            pathBaseName(path))

proc wrapEditModel*(rt: TuiRuntime; m: var EditPaneModel; buf: EditBuffer) =
  ## The file's wrap onto the Edit pane's model, with the document's column
  ## policy (the rows its display motions move over).
  m.wrapMode = rt.wordWrap.modeFor(rt.wrapKey(m.path))
  m.wrapColumn = rt.wordWrap.setting.column
  if not buf.isNil:
    m.wrapPolicy = buf.doc.settings.policy

proc wrapSourceModel*(rt: TuiRuntime; m: var SourcePaneModel) =
  m.wrapMode = rt.wordWrap.modeFor(rt.wrapKey(m.path))
  m.wrapColumn = rt.wordWrap.setting.column

proc wrappedEditPaneModel*(rt: TuiRuntime): EditPaneModel =
  ## The Edit pane's model as a frame paints it, wrap included — what a press
  ## or a hover is read back against.
  result = rt.app.editPaneModel()
  let buf = if rt.app.editSession.isNil: nil
            else: rt.app.editSession.activeBuffer()
  rt.wrapEditModel(result, buf)
  if not buf.isNil:
    result.hview = buf.hview
    result.caretViewColumn = buf.doc.caretViewColumn

proc noteFocus(rt: TuiRuntime; pane: PaneKind) =
  ## A focus move's status-line word. In the screen-reader mode the frame's
  ## focus announcement says it (Terminal-Adaptation §9.4 SR-D7), with the
  ## row, so nothing is written here. The move enters the focus history.
  rt.focusHistory.noteFocus(0, toPaneId(pane))
  if not rt.caps.screenReader:
    rt.note("focus " & $pane)

proc promptCandidates(rt: TuiRuntime): seq[string] =
  ## What `Tab` completes at the open prompt. §4.3's command names at `:`, and
  ## nothing at `/` or `?` — a search pattern is not drawn from a vocabulary.
  if rt.prompt.kind == pkCommand: commandNames() else: @[]

proc openPrompt(rt: TuiRuntime; kind: PromptKind): bool =
  discard rt.prompt.open(kind)
  true

proc changesSessionState*(action: KeyAction): bool =
  ## Whether a `drDone` for `action` changed what the session holds without
  ## moving it — the host refreshes the panes but pumps nothing.
  action == kaToggleBreakpoint

proc movesTheDebugger*(action: KeyAction): bool =
  ## Whether firing `action` sends a navigation command the host must pump.
  ##
  ## Enumerated rather than inferred from the dispatch result, because
  ## `drDone` is also what a purely local action answers: `kaMaximizePane`
  ## reports `drDone` and sends nothing, and a host that pumped after it would
  ## block on an event no engine is going to send. `waitForEvent` reads the
  ## pipe until its message budget runs out, so getting this wrong is a hang
  ## rather than a wrong screen.
  case action
  of kaStepOver, kaReverseStepOver, kaStepInto, kaReverseStepInto,
     kaStepOut, kaReverseStepOut, kaContinue, kaReverseContinue,
     kaPrevCall, kaNextCall, kaPrevMutation, kaNextMutation,
     kaJumpToStart, kaJumpToEnd, kaSeekToTick, kaHistoryBack, kaHistoryForward,
     kaValueOrigin, kaReverseOrigin: true
  else: false

proc operationWhileMoving*(action: KeyAction): string =
  ## The operation the status line names while the move `action` sent is in
  ## flight (`stable: <operation>`), in the desktop's words: the toolbar's
  ## step ids (`transport_icons.TransportControls`, which the desktop's
  ## `dapStep` puts in `NewOperation.name`), `history-jump` for a history
  ## move (`event_helpers.HISTORY_JUMP_VALUE`), and the action's own name for
  ## the moves the desktop's toolbar does not have.
  case action
  of kaStepOver: "next"
  of kaReverseStepOver: "reverse-next"
  of kaStepInto: "step-in"
  of kaReverseStepInto: "reverse-step-in"
  of kaStepOut: "step-out"
  of kaReverseStepOut: "reverse-step-out"
  of kaContinue: "continue"
  of kaReverseContinue: "reverse-continue"
  of kaHistoryBack, kaHistoryForward: "history-jump"
  else: $action

proc refreshMenuForKeymap*(rt: TuiRuntime)
  ## FORWARD-DECLARED for `:keys`; defined with the top bar below.

const EventLogColumnVerbs* = ["columns", "column-show", "column-hide",
                              "column-left", "column-right", ColumnWidthVerb]
const WatchVerbs* = ["watch", "unwatch", "watch-edit"]
  ## PLAT-51: the watch verbs (`runPromptLine`).
  ## PLAT-49 part B: the event log's column verbs (`runColumnVerb`).

proc describeColumns(c: EventLogColumns): string =
  var parts: seq[string] = @[]
  for col in c.order:
    parts.add (if c.isVisible(col): "" else: "(") & eventLogColumnTitle(col) &
              (if c.isVisible(col): "" else: ")")
  "event log columns: " & parts.join(" ") & " — hidden in parentheses"

proc rememberEventLogWidths(rt: TuiRuntime): string =
  ## PLAT-70 Part B: the Event Log's widths into the remembered document
  ## (Horizontal-Overflow.md §5.2, HO-9); "" when written or not kept.
  if rt.saveColumnWidths.isNil: ""
  else: rt.saveColumnWidths(EventLogTableName,
                            rt.app.eventLog.columns.columnWidthEntries)

proc describeWidth(rt: TuiRuntime; col: EventLogColumn): string =
  let failure = rt.rememberEventLogWidths()
  "event log column " & eventLogColumnTitle(col) & ": " &
    $rt.app.eventLog.columns.widths[col] & " cells" &
    (if failure.len > 0: " (" & failure & ")" else: "")

proc runColumnVerb*(rt: TuiRuntime; verb, arg: string): string =
  ## One column verb against the event log's `EventLogColumns`; answers the
  ## status line's text (every verb says what it did, or why it did nothing).
  if verb == "columns":
    return describeColumns(rt.app.eventLog.columns)
  if verb == ColumnWidthVerb:
    # PLAT-70 Part B (Horizontal-Overflow.md §5.2): `:column-width <title>
    # <cells>`, never narrower than `MinColumnCells`.
    let parsed = parseColumnWidthLine(@[verb] & arg.splitWhitespace)
    if not parsed.ok:
      return parsed.message
    discard rt.app.eventLog.columns.setColumnWidth(parsed.column, parsed.cells)
    return rt.describeWidth(parsed.column)
  if arg.len == 0:
    return ":" & verb & " needs a column: tick, #, location, kind or output"
  let (ok, col) = parseEventLogColumn(arg)
  if not ok:
    return "no event log column '" & arg &
           "'; the columns are tick, #, location, kind and output"
  var c = rt.app.eventLog.columns
  let changed =
    case verb
    of "column-show": c.showColumn(col)
    of "column-hide": c.hideColumn(col)
    of "column-left": c.moveColumn(col, -1)
    else: c.moveColumn(col, 1)
  if not changed:
    return "event log column " & eventLogColumnTitle(col) & ": " &
      (case verb
       of "column-show": "already shown"
       of "column-hide":
         (if not c.isVisible(col): "already hidden"
          else: "the last visible column stays")
       else: (if not c.isVisible(col): "hidden; show it first"
              else: "already at that end"))
  rt.app.eventLog.columns = c
  if not rt.saveEventLogLayout.isNil:
    discard rt.saveEventLogLayout()
  describeColumns(c)

proc applyLayoutSetting*(rt: TuiRuntime; which: LayoutSetting; value: string;
                         remember = true): string =
  ## PLAT-51 deliverables 9 and 11, PLAT-70 Part H: set one layout setting —
  ## the focus highlight, live resize, the overflow markers, a scrollbar
  ## option — for this session and, from a command rather than a CLI flag,
  ## REMEMBER it (`savePreference`, beside the remembered layout). `value` is
  ## the setting's word (`on`, `thick` …). Answers the status line's text.
  var current = LayoutSettings(scrollbars: rt.scrollbars.options)
  if not current.assignValue(which, value):
    return "'" & value & "' is not a value of " & $which
  let on = value == "on"
  if which.isTerminalSetting:
    # PLAT-71: a TERMINAL setting is a rank of the capability profile
    # (Terminal-Adaptation §5.2): the host re-resolves, and the screen is
    # repainted from the new profile. `modern-unicode` among them (OQ-T9).
    if rt.terminalService.isNil or rt.terminalService.setChoice.isNil:
      return describe(which, value) & " (no terminal to apply it to)"
    result = rt.terminalService.setChoice(which, value)
    for pane in PaneKind:
      rt.scrollbars.fades[pane].wake(rt.scrollbars.clockMs)
    if remember:
      let saved =
        if rt.savePreference.isNil: "not remembered: this session keeps no state"
        else: rt.savePreference($which, value)
      if saved.len > 0:
        result.add " (" & saved & ")"
    return
  case which
  of lsFocusHighlight:
    rt.app.focusHighlightOff = not on
  of lsLiveResize:
    if not rt.app.layoutBinding.isNil:
      rt.app.layoutBinding.liveResize = on
  of lsOverflowMarkers:
    rt.app.overflowMarkersOff = not on
  of lsMultiClickInterval:
    rt.multiClickIntervalMs = parseInt(value)
  of lsWordSeparators:
    rt.app.editorSettings.wordSeparators = value
  of lsResizeStep:
    rt.resizeStepPercent = parseInt(value)
  of lsModifierDrag:
    rt.modifierDrag = on
  of lsTabStripWheel:
    rt.tabStripWheel = on
    if not rt.app.layoutBinding.isNil:
      rt.app.layoutBinding.tabStripWheel = on
  of lsModernUnicode, lsGlyphs, lsAmbiguousWidth, lsColors,
     lsTerminalProbe, lsReduceMotion, lsPointerShapes, lsScreenReader,
     lsTerminalHints:
    discard
  of lsScrollbarThickness, lsScrollbarFade, lsScrollbarTrack,
     lsScrollbarClick:
    rt.scrollbars.options = current.scrollbars
    # A changed option shows on every bar at once.
    for pane in PaneKind:
      rt.scrollbars.fades[pane].wake(rt.scrollbars.clockMs)
  result = describe(which, value)
  if remember:
    let saved =
      if rt.savePreference.isNil: "not remembered: this session keeps no state"
      else: rt.savePreference($which, value)
    if saved.len > 0:
      result.add " (" & saved & ")"

proc applyLayoutSetting*(rt: TuiRuntime; which: LayoutSetting; on: bool;
                         remember = true): string =
  ## An on / off setting.
  rt.applyLayoutSetting(which, (if on: "on" else: "off"), remember)

proc chooseKeymap*(rt: TuiRuntime; name: string) =
  ## PLAT-43 / PLAT-68: the base-keymap selector — `:keymap <name>` and the
  ## palette's **Preferences: Select Base Keymap** both land here. The NAME is
  ## decided by `keymap_selection.selectKeymap` and nowhere else — the same
  ## function the stored preference and `--keymap` go through — so an unknown
  ## base (including the retired `default`) is refused by name with the
  ## accepted set rather than silently defaulted. With no name it says which
  ## base is active and why.
  let current = rt.keymapModel
  if name.len == 0:
    let sourced =
      if rt.app.editSession.isNil or rt.app.editSession.imported.isNil: ""
      else: " with " & rt.app.editSession.imported.source & " sourced"
    rt.note("keymap " & $current & " (" & $rt.router.baseSource & ")" &
            sourced & "; the accepted values are " &
            acceptedKeymapNamesText())
    return
  let selection = selectKeymap(name)
  if not selection.ok:
    rt.note(selection.refusal)
    return
  if rt.app.editSession.isNil:
    rt.app.editSession = rt.newEditSessionHere(selection.model)
  rt.selectBase(selection.model, ksCommand)
  let saved =
    if rt.editServices.saveKeymap.isNil:
      "not remembered: this session keeps no state"
    else: rt.editServices.saveKeymap(selection.model)
  rt.note("keymap " & $selection.model &
          (if saved.len == 0: "" else: " (" & saved & ")"))

# ---------------------------------------------------------------------------
# K19: THE FILES PANE'S MENU — Create, Rename, Delete, Edit
# (codetracer-pm `spec/GUI/Core-Panes/Filesystem-Pane.md` § "Context menu")
# ---------------------------------------------------------------------------
#
# The entries, their order and their disabled reasons are the shared Files
# model's (`FilesystemVM.fileTreeMenu`, read as a native menu by
# `headless_app/file_tree_menu`): the replay's tree is the session's model,
# Edit mode's is `TuiApp.editFilesVM` over the opened folder. This terminal
# has no inline name field, so Create and Rename open the command line with
# `create ` / `rename <name>` typed, and Delete — which asks first here — with
# `trash <path>`; Enter answers, Escape cancels. Those three words are read
# ONLY while the model has that field or question open: they are not
# commands (§4.3's table is unchanged), and with nothing open they fall
# through to the interpreter as before.

const
  CreateVerb = "create"
  RenameVerb = "rename"
  TrashVerb = "trash"

proc openContextMenu(rt: TuiRuntime; menu: ContextMenuModel; row, col: int;
                     outcome: var RuntimeOutcome)
  ## Forward-declared: defined with the other click routes below.

proc editTreeRoot*(rt: TuiRuntime): string =
  ## The opened folder Edit mode's Files tree is rooted at, absolute and
  ## without a trailing separator (`projectTreeOf`'s spelling of its row).
  let root = if rt.app.projectRoot.len > 0: rt.app.projectRoot
             else: getCurrentDir()
  result = absolutePath(root).normalizedPath
  while result.len > 1 and result[^1] in {'/', '\\'}:
    result.setLen(result.len - 1)

proc filesMenuVM(rt: TuiRuntime): FilesystemVM =
  ## The Files model the pane's rows belong to: a replay's tree (the
  ## session's), or Edit mode's opened folder.
  if rt.app.fileTree.entries.len > 0: rt.app.filesVM
  else: rt.app.editFilesVM

proc filesRowPath(rt: TuiRuntime; i: int): string =
  ## The Files model's path of row `i` of the pane.
  let t = rt.app.fileTree
  if t.entries.len > 0:
    if i >= 0 and i < t.entries.len: t.entries[i].path else: ""
  elif i >= 0 and i < t.files.len:
    joinTreePath(rt.editTreeRoot(), t.files[i])
  else: ""

proc fileTreeOperationDone*(rt: TuiRuntime; r: FileTreeOperationResult)

proc installProjectListing*(rt: TuiRuntime; listing: EditListResult) =
  ## Edit mode's Files pane over `listing` (the project walk): the rows, and
  ## the Files model the menu decides on. The open file, the selection and
  ## the reader's place are kept where the rows still hold them.
  let old = rt.app.fileTree
  var tree = initFileTreeModel(files = listing.files,
                               selected = (if listing.files.len > 0: 0
                                           else: -1),
                               truncated = listing.truncated)
  tree.openPath = old.openPath
  tree.scrollTop = old.scrollTop
  if old.selected >= 0 and old.selected < old.files.len:
    let at = listing.files.find(old.files[old.selected])
    if at >= 0: tree.selected = at
  rt.app.fileTree = tree
  if rt.app.editFilesVM.isNil:
    let vm = createFilesystemVM(nil)
    # With no host to act on the disk, the opened folder is still the tree,
    # and the menu says nothing carries the operations out.
    let root = proc(): string = rt.editTreeRoot()
    vm.hostFacts = proc(): FileTreeHostFacts =
      FileTreeHostFacts(layout: ToolbarMode.EditMode, openedFolder: root(),
                        hasIndexProcess: false, canTrash: false)
    if not rt.editServices.wireFileTree.isNil:
      rt.editServices.wireFileTree(vm, root,
        proc(r: FileTreeOperationResult) = rt.fileTreeOperationDone(r))
    rt.app.editFilesVM = vm
  rt.app.editFilesVM.setRoot(projectTreeOf(rt.editTreeRoot(), listing.files))

proc openProjectFile(rt: TuiRuntime; relative: string): bool =
  ## Edit mode's K17 (and the Files menu's Edit): the project file in the
  ## editor, as `:e <relative>` opens it.
  if rt.editServices.readFile.isNil:
    rt.note("this session has no reader for " & relative)
    return false
  let opened = rt.editServices.readFile(relative)
  if not opened.ok:
    rt.note(opened.message)
    return false
  if rt.app.editSession.isNil:
    rt.app.editSession = rt.newEditSessionHere(rt.keymapModel)
  discard rt.app.editSession.openFile(relative, opened.text,
                                      max(1, rt.sourcePaneRows()))
  rt.app.fileTree.openPath = relative
  # M102 (#877): the file is shown, not only loaded — an arrangement whose
  # editor tab was closed (or is behind another tab) gets it back.
  rt.revealEditor()
  rt.note("editing " & relative)
  true

proc fileTreeOperationDone*(rt: TuiRuntime; r: FileTreeOperationResult) =
  ## The host's answer to a Create, Rename or Delete: the folder is listed
  ## again (the pane follows the disk), the status line says what changed or
  ## why not, and a new file opens in the editor (Filesystem-Pane.md, "Create
  ## makes an empty file and opens it in the editor"). Open editor tabs are
  ## left alone.
  let root = rt.editTreeRoot()
  if r.error.len == 0 and not rt.editServices.listFiles.isNil:
    rt.installProjectListing(rt.editServices.listFiles())
    let rel = relativeToRoot(root, r.path)
    let at = rt.app.fileTree.files.find(rel)
    if at >= 0 and r.operation != ftaDelete:
      rt.app.fileTree.selected = at
    if r.operation == ftaCreate and rel.len > 0:
      discard rt.openProjectFile(rel)
  rt.note(describeFileTreeOperation(r, root))

proc filesFieldOpen(rt: TuiRuntime): bool =
  ## Whether the Files model has a name field or a Delete question open.
  let vm = rt.filesMenuVM()
  not vm.isNil and (vm.nameEdit.val.kind != fneNone or
                    vm.pendingDelete.len > 0)

proc cancelFilesField(rt: TuiRuntime): string =
  ## Close an open name field or Delete question without acting; what to say.
  let vm = rt.filesMenuVM()
  if vm.isNil:
    return ""
  if vm.pendingDelete.len > 0:
    let kept = entryNameOf(vm.pendingDelete)
    vm.cancelDelete()
    return "kept " & kept
  if vm.nameEdit.val.kind != fneNone:
    let what = nameEditPrompt(vm.nameEdit.val)
    vm.cancelNameEdit()
    return what & ": cancelled"
  ""

proc askOnPrompt(rt: TuiRuntime; question: string) =
  ## Say `question` where it is read while the command line is open: after
  ## the line (`CommandLineModel.message`, which the next edit clears), and
  ## on the status line once it closes.
  rt.prompt.message = question
  rt.note(question)

proc promptForFilesField(rt: TuiRuntime) =
  ## The model opened a name field or asked about Delete: the command line,
  ## with the answer's word typed, and what Enter and Escape do.
  let vm = rt.filesMenuVM()
  if vm.isNil:
    return
  let root = rt.editTreeRoot()
  if vm.pendingDelete.len > 0:
    let rel = relativeToRoot(root, vm.pendingDelete)
    discard rt.openPrompt(pkCommand)
    discard rt.prompt.insert(TrashVerb & " " &
                             (if rel.len > 0: rel else: vm.pendingDelete))
    rt.askOnPrompt(deletePrompt(vm.pendingDelete) &
                   " Enter moves it to the trash, Escape keeps it")
    return
  let edit = vm.nameEdit.val
  case edit.kind
  of fneCreate:
    discard rt.openPrompt(pkCommand)
    discard rt.prompt.insert(CreateVerb & " ")
    rt.askOnPrompt(nameEditPrompt(edit) &
                   " — type its name; Enter creates it, Escape cancels")
  of fneRename:
    discard rt.openPrompt(pkCommand)
    discard rt.prompt.insert(RenameVerb & " " & edit.name)
    rt.askOnPrompt(nameEditPrompt(edit) &
                   " — edit the name; Enter renames it, Escape cancels")
  of fneNone:
    discard

proc runFilesFieldLine(rt: TuiRuntime; text: string): bool =
  ## A submitted command line while the Files model has a field or a
  ## question open: its answer, when the line is one (`create <name>`,
  ## `rename <name>`, `trash …`). Any other line closes the field first and
  ## is run as itself (false).
  if not rt.filesFieldOpen():
    return false
  let vm = rt.filesMenuVM()
  let words = text.splitWhitespace()
  let verb = if words.len > 0: words[0] else: ""
  let rest = if words.len > 0: text.strip()[verb.len .. ^1].strip() else: ""
  if vm.pendingDelete.len > 0 and verb == TrashVerb:
    let asked = vm.pendingDelete
    if vm.confirmDelete():
      if rt.app.notification.len == 0:
        rt.note("moved " & entryNameOf(asked) & " to the trash")
    return true
  let edit = vm.nameEdit.val
  if (edit.kind == fneCreate and verb == CreateVerb) or
     (edit.kind == fneRename and verb == RenameVerb):
    rt.app.notification = ""
    if vm.commitNameEdit(rest):
      if edit.kind == fneRename and rest == edit.name:
        rt.note("the name is unchanged")
    else:
      # The field stays open with its reason (the spec's refused name).
      rt.filesReprompt = verb & " " & rest
      rt.note(vm.nameEdit.val.error)
    return true
  discard rt.cancelFilesField()
  false

proc openFilesMenu(rt: TuiRuntime; i, row, col: int;
                   outcome: var RuntimeOutcome) =
  ## K19: row `i`'s menu, at the cell (`row`, `col`), the row selected.
  let vm = rt.filesMenuVM()
  let path = rt.filesRowPath(i)
  if vm.isNil or (path.len == 0 and rt.app.fileTree.entries.len == 0):
    rt.note("the Files pane has no menu here")
    outcome.repaint = true
    return
  rt.app.fileTree.selected = i
  rt.openContextMenu(vm.fileTreeContextMenuOf(path), row, col, outcome)

proc activateFilesRow(rt: TuiRuntime; i: int; outcome: var RuntimeOutcome) =
  ## K17 / K18 from the keyboard or a press: a file opens, a folder opens or
  ## closes.
  let t = rt.app.fileTree
  rt.app.fileTree.selected = i
  outcome.repaint = true
  if t.entries.len > 0:
    if i < 0 or i >= t.entries.len:
      return
    let e = t.entries[i]
    outcome.paneClick = PaneClickRequest(
      kind: (if e.isFolder: pcToggleFolder else: pcOpenFile), path: e.path)
  elif i >= 0 and i < t.files.len:
    discard rt.openProjectFile(t.files[i])

proc runFilesMenuAction(rt: TuiRuntime; action: ContextAction;
                        target: ContextTarget; outcome: var RuntimeOutcome) =
  ## A chosen Files entry, as the model decides it now.
  let vm = rt.filesMenuVM()
  outcome.repaint = true
  if action == caFileEdit:
    # Opening a file is this front-end's editor: the model is asked only
    # whether the entry acts here.
    let why = vm.fileTreeEntryReason(target.path, action)
    if why.len > 0:
      rt.note(why)
    elif rt.app.fileTree.entries.len > 0:
      outcome.paneClick = PaneClickRequest(kind: pcOpenFile, path: target.path)
    else:
      discard rt.openProjectFile(relativeToRoot(rt.editTreeRoot(),
                                                target.path))
    return
  let why = vm.runFileTreeAction(target.path, action)
  if why.len > 0:
    rt.note(why)
    return
  rt.promptForFilesField()

proc revealBuildPane*(rt: TuiRuntime)
  ## FORWARD-DECLARED for `:build: history`; defined with the pane's readers.

proc buildTaskConfig*(rt: TuiRuntime): BuildTaskConfig =
  ## Build-Output-Pane.md §3.6, §5.2: the project's tasks, read from
  ## `.codetracer/build.yaml` NOW (an edit to the file is seen at once).
  if rt.editServices.readFile.isNil:
    return BuildTaskConfig()
  let read = rt.editServices.readFile(BuildTasksFile)
  loadBuildTasks(read.text, read.ok)

proc buildRunning(rt: TuiRuntime): bool =
  not rt.app.build.isNil and rt.app.build.verdict == bvRunning

proc openBuildTaskPicker*(rt: TuiRuntime): string =
  ## §3.11: `Ctrl+Shift+B` — the omnibox on `:build: `, the default task
  ## first (`Enter` runs it), the pane's commands after. What to say.
  let c = rt.buildTaskConfig()
  rt.app.omnibar.setBuildTasks(buildTaskEntries(c))
  rt.openOmnibar(BuildTaskQuery)
  let note = pickerNote(c)
  if note.len > 0: note
  else: "build tasks: Enter runs " &
        (if c.defaultTask.found: c.defaultTask.task.name else: "the chosen one")

proc buildTaskHost*(rt: TuiRuntime): BuildTaskHost =
  ## What this window does for `build_tasks` (its runner, its pane).
  result.running = rt.buildRunning
  result.projectDir = (if rt.editServices.projectDir.isNil: rt.app.projectRoot
                       else: rt.editServices.projectDir())
  result.start = proc(command, dir, task, matcher: string): string =
    if rt.editServices.startTask.isNil:
      return "this session has no build runner"
    let started = rt.editServices.startTask(command, dir, task, matcher)
    if started.ok: "" else: started.message
  result.stop = proc(): string =
    rt.app.build.requestCancel()
    "cancelling " & $rt.app.build.kind & " …"
  result.clear = proc(): string =
    if rt.app.buildCommand.isNil: "this window has no Build Output pane host"
    else: rt.app.buildCommand(bpcClear, -1)
  result.showHistory = proc(): string =
    if rt.app.buildPane.history.len == 0:
      return "no earlier build in this window"
    rt.revealBuildPane()
    if not rt.app.buildPane.historyOpen and not rt.app.buildCommand.isNil:
      discard rt.app.buildCommand(bpcHistory, -1)
    "build history: choose a build"
  result.openPicker = proc(): string = rt.openBuildTaskPicker()

proc runBuildLine*(rt: TuiRuntime; line: string): string =
  ## A `:build` line (§3.12) through the shared grammar. What to say.
  runBuildVerb(rt.buildTaskHost, rt.buildTaskConfig, parseBuildVerb(line))

const
  CiLogNeedsEditModeReason* =
    "a CI log opens in Edit mode's editor; Ctrl+F5 switches to Edit mode"
    ## Debug mode's editor draws the recording's source, not the edit
    ## session's buffers (`openReadOnlyDocument`). `Ctrl+F5` is
    ## `session.toggle-product-mode` in the CUA and Emacs bases, and in Vim
    ## and Kakoune through the navigation layer (`withNavigation`) in their
    ## NORMAL mode. Written out, as `PointsInEditModeReason` is: the reason
    ## is a constant callers compare against.
  VirtualDocumentReadOnlyReason* =
    "a CI log is read-only: it has no file to edit, write or reload"
    ## A read-only virtual document (`EditBuffer.readOnly`, a `ct-ci://` log):
    ## `editor.toggle-read-only`, `:w` and `:e!` refuse it, as the desktop's
    ## CI log tab cannot be made writable. *Reopen File* passes over it
    ## (`EditSession.reopenCandidate`).

proc showContent(rt: TuiRuntime; title, text: string; diff = false;
                 outcome: var RuntimeOutcome)

proc runCommandLine(rt: TuiRuntime; line: string; outcome: var RuntimeOutcome;
                    unknownFallsThrough = false): bool =
  ## One command line, through CTUI-10's interpreter and the verbs beside it —
  ## from the command prompt (`runPromptLine`) or typed into the omnibar after
  ## its `:` (`acceptOmnibar`). Answers whether the line was run: always,
  ## unless `unknownFallsThrough` is set and its verb is no command at all, in
  ## which case NOTHING has happened and the caller decides (the omnibar then
  ## takes its chosen palette entry instead).
  result = true
  if line.strip().len == 0:
    discard rt.cancelFilesField()
    rt.note("")
    return

  # K19: the answer to an open Files name field or Delete question.
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    if rt.runFilesFieldLine(text):
      outcome.repaint = true
      outcome.detail = rt.app.notification
      return

  # The editor settings' `:set` items (`editor_settings.runEditorSetLine`):
  # `:set ts=8 noet`, `:set relativenumber`, `:set scrolloff=3`.
  block:
    let es = rt.app.editorSettings.runEditorSetLine(line)
    if es.handled:
      outcome.repaint = true
      rt.note(rt.editorSettingsChanged(es.outcomes))
      outcome.detail = rt.app.notification
      return

  # PLAT-51: `:set focus-highlight on|off`, `:set live-resize on|off` — the
  # two layout preferences (`layout_settings.parseSetLine`), remembered. A
  # separate surface from §4.3 for the reason the layout verbs below give.
  block:
    let sl = parseSetLine(line)
    if sl.isSet:
      outcome.repaint = true
      if not sl.ok:
        rt.note(sl.message)
      else:
        rt.note(rt.applyLayoutSetting(sl.setting, sl.value))
      outcome.detail = rt.app.notification
      return

  # `:plugins` — the session's plugins (Extensibility-Model.md §11): their
  # state, their panes, their commands, the grant screen, and the user's
  # actions on a plugin that misbehaves.
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    if words.len > 0 and words[0] == "plugins":
      outcome.repaint = true
      if rt.plugins.isNil:
        rt.note("this session runs no plugins")
      elif words.len > 2 and words[1] == "show" and
           rt.showContributedPane(words[2]):
        # A plugin pane is shown IN THE LAYOUT — docked beside a core pane,
        # its tab selected and focused — rather than as an overlay.
        rt.note("showing " & words[2])
      else:
        let (title, body) = rt.plugins.control(words[1 .. ^1])
        if title.len > 0:
          rt.showContent(title, body, false, outcome)
        else:
          rt.note(body)
      outcome.detail = rt.app.notification
      return

  # `:project` — the open checkout's project definitions, and the trust
  # decision about the code it ships (`ProjectDefinitionsService`).
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    if words.len > 0 and words[0] == "project":
      outcome.repaint = true
      let svc = rt.projectDefinitions
      let sub = if words.len > 1: words[1] else: ""
      if svc.isNil:
        rt.note("no recording is open, so no project definitions were read")
      else:
        case sub
        of "":
          rt.showContent("PROJECT DEFINITIONS", svc.report(), false, outcome)
        of "review":
          let (ok, body) = svc.review()
          if ok: rt.showContent("TRUST THIS PROJECT'S CODE?", body, false,
                                outcome)
          else: rt.note(body)
        of "grant": rt.note(svc.grant())
        of "revoke": rt.note(svc.revoke())
        of "reload": rt.note(svc.reload())
        else:
          rt.note(":project takes nothing, review, grant, revoke or reload")
      outcome.detail = rt.app.notification
      return

  # PLAT-71: `:terminal-info` (Terminal-Adaptation §10.1) — the live report
  # and the glyph test card — and `:terminal-info dismiss`, which turns the
  # start-up hint off for good (§10.2).
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    if words.len > 0 and words[0] == "terminal-info":
      outcome.repaint = true
      if words.len > 1 and words[1] == "dismiss":
        rt.note(if rt.terminalService.isNil or
                   rt.terminalService.dismissHints.isNil:
                  "no terminal hints to dismiss in this session"
                else: rt.terminalService.dismissHints())
      elif words.len > 1:
        rt.note(":terminal-info takes nothing or `dismiss`")
      else:
        rt.openTerminalInfo()
      outcome.detail = rt.app.notification
      return

  # PLAT-48's TWO TOP-BAR VERBS, `:icons` and `:keys`. A separate surface
  # from §4.3 for the reason the layout verbs below give (its sixteen
  # commands are a published table), and routed in every product mode.
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    # PLAT-57 (CodeTracer-TUI.md §4.3): `:grep <pattern>` searches the
    # recording's sources into Find in Files — nothing opens — and `:grep`
    # alone opens its field; `:cnext` / `:cprev` (`:cn` / `:cp`) open the
    # next / previous result.
    if words.len > 0 and words[0] == "grep":
      if words.len == 1: rt.openFindInFiles(outcome)
      else: rt.runFindInFiles(text[4 .. ^1].strip(), outcome)
      outcome.detail = rt.app.notification
      return
    # PLAT-58 (Request-Panel.md § N.4): `:requests <text>` sets the Requests
    # pane's URL search; `:requests` alone opens its field, and submitted
    # with nothing after the verb (`:requests `) clears the search.
    let requests = requestsCommandOf(line)
    if requests.isRequests:
      # `:requests` alone with a search on CLEARS it (the field opens
      # holding the search; emptied and submitted, it arrives as the bare
      # verb); with none it opens the field.
      if requests.openField and rt.app.requests.search.len == 0:
        rt.openRequestsField(outcome)
      else:
        rt.showPane(paneRequests, outcome)
        discard rt.actOnRequests(RequestsAct(kind: rakSearch,
                                             text: requests.search), outcome)
      outcome.detail = rt.app.notification
      return
    # PLAT-63: `:verify` opens the Verification pane (View › Verification);
    # `:verify run` runs the project's declared Verno action, `:verify stop`
    # stops it — the pane's Run and Stop controls.
    if words.len > 0 and words[0] == "verify":
      rt.showPane(paneVerification, outcome)
      if words.len > 1 and words[1] in ["run", "stop"]:
        discard rt.actOnVerification(VerificationAct(
          kind: (if words[1] == "run": vrRun else: vrStop)), outcome)
      elif words.len > 1:
        rt.note(":verify takes `run` or `stop`, not '" & words[1] & "'")
      outcome.detail = rt.app.notification
      return
    # PLAT-62: `:constraints` shows the Constraints pane — revealed when it is
    # docked, its tab brought forward when the arrangement places it, opened
    # beside the event log when it does not (Debug mode's default places it
    # nowhere; a user who opens it keeps it).
    if words.len == 1 and words[0] == "constraints":
      rt.showPane(paneConstraints, outcome)
      outcome.detail = rt.app.notification
      return
    # PLAT-61 (CodeTracer-Shell.md §7.5): `:shell` shows the Shell pane,
    # focused — its keys go to its shell from here on.
    if words.len == 1 and words[0] == "shell":
      rt.showPane(paneShell, outcome)
      outcome.detail = rt.app.notification
      return
    if words.len == 1 and words[0] in ["cnext", "cn", "cprev", "cp"]:
      rt.stepFindInFiles((if words[0] in ["cnext", "cn"]: 1 else: -1),
                         outcome)
      outcome.detail = rt.app.notification
      return
    if words.len > 0 and words[0] in ["icons", "keys"]:
      let arg = if words.len > 1: words[1] else: ""
      if words[0] == "icons":
        if arg.len == 0:
          rt.note("icons " & $rt.app.icons & "; the accepted values are " &
                  iconsModeNames())
        else:
          let (ok, mode) = parseIconsMode(arg)
          if not ok:
            rt.note("unknown icons value '" & arg &
                    "'; the accepted values are " & iconsModeNames())
          else:
            rt.app.icons = mode
            rt.app.iconsChosen = true
            let saved =
              if rt.saveIcons.isNil: "not remembered: this session keeps " &
                                     "no state"
              else: rt.saveIcons(mode)
            var msg = "icons " & $mode
            if mode == imGraphics and not rt.app.graphicsDrawn:
              msg.add " — this terminal did not answer the graphics query, " &
                      "so the controls are drawn as unicode"
            if saved.len > 0:
              msg.add " (" & saved & ")"
            rt.note(msg)
      else:
        # PLAT-68: `keybindings.json` is the one user keymap
        # (Base-Keymaps-And-Layer-Stack.md §3.5), so `:keys` reports it:
        # `:keys` its load summary, `:keys reload` reads it again, and
        # `:keys check` is Help: Check Key Delivery (§7.3). The menu's
        # shortcuts and the controls' tooltips follow a reload at once —
        # they are resolved from the router, never written beside it.
        case arg
        of "":
          rt.note(rt.router.loadSummary)
        of "reload":
          rt.note(if rt.editServices.reloadKeybindings.isNil:
                    "keys: this session keeps no configuration"
                  else: rt.editServices.reloadKeybindings())
        of "check":
          rt.keyCheck = startCheck()
          rt.note("keys check: press keys to see how they arrive; " &
                  "Esc ends the check")
        of "reference":
          rt.showShortcutReference(outcome)
        else:
          rt.note("keys: '" & arg & "' is not a keys verb " &
                  "(reload, check, reference)")
        rt.refreshMenuForKeymap()
      outcome.detail = rt.app.notification
      return

  # PLAT-49 part B (finding 14): THE EVENT LOG'S COLUMN VERBS — the desktop's
  # show / hide / reorder capability, over the Event Log ViewModel's column
  # model (`EventLogColumns`). `:columns` lists them; `:column-show NAME`,
  # `:column-hide NAME`, `:column-left NAME`, `:column-right NAME`.
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    if words.len > 0 and words[0] in EventLogColumnVerbs:
      rt.note(rt.runColumnVerb(words[0],
                               (if words.len > 1: words[1 .. ^1].join(" ")
                                else: "")))
      outcome.detail = rt.app.notification
      outcome.repaint = true
      return

  # PLAT-51: THE WATCH VERBS — the desktop's watch field and row controls
  # (Variable-State-Pane.md: watch expressions "add, edit, remove"):
  # `:watch EXPR`, `:unwatch EXPR`, `:watch-edit OLD -> NEW`. Outside §4.3's
  # published table, for the reason the layout verbs below give.
  block:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let sp = text.find(' ')
    let verb = if sp < 0: text else: text[0 ..< sp]
    let arg = if sp < 0: "" else: text[sp + 1 .. ^1].strip()
    if verb in WatchVerbs:
      outcome.repaint = true
      if arg.len == 0:
        rt.note(":" & verb & " needs an expression")
      elif verb == "watch":
        outcome.paneClick = (PaneClickRequest(kind: pcWatch, text: arg))
        rt.note("watching " & arg)
      elif verb == "unwatch":
        outcome.paneClick = (PaneClickRequest(kind: pcWatch, path: arg,
                                              behaviour: "remove"))
        rt.note("no longer watching " & arg)
      else:
        let at = arg.find("->")
        if at < 0:
          rt.note(":watch-edit needs OLD -> NEW")
        else:
          let old = arg[0 ..< at].strip()
          let now = arg[at + 2 .. ^1].strip()
          outcome.paneClick = (PaneClickRequest(kind: pcWatch, path: old,
                                                text: now, behaviour: "edit"))
          rt.note("watching " & now & " instead of " & old)
      outcome.detail = rt.app.notification
      return

  # PLAT-6's TWELVE LAYOUT VERBS, ROUTED HERE AND ONLY WHEN A BINDING IS
  # ENABLED. This is the line that makes a layout gesture reachable from the
  # product's own input path rather than from a test that constructs a
  # `LayoutBinding` directly, and it is what a Tier-2 case can drive through a
  # real pty.
  #
  # A SEPARATE SURFACE FROM §4.3, deliberately and structurally — see
  # `binding.LayoutVerb`: §4.3's sixteen commands are a published table
  # `app/tests/test_gdb_command_surface.nim` parses out of `CodeTracer-TUI.md`
  # and compares row by row, so a seventeenth value in that enum is a failing
  # test by construction. The routing is therefore a PREFIX on this path rather
  # than an entry in that table.
  #
  # WITH NO BINDING NOTHING CHANGES: `:move-tab` falls through to `runCommand`
  # and is reported as the unknown command it has always been, which is the
  # behaviour every existing suite asserts.
  if rt.layoutBindingEnabled():
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    if words.len > 0 and words[0] == "arrange":
      # `:arrange` opens the arrange mode, which is this front end's.
      rt.arrangeEvent(aeEnter)
      rt.note("arrange mode")
      outcome.detail = "arrange mode"
      return
    if words.len > 0 and parseLayoutVerb(words[0])[0]:
      # The pane a layout verb acts on is THE ONE `Tab` AND `Ctrl+w` MOVED TO.
      # Synchronised here rather than kept in step by convention, so `:dock
      # bottom` cannot dock a pane other than the focused one.
      let (had, focused) = rt.focus.focusedPane()
      if had:
        rt.app.layoutBinding.focus = focused
      let acted = rt.app.layoutBinding.runLayoutCommand(rt.layoutGeometry(),
                                                        line)
      let intendedFocus = rt.app.layoutBinding.focus
      outcome.detail = acted.message
      rt.note(acted.message)
      if acted.status == lasApplied:
        rt.afterLayoutCommit()
      # A layout command can take a pane off the screen (`:dock`) or put one
      # back (`:undock`), so the focus ring is re-derived from the arrangement
      # the next frame will paint rather than from the one before the command.
      rt.rebuildFocus()
      # `:focus` changes the binding's owner without changing the layout.
      # Carry that explicit request into the rebuilt ring; if a command hid
      # its pane, the ring's normal visible-pane fallback remains in place.
      discard rt.focus.focusPaneKind(intendedFocus)
      return

  # PLAT-16's FIVE EDIT VERBS, ROUTED HERE AND ONLY IN EDIT MODE.
  #
  # A SEPARATE SURFACE FROM §4.3, on exactly the argument PLAT-6's block above
  # makes and for exactly the same structural reason: §4.3's sixteen commands
  # are a published table `app/tests/test_gdb_command_surface.nim` parses out of
  # `CodeTracer-TUI.md` and compares row by row, so a seventeenth entry there is
  # a failing test by construction. `:build`, `:run`, `:cancel`, `:w` and `:e`
  # come from CodeTracer-TUI-Edit-Mode.md §5 instead, and they are a PREFIX on
  # this path.
  #
  # IN DEBUG MODE NOTHING CHANGES: they fall through to `runCommand` and are
  # reported as the unknown commands they have always been.
  if rt.app.modes.product == pmEdit:
    var text = line.strip()
    if text.startsWith(":"):
      text = text[1 .. ^1].strip()
    let words = text.splitWhitespace()
    let verb = if words.len > 0: words[0] else: ""
    let rest = if words.len > 1: text[text.find(words[1]) .. ^1] else: ""
    # Build-Output-Pane.md §3.12: `:build: <task>` and the pane's words
    # (`:build: stop|clear|history|tasks`) — the colon after the verb.
    if parseBuildVerb(text).kind in {bvkRunTask, bvkPick, bvkStop, bvkClear,
                                     bvkHistory}:
      rt.note(rt.runBuildLine(text))
      outcome.detail = rt.app.notification
      return
    case verb
    of "keymap":
      rt.chooseKeymap(rest)
      outcome.detail = rt.app.notification
      return
    of "break", "b":
      # §4.3's `:break`, in Edit mode: the same toggle `F9` makes, at the
      # caret or at the line given. A function name — which Debug mode
      # resolves against the recording — has nothing to resolve against here,
      # and is refused by name rather than guessed.
      let buf = if rt.app.editSession.isNil: nil
                else: rt.app.editSession.activeBuffer()
      if buf.isNil:
        rt.note("no file is open to place a breakpoint in")
      else:
        var line = buf.caretLine
        var ok = true
        if rest.len > 0:
          try:
            line = parseInt(rest)
          except ValueError:
            ok = false
            rt.note("`" & rest & "` is not a line number; in Edit mode " &
                    ":break takes a line of " & buf.path)
        if ok and (line < 1 or line > buf.lineCount):
          ok = false
          rt.note(buf.path & " has no line " & $line)
        if ok:
          let placed = rt.app.editSession.togglePointAt(buf.path, line)
          rt.note((if placed: "breakpoint at " else: "removed the breakpoint at ") &
                  buf.path & ":" & $line)
      outcome.detail = rt.app.notification
      return
    of "source", "so":
      # PLAT-36. A user's Vim configuration, imported on top of the Vim
      # keymap and installed for THIS SESSION. Not remembered: the stored
      # preference names a model, and an import is a model plus a file whose
      # contents may change — re-reading it silently at start-up would make
      # a key's meaning depend on a file the user did not name that day.
      # The status line carries §6.3's count and the first untranslated line.
      if rest.len == 0:
        rt.note(":source needs a file, e.g. ':source ~/.vimrc'")
      elif rt.editServices.readConfig.isNil:
        rt.note(":source has no reader in this session")
      else:
        let read = rt.editServices.readConfig(rest)
        if not read.ok:
          rt.note(read.message)
        else:
          let sourced = sourceVimConfig(rest, read.text)
          if rt.app.editSession.isNil:
            rt.app.editSession = rt.newEditSessionHere(bkVim)
          rt.app.editSession.installImported(sourced.imported)
          rt.router.switchBase(bkVim, ksCommand)
          rt.router.importedEditor = sourced.imported.keymap
          rt.router.hasImported = true
          # The vimrc's applied options (`tabstop`, `expandtab`, `scrolloff`,
          # `number`, `relativenumber`) onto the editor settings, for this
          # session only: nothing is written to the configuration file.
          var applied: seq[EditorSetOutcome]
          for (word, value) in sourced.settingItems:
            applied.add rt.app.editorSettings.applySetWord(word, value)
          if applied.len > 0:
            discard rt.editorSettingsChanged(applied, persist = false)
          rt.note(sourcedSummary(sourced))
      outcome.detail = rt.app.notification
      return
    of "w", "write":
      rt.writeBuffers(":w")
      outcome.detail = rt.app.notification
      return
    of "e!", "edit!":
      # PLAT-29. Vim's `:e!`: reload the open file from disk. The read is a
      # producer — see `file_io_producer` — so a reload the user typed past
      # while it was in flight is discarded and SAID so, never installed
      # over the typing; one that lands on an unmoved buffer replaces its text
      # through the editing core, where it can be undone.
      let buf = if rt.app.editSession.isNil: nil
                else: rt.app.editSession.activeBuffer()
      if buf.isNil:
        rt.note(":e! needs an open file")
      elif buf.readOnly:
        rt.note(VirtualDocumentReadOnlyReason)
      else:
        rt.note("reloading " & buf.path & "…")
        rt.runFileJob(fileJobFor(fjRead, buf.doc, buf.path, buf.serial))
      outcome.detail = rt.app.notification
      return
    of "e", "edit":
      if rest.len == 0:
        rt.note(":e needs a project-relative path")
      elif rt.editServices.readFile.isNil:
        rt.note(":e has no reader in this session")
      else:
        let opened = rt.editServices.readFile(rest)
        if opened.ok:
          if rt.app.editSession.isNil:
            rt.app.editSession = rt.newEditSessionHere(rt.keymapModel)
          discard rt.app.editSession.openFile(
            rest, opened.text, max(1, rt.sourcePaneRows()))
          rt.app.fileTree.openPath = rest
          rt.note("editing " & rest)
        else:
          rt.note(opened.message)
      outcome.detail = rt.app.notification
      return
    of "build", "run":
      if verb == "build" and parseBuildVerb(text).kind != bvkRunCommand:
        # Build-Output-Pane.md §3.12: `:build` runs the default task.
        rt.note(rt.runBuildLine(text))
      elif rest.len == 0:
        rt.note(":" & verb & " needs a command, e.g. ':" & verb &
                " just build'")
      elif rt.editServices.startBuild.isNil:
        rt.note(":" & verb & " has no runner in this session")
      elif not rt.app.build.isNil and rt.app.build.verdict == bvRunning:
        # ONE AT A TIME, and refused rather than queued: two compilers writing
        # into one pane produce interleaved output that belongs to neither, and
        # the verdict would be whichever finished last.
        rt.note("a " & $rt.app.build.kind & " is already running; :cancel it" &
                " first")
      else:
        let kind = if verb == "build": bkBuild else: bkRun
        let started = rt.editServices.startBuild(kind, rest)
        rt.note(started.message)
      outcome.detail = rt.app.notification
      return
    of "cancel":
      if rt.app.build.isNil or rt.app.build.verdict != bvRunning:
        rt.note("nothing is running")
      else:
        # THE FLAG, NOT A KILL. `app/` does not own the process; the host's
        # poll loop reads this on its next tick and terminates it, which is
        # what keeps the cancellation inside the same loop that reads the
        # keyboard. See `host/build_runner.pollBuild`.
        rt.app.build.requestCancel()
        rt.note("cancelling " & $rt.app.build.kind & " …")
      outcome.detail = rt.app.notification
      return
    else:
      discard

  if unknownFallsThrough and parseCommand(line).status == csUnknown:
    return false

  # PLAT-50: "Add tracepoint" on an editor line chose WHERE the next
  # `:tracepoint` goes (the desktop's tracepoint editor opens on that line);
  # any other command forgets it.
  var context = rt.context
  if rt.app.tracepointAt.path.len > 0:
    let verb = line.strip().strip(chars = {':'}).splitWhitespace()
    if verb.len > 0 and verb[0] == "tracepoint":
      context.file = rt.app.tracepointAt.path
      context.line = rt.app.tracepointAt.line
    rt.app.tracepointAt = ("", 0)
  # A COMMAND THAT MOVES (`:next`, `:goto 900`) is a move in flight too.
  if not rt.moveStarting.isNil:
    let parsed = parseCommand(line)
    if parsed.status == csOk:
      let (bound, action) = keyActionFor(parsed.kind)
      if bound and movesTheDebugger(action):
        rt.moveStarting(action)
  let ran = runCommand(rt.dispatcher, context, line)
  outcome.detail = ran.message
  var text = describeOutcome(ran)
  if text.len == 0:
    text = ran.message
  for extra in ran.lines:
    text.add "  |  " & extra
  rt.note(text)
  # THE ACTION THE COMMAND RESOLVED TO IS CARRIED OUT, so `handleToken` can
  # route it exactly as it routes the same action arriving as a KEY.
  #
  # CTUI-14 found the defect this closes, and `tests/real_terminal/
  # test_real_pty_lifecycle.nim` is what found it: §4.3 publishes `quit` (alias
  # `q`), `interpreter.dispatchAction` answered `drDone` for it, the status bar
  # said `quit` — and the session carried on, because ENDING THE LOOP IS NOT
  # SOMETHING THE DISPATCHER CAN DO. `kaQuit` is a local action; the loop that
  # stops is `main.nim`'s, and only `applyLocalAction` reaches it. The key path
  # (`q`, `Ctrl+c`) always went through there and always worked, which is why a
  # published command was broken behind two working keys.
  outcome.action = ran.dispatch.action
  # ONLY A NAVIGATION IS PUMPED. This said `drDone` alone until 2026-09-23,
  # which was harmless while every command that answered `drDone` moved the
  # debugger; `:break` answering `drDone` (its service is now wired) would have
  # blocked the loop on a `stopped` event no engine sends — see
  # `movesTheDebugger` on why that is a hang rather than a wrong screen.
  if ran.dispatch.status == drDone:
    outcome.awaitsMove = movesTheDebugger(outcome.action)
    outcome.refreshesSession = changesSessionState(outcome.action)
    # PLAT-50: an origin query is not a move (`awaitsOrigin`).
    if outcome.action == kaValueOrigin and
       ran.message.startsWith(OriginPendingText):
      outcome.awaitsMove = false
      outcome.awaitsOrigin = true
      outcome.originRetry = line

proc runPromptLine(rt: TuiRuntime; line: string;
                   outcome: var RuntimeOutcome) =
  ## A committed prompt line.
  ##
  ## Search prompts do not reach the interpreter: `/pattern` is not a §4.3
  ## command, and handing it to `parseCommand` would report "unknown command
  ## pattern" for a perfectly good search. It is reported as an unbuilt seam
  ## instead, by name — CTUI-10 built the incremental search MODEL
  ## (`app/views/search.nim`) and no pane in the shell binds it yet.
  if rt.prompt.kind != pkCommand:
    # PLAT-70 Part C: the field committed is the session accepted (the
    # prompt itself already closed).
    let buf = rt.editorBuffer()
    if not buf.isNil and rt.app.find.open:
      let reveal = rt.app.find.accept(buf.doc)
      rt.revealFind(buf, reveal, outcome)
    return
  discard rt.runCommandLine(line, outcome)

const CallTraceWheelRows* = 3
  ## Rows one wheel notch scrolls the call trace — the common terminal
  ## default (xterm, VTE and tmux all scroll three lines a notch).

proc callTraceTreeKey(rt: TuiRuntime; operation: string;
                      outcome: var RuntimeOutcome): bool =
  ## The focused call trace's tree operations. This pane has no row cursor of
  ## its own, so they act on the current call, the row `list.copy` reads too.
  ## Answers whether `operation` was the pane's.
  let (had, focused) = rt.focus.focusedPane()
  if not had or focused != paneCalltrace:
    return false
  outcome.repaint = true
  let (ok, row) = rt.app.callTrace.rowAt(rt.app.callTrace.currentTraceIndex)
  if not ok:
    rt.note("the call trace shows no current call")
    return true
  let toggle = row.callOf.toggle
  let applies =
    case operation
    of "list.expand": toggle == crtCollapsed
    of "list.collapse": toggle == crtExpanded
    else: toggle != crtLeaf
  if applies:
    outcome.togglesCall = true
    outcome.callIndex = row.index
  true

proc scrollCallTrace(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-47: scroll the call trace by `delta` rows (down is positive), from
  ## where it is drawn now, and stop following the current call. The host
  ## loads the section the pane then shows (`RuntimeOutcome.pagesCallTrace`),
  ## as the desktop's calltrace pane loads a section when it is scrolled.
  let body = max(1, rt.paneBodyRows(paneCalltrace))
  let m = rt.app.callTrace
  let top = m.clampTop(m.visibleTop(body) + delta, body)
  rt.app.callTrace.scrollTop = top
  rt.app.callTraceAtEnd = false
  rt.app.callTrace.follow = false
  rt.app.callTraceScrolled = true
  outcome.pagesCallTrace = true
  outcome.repaint = true
  rt.note("call trace " & $(top + 1) & "-" & $min(m.total, top + body) &
          " of " & $m.total)

const GestureInteractions = {ikDraggingTab, ikResizingSplit}
  ## A drag or a resize: gestures whose progress the status line narrates.
const MouseNoteStatuses* = {lasRefused, lasBadArgument, lasUnknownCommand}
  ## PLAT-49 part B: the outcomes of a MOUSE gesture the status line reports —
  ## the ones whose result is not on the screen. A click, a drag, a drop, a
  ## resize or a reveal that worked is visible and says nothing.

# ---------------------------------------------------------------------------
# PLAT-50: CLICKS IN PANES — the desktop's click behaviours
# (`headless_app/pane_clicks.ClickInventory`)
# ---------------------------------------------------------------------------

proc applyLocalAction(rt: TuiRuntime; action: KeyAction;
                      outcome: var RuntimeOutcome): bool
  ## Forward-declared for the tab menu's "Maximise container".

proc shellScreenOf*(rt: TuiRuntime): ShellScreen
  ## FORWARD-DECLARED for the top bar's and the panes' hit-testing, which
  ## read the cells the next frame is painted with; defined with the other
  ## screen readers.

proc paneUnderStrip(geometry: LayoutGeometry; idx: int): CellArea =
  ## The rectangle a pane's painter is handed (`shell.paintPane`'s `under`):
  ## from its strip's row, its box's width and height. Its first row is the
  ## painter's heading, which the strip covers; its content starts below.
  let region = geometry.projection.regions[idx]
  let frame = paneFrame(region.area, geometry.body)
  CellArea(col: region.area.col, row: region.area.row,
           width: frame.box.width, height: frame.box.height)

proc openContextMenu(rt: TuiRuntime; menu: ContextMenuModel; row, col: int;
                     outcome: var RuntimeOutcome) =
  ## A right-click's menu, at the cell pressed.
  rt.app.contextMenu.openAt(menu, row, col)
  rt.app.menu.close()
  outcome.repaint = true

proc toggleOverflowMenu(rt: TuiRuntime; lay: TopBarLayout;
                        outcome: var RuntimeOutcome) =
  ## CTF-M3 4e: the caption strip's `+N` menu (`session_tabs.overflowMenuOf`,
  ## the tabs the chip hides), opened as the context menu, so its keys and
  ## presses are the menu's; under the chip (or the active tab, when the chip
  ## gave way to it), its right edge on the chip's, as the window hosts hang
  ## it. Pressed again, it closes.
  if rt.app.contextMenu.open and
     rt.app.contextMenu.menu.kind == cmkSessionTabsOverflow:
    rt.app.contextMenu.close()
    outcome.repaint = true
    return
  let (row, right) = lay.overflowMenuAnchor
  if right < 0 or lay.hiddenTabs.len == 0: return
  # The strip's own tabs, the editor tab included, as the press handling
  # reads them, so the entries are the tabs `lay.hiddenTabs` counts.
  let menu = overflowMenuOf(rt.app.shell.stripTabsOf(rt.app.welcomeTabs,
                                                     rt.app.editorTabTitle),
                            lay.hiddenTabs)
  var probe: ContextMenuState
  probe.openAt(menu, row, 0)
  let w = contextMenuArea(probe, rt.width, rt.height).width
  rt.openContextMenu(menu, row, max(0, right - w), outcome)

proc requestClick(outcome: var RuntimeOutcome; request: PaneClickRequest) =
  outcome.paneClick = request
  outcome.repaint = true

# ---------------------------------------------------------------------------
# PLAT-52: the Terminal Output pane — K32 and its scrubbers
# ---------------------------------------------------------------------------

const TerminalWheelRows* = 3

proc terminalOutputArea(rt: TuiRuntime; geometry: LayoutGeometry): CellArea =
  ## The rectangle the Terminal Output pane is painted into (its strip row
  ## first), or an empty one when it is not on the screen.
  for i, region in geometry.projection.regions:
    if region.pane == paneTerminalOutput:
      return paneUnderStrip(geometry, i)
  CellArea()

proc terminalOutputRows*(rt: TuiRuntime): int =
  ## How many lines the Terminal Output's line view shows on the current
  ## screen — what its viewport reports (Viewport-Driven-Loading Q3); 0 when
  ## the pane is not on the screen.
  let area = rt.terminalOutputArea(rt.paintedGeometry())
  if area.width <= 0:
    return 0
  terminalPaneGeometry(rt.app.terminalOutput, area).contentRows

proc terminalWriteJump(rt: TuiRuntime; write: int;
                       outcome: var RuntimeOutcome): bool =
  ## Go to the moment write `write` was produced: the host's `ct/event-jump`
  ## (`pcEventJump`), the desktop's fragment click (K32).
  let m = rt.app.terminalOutput
  var ev: TerminalOutputEvent
  if not m.screen.isNil and write >= 0 and write < m.screen.writes.len:
    ev = m.screen.writes[write]
  elif not m.writeOf.isNil:
    # The line view's writes are not loaded: the held lines name them.
    ev = m.writeOf(write)
    if ev.eventIndex < 0:
      return false
  else:
    return false
  outcome.requestClick(PaneClickRequest(
    kind: pcEventJump, index: ev.logIndex, tick: ev.rrTicks, path: ev.path,
    line: ev.line))
  true

proc scrollTerminalOutput(rt: TuiRuntime; delta: int;
                          outcome: var RuntimeOutcome) =
  ## Scroll the line view by `delta` rows (wheel, keys), leaving follow.
  let area = rt.terminalOutputArea(rt.paintedGeometry())
  let geo = terminalPaneGeometry(rt.app.terminalOutput, area)
  let rows = max(1, geo.contentRows)
  let m = rt.app.terminalOutput
  let top = max(0, min(max(0, m.lineCount - rows), m.visibleTop(rows) + delta))
  rt.app.terminalOutput.scrollTop = top
  rt.app.terminalOutput.follow = false
  rt.app.terminalOutput.ensureShown(rows)
  outcome.repaint = true

proc scrubTerminalScreen(rt: TuiRuntime; area: CellArea; col: int;
                         outcome: var RuntimeOutcome) =
  ## The screen's built-in scrubber held at column `col`. REAL-TIME (the
  ## user, 2026-10-06; Terminal-Output-Pane.md §3): the debugger moves to the
  ## write under the pointer as it is dragged — one jump per write crossed —
  ## and the screen shows that write while the move is made.
  let m = rt.app.terminalOutput
  if m.screen.isNil:
    return
  let geo = terminalPaneGeometry(m, area)
  let f = fractionAt(col - geo.screenTrackCol, geo.screenTrackWidth)
  let w = writeAtFraction(m.screen.writeCount, f)
  if w < 0:
    return
  rt.app.terminalOutput.shownWrite = w
  rt.app.terminalOutput.previewing = true
  if w != m.scrubSent:
    rt.app.terminalOutput.scrubSent = w
    discard rt.terminalWriteJump(w, outcome)
  outcome.repaint = true

proc endTerminalScrub(rt: TuiRuntime) =
  rt.app.terminalOutput.previewing = false
  rt.app.terminalOutput.scrubSent = -1

proc pointerCellX(event: MouseEvent; fallback = -1.0): float =
  ## PLAT-70: the pointer's column in fractional cells when the terminal
  ## reports pixels (SGR-pixel, DECSET 1016), else `fallback`.
  if event.pixel: event.px / mouseMetrics().cellW else: fallback

proc pressElement(rt: TuiRuntime; event: MouseEvent; pane: PaneKind;
                  kind: ElementKind; operation: string; target: ContextTarget;
                  outcome: var RuntimeOutcome; scope = ""): bool
  ## A press on an element, through the router: defined beside `runPointer`.

proc routeTerminalOutputClick(rt: TuiRuntime; area: CellArea;
                              event: MouseEvent;
                              outcome: var RuntimeOutcome): bool =
  ## A press in the Terminal Output pane: the toggle, a fragment (K32), the
  ## line view's scrubber, the screen's scrubber. The desktop has no menu on
  ## the pane, so a right press is not taken.
  if event.button != mbLeft or not rt.app.terminalOutput.loaded:
    return false
  let hit = rt.app.terminalOutput.terminalOutputHitAt(
    area, event.row, event.col, event.pointerCellX)
  case hit.kind
  of thNone, thScreen:
    return false
  of thCorner:
    # PLAT-70 (HO-7): the cell between the two tracks belongs to neither.
    discard
  of thHBarTrack, thHBarThumb, thLineTrack, thLineThumb:
    # PLAT-70 Part H: the line view's two scrollbars are every bar's
    # (`routeScrollbars` took the press before the pane saw it).
    discard
  of thViewLines:
    outcome.requestClick(PaneClickRequest(kind: pcTerminalView,
                                          text: $tvLines))
  of thViewScreen:
    outcome.requestClick(PaneClickRequest(kind: pcTerminalView,
                                          text: $tvScreen))
  of thFragment:
    return rt.pressElement(event, paneTerminalOutput, ekRow, "",
                           ContextTarget(pane: paneTerminalOutput,
                                         index: int64(hit.eventIndex)), outcome)
  of thScreenTrack:
    rt.app.terminalDrag = tdScreen
    rt.app.terminalOutput.scrubSent = -1
    rt.scrubTerminalScreen(area, event.col, outcome)
  true

proc routeTerminalDrag(rt: TuiRuntime; event: MouseEvent;
                       outcome: var RuntimeOutcome): bool =
  ## A press held on one of the pane's scrubbers owns the pointer until it is
  ## released: the line view's thumb follows it (the view, never the
  ## debugger); the screen's scrubber moves the debugger LIVE to the write
  ## under it (§3, real-time), and the release ends the drag there.
  if rt.app.terminalDrag == tdNone:
    return false
  let kind = rt.app.terminalDrag
  if event.kind == mekPress:
    rt.app.terminalDrag = tdNone
    if kind == tdScreen:
      rt.endTerminalScrub()
    return false
  let area = rt.terminalOutputArea(rt.paintedGeometry())
  if event.kind == mekMotion:
    case kind
    of tdScreen: rt.scrubTerminalScreen(area, event.col, outcome)
    of tdNone: discard
    return true
  # The release: the screen's drag ends on the write under the pointer.
  rt.app.terminalDrag = tdNone
  if kind == tdScreen:
    rt.scrubTerminalScreen(area, event.col, outcome)
    rt.endTerminalScrub()
  outcome.repaint = true
  true

proc scrubFrameViewer(rt: TuiRuntime; col: int; behaviour: string;
                      outcome: var RuntimeOutcome) =
  ## The frame viewer's scrubber at column `col`: the pane shows the frame
  ## under the pointer at once, and the host is asked for it — once per
  ## frame crossed while held, and once more where it is released.
  let geometry = rt.layoutGeometry()
  let area = frameViewerOverlayArea(geometry.body)
  let f = rt.app.frameViewer.frameAtColumn(area, col)
  if f < 0:
    return
  let moved = f != rt.app.frameViewer.frameIndex
  rt.app.frameViewer.frameIndex = f
  if moved or behaviour == "release":
    outcome.requestClick(PaneClickRequest(kind: pcFrameSeek, index: f,
                                          behaviour: behaviour))
  outcome.repaint = true

proc routeFrameViewerMouse(rt: TuiRuntime; event: MouseEvent;
                           outcome: var RuntimeOutcome): bool =
  ## PLAT-51 (CodeTracer-TUI-Graphics.md §4): the open frame viewer's OWN
  ## scrubber, along its bottom row. A press on it jumps there and holds
  ## the scrubber; motion while held follows the pointer; the release
  ## settles on the frame under it.
  if not rt.app.frameViewer.open:
    return false
  if rt.app.frameViewer.scrubbing:
    case event.kind
    of mekMotion:
      rt.scrubFrameViewer(event.col, "drag", outcome)
    of mekRelease:
      rt.app.frameViewer.scrubbing = false
      rt.scrubFrameViewer(event.col, "release", outcome)
    else:
      rt.app.frameViewer.scrubbing = false
      return false
    return true
  if event.kind != mekPress or event.button != mbLeft:
    return false
  let area = frameViewerOverlayArea(rt.layoutGeometry().body)
  let row = rt.app.frameViewer.frameScrubberRow(area)
  if row < 0 or event.row != row or event.col < area.col or
     event.col >= area.col + area.width:
    return false
  rt.app.frameViewer.scrubbing = true
  rt.scrubFrameViewer(event.col, "drag", outcome)
  true

proc terminalOutputFocused(rt: TuiRuntime): bool =
  ## The Terminal Output pane holds the focus and has a recording's output.
  let (had, focused) = rt.focus.focusedPane()
  had and focused == paneTerminalOutput and rt.app.terminalOutput.loaded

proc toggleTerminalView(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `terminal-output.toggle-view`: lines / screen.
  let m = rt.app.terminalOutput
  outcome.requestClick(PaneClickRequest(
    kind: pcTerminalView,
    text: (if m.view == tvScreen: $tvLines else: $tvScreen)))

proc stepTerminalWrite(rt: TuiRuntime; delta: int;
                       outcome: var RuntimeOutcome) =
  ## `view.scroll-left` / `-right` in the SCREEN view step a write back /
  ## forward (Terminal-Output-Pane.md §3's step-by-write keys, the desktop's
  ## screen keys). In the LINE view those operations scroll it sideways
  ## (Horizontal-Overflow.md §4.4).
  let m = rt.app.terminalOutput
  let n = if m.screen.isNil: 0 else: m.screen.writeCount
  let at = m.shownWrite
  let target = if at < 0 and delta > 0: 0 else: at + delta
  if n == 0 or target < 0 or target >= n:
    rt.note(if delta < 0: "no earlier write" else: "no later write")
    outcome.repaint = true
    return
  discard rt.terminalWriteJump(target, outcome)

proc showContent(rt: TuiRuntime; title, text: string; diff = false;
                 outcome: var RuntimeOutcome) =
  ## A text over the body (`views/context_menu.ContentOverlay`).
  rt.app.content = ContentOverlay(open: true, title: title, text: text,
                                  diff: diff)
  outcome.repaint = true

proc copyToClipboard(rt: TuiRuntime; text, what: string) =
  ## PLAT-50: hand `text` to the terminal's clipboard (OSC 52, written by the
  ## next frame) and say what was copied, as the desktop's copy does.
  rt.app.clipboard = text
  rt.app.pasteBuffer = text
  # PLAT-71 (Terminal-Adaptation §8): where the profile found no way to the
  # system clipboard — no identity that takes OSC 52, no tmux passing it
  # on — the copy is said to be CodeTracer's own, and where to look.
  if rt.caps.clipboard == ClipboardInAppOnly:
    rt.note("copied " & what & " " & InAppOnlyCopyNote)
  else:
    rt.note("copied " & what)

proc terminalInfoBody*(rt: TuiRuntime): seq[StyledRow] =
  ## What `:terminal-info` shows under its live lines: the report
  ## (`terminal_report.profileReport`, the one renderer `--capabilities`
  ## and `ct doctor terminal` share) and the glyph test card.
  for line in profileReport(rt.caps):
    result.add @[StyledSpan(text: line)]
  result.add @[StyledSpan(text: "")]
  result.add glyphTestCard(rt.caps)

proc runOperation(rt: TuiRuntime; res: EditingResolution; nowMs: int64;
                  outcome: var RuntimeOutcome)
proc probeKey*(rt: TuiRuntime; name: string): EditingResolution

proc overlayTakes(rt: TuiRuntime; name, table: string; nowMs: int64;
                  outcome: var RuntimeOutcome): bool =
  ## `name` resolved here to an operation of the open overlay's `table`: it is
  ## run, and the key is the overlay's. Anything else is left to the caller,
  ## who knows whether the overlay owns every key.
  let res = rt.probeKey(name)
  if res.kind != erOperation or tableOfOperation(res.operation) != table:
    return false
  rt.runOperation(res, nowMs, outcome)
  true

proc handleTerminalInfoToken(rt: TuiRuntime; token: string; nowMs: int64;
                             outcome: var RuntimeOutcome) =
  ## Every token while `:terminal-info` is open is its own: a key is shown
  ## decoded (the interactive half of the report), a pointer report is shown
  ## as the cell it is over, and the view's few keys act.
  outcome.repaint = true
  let (isMouse, event) = decodeMouse(token)
  if isMouse:
    rt.terminalInfo.pointer = "cell " & $event.col & "," & $event.row &
      (if event.kind == mekPress: " pressed " & $event.button else: "")
    return
  let name = rt.keyOf(token)
  rt.terminalInfo.lastKey = name
  discard rt.overlayTakes(name, TerminalInfoTable, nowMs, outcome)

proc eventLogScreenIn(model: EventLogModel; area: CellArea): EventLogScreen =
  ## The screen the log's painter produces in `area`, re-run on a scratch
  ## grid so a hit test reads what the paint placed where.
  var g = newStyledGrid(area.col + area.width, area.row + area.height)
  paintEventLog(g, area, model)

proc eventRowAt(model: EventLogModel; area: CellArea;
                row: int): (bool, event_log.EventLogRow, EventLogScreen) =
  ## The row painted on `row` when the log is painted into `area`, and that
  ## screen (its header, for a header press).
  let screen = eventLogScreenIn(model, area)
  let (ok, hit) = screen.eventRowAtScreen(row)
  (ok, hit, screen)

proc paneAt(geometry: LayoutGeometry; row, col: int):
    tuple[found: bool, region: PaneRegion, under: CellArea] =
  ## The pane painted at `(row, col)` and the rectangle its painter was
  ## handed: a pane of the tiled arrangement, or — PLAT-57 — a docked pane
  ## shown open in its band or revealed over the body, which `shell` paints
  ## through the same `paintPane` (so its box is its whole area).
  # The revealed overlay is painted OVER the arrangement, so it is asked
  # first.
  if geometry.revealing and geometry.reveal.contains(row, col):
    if geometry.revealContributed.len > 0:
      return   # an extension's pane: no built-in pane is painted here
    return (true, PaneRegion(pane: geometry.revealPane, area: geometry.reveal,
                             activeTab: -1),
            geometry.reveal)
  let idx = geometry.regionIndexAt(row, col)
  if idx >= 0:
    return (true, geometry.projection.regions[idx],
            paneUnderStrip(geometry, idx))
  if not geometry.openDock.isEmptyArea and geometry.openDock.contains(row, col) and
     geometry.openDockContributed.len == 0:
    return (true, PaneRegion(pane: geometry.openDockPane,
                             area: geometry.openDock, activeTab: -1),
            geometry.openDock)

proc paneAreaOf*(rt: TuiRuntime; kind: PaneKind): CellArea =
  ## The rectangle pane `kind` is painted into (its strip row first), or an
  ## empty one when it is not on the screen — PLAT-57: a docked pane shown
  ## open or revealed included; a maximized pane's (`paintedGeometry`).
  let geometry = rt.paintedGeometry()
  for i, region in geometry.projection.regions:
    if region.pane == kind:
      return paneUnderStrip(geometry, i)
  if geometry.revealing and geometry.revealContributed.len == 0 and
     geometry.revealPane == kind:
    return geometry.reveal
  if not geometry.openDock.isEmptyArea and
     geometry.openDockContributed.len == 0 and geometry.openDockPane == kind:
    return geometry.openDock
  CellArea()

# ---------------------------------------------------------------------------
# PLAT-70: the text panes' horizontal views (Horizontal-Overflow.md §4) — the
# editor (both modes), the Terminal Output line view and Build Output. The
# model is `codetracer_embed.horizontal_scroll` (and the editor's
# `editing_core.followView`); this section only finds where each pane is
# painted, feeds it its width, and routes the wheel, the bar and the keys.
# ---------------------------------------------------------------------------

proc paintedAreaOf*(rt: TuiRuntime; kind: PaneKind): CellArea =
  ## The rectangle pane `kind`'s painter is handed this frame (its strip row
  ## first): the maximized pane's under `z`, else `paneAreaOf`'s (a tiled
  ## pane, or a docked one shown open or revealed).
  if rt.shownZoom.active or rt.hostingPane:
    let body = bodyArea(rt.width, rt.height, rt.topRows)
    let projection = projectLayout(
      rt.zoomedTreeOf(rt.app.shellModel(rt.width, rt.height).layout), body)
    for region in projection.regions:
      if region.pane == kind:
        let frame = paneFrame(region.area, body)
        return CellArea(col: region.area.col, row: region.area.row,
                        width: frame.box.width, height: frame.box.height)
    return CellArea()
  rt.paneAreaOf(kind)

func sameRecordedPath*(a, b: string): bool =
  ## PLAT-60: one recorded file, however the engine and the editor spell it
  ## (the listing's rule, `low_level_code_vm.sameSourcePath`).
  sameSourcePath(a, b)

proc editorPaneModel(rt: TuiRuntime; model: var ShellModel; follow: bool) =
  ## The editor's part of a frame's model: PLAT-68's Debug-mode document (its
  ## selection over the recording's source while read-only; the Edit pane
  ## once writable) and PLAT-70's horizontal view — the content width and the
  ## pane's code width brought up to date and, when `follow`, the caret
  ## followed (§4.5) — before the frame is painted from it.
  # PLAT-60: the Low Level Code listing's cross-reference back to the source —
  # the line its selected instruction came from — while the pane is shown.
  model.extensionsVM = rt.extensionsVM
  let ll = rt.app.lowLevel
  if ll.loaded and ll.crossRefLine > 0 and
     rt.paneAreaOf(paneLowLevelCode).width > 0 and
     sameRecordedPath(ll.crossRefPath, model.source.path):
    model.source.crossRefLine = ll.crossRefLine
  # Soft word wrap: the shown file's mode on both panes' models.
  rt.wrapSourceModel(model.source)
  if rt.app.modes.product == pmDebug and not rt.app.editSession.isNil:
    let at = rt.app.editSession.indexOfPath(rt.app.source.path)
    if at >= 0:
      let buf = rt.app.editSession.buffers[at]
      if buf.doc.isReadOnly:
        model.source.selected = selectedCells(buf)
        model.source.extraCarets = buf.doc.secondaryCarets
      else:
        model.editorWritable = true
        model.edit = editPaneModelFor(rt.app.editSession, buf)
        model.edit.hintLine = rt.app.editorPointer.hintLine
        model.edit.extraCarets = buf.doc.secondaryCarets
  let buf = rt.editorBuffer()
  if buf.isNil:
    return
  let editShown = model.product == pmEdit or model.editorWritable
  if not editShown and model.source.path != buf.path:
    return
  let area = rt.paintedAreaOf(paneEditor)
  if editShown:
    rt.wrapEditModel(model.edit, buf)
  # Soft word wrap: the document's display motions and paging move over the
  # rows the pane draws (`wrapSettingsFor`), and 0 columns while it does not
  # wrap. The Edit pane's window then starts where its row plan starts, so
  # the caret's row stays on screen as it moves (by display rows).
  block:
    let wrapCols =
      if area.width <= 0: 0
      elif editShown: model.edit.editWrapColumns(area)
      else: wrapColumnsFor(model.source.wrapMode,
                           model.source.sourceCodeWidth(area),
                           model.source.wrapColumn)
    if wrapCols != buf.doc.settings.wrapColumn:
      buf.doc.settings =
        if wrapCols > 0: wrapSettingsFor(wrapCols, buf.doc.settings.policy)
        else: WrapSettings(wrapColumn: 0, policy: buf.doc.settings.policy)
    if editShown and wrapCols > 0:
      let plan = model.edit.editRowPlan(area)
      if plan.len > 0 and plan[0].line > 0 and plan[0].line != buf.viewportTop:
        buf.viewportTop = plan[0].line
        model.edit.viewportTop = plan[0].line
  # M73: the read-only pane's code columns are the painter's own
  # (`sourceCodeWidth`), one fewer while its vertical bar is shown — so the
  # view is measured against the cells the code is really drawn in.
  var probe = model.source
  probe.hview = buf.hview
  let cols = if area.width <= 0: buf.hview.viewportCols
             elif editShown: max(0, area.width - paneGutterWidth(model.edit))
             else: probe.sourceCodeWidth(area)
  if follow:
    # The first frame that knows the pane's width follows the caret where
    # it already is; after that only a caret move does (§4.5).
    if buf.hview.viewportCols == 0 and cols > 0:
      buf.follow.armed = false
    # #879: for the source pane, extend the scroll range to cover inline
    # annotations — they sit after the source text in content space and the
    # bar must reach them.
    let annotMinCols = if editShown: 0 else: model.source.maxAnnotationContentCols
    discard buf.doc.followView(buf.hview, buf.follow, cols, annotMinCols)
  let markers = not rt.app.overflowMarkersOff
  # PLAT-70 Part C (Find-And-Incremental-Search.md §3.3 step 4): the find
  # session's highlights on the lines this frame draws, from the shared
  # session — the editor's own surface, not an overlay.
  let rows = max(1, area.height)
  let first = if editShown: max(1, buf.viewportTop)
              else: max(1, rt.app.source.viewportTop)
  var marks: seq[tuple[line, fromColumn, toColumn: int; current: bool]] = @[]
  for m in rt.app.find.marksInWindow(buf.doc, first, rows):
    marks.add (m.line, m.fromColumn, m.toColumn, m.current)
  if editShown:
    model.edit.hview = buf.hview
    model.edit.caretViewColumn = buf.doc.caretViewColumn
    model.edit.overflowMarkers = markers
    model.edit.selected = selectedCells(buf)
    model.edit.hintLine = rt.app.editorPointer.hintLine
    model.edit.extraCarets = buf.doc.secondaryCarets
    model.edit.findMarks = marks
  else:
    model.source.hview = buf.hview
    model.source.caretViewColumn = buf.doc.caretViewColumn
    model.source.overflowMarkers = markers
    model.source.findMarks = marks
    # The shown document's columns and the editor's display options
    # (`editor_display`), as the Edit pane takes them (`editPaneModelFor`).
    let es = rt.app.editorSettings
    model.source.policy = buf.doc.viewPolicy
    model.source.lineNumbers = es.lineNumbers
    model.source.renderWhitespace = es.renderWhitespace
    model.source.bracketCells = buf.doc.bracketCellsOf(es.matchBrackets)
    model.source.occurrences = buf.doc.occurrenceCellsOf(
      es.occurrencesHighlight, first, rows)

proc syncOutputViews(rt: TuiRuntime) =
  ## The output panes' widths, before a frame: Build Output's content (the
  ## widest line measured so far of this build) and both panes' text widths
  ## where they are painted. A pane not on the screen keeps its last width.
  rt.app.buildView.measureContent(rt.app.currentBuildPane())
  let b = rt.paintedAreaOf(paneBuildOutput)
  if b.width > 0:
    rt.app.buildView.hview.setViewport(b.width)
  let t = rt.paintedAreaOf(paneTerminalOutput)
  if t.width > 0:
    let geo = terminalPaneGeometry(rt.app.terminalOutput, t)
    rt.app.terminalOutput.hview.setViewport(geo.textWidth)

const TableViewPanes = {paneEventLog, paneCalltrace, paneState}
  ## PLAT-70 Part I (Horizontal-Overflow.md §5.5): the table panes, whose
  ## columns scroll sideways when their floors do not fit.

proc tableViewOf(rt: TuiRuntime; pane: PaneKind):
    tuple[shown: bool; row, left, cols: int; view: HorizontalView] =
  ## A table pane's horizontal view this frame, settled over its fit, and
  ## where its bar is — the painters' own geometry functions, so the wheel,
  ## the bar and the drawing read one decision.
  let area = rt.paintedAreaOf(pane)
  if area.width <= 0 or area.height <= 0:
    return
  case pane
  of paneEventLog:
    if not rt.app.eventLog.hasContent: return
    let geo = rt.app.eventLog.eventLogGeometry(area)
    (geo.barRow >= 0, geo.barRow, area.col, geo.width, geo.view)
  of paneCalltrace:
    if rt.app.callTrace.isEmpty: return
    let geo = rt.app.callTrace.callTraceGeometry(area)
    (geo.barRow >= 0, geo.barRow, area.col, geo.rowWidth, geo.view)
  of paneState:
    if rt.app.variables.isEmpty: return
    let geo = rt.app.variables.variablesGeometry(area)
    (geo.barRow >= 0, geo.barRow, area.col, geo.width, geo.view)
  else: (false, -1, 0, 0, HorizontalView())

proc storeTableView(rt: TuiRuntime; pane: PaneKind; v: HorizontalView) =
  case pane
  of paneEventLog: rt.app.eventLog.hview = v
  of paneCalltrace: rt.app.callTrace.hview = v
  of paneState: rt.app.variables.hview = v
  else: discard

proc syncTableViews(rt: TuiRuntime) =
  ## PLAT-70 Part I: each table pane's view settled over this frame's fit
  ## before the frame is painted — so a pane widened until its columns fit
  ## comes back at column 0, and is there when its bar next appears (§4.1).
  for pane in TableViewPanes:
    let area = rt.paintedAreaOf(pane)
    if area.width <= 0:
      continue
    let t = rt.tableViewOf(pane)
    if t.cols > 0:
      rt.storeTableView(pane, t.view)

proc horizontalViewPane(rt: TuiRuntime; pane: PaneKind): bool =
  ## Whether `pane` is a text pane with a horizontal view now (§4.1): the
  ## editor with a document, the Terminal Output's LINE view (the screen
  ## view has no bar, OQ-H3), Build Output.
  case pane
  of paneEditor: not rt.editorBuffer().isNil
  of paneTerminalOutput: rt.app.terminalOutput.loaded and
                         not rt.app.terminalOutput.screenShown
  of paneBuildOutput: true
  of paneEventLog, paneCalltrace, paneState: rt.tableViewOf(pane).view.overflows
  else: false

proc scrollPaneView(rt: TuiRuntime; pane: PaneKind;
                    step: proc(v: var HorizontalView): bool): bool =
  ## Apply one view step to `pane`'s horizontal view; answers whether it
  ## moved. The caret, the selection and the debugger are not touched
  ## (HO-4): only the view is handed over.
  case pane
  of paneEditor:
    let buf = rt.editorBuffer()
    if buf.isNil: return false
    step(buf.hview)
  of paneTerminalOutput: step(rt.app.terminalOutput.hview)
  of paneBuildOutput: step(rt.app.buildView.hview)
  of paneEventLog, paneCalltrace, paneState:
    # PLAT-70 Part I: the view as this frame settled it, stepped, kept.
    var v = rt.tableViewOf(pane).view
    let moved = step(v)
    rt.storeTableView(pane, v)
    moved
  else: false

proc routeHorizontalWheel(rt: TuiRuntime; event: MouseEvent;
                          outcome: var RuntimeOutcome): bool =
  ## §4.3: a horizontal wheel notch (SGR 66 / 67, or a delivered Shift +
  ## wheel) over a text pane moves its view `WheelColumns` columns — the pane
  ## under the pointer, focused or not, as the vertical wheel does. Never
  ## the rows (HO-6).
  if event.kind != mekPress or event.button notin {mbWheelLeft, mbWheelRight}:
    return false
  let at = rt.layoutGeometry().paneAt(event.row, event.col)
  var pane = if at.found: at.region.pane else: paneEditor
  if rt.shownZoom.active:
    for kind in [paneEditor, paneTerminalOutput, paneBuildOutput,
                 paneEventLog, paneCalltrace, paneState]:
      if rt.paintedAreaOf(kind).contains(event.row, event.col):
        pane = kind
  elif not at.found:
    return false
  if not rt.horizontalViewPane(pane):
    return false
  let cols = if event.button == mbWheelRight: WheelColumns else: -WheelColumns
  if rt.scrollPaneView(pane, proc(v: var HorizontalView): bool =
                         v.scrollBy(cols)):
    outcome.repaint = true
  true

proc runViewOperation(rt: TuiRuntime; operation: string;
                      outcome: var RuntimeOutcome): bool =
  ## §4.4's `view.*` operations on the focused output pane: by `WheelColumns`
  ## (`view.scroll-left` / `-right`), by half the view, back to column 0.
  let (had, focused) = rt.focus.focusedPane()
  let pane = if had: focused else: paneEditor
  if pane notin {paneTerminalOutput, paneBuildOutput} + TableViewPanes or
     not rt.horizontalViewPane(pane):
    rt.note("`" & operation & "` scrolls a pane wider than its content " &
            "area: Terminal Output, Build Output, or a table pane whose " &
            "columns do not fit")
    outcome.repaint = true
    return true
  discard rt.scrollPaneView(pane, proc(v: var HorizontalView): bool =
    case operation
    of "view.scroll-left": v.scrollBy(-WheelColumns)
    of "view.scroll-right": v.scrollBy(WheelColumns)
    of "view.scroll-left-half": v.scrollHalf(right = false)
    of "view.scroll-right-half": v.scrollHalf(right = true)
    of "view.scroll-to-line-start": v.scrollToLineStart()
    else: false)
  outcome.repaint = true
  true

proc searchPaneScreen(rt: TuiRuntime): tuple[area: CellArea,
                                             screen: SearchPaneScreen] =
  ## PLAT-57: Find in Files' rows below its strip, and where the painter put
  ## its parts — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneSearch)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintSearchResults(g, result.area, rt.app.search)

proc agentPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                           screen: AgentPaneScreen] =
  ## PLAT-54: Agent Activity's rows below its strip and where the painter put
  ## them — the arithmetic a press, the wheel and the scrollbar read back.
  let under = rt.paneAreaOf(paneAgentActivity)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintAgentActivity(g, result.area, rt.app.agent)

proc scrollAgentTo*(rt: TuiRuntime; top: int) =
  ## PLAT-54: the reader moved the view — held on this line, following the
  ## end again only at the end (`FeedScroll.scrollTo`).
  let (_, screen) = rt.agentPaneScreen()
  rt.app.agent.scroll.scrollTo(top, markedRows(rt.app.agent.rows),
                               screen.lines, screen.listRows)

proc scrollAgent(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-54: the wheel over Agent Activity scrolls its lines.
  let (_, screen) = rt.agentPaneScreen()
  rt.scrollAgentTo(screen.top + delta)
  outcome.repaint = true

proc runAgentPrompt*(rt: TuiRuntime; text: string;
                     outcome: var RuntimeOutcome) =
  ## PLAT-54: `/ai <text>` — the desktop's agent query: Agent Activity shown
  ## and the prompt sent to the agent.
  outcome.repaint = true
  rt.showPane(paneAgentActivity, outcome)
  if rt.app.agentPrompt.isNil:
    rt.note("this session has no agent to send a prompt to")
    return
  let why = rt.app.agentPrompt(text)
  rt.note(if why.len > 0: why else: "sent to the agent: " & text)

proc agentEditorSelection(rt: TuiRuntime): string =
  ## What the "add context" menu's *Editor selection* attaches: the editor's
  ## file and the lines its selection covers (the caret's line when nothing
  ## is selected); "" when no file is shown.
  let buf = rt.editorBuffer()
  if buf.isNil or buf.path.len == 0:
    return ""
  let (first, last) = buf.doc.selectedLines
  editorSelectionContext(buf.path, first, last)

proc attachAgentContext(rt: TuiRuntime; context: string;
                        outcome: var RuntimeOutcome; mustExist = true) =
  ## PLAT-54 (§2.2.7): attach `context` to the agent's next prompt and show
  ## Agent Activity, where it is listed above the prompt.
  outcome.repaint = true
  if rt.app.agentAttach.isNil:
    rt.note("this session has no agent to attach context for")
    return
  rt.showPane(paneAgentActivity, outcome)
  let words = rt.app.agentAttach(context, mustExist)
  if words.len > 0:
    rt.note(words)

proc scrollSearch(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-57: the wheel over Find in Files scrolls its rows.
  let (_, screen) = rt.searchPaneScreen()
  rt.app.search.scrollTop = rt.app.search.clampScrollTop(
    rt.app.search.scrollTop + delta, screen.listRows)
  outcome.repaint = true

proc testsPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                            screen: TestsPaneScreen] =
  ## PLAT-53: Test Results' rows below its strip, and where the painter put
  ## its parts — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneTestResults)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintTestResults(g, result.area, rt.app.tests)

proc testsControlTitleAt(rt: TuiRuntime; row, col: int): string =
  ## Test-Results-Pane.md §9.6: the title of the Test Results control drawn at
  ## `(row, col)` — the ▶, a `⟳` or a `⏵`, the desktop's tooltip words — or
  ## "" when the cell holds none.
  if not rt.app.tests.loaded:
    return ""
  let (area, screen) = rt.testsPaneScreen()
  if area.width <= 0:
    return ""
  let t = rt.app.tests.testsTargetAt(screen, area, row, col)
  case t.kind
  of tpRun: rt.app.tests.run.title
  of tpOpen: rt.app.tests.rows[t.row].open.title
  else: ""

proc testsHoverPointer(rt: TuiRuntime; event: MouseEvent;
                       outcome: var RuntimeOutcome) =
  ## §9.6: the pointer passing over the screen (`?1003` motion, no button)
  ## puts the hovered control's title on the status line, and leaving it
  ## gives the line back (`shellScreenOf` shows the hover over the
  ## notification, which it does not replace).
  let title = if rt.caps.screenReader: ""   # §9.4 SR-D4: no hover speaks
              else: rt.testsControlTitleAt(event.row, event.col)
  if title != rt.app.testsHover:
    rt.app.testsHover = title
    outcome.repaint = true

proc scrollTests(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-53: the wheel over Test Results scrolls its list.
  let (_, screen) = rt.testsPaneScreen()
  rt.app.tests.scrollTop = clampTestsTop(screen.wrapped.len,
    rt.app.tests.scrollTop + delta, screen.listRows)
  outcome.repaint = true

proc selectTestRow(rt: TuiRuntime; row: int) =
  ## PLAT-53: select Test Results row `row`, kept in view.
  if row < 0 or row >= rt.app.tests.rows.len:
    return
  rt.app.tests.selected = row
  let (_, screen) = rt.testsPaneScreen()
  rt.app.tests.scrollTop = rt.app.tests.revealRow(screen, row)

proc pressTestsControl(rt: TuiRuntime; control: TestsPaneControl;
                       request: PaneClickRequest;
                       outcome: var RuntimeOutcome) =
  ## PLAT-53: the ▶, a `⟳` or a `⏵`, pressed. An enabled control is the
  ## host's (`test_results_source.applyClick`); a disabled one says why on
  ## the status line — its title, the ViewModel's (§8.4) — and does nothing.
  outcome.repaint = true
  if control.enabled:
    outcome.requestClick(request)
  else:
    rt.note(control.title)

proc buildPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                            model: BuildPaneModel,
                                            screen: BuildPaneScreen] =
  ## PLAT-56: Build Output below its strip, its value as painted, and where
  ## the painter put its parts — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneBuildOutput)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  result.model = rt.app.currentBuildPane()
  result.model.hview = rt.app.buildView.hview
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintBuildOutput(g, result.area, result.model)

proc scrollBuild(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-56: the wheel over Build Output scrolls its lines.
  rt.app.buildPaneTouched = true
  let (_, model, screen) = rt.buildPaneScreen()
  rt.app.buildPane.scrollTop = clampBuildTop(model.output.len,
    screen.first + delta, screen.listRows)
  outcome.repaint = true

proc buildCommand(rt: TuiRuntime; kind: BuildPaneCommandKind; index: int;
                  outcome: var RuntimeOutcome) =
  ## PLAT-56: ask the host (`build_output_source`) — run again, stop, clear,
  ## auto-scroll, the history picker, a located line opened — and say what it
  ## said. An open focuses the editor, as a Problems row's does.
  outcome.repaint = true
  rt.app.buildPaneTouched = true
  if rt.app.buildCommand.isNil:
    rt.note("this window has no Build Output pane host")
    return
  let said = rt.app.buildCommand(kind, index)
  if said.len > 0:
    rt.note(said)

proc revealBuildPane*(rt: TuiRuntime) =
  ## PLAT-56 (§3.10): the status line's build indicator pressed — the Build
  ## Output pane brought on screen: its tab activated where the arrangement
  ## places it, revealed from its edge where it is docked.
  if not rt.layoutBindingEnabled():
    return
  let b = rt.app.layoutBinding
  let at = b.layout.dockedIndex(paneBuildOutput)
  if at >= 0:
    if not b.layout.docked[at].open and b.interaction.kind != ikRevealingDock:
      discard b.beginRevealDock(paneBuildOutput)
  elif b.layout.tree.contains(paneBuildOutput):
    let acted = b.dispatch(cmdActivateTab(paneBuildOutput))
    if acted.status == lasApplied:
      rt.afterLayoutCommit()

proc revealProblemsPane*(rt: TuiRuntime) =
  ## Build-Output-Pane.md §3.8: a failed build brings the Problems pane on
  ## screen, as `revealBuildPane` brings Build Output — revealed from its
  ## edge where it is docked, its tab activated where it is placed. The
  ## keyboard stays where it was (EMT-D21).
  if not rt.layoutBindingEnabled():
    return
  let b = rt.app.layoutBinding
  let at = b.layout.dockedIndex(paneProblems)
  if at >= 0:
    if not b.layout.docked[at].open:
      if b.interaction.kind == ikRevealingDock:
        b.interaction = b.interaction.cancel()
      discard b.beginRevealDock(paneProblems)
  elif b.layout.tree.contains(paneProblems):
    let acted = b.dispatch(cmdActivateTab(paneProblems))
    if acted.status == lasApplied:
      rt.afterLayoutCommit()

proc autoRevealBuildPane*(rt: TuiRuntime) =
  ## §3.8: a build started — Build Output brought on screen, in place of
  ## another pane revealed now (a failed build's Problems) — the desktop's
  ## overlay, which shows one pane at a time.
  if rt.layoutBindingEnabled():
    let b = rt.app.layoutBinding
    if b.interaction.kind == ikRevealingDock and
       b.interaction.pane != paneBuildOutput and
       b.layout.dockedIndex(paneBuildOutput) >= 0:
      b.interaction = b.interaction.cancel()
  rt.revealBuildPane()

proc revealFailedBuild*(rt: TuiRuntime) =
  ## §3.8: a failed build — Build Output brought on screen, and Problems
  ## revealed in its place WHEN BUILD OUTPUT IS ITSELF DOCKED (the desktop's
  ## footer, where both are: the overlay shows one pane, and the list is the
  ## one to read). Where Build Output is placed in the arrangement (the shared
  ## Edit-mode default) the failure is on screen already, and an overlay over
  ## it would hide the very lines that failed: Problems stays on its edge with
  ## its first error highlighted (EMT-D21), one `F8` away.
  rt.autoRevealBuildPane()
  if rt.layoutBindingEnabled():
    let b = rt.app.layoutBinding
    let at = b.layout.dockedIndex(paneBuildOutput)
    if at >= 0 and not b.layout.docked[at].open:
      rt.revealProblemsPane()

proc dismissBuildReveal*(rt: TuiRuntime): bool =
  ## §3.8: a clean success's delay ran out — the Build Output pane put back on
  ## its edge, if it is the pane revealed now (one docked open or placed in
  ## the arrangement stays). Whether it was.
  if not rt.layoutBindingEnabled():
    return false
  let b = rt.app.layoutBinding
  if b.interaction.kind == ikRevealingDock and
     b.interaction.pane == paneBuildOutput:
    b.interaction = b.interaction.cancel()
    return true
  false

proc problemsPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                               screen: ProblemsPaneScreen] =
  ## PLAT-55: Problems below its strip, and where the painter put its parts —
  ## the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneProblems)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintProblems(g, result.area, rt.app.problems)

proc scrollProblems(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-55: the wheel over Problems scrolls its list.
  let (_, screen) = rt.problemsPaneScreen()
  rt.app.problems.scrollTop = clampProblemsTop(rt.app.problems.lines.len,
    rt.app.problems.scrollTop + delta, screen.listRows)
  outcome.repaint = true

proc revealProblem*(rt: TuiRuntime; index: int) =
  ## PLAT-55: keep diagnostic `index` (master) in Problems' view.
  let (_, screen) = rt.problemsPaneScreen()
  rt.app.problems.scrollTop = rt.app.problems.revealIndex(screen.listRows,
                                                          index)

proc problemsCommand(rt: TuiRuntime; kind: ProblemsCommandKind; index: int;
                     outcome: var RuntimeOutcome) =
  ## PLAT-55: ask the host (`problems_source`) — a selection, an open, a step,
  ## a filter, the grouping — and say what it said. A step reveals the pane
  ## (EMT-D22.4: navigation works with the pane hidden, and brings it up)
  ## without focusing it; an open focuses the editor (EMT-D21).
  outcome.repaint = true
  if rt.app.problemsCommand.isNil:
    rt.note("this window has no Problems pane host")
    return
  let said = rt.app.problemsCommand(kind, index)
  if said.len > 0:
    rt.note(said)
  if kind in {pcmOpen, pcmNext, pcmPrevious}:
    # The editor has the keyboard now (EMT-D21's table).
    rt.hasDockKeys = false
  if kind in {pcmNext, pcmPrevious} and rt.app.problems.selected >= 0:
    let b = rt.app.layoutBinding
    let at = if rt.layoutBindingEnabled(): b.layout.dockedIndex(paneProblems)
             else: -1
    if at >= 0:
      # Docked (the shared default's footer): revealed unless it is shown
      # open or already revealed.
      if not b.layout.docked[at].open and
         b.interaction.kind != ikRevealingDock:
        discard b.beginRevealDock(paneProblems)
    elif rt.layoutBindingEnabled() and b.layout.tree.contains(paneProblems):
      let acted = b.dispatch(cmdActivateTab(paneProblems))
      if acted.status == lasApplied:
        rt.afterLayoutCommit()
  if rt.app.problems.selected >= 0:
    rt.revealProblem(rt.app.problems.selected)

# ---------------------------------------------------------------------------
# PLAT-60: the Low Level Code pane
# ---------------------------------------------------------------------------

proc requestSourceScroll(rt: TuiRuntime; scroll: SourceScroll;
                         outcome: var RuntimeOutcome)
  ## FORWARD-DECLARED for the listing's cross-reference; defined with the
  ## scrollbars.

proc lowLevelPaneShown*(rt: TuiRuntime): bool =
  ## Whether the Low Level Code pane is on screen — what the host tells the
  ## session's `LowLevelCodeVM` (`setShown`), so the listing is asked for
  ## only then. On screen is the terminal's own screen, or an editor's window
  ## showing the hosted pane (`hostedRows`, 0 once the editor closes it):
  ## until 2026-11-12 only the first counted, and an editor's Low Level Code
  ## pane was never sent a listing.
  rt.paneAreaOf(paneLowLevelCode).width > 0 or
    rt.hostedRows.getOrDefault(paneLowLevelCode, 0) > 0

proc lowLevelPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                               screen: LowLevelPaneScreen] =
  ## The pane below its strip, and where the painter put its parts — the
  ## arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneLowLevelCode)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintLowLevelCode(g, result.area, rt.app.lowLevel)

proc macroExpansionPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
    screen: MacroExpansionPaneScreen] =
  ## §E15: the Macro Expansion pane below its strip, and where the painter put
  ## its rows — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneMacroExpansion)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintMacroExpansion(g, result.area, rt.app.macroExpansion)

proc lowLevelListRows(rt: TuiRuntime): int =
  ## How many rows of the listing the pane shows: the terminal's screen's,
  ## or an editor's window's (`hostedRows`), less the header — 1 while the
  ## pane is shown nowhere.
  let (_, screen) = rt.lowLevelPaneScreen()
  if screen.listRows > 0: screen.listRows
  else: max(1, rt.hostedRows.getOrDefault(paneLowLevelCode, 0) - 1)

proc revealLowLevelRow*(rt: TuiRuntime; row: int) =
  ## Keep display row `row` of the listing in view.
  if row < 0:
    return
  rt.app.lowLevel.scrollTop = rt.app.lowLevel.revealRow(rt.lowLevelListRows(), row)

proc revealAnchoredRow*(rt: TuiRuntime; row: int) =
  ## A generated-code listing's anchored row (`LowLevelPaneModel.activeRow`)
  ## brought into view WITH WHAT FOLLOWS IT: the C a line compiled to is the
  ## run of rows from its anchor on, so the anchor is put a quarter of the
  ## way down rather than wherever the least scroll leaves it (at the
  ## bottom edge, with the run below it hidden). In a pane shown nowhere yet
  ## the anchor is the top row, which a window opened later keeps.
  if row < 0:
    return
  let rows = rt.lowLevelListRows()
  rt.app.lowLevel.scrollTop = clampLowLevelTop(rt.app.lowLevel.rows.len,
                                               row - rows div 4, rows)

proc scrollLowLevel(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## The wheel over the listing scrolls it.
  let (_, screen) = rt.lowLevelPaneScreen()
  rt.app.lowLevel.scrollTop = clampLowLevelTop(rt.app.lowLevel.rows.len,
    rt.app.lowLevel.scrollTop + delta, screen.listRows)
  outcome.repaint = true

proc revealSourceLine(rt: TuiRuntime; line: int;
                      outcome: var RuntimeOutcome) =
  ## INSTRUCTION → SOURCE: the editor brought to `line` when it is outside
  ## the editor's window (the window only: the caret and the debugger stay).
  if line <= 0 or rt.app.source.path.len == 0:
    return
  let rows = max(1, rt.paintedAreaOf(paneEditor).height - 2)
  let top = rt.app.source.viewportTop
  if line < top or line >= top + rows:
    rt.requestSourceScroll(SourceScroll(kind: sskTo,
                                        top: max(1, line - rows div 2)),
                           outcome)

proc actOnLowLevel*(rt: TuiRuntime; act: LowLevelAct;
                    outcome: var RuntimeOutcome): LowLevelActResult =
  ## Hand `act` to the host (`TuiApp.lowLevelAct`), which does it through the
  ## session's `LowLevelCodeVM` and refreshes the pane (every pane, when the
  ## debugger moved); its words go to the status line and copied text to the
  ## clipboard. The listing then keeps its cursor in view, and the editor the
  ## cursor's source line.
  outcome.repaint = true
  if rt.app.lowLevelAct.isNil:
    rt.note("this session has no Low Level Code pane")
    return
  let before = rt.app.lowLevel.selectedRow
  result = rt.app.lowLevelAct(act)
  if result.copied.len > 0:
    rt.copyToClipboard(result.copied, "the instruction")
  if result.note.len > 0 and not result.moved:
    rt.note(result.note)
  let m = rt.app.lowLevel
  if m.selectedRow >= 0 and m.selectedRow != before:
    rt.revealLowLevelRow(m.selectedRow)
    if not result.moved and m.crossRefLine > 0 and
       sameRecordedPath(m.crossRefPath, rt.app.source.path):
      rt.revealSourceLine(m.crossRefLine, outcome)
  elif result.moved and m.executionRow >= 0:
    rt.revealLowLevelRow(m.executionRow)

proc syncLowLevelCursor(rt: TuiRuntime) =
  ## SOURCE → INSTRUCTIONS: the editor's caret, told to the listing whenever
  ## it moved, so the instructions generated from its line are the
  ## cross-referenced ones — and brought into the listing's view.
  if not rt.app.lowLevel.loaded or rt.app.lowLevelAct.isNil or
     not rt.lowLevelPaneShown():
    return
  let at = if rt.app.caret.line > 0 and rt.app.caret.path == rt.app.source.path:
             (rt.app.source.path, rt.app.caret.line)
           else: ("", 0)
  if at == rt.lowLevelCursor:
    return
  rt.lowLevelCursor = at
  discard rt.app.lowLevelAct(LowLevelAct(kind: llaSourceCursor, path: at[0],
                                         line: at[1]))
  if rt.app.lowLevel.linkedRow >= 0:
    rt.revealLowLevelRow(rt.app.lowLevel.linkedRow)

const GeneratedCTarget = "nim.c"
  ## The Generated Code Listing's Nim target (`generated_code_operation`).

proc nimTraceDocument(rt: TuiRuntime): tuple[path: string;
                                              lines: seq[string]]

proc generatedCodeSubject(rt: TuiRuntime): tuple[path: string; line: int] =
  ## The source position "View Generated C Source" is about: Edit mode's
  ## caret in its buffer; in Debug mode the command context — an editor's
  ## cursor (`source/cursor`, `pane_server.applyCursor`), the terminal's
  ## stop until a move — else the shown source at the caret.
  # AN EDITOR'S CURSOR FIRST: a hosted session's source window is the
  # editor's (`hostedRows[paneEditor]`), and the runtime's own buffer is
  # only the shown source's read-only copy (PLAT-68), whose caret is not
  # where the user is.
  if rt.hostedRows.hasKey(paneEditor) and rt.context.file.len > 0 and
     rt.context.line > 0:
    return (rt.context.file, rt.context.line)
  let buf = rt.editorBuffer()
  if not buf.isNil:
    return (rt.nimTraceDocument().path, buf.caretLine)
  if rt.context.file.len > 0 and rt.context.line > 0:
    return (rt.context.file, rt.context.line)
  (rt.app.source.path, rt.editorCaretLine())

proc openLowLevelCode(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `view.low-level-code` (Alt+1, the desktop's `aLowLevel1`): the Low Level
  ## Code pane opened BESIDE THE SOURCE — the editor's region split, the
  ## listing after it — as the desktop opens its view in a new container
  ## next to the editor; focused when it is already placed. No default
  ## layout places it (Generated-Code-Listing.md §10).
  outcome.repaint = true
  if not rt.layoutBindingEnabled():
    rt.note("Low Level Code: the layout is not rearrangeable in this session")
    return
  let b = rt.app.layoutBinding
  if not b.layout.tree.contains(paneLowLevelCode):
    let acted = b.dispatch(cmdSplit(paneEditor, paneLowLevelCode, saRow,
                                    ssAfter))
    if acted.status != lasApplied:
      rt.note("Low Level Code could not be opened: " & acted.message)
      return
    rt.afterLayoutCommit()
  else:
    let acted = b.dispatch(cmdActivateTab(paneLowLevelCode))
    if acted.status == lasApplied:
      rt.afterLayoutCommit()
  rt.rebuildFocus()
  discard rt.focus.focusPaneKind(paneLowLevelCode)
  b.focus = paneLowLevelCode
  # The host loads the listing now that the pane is on screen.
  if not rt.app.lowLevelAct.isNil:
    discard rt.app.lowLevelAct(LowLevelAct(kind: llaClearSelection))
    if rt.app.lowLevel.executionRow >= 0:
      rt.revealLowLevelRow(rt.app.lowLevel.executionRow)
  rt.note(LowLevelCodeTitle & " beside the source")

proc showMacroExpansionPane*(rt: TuiRuntime): string =
  ## Editor-Hosted-Front-Ends §E15: the Macro Expansion pane placed BESIDE THE
  ## SOURCE — the editor's region split, the pane after it, as
  ## `openLowLevelCode` places its own — when an expansion opens and no layout
  ## holds the pane; brought forward when one does. The focus stays where it
  ## was: the user toggled from the source, and steps from it. "" when the
  ## pane is shown, else why not. A hosted session's layout is the server's,
  ## which places the pane itself (`pane_server.placeBesideSource`).
  if rt.hostedRows.hasKey(paneEditor):
    rt.macroExpansionWanted = true
    return ""
  if not rt.layoutBindingEnabled():
    return "Macro Expansion: the layout is not rearrangeable in this session"
  let b = rt.app.layoutBinding
  let acted =
    if b.layout.tree.contains(paneMacroExpansion):
      b.dispatch(cmdActivateTab(paneMacroExpansion))
    else:
      b.dispatch(cmdSplit(paneEditor, paneMacroExpansion, saRow, ssAfter))
  if acted.status == lasApplied:
    rt.afterLayoutCommit()
    rt.rebuildFocus()
  elif not b.layout.tree.contains(paneMacroExpansion):
    return "the Macro Expansion pane could not be placed beside the source: " &
           acted.message
  ""

proc toggleMacroExpansionAt(rt: TuiRuntime; path: string; line: int;
                            outcome: var RuntimeOutcome) =
  ## Toggle Macro Expansion on the call at `path:line` (§E15): the host asks
  ## the replay through the session's `MacroExpansionVM`; an expansion that
  ## opened is shown beside the source. The status line says what happened.
  outcome.repaint = true
  if rt.app.toggleMacroExpansion.isNil:
    rt.note("Toggle Macro Expansion: this window has no recording to " &
            "expand a macro of")
    outcome.refused = rt.app.notification
    return
  let answer = rt.app.toggleMacroExpansion(path, line)
  if not answer.ok:
    # A line that expands nothing is a refusal: an editor's `operation/run`
    # answers `ok: false` with it (§E9).
    rt.note(answer.detail)
    outcome.refused = answer.detail
    return
  if answer.opened:
    let why = rt.showMacroExpansionPane()
    if why.len > 0:
      rt.note(why)
      return
  rt.note(answer.detail)

proc runLowLevelKeyOperation(rt: TuiRuntime; operation: string;
                             outcome: var RuntimeOutcome): bool =
  ## PLAT-60 FROM THE KEYBOARD, while the Low Level Code pane has the focus:
  ## the `list.*` moves put the listing's cursor on an instruction (the
  ## editor cross-references its source line), `list.activate` goes to that
  ## line, `list.copy` copies the instruction, `list.clear-selection`
  ## clears the cursor; a step steps by instruction when the engine offers
  ## it (else the ordinary step runs, by line, as the header says). Answers
  ## whether `operation` was the pane's.
  case operation
  of "list.focus-next", "list.focus-previous", "list.focus-first",
     "list.focus-last", "list.focus-page-down", "list.focus-page-up",
     "editor.scroll-line-down", "editor.scroll-line-up":
    let op = case operation
             of "editor.scroll-line-down": "list.focus-next"
             of "editor.scroll-line-up": "list.focus-previous"
             else: operation
    let (_, screen) = rt.lowLevelPaneScreen()
    discard rt.actOnLowLevel(LowLevelAct(kind: llaKey, operation: op,
      page: max(1, screen.listRows - 1)), outcome)
    true
  of "list.activate":
    discard rt.actOnLowLevel(LowLevelAct(kind: llaActivate), outcome)
    true
  of "list.copy":
    let i = rt.app.lowLevel.selectedRow
    if i >= 0:
      let r = rt.app.lowLevel.rows[i]
      rt.copyToClipboard(r.offset & "  " & r.instruction, "the instruction")
    else:
      rt.note("no instruction is selected")
    outcome.repaint = true
    true
  of "list.clear-selection":
    discard rt.actOnLowLevel(LowLevelAct(kind: llaClearSelection), outcome)
    true
  of "debugger.step-over", "debugger.step-into", "debugger.reverse-step-over",
     "debugger.reverse-step-into":
    if rt.app.lowLevel.stepping != SteppingByInstructionText:
      return false
    let r = rt.actOnLowLevel(LowLevelAct(kind: llaStep, operation: operation),
                             outcome)
    r.handled
  else: false

# ---------------------------------------------------------------------------
# PLAT-63: the Verification pane — a Verno run's findings by kind (K64-K66)
# ---------------------------------------------------------------------------

proc verificationPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
    screen: VerificationPaneScreen] =
  ## Verification below its strip, and where the painter put its parts — the
  ## arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneVerification)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintVerification(g, result.area, rt.app.verification)

proc scrollVerification(rt: TuiRuntime; delta: int;
                        outcome: var RuntimeOutcome) =
  ## The wheel over Verification scrolls its list.
  let (_, screen) = rt.verificationPaneScreen()
  rt.app.verification.scrollTop = clampVerificationTop(
    rt.app.verification.lines.len, rt.app.verification.scrollTop + delta,
    screen.listRows)
  outcome.repaint = true

proc revealVerificationCursor(rt: TuiRuntime) =
  ## Keep the cursor's line in Verification's view.
  let at = rt.app.verification.lineOfSelected
  if at < 0:
    return
  let (_, screen) = rt.verificationPaneScreen()
  rt.app.verification.scrollTop = rt.app.verification.revealLine(
    screen.listRows, at)

proc actOnVerification*(rt: TuiRuntime; act: VerificationAct;
                        outcome: var RuntimeOutcome): VerificationActResult =
  ## Hand `act` to the host (`TuiApp.verificationAct`), which does it through
  ## the window's `VerificationVM` and refreshes the pane; its words go to the
  ## status line and copied text to the clipboard. The cursor stays in view;
  ## a file opened in the editor has the keyboard (EMT-D21's rule, as a
  ## Problems row's).
  outcome.repaint = true
  if rt.app.verificationAct.isNil:
    rt.note("this window has no Verification pane host")
    return
  result = rt.app.verificationAct(act)
  if result.copied.len > 0:
    rt.copyToClipboard(result.copied, "the line")
  if result.note.len > 0 and result.copied.len == 0:
    rt.note(result.note)
  rt.revealVerificationCursor()

proc runVerificationKeyOperation(rt: TuiRuntime; operation: string;
                                 outcome: var RuntimeOutcome): bool =
  ## PLAT-63 FROM THE KEYBOARD, while Verification has the focus (a list
  ## pane, CUA-Keymap.md §3.6): Up / Down (and the modal bases' `j` / `k`),
  ## Home / End and the pages move the cursor; Enter is the press on its
  ## line. Answers whether `operation` was the pane's.
  case operation
  of "list.focus-next", "list.focus-previous", "list.focus-first",
     "list.focus-last", "list.focus-page-down", "list.focus-page-up",
     "editor.scroll-line-down", "editor.scroll-line-up":
    let (_, screen) = rt.verificationPaneScreen()
    discard rt.actOnVerification(VerificationAct(kind: vrKey,
      operation: operation, page: max(1, screen.listRows - 1)), outcome)
    true
  of "list.activate":
    discard rt.actOnVerification(VerificationAct(kind: vrActivate), outcome)
    true
  else: false


# ---------------------------------------------------------------------------
# PLAT-59: the Visual Replay panes
# ---------------------------------------------------------------------------

proc nowMonoMs(): int64 =
  ## The Visual Replay scrubbers' clock (the coalescing window): monotonic.
  getMonoTime().ticks div 1_000_000

const
  VisualTickMs* = 16
    ## How soon the loop wakes while the Visual Replay panes have work due
    ## (`visualBusy`): playback's pace and a held scrubber's coalesced frame.
  VisualPanes* = {paneVideoPlayer, panePixelHistory, paneShaderDebug}

proc visualContentArea(rt: TuiRuntime; kind: PaneKind): CellArea =
  ## A Visual Replay pane's content, below its strip; empty when off screen.
  let under = rt.paneAreaOf(kind)
  if under.width <= 0 or under.height <= 1:
    return CellArea()
  CellArea(col: under.col, row: under.row + 1, width: under.width,
           height: under.height - 1)

proc videoPlayerScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                               screen: FrameViewerScreen] =
  ## The Video Player pane below its strip, and where the painter put its
  ## parts — the arithmetic a press is read back with.
  result.area = rt.visualContentArea(paneVideoPlayer)
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintFrameViewer(g, result.area, rt.app.frameViewer)

proc videoPictureSize*(rt: TuiRuntime): tuple[cols, rows: int] =
  ## The cells the picture may take in the Video Player pane: what the host
  ## fits the frame to.
  let area = rt.visualContentArea(paneVideoPlayer)
  if area.width <= 0:
    return (0, 0)
  var m = rt.app.frameViewer
  m.pane = true
  let reserved = 1 + (if m.hasTransport(area): 1 else: 0) +
                 (if m.hasFrameScrubber(area): 1 else: 0) +
                 (if m.hasDrawScrubber(area): 1 else: 0) +
                 (if m.magnified: 1 else: 0)
  (area.width, max(0, area.height - reserved))

proc pixelHistoryScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                                screen: PixelHistoryPaneScreen] =
  result.area = rt.visualContentArea(panePixelHistory)
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintPixelHistory(g, result.area, rt.app.pixelHistory)

proc shaderDebugScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                               screen: ShaderDebugPaneScreen] =
  result.area = rt.visualContentArea(paneShaderDebug)
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintShaderDebug(g, result.area, rt.app.shaderDebug)

proc actOnVisual*(rt: TuiRuntime; act: VisualAct;
                  outcome: var RuntimeOutcome): VisualActResult =
  ## Hand `act` to the host (`TuiApp.visualAct`), which does it over the
  ## session's `VisualReplayPanesVM` and refreshes the three panes; its words
  ## go to the status line.
  outcome.repaint = true
  if rt.app.visualAct.isNil:
    rt.note("this recording carries no graphics")
    return
  result = rt.app.visualAct(act)
  if result.note.len > 0:
    rt.note(result.note)

proc closeMagnifier(rt: TuiRuntime) =
  rt.app.frameViewer.magnified = false

proc openMagnifierAtCell(rt: TuiRuntime; col, row: int;
                         outcome: var RuntimeOutcome): bool =
  ## §5's FIRST stage: the cell under a press (or the frame's centre for the
  ## keyboard's `p`) opened into a magnifier over the source pixels it
  ## shows; the picker is on until a pixel is committed or it is cancelled.
  let (area, screen) = rt.videoPlayerScreen()
  let m = rt.app.frameViewer
  if not m.hasRaster or screen.pictureTop < 0 or screen.pictureRows <= 0:
    rt.note("there is no frame to pick a pixel from")
    outcome.repaint = true
    return false
  let localCol = max(0, min(col - area.col, max(0, screen.pictureCols - 1)))
  let localRow = max(0, min(row - screen.pictureTop,
                            max(0, screen.pictureRows - 1)))
  let (cols, rows) = rt.videoPictureSize()
  try:
    rt.app.frameViewer = openMagnifierAt(m, localCol, localRow, cols,
                                         max(1, rows))
  except CatchableError as e:
    rt.note(e.msg)
    outcome.repaint = true
    return false
  discard rt.actOnVisual(VisualAct(kind: vaPickerState, on: true), outcome)
  rt.note(describeMagnifier(rt.app.frameViewer.magnifier) &
          " — arrows move, Enter picks, Esc cancels")
  true

proc commitMagnifier(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## §5's SECOND stage committed: the magnifier's pixel goes to the pixel
  ## history and the shader debugger (`selectPixel`), and the picker closes.
  if not rt.app.frameViewer.magnified:
    return
  let (x, y) = rt.app.frameViewer.magnifier.pickedPixel()
  rt.closeMagnifier()
  discard rt.actOnVisual(VisualAct(kind: vaPickPixel, x: x, y: y), outcome)

proc cancelPicker(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  rt.closeMagnifier()
  discard rt.actOnVisual(VisualAct(kind: vaPickerState, on: false), outcome)

proc playerAction(rt: TuiRuntime; action: VideoPlayerAction;
                  outcome: var RuntimeOutcome) =
  discard rt.actOnVisual(VisualAct(kind: vaPlayer, action: action), outcome)

proc openPickerByKeyboard(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `video-player.toggle-picker` with the picker off: §5's first stage at the
  ## frame's centre — the magnifier — or, with no frame drawn, the player's
  ## own picker state.
  let (area, screen) = rt.videoPlayerScreen()
  if screen.pictureTop >= 0:
    discard rt.openMagnifierAtCell(area.col + screen.pictureCols div 2,
      screen.pictureTop + screen.pictureRows div 2, outcome)
  else:
    rt.playerAction(VpaTogglePicker, outcome)

proc togglePicker(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  if rt.app.frameViewer.magnified or rt.app.frameViewer.transport.picker:
    rt.cancelPicker(outcome)
  else:
    rt.openPickerByKeyboard(outcome)

proc moveMagnifier(rt: TuiRuntime; dx, dy: int; outcome: var RuntimeOutcome) =
  rt.app.frameViewer = rt.app.frameViewer.moveCursorBy(dx, dy)
  rt.note(describeMagnifier(rt.app.frameViewer.magnifier))
  outcome.repaint = true

proc videoPlayerFocused(rt: TuiRuntime): bool =
  let (had, focused) = rt.focus.focusedPane()
  had and focused == paneVideoPlayer and rt.app.frameViewer.pane

proc syncVideoPlayerLayers(rt: TuiRuntime) =
  ## The picker's layer while it is on, the magnifier's over it while that is
  ## open — owned by the pane, so their keys hold only while it has the focus.
  var wanted: seq[tuple[table, label: string]] = @[]
  if rt.app.frameViewer.pane and
     (rt.app.frameViewer.transport.picker or rt.app.frameViewer.magnified):
    wanted.add (VideoPickerTable, "PICKER")
  if rt.app.frameViewer.pane and rt.app.frameViewer.magnified:
    wanted.add (VideoMagnifierTable, "PICKER")
  rt.router.syncOwnedLayers($paneVideoPlayer, wanted)

proc videoPlayerOwnsToken*(rt: TuiRuntime; token: string): bool =
  ## Whether `token` reaches one of the Video Player's operations from where
  ## the focus is now (its rows in `overlay_rows`): a question for the suites,
  ## answered by the router itself.
  rt.syncVideoPlayerLayers()
  let res = rt.probeKey(rt.keyOf(token))
  res.kind == erOperation and res.operation.startsWith("video-player.")

proc routeVideoPlayerDrag*(rt: TuiRuntime; event: MouseEvent;
                           outcome: var RuntimeOutcome): bool =
  ## A press held on one of the Video Player's scrubbers (Coarse, Precision,
  ## Zoom Slider, or Draw-Call): motion follows the pointer smoothly, and the
  ## release settles where it is.
  let m = rt.app.frameViewer
  if not m.pane or not (m.scrubbing or m.precisionScrubbing or
                        m.zoomScrubbing or m.drawScrubbing):
    return false
  let (area, _) = rt.videoPlayerScreen()
  if m.zoomScrubbing:
    let z = m.zoomAtColumn(area, event.col)
    rt.app.frameViewer.precisionZoom = z
    rt.app.frameViewer.precisionZoomSet = true
    if event.kind != mekMotion:
      rt.app.frameViewer.zoomScrubbing = false
    outcome.repaint = true
    return event.kind in {mekMotion, mekRelease}
  let axis = if m.drawScrubbing: scrubDraw else: scrubFrame
  let at =
    if m.precisionScrubbing: m.precisionFrameAtColumn(area, event.col)
    elif axis == scrubFrame: m.frameAtColumn(area, event.col)
    else: m.drawAtColumn(area, event.col)
  case event.kind
  of mekMotion:
    if at >= 0:
      if not m.precisionScrubbing and axis == scrubFrame:
        rt.app.frameViewer.precisionCenterFrame = at
      discard rt.actOnVisual(VisualAct(kind: vaScrubDrag, axis: axis,
                                       position: at,
                                       nowMs: float(nowMonoMs())), outcome)
  of mekRelease:
    if m.precisionScrubbing:
      rt.app.frameViewer.precisionScrubbing = false
      rt.app.frameViewer.precisionCenterFrame = max(0, at)
    elif axis == scrubFrame:
      rt.app.frameViewer.precisionCenterFrame = max(0, at)
    discard rt.actOnVisual(VisualAct(kind: vaScrubRelease, axis: axis,
                                     position: max(0, at),
                                     nowMs: float(nowMonoMs())), outcome)
  else:
    rt.app.frameViewer.precisionScrubbing = false
    discard rt.actOnVisual(VisualAct(kind: vaScrubRelease, axis: axis,
                                     position: max(0, at),
                                     nowMs: float(nowMonoMs())), outcome)
    return false
  true

proc pressVideoPlayer(rt: TuiRuntime; event: MouseEvent;
                      outcome: var RuntimeOutcome): bool =
  ## A press in the Video Player: a transport control, a scrubber (Coarse,
  ## Precision, Zoom Slider, or Draw-Call), the picture (§5's stages), or
  ## nothing.
  if event.button != mbLeft or not rt.app.frameViewer.pane:
    return false
  rt.app.layoutBinding.focus = paneVideoPlayer
  discard rt.focus.focusPaneKind(paneVideoPlayer)
  let (area, screen) = rt.videoPlayerScreen()
  let m = rt.app.frameViewer
  if event.row == screen.transportRow:
    for b in screen.transportButtons:
      if event.col >= b.col and event.col < b.col + b.width:
        # K69: the button runs the operation it carries.
        discard rt.pressElement(event, paneVideoPlayer, ekButton,
                                VideoPlayerOperations[b.action],
                                ContextTarget(pane: paneVideoPlayer), outcome)
        return true
    return true
  if event.row == screen.scrubberRow and screen.scrubberRow >= 0:
    let f = m.frameAtColumn(area, event.col)
    if f >= 0:
      rt.app.frameViewer.precisionScrubbing = false
      rt.app.frameViewer.precisionCenterFrame = f
      discard rt.actOnVisual(VisualAct(kind: vaScrubBegin, axis: scrubFrame,
                                       position: f,
                                       nowMs: float(nowMonoMs())), outcome)
    return true
  if event.row == screen.precisionScrubberRow and screen.precisionScrubberRow >= 0:
    if event.col == screen.precisionStepBackCol:
      discard rt.pressElement(event, paneVideoPlayer, ekButton,
                              VideoPlayerOperations[VpaStepFrameBack],
                              ContextTarget(pane: paneVideoPlayer), outcome)
      return true
    if event.col == screen.precisionStepFwdCol:
      discard rt.pressElement(event, paneVideoPlayer, ekButton,
                              VideoPlayerOperations[VpaStepFrameForward],
                              ContextTarget(pane: paneVideoPlayer), outcome)
      return true
    if screen.zoomSliderRow == event.row and screen.zoomSliderWidth > 0 and
       event.col >= screen.zoomSliderCol and
       event.col < screen.zoomSliderCol + screen.zoomSliderWidth:
      rt.app.frameViewer.precisionZoom = m.zoomAtColumn(area, event.col)
      rt.app.frameViewer.precisionZoomSet = true
      rt.app.frameViewer.zoomScrubbing = true
      outcome.repaint = true
      return true
    if screen.precisionScrubberWidth > 0 and
       event.col >= screen.precisionScrubberCol and
       event.col < screen.precisionScrubberCol + screen.precisionScrubberWidth:
      let f = m.precisionFrameAtColumn(area, event.col)
      if f >= 0:
        if rt.app.frameViewer.precisionCenterFrame < 0:
          rt.app.frameViewer.precisionCenterFrame = m.frameIndex
        rt.app.frameViewer.precisionScrubbing = true
        discard rt.actOnVisual(VisualAct(kind: vaScrubBegin, axis: scrubFrame,
                                         position: f,
                                         nowMs: float(nowMonoMs())), outcome)
      return true
    return true
  if event.row == screen.drawScrubberRow and screen.drawScrubberRow >= 0:
    let d = m.drawAtColumn(area, event.col)
    if d >= 0:
      discard rt.actOnVisual(VisualAct(kind: vaScrubBegin, axis: scrubDraw,
                                       position: d,
                                       nowMs: float(nowMonoMs())), outcome)
    return true
  if screen.pictureTop >= 0 and event.row >= screen.pictureTop and
     event.row < screen.pictureTop + screen.pictureRows and
     event.col >= area.col and event.col < area.col + screen.pictureCols:
    # K72: the frame is a value; its press is the pointer keymap's
    # (`video-player.select-pixel`), on the cell pressed.
    discard rt.pressElement(event, paneVideoPlayer, ekValue, "",
                            ContextTarget(pane: paneVideoPlayer,
                                          column: event.col, line: event.row),
                            outcome)
    return true
  false

proc selectPixelAtCell(rt: TuiRuntime; col, row: int;
                       outcome: var RuntimeOutcome) =
  ## `video-player.select-pixel` on the terminal: §5's first stage (the
  ## magnifier over the cell pressed), or with the magnifier open its second
  ## stage — the pixel under the press, committed.
  let (area, screen) = rt.videoPlayerScreen()
  let m = rt.app.frameViewer
  if m.magnified:
    let (cc, cr) = m.magnifier.cursorCell()
    let dx = (col - area.col - cc) div max(1, m.magnifier.zoomCols)
    let dy = (row - screen.pictureTop - cr) div max(1, m.magnifier.zoomRows)
    rt.app.frameViewer = m.moveCursorBy(dx, dy)
    rt.commitMagnifier(outcome)
  else:
    discard rt.openMagnifierAtCell(col, row, outcome)

proc pressPixelHistory(rt: TuiRuntime; event: MouseEvent;
                       outcome: var RuntimeOutcome): bool =
  ## A press on a history row navigates (the desktop's click); a right press
  ## opens its menu (K76).
  if event.button notin {mbLeft, mbRight} or not rt.app.pixelHistory.loaded:
    return false
  rt.app.layoutBinding.focus = panePixelHistory
  discard rt.focus.focusPaneKind(panePixelHistory)
  let (_, screen) = rt.pixelHistoryScreen()
  let t = screen.historyTargetAt(rt.app.pixelHistory, event.row)
  if t.kind != vtHistoryRow:
    return true
  if event.button == mbRight:
    # K76: the row selected, its menu opened, as a Constraints row's is.
    discard rt.actOnVisual(VisualAct(kind: vaHistorySelect, index: t.index),
                           outcome)
    rt.openContextMenu(pixelHistoryEntryContextMenu(t.index), event.row,
                       event.col, outcome)
    return true
  # K73: a row's press is the pointer keymap's (`pixel-history.activate`).
  discard rt.pressElement(event, panePixelHistory, ekRow, "",
                          ContextTarget(pane: panePixelHistory,
                                        index: int64(t.index)), outcome)
  true

proc pressShaderDebug(rt: TuiRuntime; event: MouseEvent;
                      outcome: var RuntimeOutcome): bool =
  if event.button != mbLeft or not rt.app.shaderDebug.loaded:
    return false
  rt.app.layoutBinding.focus = paneShaderDebug
  discard rt.focus.focusPaneKind(paneShaderDebug)
  let (_, screen) = rt.shaderDebugScreen()
  let t = screen.shaderTargetAt(event.row, event.col)
  if t.kind == vtShaderButton:
    # K74: the button runs the operation it carries, on its own step.
    discard rt.pressElement(event, paneShaderDebug, ekButton,
                            "shader-debug.step",
                            ContextTarget(pane: paneShaderDebug,
                                          text: $t.button), outcome)
  true

proc revealHistory(rt: TuiRuntime; row: int) =
  let (_, screen) = rt.pixelHistoryScreen()
  rt.app.pixelHistory.scrollTop =
    rt.app.pixelHistory.revealHistoryRow(screen.listRows, row)

proc scrollPixelHistory(rt: TuiRuntime; delta: int;
                        outcome: var RuntimeOutcome) =
  let (_, screen) = rt.pixelHistoryScreen()
  rt.app.pixelHistory.scrollTop = clampHistoryTop(
    rt.app.pixelHistory.rows.len, rt.app.pixelHistory.scrollTop + delta,
    screen.listRows)
  outcome.repaint = true

proc runVisualKeyOperation(rt: TuiRuntime; pane: PaneKind; operation: string;
                           outcome: var RuntimeOutcome): bool =
  ## The list keys in the Pixel History (a row's cursor; `list.activate`
  ## navigates) and the Shader Debug pane (the step: next / previous, first /
  ## last). Answers whether `operation` was the pane's.
  case pane
  of panePixelHistory:
    let m = rt.app.pixelHistory
    if m.rows.len == 0:
      return false
    let (_, screen) = rt.pixelHistoryScreen()
    let page = max(1, screen.listRows - 1)
    let at = m.selected
    let target =
      case operation
      of "list.focus-next": (if at < 0: 0 else: min(at + 1, m.rows.len - 1))
      of "list.focus-previous": (if at < 0: 0 else: max(at - 1, 0))
      of "list.focus-first": 0
      of "list.focus-last": m.rows.len - 1
      of "list.focus-page-down": min(max(at, 0) + page, m.rows.len - 1)
      of "list.focus-page-up": max(max(at, 0) - page, 0)
      of "list.activate": -2
      of "context-menu.open": -4
      else: -3
    if target == -3:
      return false
    if target == -4:
      # K76 from the keyboard: the selected row's menu, beside it.
      if at < 0:
        rt.note("no row of the Pixel History is selected")
        outcome.repaint = true
        return true
      let row = if screen.listTop >= 0: screen.listTop + at - screen.top
                else: 1
      let area = rt.visualContentArea(panePixelHistory)
      rt.openContextMenu(pixelHistoryEntryContextMenu(at), row,
                         area.col + 2, outcome)
      return true
    if target == -2:
      if at >= 0:
        discard rt.actOnVisual(VisualAct(kind: vaHistoryActivate, index: at),
                               outcome)
      return true
    discard rt.actOnVisual(VisualAct(kind: vaHistorySelect, index: target),
                           outcome)
    rt.revealHistory(target)
    true
  of paneShaderDebug:
    let button =
      case operation
      of "list.focus-next": sbStep
      of "list.focus-previous": sbBack
      of "list.focus-first": sbFirst
      of "list.focus-last": sbLast
      else: return false
    discard rt.actOnVisual(VisualAct(kind: vaShaderStep, button: button),
                           outcome)
    true
  else: false

proc noteEngineRefusal*(rt: TuiRuntime; words: string) =
  ## The engine refused this recording and its graphics opened anyway: said on
  ## the status row, where the terminal says everything else that happened.
  rt.note(words)

proc setVisualReplayPanes*(rt: TuiRuntime; on: bool): bool =
  ## Visual-Replay.md § Activation, on the terminal: the Video Player added
  ## as a tab beside the editor and Pixel History and Shader Debug as tabs
  ## beside the state pane when the recording carries graphics — ADDITIVE,
  ## the user's arrangement otherwise untouched and the tabs they had kept
  ## active — and removed again for one that does not. Whether the layout
  ## changed.
  if not rt.layoutBindingEnabled():
    return false
  let b = rt.app.layoutBinding
  var changed = false
  if on:
    let editorActive = b.layout.tree.contains(paneEditor)
    for (pane, beside) in [(paneVideoPlayer, paneEditor),
                           (panePixelHistory, paneState),
                           (paneShaderDebug, panePixelHistory)]:
      if b.layout.tree.contains(pane):
        continue
      var acted: LayoutAction
      if b.layout.tree.contains(beside):
        acted = b.dispatch(cmdAddPane(pane, after = some(beside)))
        if acted.status == lasApplied:
          # A bare leaf (the editor) gets the tab as a stack of two; one in a
          # stack already took it there.
          discard b.dispatch(cmdMergeIntoStack(pane, beside))
      else:
        acted = b.dispatch(cmdAddPane(pane))
      if acted.status == lasApplied:
        changed = true
    # The user's tabs stay the ones shown (additive placement).
    if editorActive and b.layout.tree.contains(paneEditor):
      discard b.dispatch(cmdActivateTab(paneEditor))
    if b.layout.tree.contains(paneState):
      discard b.dispatch(cmdActivateTab(paneState))
  else:
    for pane in [paneShaderDebug, panePixelHistory, paneVideoPlayer]:
      if b.layout.tree.contains(pane):
        if b.dispatch(cmdRemovePane(pane)).status == lasApplied:
          changed = true
  if changed:
    rt.afterLayoutCommit()
    rt.rebuildFocus()
  changed

proc showVisualPane*(rt: TuiRuntime; pane: PaneKind) =
  ## Bring a Visual Replay pane's tab forward (a picked pixel shows its
  ## history), keeping the focus where it is.
  if not rt.layoutBindingEnabled():
    return
  let b = rt.app.layoutBinding
  if b.layout.tree.contains(pane) and
     b.dispatch(cmdActivateTab(pane)).status == lasApplied:
    rt.afterLayoutCommit()
    # The tab brought forward is now its stack's pane on screen: the focus
    # ring is re-derived so a press on it can focus it. Left stale, the ring
    # still named the tab it replaced, the press's `focusPaneKind` found no
    # region, and the row's operation (`pixel-history.activate`, whose table
    # wants the pane focused) was "not available in the terminal".
    rt.rebuildFocus()

proc openWorkingFileAt*(rt: TuiRuntime; path: string; line, col: int): string =
  ## PLAT-55 (K35): a working-tree file opened in Edit mode's editor — the
  ## `:e` route (`editServices.readFile`, `EditSession.openFile`) — with the
  ## caret at `line:col` (1-based; `col` <= 0 for none), kept in view, and
  ## the editor focused. "" when it opened, else why not. `path` is
  ## absolute; it must lie inside the project the services read.
  let root = rt.app.projectRoot
  var rel = path
  if root.len > 0:
    let prefix = if root.endsWith("/"): root else: root & "/"
    if path.startsWith(prefix):
      rel = path[prefix.len .. ^1]
    elif path.startsWith("/"):
      return path & " is outside the project (" & root & ")"
  if rt.editServices.readFile.isNil:
    return "this session cannot read " & rel
  let opened = rt.editServices.readFile(rel)
  if not opened.ok:
    return opened.message
  if rt.app.editSession.isNil:
    rt.app.editSession = rt.newEditSessionHere(rt.keymapModel)
  let rows = max(1, rt.sourcePaneRows())
  discard rt.app.editSession.openFile(rel, opened.text, rows)
  let buf = rt.app.editSession.activeBuffer()
  if not buf.isNil:
    buf.moveCaretTo(max(1, line) - 1, max(1, col) - 1)
    buf.followCaret(rows, rt.app.editorSettings.scrollMarginOf)
  rt.app.fileTree.openPath = rel
  discard rt.focus.focusPaneKind(paneEditor)
  ""

proc openReadOnlyDocument*(rt: TuiRuntime; uri, text: string): string =
  ## A read-only virtual document (a CI log, `ct-ci://run/<id>/log`, or one
  ## process's, `ct-ci://run/<id>/process/<pid>/log`) opened in the editor,
  ## as the desktop opens it in a read-only tab of its editor area
  ## (`ui/ci_panel.openCiLogEditorTab`): the buffer read-only
  ## (`openVirtualReadOnly`), the editor brought forward and focused. "" when
  ## it opened, else why not.
  ##
  ## EDIT MODE ONLY. Debug mode's editor draws the recording's source, not
  ## the edit session's buffers, so a document opened there would be on no
  ## screen; the caller says so instead.
  if rt.app.modes.product != pmEdit:
    return CiLogNeedsEditModeReason
  if rt.app.editSession.isNil:
    rt.app.editSession = rt.newEditSessionHere(rt.keymapModel)
  discard rt.app.editSession.openVirtualReadOnly(uri, text,
                                                 max(1, rt.sourcePaneRows()))
  rt.revealEditor()
  discard rt.focus.focusPaneKind(paneEditor)
  ""

proc refreshReadOnlyDocument*(rt: TuiRuntime; uri, text: string): bool =
  ## An open read-only virtual document re-filled with `text`, its lines
  ## having arrived after it was opened; nothing is opened or focused.
  ## Whether it changed.
  if rt.app.editSession.isNil:
    return false
  rt.app.editSession.refreshVirtualReadOnly(uri, text)

proc isDocumentOpen*(rt: TuiRuntime; path: string): bool =
  ## Whether the edit session has a buffer open at `path`.
  not rt.app.editSession.isNil and rt.app.editSession.indexOfPath(path) >= 0

proc placeReadOnlyCaret*(rt: TuiRuntime; uri: string; line: int): bool =
  ## The caret of the open read-only virtual document `uri` put at the start
  ## of `line` (1-based, clamped to the document), and kept in view: where a
  ## CI log's Follow output and Next error put the desktop's
  ## `EditorVM.cursorLine`. Nothing is opened or focused. Whether `uri` is
  ## open read-only.
  if rt.app.editSession.isNil or line < 1:
    return false
  let at = rt.app.editSession.indexOfPath(uri)
  if at < 0 or not rt.app.editSession.buffers[at].readOnly:
    return false
  let buf = rt.app.editSession.buffers[at]
  buf.moveCaretTo(max(1, min(line, buf.lineCount)) - 1, 0)
  # The rows of THIS document's pane: a log re-filled behind a plain file
  # still has its toolbar row over its lines.
  buf.followCaret(max(1, rt.sourcePaneRowsFor(uri)),
                  rt.app.editorSettings.scrollMarginOf)
  true

proc constraintsPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                                  screen: ConstraintsPaneScreen] =
  ## PLAT-62: the Constraints pane below its strip, and where the painter put
  ## its parts — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneConstraints)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintConstraints(g, result.area, rt.app.constraints)

proc testResultsChordFor*(rt: TuiRuntime; operation: string): string =
  ## Live router-resolved shortcut chord for a Test Results row operation.
  rt.router.chordFor(operation, rt.sessionFacts, testResultsScopePath(),
                     rt.navMode, "")

proc actOnTests*(rt: TuiRuntime; act: TestsAct;
                 outcome: var RuntimeOutcome): TestsActResult =
  ## CTFEAT-M3: hand `act` to the host (`TuiApp.testsAct`), which runs it
  ## through `TestResultsVM` and refreshes the pane.
  outcome.repaint = true
  if rt.app.testsAct.isNil:
    rt.note("this window has no Test Results pane host")
    return
  result = rt.app.testsAct(act)
  if result.note.len > 0:
    rt.note(result.note)
  if result.opened:
    rt.hasDockKeys = false
    if rt.layoutBindingEnabled():
      rt.app.layoutBinding.focus = paneEditor
    discard rt.focus.focusPaneKind(paneEditor)

proc actOnConstraints*(rt: TuiRuntime; act: ConstraintsAct;
                       outcome: var RuntimeOutcome): ConstraintsActResult =
  ## PLAT-62: hand `act` to the host (`TuiApp.constraintsAct`), which does it
  ## through the window's `ConstraintsVM` and refreshes the pane; its words go
  ## to the status line and a copied name or location to the clipboard. An
  ## opened source gives the editor the keys.
  outcome.repaint = true
  if rt.app.constraintsAct.isNil:
    rt.note("this window has no Constraints pane host")
    return
  result = rt.app.constraintsAct(act)
  if result.copied.len > 0:
    rt.copyToClipboard(result.copied, "the row")
  if result.note.len > 0:
    rt.note(result.note)
  if result.opened:
    # The editor has the keys now (the line it opened is where the reader
    # goes next), as a Problems row's open gives them to it.
    rt.hasDockKeys = false
    if rt.layoutBindingEnabled():
      rt.app.layoutBinding.focus = paneEditor
    discard rt.focus.focusPaneKind(paneEditor)

proc ciPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                         screen: CiPaneScreen] =
  ## CTFEAT-M4: the CI pane below its strip, and where the painter put its
  ## rows — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneCi)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintCiPane(g, result.area, rt.app.ci)

proc ciTopOf(m: CiPaneModel; listRows: int): int =
  ## The first row the painter shows (`paintCiPane`'s clamp).
  max(0, min(m.scrollTop, max(0, m.rows.len - listRows)))

proc keepCiSelected(rt: TuiRuntime) =
  ## CTFEAT-M4: the selected CI row kept in view.
  let (_, screen) = rt.ciPaneScreen()
  let rows = max(1, screen.listRows)
  let sel = rt.app.ci.selected
  if sel < 0:
    return
  let top = ciTopOf(rt.app.ci, rows)
  if sel < top:
    rt.app.ci.scrollTop = sel
  elif sel >= top + rows:
    rt.app.ci.scrollTop = sel - rows + 1

proc actOnCi*(rt: TuiRuntime; act: CiAct;
              outcome: var RuntimeOutcome): CiActResult =
  ## CTFEAT-M4: hand `act` to the host (`TuiApp.ciAct`), which does it through
  ## the window's `CiPanelVM` and refreshes the pane.
  outcome.repaint = true
  if rt.app.ciAct.isNil:
    rt.note("this window has no CI pane host")
    return
  result = rt.app.ciAct(act)
  if result.note.len > 0:
    rt.note(result.note)

proc keepConstraintSelected(rt: TuiRuntime) =
  ## PLAT-62: the selected row kept in view.
  let (_, screen) = rt.constraintsPaneScreen()
  let m = rt.app.constraints
  rt.app.constraints.scrollTop = m.revealIndex(screen.listRows, m.selected)

proc scrollConstraints(rt: TuiRuntime; delta: int;
                       outcome: var RuntimeOutcome) =
  ## PLAT-62: the wheel over the Constraints pane scrolls its list.
  let (_, screen) = rt.constraintsPaneScreen()
  rt.app.constraints.scrollTop = clampConstraintsTop(
    rt.app.constraints.rows.len, rt.app.constraints.scrollTop + delta,
    screen.listRows)
  outcome.repaint = true

proc requestsPaneScreen*(rt: TuiRuntime): tuple[area: CellArea,
                                               screen: RequestsPaneScreen] =
  ## PLAT-58: the Requests pane's rows below its strip, and where the painter
  ## put its parts — the arithmetic a press is read back with.
  let under = rt.paneAreaOf(paneRequests)
  result.area = CellArea(col: under.col, row: under.row + 1,
                         width: under.width, height: max(0, under.height - 1))
  if result.area.width <= 0:
    return
  var g = newStyledGrid(result.area.col + result.area.width,
                        result.area.row + result.area.height)
  result.screen = paintRequests(g, result.area, rt.app.requests)

proc actOnRequests*(rt: TuiRuntime; act: RequestsAct;
                    outcome: var RuntimeOutcome): RequestsActResult =
  ## PLAT-58: hand `act` to the host (`TuiApp.requestsAct`), which does it
  ## through the session's `RequestPanelVM` and refreshes the pane (every pane,
  ## when the debugger moved); its words go to the status line and a copied
  ## URL to the clipboard.
  outcome.repaint = true
  if rt.app.requestsAct.isNil:
    rt.note("this session has no Requests pane")
    return
  result = rt.app.requestsAct(act)
  if result.copied.len > 0:
    rt.copyToClipboard(result.copied, "the URL")
  if result.note.len > 0:
    rt.note(result.note)

proc showRequestsWindow(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## PLAT-58: the list's rows moved (the wheel, the scrollbar, a kept
  ## selection): the host reports them to the ViewModel, which asks the
  ## engine for that window of a completed recording.
  let (_, screen) = rt.requestsPaneScreen()
  rt.app.requests.scrollTop = clampRequestsTop(rt.app.requests.total,
    rt.app.requests.scrollTop, screen.listRows)
  if not rt.app.requestsAct.isNil and screen.listRows > 0:
    discard rt.app.requestsAct(RequestsAct(kind: rakShow,
      position: rt.app.requests.scrollTop, rows: screen.listRows))
  outcome.repaint = true

proc scrollRequests(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## PLAT-58: the wheel over the Requests pane scrolls its list.
  rt.app.requests.scrollTop = rt.app.requests.scrollTop + delta
  rt.showRequestsWindow(outcome)

proc keepRequestSelected(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## PLAT-58: the selected request kept in view.
  let (_, screen) = rt.requestsPaneScreen()
  let m = rt.app.requests
  let top = m.revealPosition(screen.listRows, m.selected)
  if top != clampRequestsTop(m.total, m.scrollTop, screen.listRows):
    rt.app.requests.scrollTop = top
    rt.showRequestsWindow(outcome)

proc revealRequestsPane*(rt: TuiRuntime): bool =
  ## PLAT-58 (Request-Panel.md § N.2, RS-M4): a recording that serves
  ## requests brings the pane on screen once — the docked REQUESTS pane opened
  ## at its edge (`cmdOpenDocked`, as the desktop docks it), its tab brought
  ## forward when the arrangement places it. Whether the layout changed.
  if not rt.layoutBindingEnabled():
    return false
  let b = rt.app.layoutBinding
  let at = b.layout.dockedIndex(paneRequests)
  let acted =
    if at >= 0:
      if b.layout.docked[at].open: return false
      b.dispatch(cmdOpenDocked(paneRequests))
    elif b.layout.tree.contains(paneRequests):
      b.dispatch(cmdActivateTab(paneRequests))
    else:
      return false
  if acted.status == lasApplied:
    rt.afterLayoutCommit()
    rt.rebuildFocus()
    return true
  false

proc openRequestsField(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## PLAT-58: the URL field — `:requests` alone, a press on the field,
  ## `list.filter` with the pane focused: the pane shown and the omnibox
  ## opened on `:requests <the current search>` (Request-Panel.md § N.4).
  rt.showPane(paneRequests, outcome)
  rt.openOmnibar(":requests " & rt.app.requests.search)
  outcome.repaint = true

# ---------------------------------------------------------------------------
# PLAT-61: the Shell pane (CodeTracer-Shell.md §7.5). The pane paints a value
# (`views/shell_session_pane`); every act goes to the host's `ShellVM`
# (`TuiApp.shellAct`), which owns the session.
# ---------------------------------------------------------------------------

proc shellPaneArea*(rt: TuiRuntime): CellArea =
  ## The Shell pane's rows below its strip — its header, then the output — or
  ## an empty area when it is not on screen.
  let under = rt.paneAreaOf(paneShell)
  if under.width <= 0 or under.height <= 1:
    return CellArea()
  CellArea(col: under.col, row: under.row + 1, width: under.width,
           height: under.height - 1)

proc shellPanePainted*(rt: TuiRuntime): seq[string] =
  ## The Shell pane's output rows as the painter draws them now, the gutter
  ## first (`paintShellPane`) — what a test reads back.
  let area = rt.shellPaneArea()
  if area.width <= 0:
    return
  var g = newStyledGrid(area.col + area.width, area.row + area.height)
  paintShellPane(g, area, rt.app.shellPane)

proc actOnShell*(rt: TuiRuntime; act: ShellAct;
                 outcome: var RuntimeOutcome): ShellActResult =
  ## Hand `act` to the host (`TuiApp.shellAct`), which does it through the
  ## session's `ShellVM` and refreshes the pane; its words go to the status
  ## line.
  outcome.repaint = true
  if rt.app.shellAct.isNil:
    rt.note("this session has no shell")
    return
  result = rt.app.shellAct(act)
  if result.note.len > 0:
    rt.note(result.note)

proc shellOwnsToken*(rt: TuiRuntime; token: string): bool =
  ## The focused, running Shell pane takes every key (§7.5) — before the
  ## keymap, so `Tab`, `Ctrl+C` and the arrows are the shell's — unless a
  ## menu, the omnibox, a prompt or an overlay is open over it.
  if rt.app.menu.isOpen or rt.app.omnibar.isOpen or rt.prompt.open or
     rt.app.content.open or rt.terminalInfo.open:
    return false
  let (had, focused) = rt.focus.focusedPane()
  had and focused == paneShell and rt.app.shellPane.loaded and
    rt.app.shellPane.state == sssRunning

proc routeTokenToShell*(rt: TuiRuntime; token: string;
                        outcome: var RuntimeOutcome): bool =
  ## One token to the shell: a named key through the model's key table
  ## (`keyBytes`, the prefix), text with no key name (`é`, a paste) as it
  ## came. False when the key is CodeTracer's after all (the prefix was
  ## armed) or the token is no key.
  let (isMouse, _) = decodeMouse(token)
  if isMouse or token.len == 0:
    return false
  let name = rt.keyOf(token)
  var act = ShellAct(kind: shaKey, chord: name)
  if name.len == 0:
    if token[0] < ' ' or token[0] == '\x7f':
      return false             # a terminal's reply, not a key
    act = ShellAct(kind: shaText, text: token)
  not rt.actOnShell(act, outcome).toApp

# ---------------------------------------------------------------------------
# M71 (#838): the panes whose whole content is in hand — State, Files, VCS —
# keep an ORDINARY scrollbar (Scrollbar-Scrubbers.md §2), drawn by their
# painters in their last column while they overflow (§4), pressed by the
# same §3 rule as every list pane's (a press centres the row at its
# fraction, the held thumb drags), and scrolled by the wheel without focus
# (CodeTracer-TUI.md §4.4). Each is read back from its own painter, re-run on
# a scratch grid, so a press and the drawing cannot disagree.
# ---------------------------------------------------------------------------

const InHandPanes = {paneState, paneFileTree, paneVcs}

const NearBarCells = 3
  ## PLAT-70 Part H (§7.5): how close to a vertical bar the pointer wakes it.

type InHandTrack = object
  ## An in-hand pane's scrollbar as its painter drew it.
  model: ScrubberModel
    ## Every row the pane lists, the view's top and height.
  col, top, rows: int
    ## The track's column and its rows; `col` is -1 while the rows fit.

proc inHandTrack(rt: TuiRuntime; pane: PaneKind; under: CellArea):
    InHandTrack =
  ## Pane `pane`'s scrollbar, for the pane painted in `under` (its strip row
  ## first, as `shell.paintPane` hands it out).
  result = InHandTrack(col: -1)
  if under.width <= 0 or under.height <= 1:
    return
  var g = newStyledGrid(under.col + under.width, under.row + under.height)
  case pane
  of paneState:
    let s = paintVariables(g, under, rt.app.variables)
    result = InHandTrack(model: s.scrubberOf, col: s.trackCol,
                         top: under.row + 1, rows: s.bodyHeight)
  of paneFileTree:
    let s = paintFileTree(g, under, rt.app.fileTree)
    result = InHandTrack(model: s.scrubberOf, col: s.trackCol,
                         top: under.row + 1, rows: s.bodyRows)
  of paneVcs:
    # The VCS pane has no heading of its own: it is painted BELOW the strip
    # (`shell`'s `belowStrip`).
    let content = CellArea(col: under.col, row: under.row + 1,
                           width: under.width, height: under.height - 1)
    let s = paintVcsPane(g, content, rt.app.vcs)
    result = InHandTrack(model: s.scrubberOf, col: s.trackCol,
                         top: content.row, rows: content.height)
  else: discard

proc setInHandTop(rt: TuiRuntime; pane: PaneKind; top: int) =
  case pane
  of paneState: rt.app.variables.scrollTop = top
  of paneFileTree: rt.app.fileTree.scrollTop = top
  of paneVcs: rt.app.vcs.scrollTop = top
  else: discard

proc inHandLoaded(rt: TuiRuntime; pane: PaneKind): bool =
  ## Whether the pane draws its rows (else the shell left its rectangle to
  ## something else, and a gesture there is not the pane's).
  case pane
  of paneState: not rt.app.variables.isEmpty
  of paneFileTree: not rt.app.fileTree.isEmpty
  of paneVcs: rt.app.vcs.loaded
  else: false

proc vcsHistoryWindow*(rt: TuiRuntime): VcsHistoryWindow =
  ## The VCS pane's history window on the current screen — what the host
  ## reports as the history list's viewport (Viewport-Driven-Loading V6, the
  ## terminal's reporter is the layout projection): the rows of the pane's
  ## rectangle below its tab strip, as `inHandTrack` paints it, and the
  ## commits its scroll position has passed. `rows` 0 when the pane is not
  ## on screen (another tab of its stack shown, or closed), so the host keeps
  ## the viewport it last reported instead of reporting an unmeasured one.
  let under = rt.paneAreaOf(paneVcs)
  if under.width <= 0 or under.height <= 1:
    return
  vcsHistoryWindow(CellArea(col: under.col, row: under.row + 1,
                            width: under.width, height: under.height - 1),
                   rt.app.vcs)

proc scrollInHand(rt: TuiRuntime; pane: PaneKind; under: CellArea;
                  delta: int; outcome: var RuntimeOutcome) =
  ## The wheel over the pane: rows, as a scroll does (§3.4 — only the track
  ## and the thumb are scrubber gestures), kept inside the pane's rows.
  let t = rt.inHandTrack(pane, under)
  rt.setInHandTop(pane, clamp(t.model.firstVisible + delta, 0,
                              t.model.maxFirstVisible))
  outcome.repaint = true

proc routeVariablesResize(rt: TuiRuntime; event: MouseEvent;
                          outcome: var RuntimeOutcome): bool =
  ## PLAT-51: the Variables pane's name / value separator held — each motion
  ## puts the separator under the pointer (the name column's width), the
  ## release ends it (the desktop's column resize).
  if not rt.app.variablesResize.active:
    return false
  if event.kind == mekPress:
    rt.app.variablesResize.active = false
    return false
  let area = rt.app.variablesResize.area
  let cells = max(1, event.col - area.col - nameFieldColumn())
  rt.app.variablesNameCells = cells
  rt.app.variables.nameCells = cells
  if event.kind != mekMotion:
    rt.app.variablesResize.active = false
  outcome.repaint = true
  true

# ---------------------------------------------------------------------------
# PLAT-70 Part B — the table panes' cut cells, their full text, and the Event
# Log's column widths (Horizontal-Overflow.md §5)
# ---------------------------------------------------------------------------

const TablePanes = {paneState, paneEventLog, paneCalltrace}
  ## The panes whose cells truncate with `…` (§5).

proc tablePaneName(pane: PaneKind): string =
  ## A pane's name in a `DetailToggle` / a hover: the names the panes' own
  ## modules use.
  case pane
  of paneState: DetailPaneName
  of paneEventLog: EventLogTableName
  of paneCalltrace: CallTracePaneName
  else: ""

proc chordOfOperation(rt: TuiRuntime; name: string): string =
  ## The chord that runs operation `name` where the focus is now (KL-8).
  rt.router.chordFor(name, rt.sessionFacts, rt.scopePath, rt.navMode, "")

type TableCellHit = object
  found: bool
  pane: PaneKind
  cut: CutCell
  bodyRows: int

proc tableCellAt(rt: TuiRuntime; row, col: int): TableCellHit =
  ## The cut cell drawn at `(row, col)` in a table pane, as that pane's
  ## painter drew it (re-run on a scratch grid, so the hit is the paint's).
  let geometry = rt.paintedGeometry()
  let (onPane, region, under) = geometry.paneAt(row, col)
  if not onPane or region.pane notin TablePanes or
     not under.contains(row, col):
    return
  var g = newStyledGrid(under.col + under.width, under.row + under.height)
  var cuts: seq[CutCell] = @[]
  var body = 0
  case region.pane
  of paneState:
    if rt.app.variables.isEmpty: return
    let screen = paintVariables(g, under, rt.app.variables)
    cuts = screen.cuts
    body = screen.bodyHeight
  of paneEventLog:
    if not rt.app.eventLog.hasContent: return
    let screen = paintEventLog(g, under, rt.app.eventLog)
    cuts = screen.cuts
    body = screen.bodyHeight
  of paneCalltrace:
    if rt.app.callTrace.isEmpty: return
    cuts = paintCallTraceScreen(g, under, rt.app.callTrace).cuts
    body = rt.app.callTrace.callTraceBodyRows(under)
  else: return
  let i = cuts.cutCellAt(row, col)
  if i < 0:
    return
  TableCellHit(found: true, pane: region.pane, cut: cuts[i], bodyRows: body)

proc cellHoverPointer(rt: TuiRuntime; event: MouseEvent; nowMs: int64;
                      outcome: var RuntimeOutcome) =
  ## §5.3: the pointer passing over the screen (`?1003` motion, no button) —
  ## a truncated cell under it starts the 500 ms clock; anywhere else hides
  ## a shown tooltip.
  let hit = rt.tableCellAt(event.row, event.col)
  let changed =
    if hit.found:
      rt.app.cellHoverAnchor = (hit.cut.row, hit.cut.col, hit.bodyRows)
      rt.app.cellHover.pointerOver(tablePaneName(hit.pane), hit.cut.key,
                                   hit.cut.column, hit.cut.full, true, nowMs)
    else:
      # Build-Output-Pane.md §3.9: over a build diagnostic's underlined span
      # in the Edit pane, its messages — the pointer's hover, on the same
      # clock as a truncated cell's.
      let area = rt.paintedAreaOf(paneEditor)
      let over = if rt.app.modes.product == pmEdit and
                    area.contains(event.row, event.col):
                   rt.wrappedEditPaneModel().diagnosticHoverAt(area, event.row,
                                                            event.col)
                 else: (line: 0, text: "")
      if over.text.len > 0:
        rt.app.cellHoverAnchor = (event.row, event.col,
                                  max(1, area.row + area.height - event.row))
        rt.app.cellHover.pointerOver("edit", $over.line, "diagnostics",
                                     over.text, true, nowMs)
      else:
        rt.app.cellHover.pointerOver("", "", "", "", false, nowMs)
  if changed:
    rt.app.cellTooltip = CellTooltip()
    outcome.repaint = true

proc tickCellHover*(rt: TuiRuntime; nowMs: int64): bool =
  ## The hover's clock: the tooltip shows once the pointer has rested
  ## `HoverDelayMs` on a truncated cell. True when the screen changed. Never
  ## in the screen-reader mode (§9.4 SR-D4): the detail gesture shows the
  ## full value instead.
  if rt.caps.screenReader:
    discard rt.app.cellHover.dismiss()
    return false
  if not rt.app.cellHover.tick(nowMs):
    return false
  let a = rt.app.cellHoverAnchor
  let view = tooltipView(rt.app.cellHover.full, rt.width, a.bodyRows,
                         rt.chordOfOperation("list.copy"), terminalMeasure)
  rt.app.cellTooltip = CellTooltip(lines: view.lines, row: a.row, col: a.col)
  true

proc cellHoverDueMs*(rt: TuiRuntime): int64 =
  ## When `tickCellHover` next has something to do, -1 for never.
  rt.app.cellHover.dueMs

proc dismissCellHover(rt: TuiRuntime): bool =
  ## A key or a press: the tooltip goes (§5.3).
  result = rt.app.cellHover.dismiss()
  rt.app.cellTooltip = CellTooltip()

proc openDetail(rt: TuiRuntime; pane: PaneKind; key, column: string): bool =
  ## §5.3: the row's full text under it — again closes it; one row at a time
  ## (opening one closes any other pane's). True when it is now open.
  let name = tablePaneName(pane)
  var toggle = case pane
               of paneState: rt.app.variables.detail
               of paneEventLog: rt.app.eventLog.detail
               else: rt.app.callTrace.detail
  result = toggle.toggleDetail(name, key, column)
  rt.app.variables.detail = DetailToggle()
  rt.app.eventLog.detail = DetailToggle()
  rt.app.callTrace.detail = DetailToggle()
  let chord = rt.chordOfOperation("list.copy")
  case pane
  of paneState:
    rt.app.variables.detail = toggle
    rt.app.variables.copyChord = chord
  of paneEventLog:
    rt.app.eventLog.detail = toggle
    rt.app.eventLog.copyChord = chord
  else:
    rt.app.callTrace.detail = toggle
    rt.app.callTrace.copyChord = chord

proc routeEllipsisClick(rt: TuiRuntime; event: MouseEvent;
                        outcome: var RuntimeOutcome): bool =
  ## §5.3: a left press on a cut cell's `…` opens (or closes) its row's
  ## detail. A press anywhere else in the cell is the row's ordinary click.
  if event.kind != mekPress or event.button != mbLeft:
    return false
  let hit = rt.tableCellAt(event.row, event.col)
  if not hit.found or [hit.cut].ellipsisAt(event.row, event.col) < 0:
    return false
  discard rt.openDetail(hit.pane, hit.cut.key, hit.cut.column)
  outcome.repaint = true
  true

proc showDetail(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `list.show-detail`: the FOCUSED row's full text, under it (§5.3) — the
  ## variable under the cursor, the selected event, the call the debugger is
  ## in.
  outcome.repaint = true
  let (had, focused) = rt.focus.focusedPane()
  if not had or focused notin TablePanes:
    rt.note("Show Detail works in the Variables, Event Log and Call Trace panes")
    return
  var key = ""
  case focused
  of paneState:
    key = rt.app.variables.focused
    if key.len == 0: key = rt.app.variables.selected
  of paneEventLog:
    let (ok, ev) = rt.app.eventLog.rowAt(rt.app.eventLog.selected)
    if ok: key = $ev.index
  else:
    let at = rt.app.callTrace.currentTraceIndex
    if at >= 0: key = $at
  if key.len == 0:
    rt.note("no row is selected here to show")
    return
  discard rt.openDetail(focused, key, "")

proc eventLogArea(rt: TuiRuntime): CellArea =
  rt.paneAreaOf(paneEventLog)

proc resizeEventLogColumn(rt: TuiRuntime; arg: string;
                          outcome: var RuntimeOutcome) =
  ## `table.resize-column([column,]delta)` on the Event Log (§5.2): the named
  ## column, else the focused one, by `delta` cells from the width it is
  ## drawn at.
  outcome.repaint = true
  let target = rt.app.eventLog.columns.columnResizeTarget(arg)
  if not target.ok:
    rt.note(target.message)
    return
  let area = rt.paintedAreaOf(paneEventLog)
  var current = 0
  # PLAT-70 Part I: the width the column is DRAWN at (the fit's).
  var g = newStyledGrid(area.col + max(1, area.width), area.row + max(1, area.height))
  for (c, _, w) in paintEventLog(g, area, rt.app.eventLog).columnCells:
    if c == target.col: current = w
  discard rt.app.eventLog.columns.resizeColumn(target.col, target.delta, current)
  rt.note(rt.describeWidth(target.col))

proc routeEventLogResize(rt: TuiRuntime; event: MouseEvent;
                         outcome: var RuntimeOutcome): bool =
  ## §5.2: an Event Log column separator held — each motion puts the
  ## separator under the pointer (the column's width, never under
  ## `MinColumnCells`), the release ends it and remembers the widths.
  if not rt.app.eventLogResize.active:
    return false
  if event.kind == mekPress:
    rt.app.eventLogResize.active = false
    return false
  let r = rt.app.eventLogResize
  discard rt.app.eventLog.columns.setColumnWidth(r.column, event.col - r.startCol)
  if event.kind != mekMotion:
    rt.app.eventLogResize.active = false
    rt.note(rt.describeWidth(r.column))
  outcome.repaint = true
  true

proc scrollEventLog(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## The wheel over the Event Log: rows, as a scroll does (Scrollbar-
  ## Scrubbers.md §3.4 — only the track and the thumb are scrubber gestures).
  let area = rt.paneAreaOf(paneEventLog)
  var g = newStyledGrid(area.col + area.width, area.row + area.height)
  let screen = paintEventLog(g, area, rt.app.eventLog)
  let body = max(1, screen.bodyHeight)
  let top = event_log.clampScrollTop(rt.app.eventLog.scrollTop + delta,
                           rt.app.eventLog.knownTotal, body)
  rt.app.eventLog.scrollTop = top
  rt.app.eventLog.ensureWindow(top, body)
  rt.app.eventLog.releaseOutside(top, body)
  outcome.repaint = true

proc buildOperationTables(rt: TuiRuntime)

func buttonOf(event: MouseEvent): PressButton =
  case event.button
  of mbMiddle: prMiddle
  of mbRight: prSecondary
  else: prPrimary

func gestureOf(event: MouseEvent): string =
  ## A press as the pointer keymap names it, modifiers and all.
  pointerGesture(event.buttonOf, event.ctrl, event.shift, event.alt)

func plainGestureOf(event: MouseEvent): string =
  ## The same press without its modifiers.
  pointerGesture(event.buttonOf, false, false, false)

proc pointerOperation(rt: TuiRuntime; event: MouseEvent; pane: PaneKind;
                      kind: ElementKind; scope = ""): EditingResolution =
  ## The operation a press on this element runs (`pointer_rows`, a user's
  ## `keybindings.json`). A modified press with no row of its own is the plain
  ## gesture: a Ctrl+click on a row is still a click on it.
  ## `scope` names the press's scope when it is not a pane's (`TopBarScope`).
  let path = @[element(ekWindow, "window"),
               pane(if scope.len > 0: scope else: $pane), element(kind, "")]
  let facts = rt.sessionFacts
  result = rt.router.routePointer(facts, path, rt.navMode, gestureOf(event))
  if result.kind != erOperation:
    result = rt.router.routePointer(facts, path, rt.navMode, plainGestureOf(event))

proc runPointer(rt: TuiRuntime; event: MouseEvent; pane: PaneKind;
                kind: ElementKind; target: ContextTarget;
                outcome: var RuntimeOutcome;
                menu = ContextMenuModel(); scope = ""): bool =
  ## **A PRESS ON AN ELEMENT, THROUGH THE ROUTER** (Input-Routing §5.1): its
  ## operation is the pointer keymap's, performed by the operation tables. A
  ## context click opens the element's `menu`. Answers whether it was taken.
  let res = rt.pointerOperation(event, pane, kind, scope)
  if res.kind != erOperation:
    return false
  if res.operation == "context-menu.open":
    if menu.entries.len == 0:
      return false
    rt.openContextMenu(menu, event.row, event.col, outcome)
    return true
  if '.' notin res.operation:
    return false
  if rt.operations.isNil:
    rt.buildOperationTables()
  outcome.repaint = true
  let answer = rt.operations.invoke(
    TerminalCall(name: res.operation, argument: res.argument, target: target,
                 pointer: true), outcome)
  case answer.kind
  of oiRan: discard
  of oiDisabled: rt.note(answer.reason)
  of oiAbsent:
    rt.note("`" & res.operation & "` (" & operationLabelOf(res.operation) &
            ") is not available in the terminal")
  answer.kind != oiAbsent

proc pressElement(rt: TuiRuntime; event: MouseEvent; pane: PaneKind;
                  kind: ElementKind; operation: string; target: ContextTarget;
                  outcome: var RuntimeOutcome; scope = ""): bool =
  ## **A PRESS ON AN ELEMENT THAT DECLARES ITS OPERATION** (Input-Routing §5.1):
  ## the hit test found the element and what it is; a pointer row for the
  ## gesture (a user's `keybindings.json`, the base's) decides first, and a
  ## plain primary press runs the element's own `operation` by name through the
  ## operation tables — a transport button's step, a Shader Debug button's.
  if rt.runPointer(event, pane, kind, target, outcome, scope = scope):
    return true
  if operation.len == 0 or event.button != mbLeft:
    return false
  if rt.operations.isNil:
    rt.buildOperationTables()
  outcome.repaint = true
  let answer = rt.operations.invoke(
    TerminalCall(name: operation, target: target, pointer: true), outcome)
  case answer.kind
  of oiRan: discard
  of oiDisabled: rt.note(answer.reason)
  of oiAbsent:
    rt.note("`" & operation & "` (" & operationLabelOf(operation) &
            ") is not available in the terminal")
  answer.kind != oiAbsent

proc routeEventLogClick(rt: TuiRuntime; area: CellArea; event: MouseEvent;
                        outcome: var RuntimeOutcome): bool =
  ## K24 / K25 / K26: a left click on an event goes to it (`eventJump`, the
  ## desktop's row click); a right click shows its whole content (the desktop
  ## opens it in a read-only editor view); a left click on a column's header
  ## orders the log by it, again to reverse (the desktop's DataTables order).
  ## (A press on its scrollbar is the bar's — `routeScrollbars`, PLAT-70
  ## Part H.)
  let (ok, row, screen) = eventRowAt(rt.app.eventLog, area, event.row)
  if not ok:
    # PLAT-70 Part B (Horizontal-Overflow.md §5.2): a press on a separator
    # holds it — the motion that follows resizes the column to its left.
    let (onSeparator, sepColumn) = screen.separatorAt(event.row, event.col)
    if onSeparator and event.button == mbLeft:
      var startCol = 0
      for (c, at, _) in screen.columnCells:
        if c == sepColumn: startCol = at
      rt.app.eventLogResize = (active: true, column: sepColumn,
                               startCol: startCol)
      outcome.repaint = true
      return true
    let (onHeader, column) = screen.headerColumnAt(event.row, event.col)
    if onHeader:
      return rt.runPointer(event, paneEventLog, ekHeader,
                           ContextTarget(pane: paneEventLog, index: int64(ord(column))),
                           outcome)
    return false
  let ev = row.event
  rt.app.eventLog.selected = row.index
  rt.runPointer(event, paneEventLog, ekRow,
                ContextTarget(pane: paneEventLog, index: ev.index, tick: ev.tick,
                              path: ev.file, line: ev.line, text: ev.content),
                outcome)

proc toggleInlineAt(rt: TuiRuntime; path: string; line, column: int;
                    outcome: var RuntimeOutcome) =
  ## `toggle-inline-breakpoint` at `line:column`: the engine's in Debug, the edit
  ## session's in Edit mode. The column rule is `sdk/breakpoints`'.
  if rt.app.modes.product == pmEdit:
    let lastColumn = max(1, cellWidthOf(rt.app.editPaneModel().lineAt(line)) + 1)
    let col = min(max(1, column), lastColumn)
    if col < 2:
      discard rt.app.editSession.togglePointAt(path, line)
    else:
      discard rt.app.editSession.toggleInlinePointAt(path, line, col)
    rt.note("inline breakpoint toggled at " & path & ":" & $line & ":" & $col)
    outcome.repaint = true
  else:
    let text = rt.app.source.heldTextAt(line)
    outcome.requestClick(PaneClickRequest(kind: pcToggleInlineBreakpoint,
                                          path: path, line: line,
                                          column: max(1, column),
                                          lastColumn: cellWidthOf(text) + 1))

proc inlineChord(rt: TuiRuntime): string =
  ## The active base's chord for the inline entry, the user's rows included.
  rt.chordOfOperation("editor.toggle-inline-breakpoint")

proc nimTraceDocument(rt: TuiRuntime): tuple[path: string;
                                              lines: seq[string]] =
  ## The editor's document for Nim tracing: its file, absolute, and its
  ## lines — Edit mode's buffer, or the recording's file in Debug mode.
  let buf = rt.editorBuffer()
  if buf.isNil:
    return (rt.app.source.path, @[])
  var path = buf.path
  if path.len > 0 and not path.isAbsolute:
    let root = if rt.editServices.projectDir.isNil: getCurrentDir()
               else: rt.editServices.projectDir()
    path = root / path
  (path, buf.lines)

proc nimTraceEntriesAt(rt: TuiRuntime; path: string; lines: seq[string];
                       line, column: int): seq[NimTraceEntry] =
  ## The editor menu's Nim trace entries at `line:column`, hinted with the
  ## active base's chords.
  let r = rt
  nimTraceEntriesOf(availableNimTraceActions(path, lines, line, column),
                    proc(op: string): string = r.chordOfOperation(op))

proc runNimTrace(rt: TuiRuntime; action: NimTraceAction; line = 0;
                 column = 0) =
  ## An `editor.trace-*` operation (its chord, the palette, the editor
  ## menu): the caret's line and column — or the menu's — traced by the
  ## host; the status line says what happened.
  let doc = rt.nimTraceDocument()
  let buf = rt.editorBuffer()
  if doc.path.len == 0:
    rt.note(nimTraceLabelOf(action) & ": there is no file in the editor")
    return
  let at = if line > 0: line elif not buf.isNil: buf.caretLine
           else: rt.editorCaretLine()
  let col = if line > 0: max(1, column)
            elif not buf.isNil: buf.caretColumn + 1
            else: 1
  if rt.editServices.startNimTrace.isNil:
    rt.note(nimTraceLabelOf(action) & ": this window runs no Nim compiler")
    return
  rt.note(rt.editServices.startNimTrace(
    NimTraceRequest(action: action, path: doc.path, line: at, column: col),
    doc.lines))

proc editorTextMenu(rt: TuiRuntime; target: SourceClickTarget):
    ContextMenuModel =
  ## The editor menu on `target`'s line, with the line's breakpoint state and
  ## the word under the pointer (`callTokenAt`).
  let src = rt.app.source
  let mark = src.markFor(target.line)
  var inFile, any = false
  for p in rt.app.points.rows:
    if p.kind == PointKindBreakpoint:
      any = true
      if p.path == src.path: inFile = true
  let onLine: LineBreakpoint =
    case mark
    of gmBreakpoint: lbEnabled
    of gmBreakpointDisabled: lbDisabled
    else: lbNone
  let (token, tokenError) = callTokenAt(target.lineText, target.column,
                                        rust = src.path.endsWith(".rs"))
  editorTextContextMenu(src.path, target.line, lineText = target.lineText,
                        column = target.column, token = token,
                        tokenError = tokenError, breakpoint = onLine,
                        fileHasBreakpoints = inFile, anyBreakpoints = any,
                        inlineBreakpoint = (target.line, target.column) in src.columnMarks,
                        inlineChord = rt.inlineChord(),
                        nimTrace = rt.nimTraceEntriesAt(
                          src.path, rt.nimTraceDocument().lines,
                          target.line, target.column),
                        # §E15: a Nim source of a replay this window can ask
                        # to expand a macro in.
                        macroExpansion = src.path.endsWith(".nim") and
                          not rt.app.toggleMacroExpansion.isNil)

proc lineValues(target: SourceClickTarget): seq[NamedValue] =
  for v in target.values:
    result.add (v.name, v.value)

proc sourceWithView(rt: TuiRuntime): SourcePaneModel =
  ## The source pane's model with its document's horizontal view (PLAT-70),
  ## so a press is read back at the column it was painted at.
  result = rt.app.source
  let buf = rt.debugBuffer()
  if not buf.isNil and buf.path == result.path:
    result.hview = buf.hview
  rt.wrapSourceModel(result)

proc placeCaret(rt: TuiRuntime; path: string; line, column: int) =
  ## The read-only editor's caret onto `line:column` (1-based) of `path`:
  ## the caret of the file's document (`debugBuffer`), so the keys move it
  ## from there and a drag selects from there.
  let buf = rt.debugBuffer()
  if not buf.isNil and buf.path == path:
    buf.moveCaretTo(line - 1, column - 1)
    rt.syncCaretFrom(buf)
  else:
    rt.app.caret = (path, line, column)

# ---------------------------------------------------------------------------
# M73 (#840): THE DEBUG-MODE SOURCE PANE'S WINDOW, MOVED BY THE USER
#
# The pane draws `SourceVM`'s window (`source_binding`: `viewportTop =
# vm.visibleFirstLine`), and until M73 only a stop moved it
# (`editor_surface.followAndRequest`). The wheel was routed to four other
# panes, the scroll keys answered for two, the caret scrolled a document
# window this pane does not draw, and there was no vertical bar. Each input
# below says what it asks for (`SourceScroll`); the host moves `SourceVM` and
# serves the lines the window then lacks (`tui_session.scrollSource`), as it
# serves a stop's. The execution pointer is never moved by any of it.
# ---------------------------------------------------------------------------

const SourceWheelRows* = 3
  ## Lines one wheel notch scrolls the source — the call trace's, the event
  ## log's and the terminal output's (`CallTraceWheelRows`,
  ## `TerminalWheelRows`): the common terminal default.

proc sourceWindowShown(rt: TuiRuntime): bool =
  ## Whether the editor pane draws the recording's source READ-ONLY now:
  ## Debug mode, a file on it, and its document not made writable — `Ctrl+E`
  ## hands the pane to the edit pane (`editorPaneModel`), which draws its
  ## document's own window and is not this milestone's (the issue's "Edit
  ## mode is not part of this report").
  if rt.app.modes.product != pmDebug or rt.app.source.isEmpty:
    return false
  if not rt.app.editSession.isNil:
    let at = rt.app.editSession.indexOfPath(rt.app.source.path)
    if at >= 0 and not rt.app.editSession.buffers[at].doc.isReadOnly:
      return false
  true

proc requestSourceScroll(rt: TuiRuntime; scroll: SourceScroll;
                         outcome: var RuntimeOutcome) =
  outcome.sourceScroll = scroll
  outcome.repaint = true

# ---------------------------------------------------------------------------
# PLAT-70 Part H (Scrollbar-Scrubbers.md §7): EVERY scrollbar of every pane,
# one implementation. The panes' painters record each bar they draw
# (`scrollbar_styles.paintBar` → `ShellScreen.bars`); the pointer is
# hit-tested against those, so the hover states, the grab (its offset kept),
# the track's two rules, the held page's repeat and the fade's wake are the
# same code for the Event Log, the editor, Find in Files and the rest. A pane
# contributes only `applyBarTop` — how its view moves to a first visible row
# (or column) — because that is the one thing that differs: the Event Log
# fetches the window it lands on, the editor asks the session to scroll, the
# Call Trace pages its section in.
# ---------------------------------------------------------------------------

proc scrollbarFrame*(rt: TuiRuntime): ScrollbarFrame =
  ## What this frame's bars are drawn with: the options, the pointer's
  ## state, and each pane's fade.
  let s = rt.scrollbars
  result = ScrollbarFrame(options: s.options, pointer: s.pointer)
  for pane in PaneKind:
    result.faded[pane] = float32(1.0 - s.fades[pane].visibility(s.options))

proc barScreen(rt: TuiRuntime): ShellScreen =
  ## The screen as the last frame drew it, for reading bars back: the
  ## frame's model (`shellScreenOf`) without its side effects — no caret
  ## follow, no highlight scheduling — so a mouse report never moves
  ## anything by being hit-tested.
  var model = rt.app.shellModel(rt.width, rt.height)
  rt.editorPaneModel(model, follow = false)
  if rt.shownZoom.active or rt.hostingPane:
    model.layout = rt.zoomedTreeOf(model.layout)
    model.docked = rt.zoomedDocked(model.docked)
  let (hasFocus, focused) = rt.focus.focusedPane()
  model.hasFocus = hasFocus
  model.focused = focused
  model.scrollbars = rt.scrollbarFrame()
  model.glyphs = glyphProfileOf(rt.caps)
  model.ambiguous = ambiguousPolicyOf(rt.caps)
  model.topBar.glyphs = model.glyphs
  model.topBar.mode = rt.caps.mode
  shellScreen(model, rt.width, rt.height)

proc applyBarTop(rt: TuiRuntime; bar: BarSpot; top: int;
                 outcome: var RuntimeOutcome) =
  ## Move pane `bar.pane`'s view so its first visible row (vertical) or
  ## column (horizontal) is `top`. The VIEW only (§3.5, HO-4).
  let rows = bar.model.visible
  case bar.axis
  of axVertical:
    case bar.pane
    of paneEventLog:
      let before = rt.app.eventLog.fetchCount
      rt.app.eventLog.scrollTop = top
      rt.app.eventLog.ensureWindow(top, rows)
      rt.app.eventLog.releaseOutside(top, rows)
      rt.app.listScrubFetches += rt.app.eventLog.fetchCount - before
    of paneCalltrace:
      rt.app.callTrace.scrollTop = top
      rt.app.callTraceAtEnd = top >= bar.model.maxFirstVisible
      rt.app.callTrace.follow = false
      rt.app.callTraceScrolled = true
      outcome.pagesCallTrace = true
    of paneSearch:
      rt.app.search.scrollTop = top
    of paneTestResults:
      rt.app.tests.scrollTop = top
    of paneRequests:
      # PLAT-58: the view moves; the host reports the rows it now shows.
      rt.app.requests.scrollTop = top
      rt.showRequestsWindow(outcome)
    of paneAgentActivity:
      rt.scrollAgentTo(top)
    of paneProblems:
      rt.app.problems.scrollTop = top
    of paneLowLevelCode:
      # PLAT-60: the listing's view moves; nothing is fetched.
      rt.app.lowLevel.scrollTop = top
    of paneMacroExpansion:
      # §E15: the expansions' view moves; nothing is fetched.
      rt.app.macroExpansion.scrollTop = top
    of paneCi:
      rt.app.ci.scrollTop = top
    of paneVerification:
      # PLAT-63: the list's view moves.
      rt.app.verification.scrollTop = top
    of paneConstraints:
      rt.app.constraints.scrollTop = top
    of paneBuildOutput:
      rt.app.buildPane.scrollTop = top
    of paneEditor:
      rt.requestSourceScroll(SourceScroll(kind: sskTo, top: top + 1), outcome)
    of InHandPanes:
      rt.setInHandTop(bar.pane, top)
    of paneTerminalOutput:
      rt.app.terminalOutput.scrollTop = top
      rt.app.terminalOutput.follow = false
      rt.app.terminalOutput.ensureShown(rows)
    of paneShell:
      # PLAT-61: the scrollback's view moves; the shell does not.
      discard rt.actOnShell(ShellAct(kind: shaScrollTo, top: top), outcome)
    else: discard
  of axHorizontal:
    discard rt.scrollPaneView(bar.pane, proc(v: var HorizontalView): bool =
      v.setViewport(bar.cells)
      v.scrollBy(top - v.leftCol))
  outcome.repaint = true

proc barFraction(bar: BarSpot; event: MouseEvent): float =
  ## The pointer along `bar` as the scrubber model's track fraction — to the
  ## pixel where the terminal reports pixels (DECSET 1016).
  if event.pixel:
    let m = mouseMetrics()
    let units = bar.cells * 8
    let pos =
      if bar.axis == axVertical: (event.py / m.cellH - float(bar.at)) * 8.0
      else: (event.px / m.cellW - float(bar.at)) * 8.0
    trackFractionAt(clamp(int(pos), 0, units - 1), units)
  else:
    trackFractionAt(bar.cellAlong(event.row, event.col), bar.cells)

proc findBar(bars: seq[BarSpot]; pane: PaneKind; axis: BarAxis):
    tuple[found: bool, bar: BarSpot] =
  for b in bars:
    if b.pane == pane and b.axis == axis:
      return (true, b)

proc nearBar(bar: BarSpot; row, col: int): bool =
  ## The pointer is approaching `bar` (§7.5): within `NearBarCells` cells of
  ## it, level with it.
  case bar.axis
  of axVertical:
    row >= bar.at and row < bar.at + bar.cells and
      col >= bar.origin - NearBarCells and col <= bar.origin
  of axHorizontal:
    col >= bar.at and col < bar.at + bar.cells and
      row >= bar.origin - 1 and row <= bar.origin

proc noteBarsPainted*(rt: TuiRuntime; bars: seq[BarSpot]) =
  ## After a frame: a bar whose view moved since the last frame — a wheel, a
  ## key, a find, a jump — wakes its pane's bars (§7.5: they fade in when the
  ## pane scrolls, by any means).
  var present: array[PaneKind, array[BarAxis, bool]]
  for b in bars:
    present[b.pane][b.axis] = true
    let top = b.model.firstVisible
    let shown = rt.scrollbars.shownTops[b.pane][b.axis]
    if shown >= 0 and shown != top:
      rt.scrollbars.fades[b.pane].wake(rt.scrollbars.clockMs)
    # PLAT-70 Part I (Horizontal-Overflow.md §5.5, Scrollbar-Scrubbers §7.5):
    # a table pane's sideways bar that was not in the last frame appeared
    # because the columns no longer fit — it fades in, as a scroll's would.
    if rt.scrollbars.paintedValid and b.axis == axHorizontal and
       b.pane in TableViewPanes and not rt.scrollbars.present[b.pane][b.axis]:
      rt.scrollbars.fades[b.pane].wake(rt.scrollbars.clockMs)
    rt.scrollbars.shownTops[b.pane][b.axis] = top
  rt.scrollbars.present = present
  rt.scrollbars.painted = bars
  rt.scrollbars.paintedValid = true

proc setBarPointer(rt: TuiRuntime; p: BarPointer;
                   outcome: var RuntimeOutcome) =
  if p != rt.scrollbars.pointer:
    rt.scrollbars.pointer = p
    outcome.repaint = true

proc pressBar(rt: TuiRuntime; bar: BarSpot; event: MouseEvent; nowMs: int64;
              outcome: var RuntimeOutcome) =
  ## A press on `bar` (§7.4). On the thumb (either button) the thumb is
  ## grabbed where it was taken; on the track the left button follows
  ## `scrollbar-click` and the middle button the other rule: the jump (the
  ## press then holds the thumb by its middle) or a page toward the pointer,
  ## repeated while held.
  let o = rt.scrollbars.options
  let f = bar.barFraction(event)
  let cell = bar.cellAlong(event.row, event.col)
  rt.scrollbars.fades[bar.pane].wake(nowMs)
  if o.onThumb(bar, cell):
    rt.scrollbars.grab = BarGrab(active: true, pane: bar.pane, axis: bar.axis,
                                 offset: bar.model.grabOffset(f))
  else:
    let rule = if event.button == mbLeft: o.click else: o.click.otherRule
    case rule
    of tcJump:
      rt.applyBarTop(bar, bar.model.clickAt(f), outcome)
      rt.scrollbars.grab = BarGrab(active: true, pane: bar.pane,
                                   axis: bar.axis,
                                   offset: bar.model.jumpGrabOffset)
    of tcPage:
      let dir = bar.model.pageDirection(f)
      let top = bar.model.pageToward(f, dir)
      if top >= 0:
        rt.applyBarTop(bar, top, outcome)
      rt.scrollbars.paging = BarHold(pane: bar.pane, axis: bar.axis)
      rt.scrollbars.paging.hold.start(f, dir, nowMs)
  let state = if rt.scrollbars.grab.active: bsHeld else: bsHoverTrack
  rt.setBarPointer(BarPointer(active: true, pane: bar.pane, axis: bar.axis,
                              state: state), outcome)
  outcome.repaint = true

proc routeScrollbars(rt: TuiRuntime; event: MouseEvent; nowMs: int64;
                     outcome: var RuntimeOutcome): bool =
  ## Every mouse report, before the panes see it: a held thumb or paging
  ## press owns the pointer until released; otherwise the bar under the
  ## pointer takes a press, and any motion updates the hover state and wakes
  ## the bars it comes near. True when the report was a scrollbar's.
  rt.scrollbars.clockMs = max(rt.scrollbars.clockMs, nowMs)
  if rt.app.menu.isOpen or rt.app.omnibar.isOpen or rt.prompt.open:
    return false
  # Another gesture in flight owns the pointer (a pane dragged, a divider
  # held, a selection or a column being drawn): no bar is read back, which
  # also keeps a live drag's frames as cheap as they were.
  if not rt.scrollbars.grab.active and not rt.scrollbars.paging.hold.active:
    let b = rt.app.layoutBinding
    if rt.app.textDrag or rt.app.variablesResize.active or
       rt.app.eventLogResize.active or
       (not b.isNil and b.interaction.kind in GestureInteractions):
      return false
  # A passing pointer (most reports, under any-motion tracking) is read
  # against the bars of the frame on screen; a press, a held thumb and a held
  # paging press against the bars as they are now.
  let passing = event.kind == mekMotion and event.button != mbLeft and
                not rt.scrollbars.grab.active and
                not rt.scrollbars.paging.hold.active
  let bars = if passing and rt.scrollbars.paintedValid: rt.scrollbars.painted
             else: rt.barScreen().bars
  # A HELD THUMB follows the pointer wherever it goes, until released.
  if rt.scrollbars.grab.active:
    let g = rt.scrollbars.grab
    let (found, bar) = bars.findBar(g.pane, g.axis)
    case event.kind
    of mekMotion:
      if found:
        rt.applyBarTop(bar, bar.model.grabbedTop(bar.barFraction(event),
                                                 g.offset), outcome)
    of mekRelease:
      rt.scrollbars.grab.active = false
      let over = found and bar.contains(event.row, event.col)
      rt.setBarPointer(
        if over: BarPointer(active: true, pane: g.pane, axis: g.axis,
                            state: (if rt.scrollbars.options.onThumb(
                                      bar, bar.cellAlong(event.row,
                                                         event.col)):
                                      bsHoverThumb else: bsHoverTrack))
        else: BarPointer(), outcome)
    of mekPress:
      rt.scrollbars.grab.active = false
      rt.setBarPointer(BarPointer(), outcome)
      return false
    rt.scrollbars.fades[g.pane].wake(nowMs)
    outcome.repaint = true
    return true
  # A HELD PAGING PRESS: the pointer may move along the track; the release
  # ends it. The repeat itself is the tick's (`tickScrollbars`).
  if rt.scrollbars.paging.hold.active:
    let h = rt.scrollbars.paging
    let (found, bar) = bars.findBar(h.pane, h.axis)
    case event.kind
    of mekMotion:
      if found:
        rt.scrollbars.paging.hold.fraction = bar.barFraction(event)
    of mekRelease, mekPress:
      rt.scrollbars.paging.hold.active = false
    return true
  # The pointer's bar, if any; entering a pane or nearing a bar wakes it.
  var under = (found: false, bar: BarSpot())
  for b in bars:
    if b.contains(event.row, event.col):
      under = (true, b)
    elif b.nearBar(event.row, event.col):
      rt.scrollbars.fades[b.pane].wake(nowMs)
  var inPane = false
  for b in bars:
    if rt.paintedAreaOf(b.pane).contains(event.row, event.col):
      if not rt.scrollbars.pointerPane.found or
         rt.scrollbars.pointerPane.pane != b.pane:
        rt.scrollbars.fades[b.pane].wake(nowMs)
        outcome.repaint = true
      rt.scrollbars.pointerPane = (true, b.pane)
      inPane = true
      break
  if not inPane:
    # Left every pane with a bar: coming back into one wakes it again.
    rt.scrollbars.pointerPane.found = false
  if not under.found:
    rt.setBarPointer(BarPointer(), outcome)
    return false
  let bar = under.bar
  rt.scrollbars.fades[bar.pane].wake(nowMs)
  let thumb = rt.scrollbars.options.onThumb(
    bar, bar.cellAlong(event.row, event.col))
  rt.setBarPointer(BarPointer(active: true, pane: bar.pane, axis: bar.axis,
                              state: (if thumb: bsHoverThumb
                                      else: bsHoverTrack)), outcome)
  if event.kind != mekPress:
    return false
  if event.button in {mbLeft, mbMiddle}:
    rt.pressBar(bar, event, nowMs, outcome)
  # Any other button on a bar is the bar's, and does nothing.
  true

proc tickScrollbars*(rt: TuiRuntime; nowMs: int64): RuntimeOutcome =
  ## The loop's clock for the scrollbars: a held paging press pages again
  ## when due; every pane's fade moves toward where it is going. `repaint`
  ## when the screen changed; the host applies the outcome as a token's (a
  ## page of the editor is a source scroll the session makes).
  rt.scrollbars.clockMs = max(rt.scrollbars.clockMs, nowMs)
  if not rt.scrollbars.started:
    rt.scrollbars.started = true
    for pane in PaneKind:
      rt.scrollbars.fades[pane] = initFade(nowMs)
  let o = rt.scrollbars.options
  if rt.scrollbars.paging.hold.due(nowMs):
    let h = rt.scrollbars.paging
    let (found, bar) = rt.barScreen().bars.findBar(h.pane, h.axis)
    let top = if found: bar.model.pageToward(h.hold.fraction, h.hold.dir)
              else: -1
    if top < 0:
      rt.scrollbars.paging.hold.active = false
    else:
      rt.applyBarTop(bar, top, result)
      rt.scrollbars.paging.hold.repeated(nowMs)
      rt.scrollbars.fades[h.pane].wake(nowMs)
  for pane in PaneKind:
    let held = (rt.scrollbars.pointer.active and
                rt.scrollbars.pointer.pane == pane) or
               (rt.scrollbars.grab.active and rt.scrollbars.grab.pane == pane)
    let before = rt.scrollbars.fades[pane].level
    discard rt.scrollbars.fades[pane].stepFade(o, nowMs, held)
    if rt.scrollbars.fades[pane].level != before:
      result.repaint = true

proc scrollbarDueMs*(rt: TuiRuntime): int64 =
  ## When `tickScrollbars` next has something to do, -1 for never: a frame
  ## from now while a fade moves or a paging press is held, else when the
  ## first resting bar starts fading out.
  let s = rt.scrollbars
  let now = s.clockMs
  if s.paging.hold.active:
    return min(s.paging.hold.dueMs, now + FadeFrameMs)
  result = -1
  for pane in PaneKind:
    let f = s.fades[pane]
    let held = (s.pointer.active and s.pointer.pane == pane) or
               (s.grab.active and s.grab.pane == pane)
    let target = f.fadeTarget(s.options, now, held)
    let due =
      if f.level != target: now + FadeFrameMs
      else: f.nextFadeMs(s.options)
    if due >= 0 and (result < 0 or due < result):
      result = due

proc followCaretInSource(rt: TuiRuntime; buf: EditBuffer;
                         before: (int, int); outcome: var RuntimeOutcome) =
  ## The read-only caret moved (a key, a find): the drawn window follows it
  ## by the least amount (`SourceVM.followCursor`), so it cannot leave the
  ## screen. `buf.followCaret` scrolls the DOCUMENT's own window, which the
  ## Debug-mode pane does not draw; that was the gap. A key that did not move
  ## the caret (a copy, a refused edit) does not scroll: after a wheel the
  ## user's window is theirs until the caret moves (Monaco's rule too).
  if buf.isNil or not buf.doc.isReadOnly or buf.path != rt.app.source.path or
     not rt.sourceWindowShown:
    return
  if (buf.caretLine, buf.caretColumn) == before:
    return
  rt.requestSourceScroll(SourceScroll(kind: sskFollowCaret,
                                      line: buf.caretLine,
                                      column: buf.caretColumn + 1), outcome)

proc pointerBuffer(rt: TuiRuntime): EditBuffer =
  ## The document a press on the editor pane acts on, in either product mode.
  if rt.app.modes.product == pmEdit:
    if rt.app.editSession.isNil: nil else: rt.app.editSession.activeBuffer()
  else:
    rt.debugBuffer()

type
  EditorPress = object
    ## A press on the editor pane, hit-tested, in the terminal's cells.
    line: int
    gutterCell: int
    gutterWidth: int
    column: int
    pixelColumn: float

proc editorPressAt(rt: TuiRuntime; under: CellArea; row, col: int):
    tuple[press: EditorPress; target: SourceClickTarget] =
  if rt.app.modes.product == pmEdit:
    let h = rt.wrappedEditPaneModel().editPaneHitAt(under, row, col)
    result.press = EditorPress(line: h.line, gutterCell: h.gutterCell,
                               gutterWidth: h.gutterWidth, column: h.column,
                               pixelColumn: h.pixelColumn)
    result.target = SourceClickTarget(value: -1)
  else:
    let t = rt.sourceWithView().sourceClickTargetAt(under, row, col)
    result.press = EditorPress(line: t.line, gutterCell: t.gutterCell,
                               gutterWidth: t.gutterWidth, column: t.column,
                               pixelColumn: t.pixelColumn)
    result.target = t

proc pointerHitOf(p: EditorPress; buf: EditBuffer; event: MouseEvent): PointerHit =
  ## The press as the shared model takes it. A cell names no caret boundary, so
  ## without DECSET 1016 the word is the cell rule's (MC.3); a pixel report
  ## names the boundary nearest the pixel.
  let zone =
    if p.gutterCell < 0: gzNone
    else: terminalGutterGeometry(p.gutterWidth, GutterMarkCells).gutterZoneAt(
      p.gutterCell)
  result.line = p.line
  result.element =
    case zone
    of gzGlyph: peGutterGlyph
    of gzLineNumber: peGutterLineNumber
    else: peText
  var view = max(1, p.column) - 1
  if event.pixel and result.element == peText:
    view = max(0, int(round(event.px / mouseMetrics().cellW - p.pixelColumn)))
  else:
    result.cellHit = result.element == peText
  result.displayColumn = view
  if not buf.isNil:
    result.offset = buf.doc.offsetAtView(p.line - 1, view)

proc lineHasMark(rt: TuiRuntime; line: int): GutterMark =
  if rt.app.modes.product == pmEdit:
    rt.app.editPaneModel().markFor(line)
  else:
    rt.app.source.markFor(line)

proc noteSelection(rt: TuiRuntime; buf: EditBuffer;
                   outcome: var RuntimeOutcome) =
  if not buf.isNil:
    rt.syncCaretFrom(buf)
  outcome.repaint = true

proc routeTextDrag(rt: TuiRuntime; event: MouseEvent;
                   outcome: var RuntimeOutcome): bool =
  ## A press held on the editor owns the pointer until it is released: each
  ## motion extends the selection a whole unit at a time (`dragEditor`,
  ## Editor-Pane.md MC.4), past the pane's edges too.
  if not rt.app.textDrag:
    return false
  if event.kind == mekPress:
    rt.app.textDrag = false
    return false
  let buf = rt.pointerBuffer()
  let geometry = rt.paintedGeometry()
  var area = CellArea()
  for i, region in geometry.projection.regions:
    if region.pane == paneEditor: area = paneUnderStrip(geometry, i)
  if not buf.isNil and area.width > 0:
    let row = clamp(event.row, area.row, area.row + area.height - 1)
    let col = clamp(event.col, area.col, area.col + area.width - 1)
    let at = rt.editorPressAt(area, row, col).press
    if at.line >= 1:
      rt.app.editorSettings.applyTo(buf.doc.state)
      let hit = at.pointerHitOf(buf, event)
      discard rt.app.editorPointer.dragEditor(buf.doc, hit, rt.pointerClockMs)
      rt.syncCaretFrom(buf)
    outcome.repaint = true
  if event.kind == mekRelease:
    rt.app.textDrag = false
    rt.app.editorPointer.releaseEditor()
  true

proc routeGutterHover(rt: TuiRuntime; event: MouseEvent;
                      outcome: var RuntimeOutcome) =
  ## Gesture 7a, under `?1003`: the pointer passing over the glyph column of an
  ## unmarked line draws the hint. Where the terminal reports no motion there is
  ## no hint, and a press still toggles.
  var element = peText
  var line = 0
  let geometry = rt.paintedGeometry()
  for i, region in geometry.projection.regions:
    if region.pane == paneEditor:
      let area = paneUnderStrip(geometry, i)
      if area.contains(event.row, event.col):
        let at = rt.editorPressAt(area, event.row, event.col).press
        if at.gutterCell >= 0:
          line = at.line
          element = at.pointerHitOf(nil, event).element
  if rt.app.editorPointer.hoverEditor(element, line, line > 0 and
                                rt.lineHasMark(line) != gmNone):
    rt.app.source.hintLine = rt.app.editorPointer.hintLine
    outcome.repaint = true

proc runEditorEffect(rt: TuiRuntime; action: PointerAction; press: EditorPress;
                     target: SourceClickTarget; event: MouseEvent;
                     outcome: var RuntimeOutcome): bool =
  ## The half of a press that is not a selection. Debug's go to the engine; Edit
  ## mode has none, and its breakpoints are the edit session's, which the next
  ## session sends.
  let editing = rt.app.modes.product == pmEdit
  let buf = rt.pointerBuffer()
  let path = if editing: (if buf.isNil: "" else: buf.path)
             else: rt.app.source.path
  let line = press.line
  case action.effect
  of pfNone:
    not action.fresh
  of pfSelected:
    rt.app.textDrag = rt.app.editorPointer.held
    rt.noteSelection(buf, outcome)
    true
  of pfToggleBreakpoint:
    if editing:
      let placed = rt.app.editSession.togglePointAt(path, line)
      rt.note((if placed: "breakpoint at " else: "removed the breakpoint at ") &
              path & ":" & $line)
      outcome.repaint = true
    else:
      outcome.requestClick(PaneClickRequest(kind: pcToggleBreakpoint,
                                            path: path, line: line))
    true
  of pfSetBreakpointEnabled:
    # The desktop's right click enables or disables a breakpoint that is there,
    # and does nothing on a line without one.
    let mark = rt.lineHasMark(line)
    if mark notin {gmBreakpoint, gmBreakpointDisabled, gmBreakpointTracepoint}:
      return false
    if editing:
      discard rt.app.editSession.setPointEnabled(path, line,
                                                 mark == gmBreakpointDisabled)
      outcome.repaint = true
    else:
      outcome.requestClick(PaneClickRequest(
        kind: pcSetBreakpointEnabled, path: path, line: line,
        enabled: mark == gmBreakpointDisabled))
    true
  of pfLineJump:
    if editing:
      return false
    outcome.requestClick(PaneClickRequest(kind: pcLineJump, path: path,
                                          line: line, behaviour: "smart"))
    true
  of pfCallJump:
    if editing:
      return false
    # K15, and the double middle click (gesture 3).
    let (token, err) = callTokenAt(target.lineText, target.column,
                                   rust = path.endsWith(".rs"))
    if token.len == 0:
      if event.button == mbMiddle:
        outcome.requestClick(PaneClickRequest(kind: pcLineJump, path: path,
                                              line: line, behaviour: "smart"))
      else:
        rt.note(if err.len > 0: err & " on line " & $line & "."
                else: NoWordSelected)
        outcome.repaint = true
    else:
      outcome.requestClick(PaneClickRequest(kind: pcCallJump, path: path,
                                            line: line, text: token,
                                            behaviour: "smart"))
    true
  of pfContextMenu:
    rt.noteSelection(buf, outcome)
    if editing:
      # Edit mode's menu holds what makes a recording — the Nim trace
      # entries — and is not opened where the caret offers none.
      let doc = rt.nimTraceDocument()
      let entries = rt.nimTraceEntriesAt(doc.path, doc.lines, target.line,
                                         target.column)
      if entries.len == 0:
        return false
      rt.openContextMenu(editorEditContextMenu(doc.path, target.line,
                                               target.lineText,
                                               target.column, entries),
                         event.row, event.col, outcome)
      return true
    rt.openContextMenu(rt.editorTextMenu(target), event.row, event.col, outcome)
    true

proc routeEditorClick(rt: TuiRuntime; under: CellArea; event: MouseEvent;
                      outcome: var RuntimeOutcome): bool =
  ## Every press on the editor pane, in Debug and in Edit mode: an inline value
  ## keeps its own gestures (K36), and everything else is the shared pointer
  ## model's (Editor-Pane.md § Mouse Gestures, MC.1 – MC.7).
  let editing = rt.app.modes.product == pmEdit
  if not editing and rt.app.source.isEmpty:
    return false
  # A CI log's toolbar (the desktop's log tab toolbar, over its lines): a
  # press on Follow output, Next error or Open trace is the host's, through
  # the window's `EditorVM` (`ci_host_source`), as the desktop's button
  # calls it. A press on a badge, or between the items, does nothing.
  if editing and event.button == mbLeft:
    let control = rt.wrappedEditPaneModel().toolbarItemAt(under, event.row,
                                                          event.col)
    if control.len > 0:
      let buf = rt.pointerBuffer()
      if not buf.isNil:
        discard rt.actOnCi(CiAct(kind: ciaLogControl, rowId: control,
                                 uri: buf.path), outcome)
      return true
  let (press, target) = rt.editorPressAt(under, event.row, event.col)
  if press.line < 1:
    return false
  # K36: AN INLINE VALUE — `ui/flow`'s value: a click goes to the step the
  # line ran at, Ctrl+click pins it, a right click opens its menu.
  if target.value >= 0:
    let v = target.values[target.value]
    let line = press.line
    case event.button
    of mbRight:
      rt.openContextMenu(flowValueContextMenu(rt.app.source.path, line, v.name,
                                              v.value, lineValues(target)),
                         event.row, event.col, outcome)
    of mbLeft:
      if event.ctrl:
        # Ctrl+click on a value is a pointer row (`scratchpad.add-value`).
        discard rt.pressElement(event, paneEditor, ekValue, "",
                                ContextTarget(pane: paneEditor,
                                              expression: v.name, text: v.value),
                                outcome)
      else:
        # The note GPUI's window gives for the same click (`gpui/main.nim`'s
        # inline-value press) — the line's value as the flow recorded it.
        rt.note(v.name & " = " & v.value & " is the value at this step")
        outcome.repaint = true
    else:
      return false
    return true
  let buf = rt.pointerBuffer()
  let button =
    case event.button
    of mbLeft: pbLeft
    of mbMiddle: pbMiddle
    of mbRight: pbRight
    else: return false
  let hit = press.pointerHitOf(buf, event)
  if buf.isNil:
    # No document to select in (no file the recording can serve): the debugger's
    # own gestures still answer.
    var scratch = initEditingDocument("", "")
    let action = rt.app.editorPointer.pressEditor(scratch, PointerPress(
      timeMs: rt.pointerClockMs, button: button,
      mods: pointerModsOf(event.ctrl, event.alt, false), hit: hit,
      documentId: rt.app.source.path, platformCount: NoPlatformCount))
    if action.effect == pfSelected:
      rt.app.editorPointer.held = false
      rt.app.caret = (rt.app.source.path, press.line, max(1, press.column))
      outcome.repaint = true
      return true
    return rt.runEditorEffect(action, press, target, event, outcome)
  rt.app.editorSettings.applyTo(buf.doc.state)
  rt.app.editorPointer.counter.intervalMs = rt.multiClickIntervalMs
  let action = rt.app.editorPointer.pressEditor(buf.doc, PointerPress(
    timeMs: rt.pointerClockMs, button: button,
    mods: pointerModsOf(event.ctrl, event.alt, false), hit: hit,
    documentId: buf.path, platformCount: NoPlatformCount))
  rt.runEditorEffect(action, press, target, event, outcome)

proc openTracepointEditorAt(rt: TuiRuntime; path: string; line: int) =
  ## PLAT-51 (and K13's "Add tracepoint"): the tracepoint editor on `line` —
  ## the prompt with `:tracepoint ` typed, placed on that line (PLAT-50's
  ## route); Enter runs the sweep and its hits are listed as the desktop's
  ## editor lists them under the line.
  rt.app.tracepointAt = (path, line)
  discard rt.openPrompt(pkCommand)
  discard rt.prompt.insert("tracepoint ")
  rt.note("a tracepoint at " & path.extractFilename & ":" & $line &
          " — type its expression and press Enter")

proc routeDockLabelClick(rt: TuiRuntime; geometry: LayoutGeometry;
                         event: MouseEvent;
                         outcome: var RuntimeOutcome): bool =
  ## K42: a right-click on a docked pane's label opens the desktop's strip
  ## menu (`ui/auto_hide`'s `onContextMenu`).
  if event.kind != mekPress or event.button != mbRight:
    return false
  let s = geometry.stripIndexAt(event.row, event.col)
  if s < 0:
    return false
  let strip = geometry.strips[s]
  let i = strip.slotAt(event.row, event.col)
  if i < 0:
    return false
  rt.openContextMenu(dockLabelContextMenu(strip.slots[i].pane, strip.edge),
                     event.row, event.col, outcome)
  true

proc runStateRowClick(rt: TuiRuntime; at: StateCursor;
                      outcome: var RuntimeOutcome)

proc routePaneClick(rt: TuiRuntime; geometry: LayoutGeometry;
                    event: MouseEvent; outcome: var RuntimeOutcome): bool =
  ## A press the layout did not act on (`lasNoGesture`), on a pane's strip or
  ## body, or a dock label: what the desktop does there. Answers whether it
  ## was taken.
  if event.kind != mekPress or
     event.button notin {mbLeft, mbRight, mbMiddle}:
    return false
  if rt.routeDockLabelClick(geometry, event, outcome):
    return true
  # K37: the status line (the desktop's status bar location and its copy
  # button) — a click on it copies the current file's path, as the
  # desktop's copy control does (measured: the path, without the line). The
  # bottom dock labels in that row are the layout's, handled before this.
  if event.row == rt.height - 1 and event.button == mbLeft:
    # PLAT-56 (§3.10): a press on the build indicator reveals Build Output.
    if rt.app.buildStatus.len > 0:
      let frame = rt.shellScreenOf()
      if frame.rows.len > 0:
        let statusRow = frame.rows[^1]
        let at = statusRow.find(rt.app.buildStatus)
        if at >= 0:
          let startCol = textCells(statusRow[0 ..< at])
          if event.col >= startCol and
             event.col < startCol + textCells(rt.app.buildStatus):
            rt.revealBuildPane()
            outcome.repaint = true
            return true
    if rt.app.location.rfind(':') <= 0:
      return false
    # K37: the location is a button carrying its operation.
    return rt.pressElement(event, paneEditor, ekButton, "status.copy-path",
                           ContextTarget(), outcome)
  let (onPane, region, under) = geometry.paneAt(event.row, event.col)
  if not onPane:
    return false
  # K7: a right-click on a TAB opens the tab's menu.
  if event.row == region.area.row:
    if event.button != mbRight:
      return false
    let pane = rt.app.layoutBinding.stripPaneAt(geometry, event.row,
                                                event.col)
    if pane.isNone:
      return false
    rt.openContextMenu(tabContextMenu(pane.get, rt.shownZoom.active),
                       event.row, event.col, outcome)
    return true
  if not under.contains(event.row, event.col):
    return false   # the divider
  case region.pane
  of paneVideoPlayer:
    # PLAT-59: the transport, the scrubbers (held), the picture's picker.
    return rt.pressVideoPlayer(event, outcome)
  of panePixelHistory:
    # PLAT-59: a history row navigates.
    return rt.pressPixelHistory(event, outcome)
  of paneShaderDebug:
    # PLAT-59: the step buttons.
    return rt.pressShaderDebug(event, outcome)
  of paneFileTree:
    # K17 / K18, and K19: a right-click opens the Files pane's menu.
    if event.button notin {mbLeft, mbRight}:
      return false
    let tree = rt.app.fileTree
    if tree.isEmpty:
      return false
    # The row under the press, by the top the painter drew from (M71: the
    # pane scrolls, and `scrollTop` is clamped there).
    var g = newStyledGrid(under.col + under.width, under.row + under.height)
    let i = paintFileTree(g, under, tree).entryIndexAt(event.row)
    if i < 0 or i >= tree.rowCount:
      return false
    if event.button == mbRight:
      rt.openFilesMenu(i, event.row, event.col, outcome)
      return true
    return rt.runPointer(event, paneFileTree, ekRow,
                         ContextTarget(pane: paneFileTree, index: int64(i)),
                         outcome)
  of paneEditor:
    return rt.routeEditorClick(under, event, outcome)
  of paneCalltrace:
    # K22 / K23 (K20 / K21 are the left press in `routeMouseReport`).
    if event.button != mbRight or rt.app.callTrace.isEmpty:
      return false
    let hit = rt.app.callTrace.callTraceHitAt(under, event.row, event.col)
    if hit.kind == cthNone:
      return false
    let local = int(hit.index - rt.app.callTrace.firstIndex)
    if local < 0 or local >= rt.app.callTrace.rows.len:
      return false
    let call = rt.app.callTrace.rows[local].callOf
    if hit.arg >= 0 and hit.arg < call.args.len:
      let a = call.args[hit.arg]
      rt.openContextMenu(callArgumentContextMenu(hit.index, a.name, a.value),
                         event.row, event.col, outcome)
      return true
    return rt.runPointer(event, paneCalltrace, ekRow,
                         ContextTarget(pane: paneCalltrace, index: hit.index),
                         outcome,
                         menu = callTraceContextMenu(call))
  of paneEventLog:
    if event.button notin {mbLeft, mbRight}:
      return false
    return rt.routeEventLogClick(under, event, outcome)
  of paneState:
    # K27 / K28.
    if rt.app.variables.isEmpty:
      return false
    var g = newStyledGrid(under.col + under.width, under.row + under.height)
    let screen = paintVariables(g, under, rt.app.variables)
    # PLAT-51: EVERY DESKTOP VALUE FEATURE HERE TOO (Variable-State-Pane.md,
    # "Every front-end has every value feature").
    let (anyRow, prow) = screen.rowAtScreenRow(event.row)
    if anyRow:
      case prow.kind
      of vrkHistory:
        # A history entry is a NAVIGATION ROW: a click goes to that moment;
        # its menu is the desktop's history row menu.
        if event.button == mbLeft:
          outcome.requestClick(PaneClickRequest(kind: pcSeek,
                                                tick: prow.ticks))
          return true
        if event.button == mbRight:
          rt.openContextMenu(valueHistoryEntryContextMenu(
                               variablePathOf(prow.node.path), prow.note,
                               prow.ticks, path = prow.node.path),
                             event.row, event.col, outcome)
          return true
        return false
      of vrkOrigin:
        if event.button != mbLeft:
          return false
        rt.runStateRowClick(StateCursor(path: prow.node.path, hop: prow.entry),
                            outcome)
        return true
      of vrkAddWatch:
        if event.button != mbLeft:
          return false
        discard rt.openPrompt(pkCommand)
        discard rt.prompt.insert("watch ")
        rt.note("type the expression to watch and press Enter")
        outcome.repaint = true
        return true
      of vrkMore:
        if event.button != mbLeft:
          return false
        # The desktop's load-more row: the next chunk of the members.
        discard rt.app.variables.expandMore(prow.node.path)
        outcome.repaint = true
        return true
      of vrkVariable:
        if event.button == mbLeft:
          case screen.controlAt(rt.app.variables, event.row, event.col)
          of vcHistory:
            return rt.pressElement(event, paneState, ekButton,
                                   "variables.value-history",
                                   ContextTarget(pane: paneState,
                                                 path: prow.node.path), outcome)
          of vcOrigin:
            return rt.pressElement(event, paneState, ekButton,
                                   "variables.value-origin",
                                   ContextTarget(pane: paneState,
                                                 path: prow.node.path), outcome)
          of vcRemoveWatch:
            outcome.requestClick(PaneClickRequest(
              kind: pcWatch, path: prow.node.name, behaviour: "remove"))
            return true
          of vcNameSeparator:
            # The desktop's column resize: the separator is held, and the
            # name column follows the pointer until the release.
            rt.app.variablesResize = (active: true, area: under)
            return true
          of vcNone: discard
      else: discard
    let path = screen.pathAtScreenRow(event.row)
    if path.len == 0:
      return false
    rt.app.variables.selected = path
    rt.app.variables.focused = path
    # `o` acts on the selected variable (`CommandContext.selectedVariable`).
    rt.context.selectedVariable = variablePathOf(path)
    if rt.runPointer(event, paneState, ekRow,
                     ContextTarget(pane: paneState, path: path), outcome,
                     menu = variablesContextMenu(path)):
      return true
    if event.button == mbLeft:
      discard
      outcome.repaint = true
      return true
    return false
  of panePointList:
    # K31: the desktop's click selects the point.
    if event.button != mbLeft or not rt.app.points.loaded:
      return false
    let i = event.row - under.row - 1
    if i < 0 or i >= rt.app.points.rows.len:
      return false
    return rt.pressElement(event, panePointList, ekRow, "",
                           ContextTarget(pane: panePointList, index: int64(i)),
                           outcome)
  of paneScratchpad:
    # K33: the close button removes the value.
    if event.button != mbLeft or not rt.app.scratchpad.loaded:
      return false
    let hit = rt.app.scratchpad.scratchpadHitAt(under, event.row, event.col)
    if hit.row < 0 or not hit.close:
      return false
    return rt.pressElement(event, paneScratchpad, ekButton, "scratchpad.remove",
                           ContextTarget(pane: paneScratchpad,
                                         index: int64(hit.row)), outcome)
  of paneAgentActivity:
    # PLAT-54: a row runs its action (a turn, a run, a test, a tool group
    # opened or closed), a `[button]` its button's (a recording opened, in
    # this tab or a new one; a review entered; an attachment removed); the
    # prompt row opens the omnibox on `/ai `; its `[+]` opens the desktop's
    # "add context" menu (DeepReview-GUI.md §2.2.7); Send / Stop as the
    # desktop's; the scrollbar column is the scrollbar's (`routeScrollbars`).
    # The desktop's panel has no context menu of its own, so a right press
    # opens nothing.
    if event.button != mbLeft or not rt.app.agent.loaded:
      return false
    let (area, screen) = rt.agentPaneScreen()
    let t = rt.app.agent.agentTargetAt(screen, area, event.row, event.col)
    case t.kind
    of atRow, atButton:
      if rt.app.agentPress.isNil:
        return false
      let words = rt.app.agentPress(t.row,
                                    (if t.kind == atButton: t.button else: -1))
      if words.len > 0:
        rt.note(words)
      outcome.repaint = true
      return true
    of atPrompt, atSend:
      rt.openOmnibar(AgentOmnibarPrefix)
      outcome.repaint = true
      return true
    of atAddContext:
      rt.openContextMenu(agentAddContextMenu(rt.agentEditorSelection()),
                         event.row, event.col, outcome)
      return true
    of atStop:
      if not rt.app.agentStop.isNil:
        let words = rt.app.agentStop()
        if words.len > 0:
          rt.note(words)
      outcome.repaint = true
      return true
    of atTrack:
      return true
    of atNone:
      return false
  of paneSearch:
    # PLAT-57 (K35): a result opens at its line; a toggle flips and the
    # search runs again; the field opens the omnibox on `:grep <query>`;
    # the scrubber column moves the view.
    if event.button != mbLeft or not rt.app.search.loaded:
      return false
    let (area, screen) = rt.searchPaneScreen()
    let t = rt.app.search.searchTargetAt(screen, area, event.row, event.col)
    case t.kind
    of stMatch:
      return rt.pressElement(event, paneSearch, ekRow, "",
                             ContextTarget(pane: paneSearch,
                                           index: int64(t.index), path: t.path),
                             outcome)
    of stOption:
      outcome.requestClick(PaneClickRequest(kind: pcSearchOption,
                                            text: t.option))
      return true
    of stQuery:
      rt.openFindInFiles(outcome)
      return true
    of stTrack:
      # PLAT-70 Part H: the scrollbar's (`routeScrollbars`).
      return true
    of stFile, stNone:
      return false
  of paneBuildOutput:
    # PLAT-56 (K35): a line that names a location opens its file at its line
    # and column; the header's controls act; a history entry is shown; the
    # scrollbar is the scrollbars' (`routeScrollbars`). The desktop opens no
    # menu on a line, so a right press does nothing here.
    if event.button != mbLeft or not rt.app.buildPane.loaded:
      return false
    let (area, model, screen) = rt.buildPaneScreen()
    let t = model.buildTargetAt(screen, area, event.row, event.col)
    case t.kind
    of btControl:
      rt.buildCommand((case t.control
                       of bcHistory: bpcHistory
                       of bcRun: bpcRun
                       of bcStop: bpcStop
                       of bcClear: bpcClear
                       of bcFollow: bpcFollow), -1, outcome)
      return true
    of btHistoryItem:
      rt.buildCommand(bpcShow, t.index, outcome)
      return true
    of btLine:
      rt.buildCommand(bpcOpen, t.index, outcome)
      return true
    of btTrack:
      return true
    of btText, btNone:
      return false
  of paneProblems:
    # PLAT-55 (K35): a diagnostic opens its file at its line and is selected
    # (the cursor `next error` continues from); a filter button or Group by
    # File acts on the list; the scrollbar is the scrollbars'
    # (`routeScrollbars`). The desktop opens no menu on a row, so a right
    # press does nothing here.
    if event.button != mbLeft or not rt.app.problems.loaded:
      return false
    let (area, screen) = rt.problemsPaneScreen()
    let t = rt.app.problems.problemsTargetAt(screen, area, event.row,
                                             event.col)
    case t.kind
    of pbRow:
      rt.problemsCommand(pcmOpen, t.index, outcome)
      return true
    of pbFilter:
      rt.problemsCommand(pcmFilter, t.index, outcome)
      return true
    of pbGroup:
      rt.problemsCommand(pcmGroup, -1, outcome)
      return true
    of pbTrack:
      return true
    of pbHeader, pbText, pbNone:
      return false
  of paneMacroExpansion:
    # §E15: a press on an expansion's heading closes it (Toggle Macro
    # Expansion on its call); a press on its lines only focuses the pane.
    if event.button != mbLeft or not rt.app.macroExpansion.loaded:
      return false
    rt.app.layoutBinding.focus = paneMacroExpansion
    let (area, screen) = rt.macroExpansionPaneScreen()
    let i = rt.app.macroExpansion.macroExpansionRowAt(screen, area, event.row,
                                                      event.col)
    if i < 0:
      return false
    let row = rt.app.macroExpansion.rows[i]
    if row.kind == mpHeading:
      rt.toggleMacroExpansionAt(row.callPath, row.callLine, outcome)
    return true
  of paneCi:
    if event.button != mbLeft or not rt.app.ci.loaded:
      return false
    rt.app.layoutBinding.focus = paneCi
    # CTFEAT-M4: the headline reads the runs again (GPUI's `⟳`); a row acts
    # by its kind, as the Desktop panel's click does.
    let (area, screen) = rt.ciPaneScreen()
    if event.row == area.row:
      discard rt.actOnCi(CiAct(kind: ciaRefresh), outcome)
    elif rt.app.ci.authenticated and event.row >= screen.listTop and
         event.row < screen.listTop + screen.listRows:
      let idx = ciTopOf(rt.app.ci, screen.listRows) +
                (event.row - screen.listTop)
      if idx >= 0 and idx < rt.app.ci.rows.len:
        rt.app.ci.selected = idx
        discard rt.actOnCi(CiAct(kind: ciaActivate, index: idx,
                                 rowId: rt.app.ci.rows[idx].id), outcome)
    return true
  of paneLowLevelCode:
    # PLAT-60 (K61 – K63): a press on an instruction goes to the source line
    # it came from (the desktop's click; the listing's cursor goes on it); a
    # right press opens its menu; the header's `sync on` toggles source
    # syncing; the scrollbar is the scrollbars' (`routeScrollbars`).
    if event.button notin {mbLeft, mbRight} or not rt.app.lowLevel.loaded:
      return false
    rt.app.layoutBinding.focus = paneLowLevelCode
    let (area, screen) = rt.lowLevelPaneScreen()
    let t = rt.app.lowLevel.lowLevelTargetAt(screen, area, event.row,
                                             event.col)
    if event.button == mbRight:
      if t.kind != ltInstruction:
        return t.kind != ltNone
      let r = rt.actOnLowLevel(LowLevelAct(kind: llaRowMenu, index: t.index),
                               outcome)
      if r.menu.entries.len > 0:
        rt.openContextMenu(r.menu, event.row, event.col, outcome)
      return true
    case t.kind
    of ltInstruction:
      return rt.pressElement(event, paneLowLevelCode, ekRow, "",
                             ContextTarget(pane: paneLowLevelCode,
                                           index: int64(t.index)), outcome)
    of ltSync:
      return rt.pressElement(event, paneLowLevelCode, ekToggle, "",
                             ContextTarget(pane: paneLowLevelCode), outcome)
    of ltSource, ltHeader, ltTrack:
      return true
    of ltNone:
      return false
  of paneVerification:
    # PLAT-63 (K64 - K66): a press on a finding goes to its source location,
    # on an offer opens its counterexample, on a step moves the
    # counterexample there (and to its source when recorded); a right press
    # opens the line's menu; Run and Stop act on the project's Verno run;
    # the scrollbar is the scrollbars' (`routeScrollbars`).
    if event.button notin {mbLeft, mbRight} or not rt.app.verification.loaded:
      return false
    rt.app.layoutBinding.focus = paneVerification
    let (area, screen) = rt.verificationPaneScreen()
    let t = rt.app.verification.verificationTargetAt(screen, area, event.row,
                                                     event.col)
    if event.button == mbRight:
      if t.kind != vtLine or t.key.len == 0:
        return t.kind != vtNone
      let r = rt.actOnVerification(VerificationAct(kind: vrRowMenu,
                                                   key: t.key), outcome)
      if r.menu.entries.len > 0:
        rt.openContextMenu(r.menu, event.row, event.col, outcome)
      return true
    case t.kind
    of vtLine:
      if t.key.len > 0:
        discard rt.pressElement(event, paneVerification, ekRow, "",
                                ContextTarget(pane: paneVerification,
                                              token: t.key), outcome)
      return true
    of vtRun:
      return rt.pressElement(event, paneVerification, ekButton,
                             "verification.run",
                             ContextTarget(pane: paneVerification), outcome)
    of vtStop:
      return rt.pressElement(event, paneVerification, ekButton,
                             "verification.stop",
                             ContextTarget(pane: paneVerification), outcome)
    of vtHeader, vtTrack:
      return true
    of vtNone:
      return false
  of paneTestResults:
    # PLAT-53 + CTFEAT-M3: ▶ runs the suite; each row has one smart action
    # button (⏵ / ⏺⏵ / ⟳⏵); right-click on a row opens its context menu with
    # disabled states and live router-resolved shortcuts; clicking a row selects
    # it; the scrollbar is the scrollbars' (`routeScrollbars`).
    if event.button notin {mbLeft, mbRight} or not rt.app.tests.loaded:
      return false
    let (area, screen) = rt.testsPaneScreen()
    let t = rt.app.tests.testsTargetAt(screen, area, event.row, event.col)
    if event.button == mbRight:
      if t.kind in {tpRow, tpOpen} and t.row >= 0 and
         t.row < rt.app.tests.rows.len:
        rt.selectTestRow(t.row)
        let r = rt.app.tests.rows[t.row]
        let res = rt.actOnTests(TestsAct(kind: takRowMenu, testId: r.testId),
                                outcome)
        if res.menu.entries.len > 0:
          rt.openContextMenu(res.menu, event.row, event.col, outcome)
        return true
      return false
    case t.kind
    of tpRun:
      rt.pressTestsControl(rt.app.tests.run,
                           PaneClickRequest(kind: pcTestsRun), outcome)
      return true
    of tpOpen:
      let r = rt.app.tests.rows[t.row]
      rt.app.tests.selected = t.row
      # §9.3: Ctrl on the press inverts the destination for this press.
      rt.pressTestsControl(r.open, PaneClickRequest(kind: pcTestsOpen,
                           text: r.testId,
                           behaviour: (if event.ctrl: TestsRedirectBehaviour
                                       else: "")), outcome)
      return true
    of tpRow:
      rt.selectTestRow(t.row)
      outcome.repaint = true
      return true
    of tpTrack:
      return true
    of tpText, tpNone:
      return false
  of paneShell:
    # PLAT-61 (CodeTracer-Shell.md §7.6): a press focuses the pane, so the
    # keys go to its shell; a press on a recorded command's gutter opens its
    # recording (or says why it cannot); the scrollbar is the scrollbars'.
    if event.button != mbLeft or not rt.app.shellPane.loaded:
      return false
    rt.app.layoutBinding.focus = paneShell
    discard rt.focus.focusPaneKind(paneShell)
    let hit = rt.app.shellPane.shellHitAt(rt.shellPaneArea(), event.row,
                                          event.col)
    if hit.kind == shGutter:
      discard rt.actOnShell(ShellAct(kind: shaPress, action: hit.action),
                            outcome)
    outcome.repaint = true
    return hit.kind != shNone
  of paneRequests:
    # PLAT-58 (K58 – K60): a press selects a request and a double press goes
    # to its handler (the ViewModel counts it); a right press opens the row's
    # menu; a picker opens its options; the field opens the omnibox on
    # `:requests`; `Handler ›` goes to the selected request's handler; the
    # scrollbar is the scrollbars' (`routeScrollbars`).
    if event.button notin {mbLeft, mbRight} or not rt.app.requests.loaded:
      return false
    # A press on the pane focuses it — docked open at its edge included, which
    # the layout binding's own press does not focus — so its keys follow.
    rt.app.layoutBinding.focus = paneRequests
    let (area, screen) = rt.requestsPaneScreen()
    let t = rt.app.requests.requestsTargetAt(screen, area, event.row,
                                             event.col)
    if event.button == mbRight:
      if t.kind != rqRow or not t.held:
        return t.kind != rqNone
      let r = rt.actOnRequests(RequestsAct(kind: rakRowMenu,
                                           position: t.position), outcome)
      if r.menu.entries.len > 0:
        rt.openContextMenu(r.menu, event.row, event.col, outcome)
      return true
    case t.kind
    of rqRow:
      if t.held:
        # K58: a row's press is the pointer keymap's; the ViewModel counts a
        # second press as the double press that goes to the handler.
        discard rt.pressElement(event, paneRequests, ekRow, "",
                                ContextTarget(pane: paneRequests,
                                              index: int64(t.position)),
                                outcome)
      return true
    of rqMethod, rqStatus:
      # K60: the picker is a button carrying its filter's operation.
      return rt.pressElement(event, paneRequests, ekButton,
                             (if t.kind == rqStatus: "requests.filter-status"
                              else: "requests.filter-method"),
                             ContextTarget(pane: paneRequests, line: event.row + 1,
                                           column: event.col), outcome)
    of rqField:
      rt.openRequestsField(outcome)
      return true
    of rqHandler:
      discard rt.actOnRequests(RequestsAct(kind: rakGoToHandler), outcome)
      return true
    of rqTrack, rqHeader, rqDetail, rqMessage:
      return true
    of rqNone:
      return false
  of paneConstraints:
    # PLAT-62 (K67, K68): a press selects a row and opens the line that
    # declares its function (a row no source declares says why); a right
    # press opens the row's menu; the scrollbar is the scrollbars'
    # (`routeScrollbars`).
    if event.button notin {mbLeft, mbRight} or not rt.app.constraints.loaded:
      return false
    let (area, screen) = rt.constraintsPaneScreen()
    let t = rt.app.constraints.constraintsTargetAt(screen, area, event.row,
                                                   event.col)
    case t.kind
    of cgRow:
      if event.button == mbRight:
        let r = rt.actOnConstraints(ConstraintsAct(kind: cakRowMenu,
                                                   index: t.index), outcome)
        if r.menu.entries.len > 0:
          rt.openContextMenu(r.menu, event.row, event.col, outcome)
      else:
        discard rt.pressElement(event, paneConstraints, ekRow, "",
                                ContextTarget(pane: paneConstraints,
                                              index: int64(t.index)), outcome)
      return true
    of cgTrack, cgText:
      return true
    of cgNone:
      return false
  of paneVcs:
    # K34 / K53: a changed file opens its diff; a commit opens (lists the
    # files it changed) or closes; a commit's file opens that change.
    if event.button != mbLeft or not rt.app.vcs.loaded:
      return false
    var g = newStyledGrid(under.col + under.width, under.row + under.height)
    let content = CellArea(col: under.col, row: under.row + 1,
                           width: under.width,
                           height: max(0, under.height - 1))
    let screen = paintVcsPane(g, content, rt.app.vcs)
    let t = screen.vcsTargetAt(event.row)
    case t.kind
    of vrNone:
      return false
    of vrFile, vrCommitFile:
      return rt.pressElement(event, paneVcs, ekRow, "",
                             ContextTarget(pane: paneVcs, path: t.path,
                                           text: t.status, token: t.hash),
                             outcome)
    of vrCommit:
      return rt.pressElement(event, paneVcs, ekToggle, "",
                             ContextTarget(pane: paneVcs, index: int64(t.index)),
                             outcome)
  of paneTerminalOutput:
    # PLAT-52 (K32): a fragment goes to the write that produced it; the
    # toggle and the two scrubbers.
    return rt.routeTerminalOutputClick(under, event, outcome)
  else:
    return false

proc runContextAction(rt: TuiRuntime; action: ContextAction;
                      target: ContextTarget; outcome: var RuntimeOutcome) =
  ## A context-menu entry was chosen: route its action to the operation the
  ## desktop's entry runs.
  outcome.repaint = true
  let binding = rt.app.layoutBinding
  proc layout(rt: TuiRuntime; cmd: LayoutCommand) =
    if binding.isNil:
      return
    let acted = binding.dispatch(cmd)
    if acted.status == lasApplied:
      rt.afterLayoutCommit()
      rt.rebuildFocus()
    elif acted.status in MouseNoteStatuses:
      rt.note(acted.message)
  case action
  of caNone: discard
  of caPinLeft: rt.layout(cmdDock(target.pane, leLeft))
  of caPinBottom: rt.layout(cmdDock(target.pane, leBottom))
  of caPinRight: rt.layout(cmdDock(target.pane, leRight))
  of caPinTop: rt.layout(cmdDock(target.pane, leTop))
  of caUnpin: rt.layout(cmdRestoreDocked(target.pane))
  of caClosePane: rt.layout(cmdRemovePane(target.pane))
  of caMaximise:
    rt.rebuildFocus()
    discard rt.focus.focusPaneKind(target.pane)
    discard rt.applyLocalAction(kaMaximizePane, outcome)
  of caCopy:
    # Monaco's Copy with nothing selected copies the caret's line, and the
    # right-click put the caret on it.
    rt.copyToClipboard(target.text & "\n", "line " & $target.line)
  of caFind:
    # The desktop's Find (Monaco's find widget): this front-end's search.
    discard rt.applyLocalAction(kaSearchForward, outcome)
  of caToggleInlineBreakpoint:
    rt.toggleInlineAt(target.path, target.line, target.column, outcome)
  of caAddBreakpoint, caDeleteBreakpoint:
    outcome.requestClick(PaneClickRequest(kind: pcToggleBreakpoint,
                                          path: target.path,
                                          line: target.line))
  of caEnableBreakpoint, caDisableBreakpoint:
    outcome.requestClick(PaneClickRequest(
      kind: pcSetBreakpointEnabled, path: target.path, line: target.line,
      enabled: action == caEnableBreakpoint))
  of caDeleteBreakpointsInFile:
    outcome.requestClick(PaneClickRequest(kind: pcDeleteBreakpoints,
                                          path: target.path))
  of caDeleteAllBreakpoints:
    outcome.requestClick(PaneClickRequest(kind: pcDeleteBreakpoints))
  of caJumpToLine, caRunToCursor, caJumpBackwardToLine:
    outcome.requestClick(PaneClickRequest(
      kind: pcLineJump, path: target.path, line: target.line,
      behaviour: (case action
                  of caRunToCursor: "forward"
                  of caJumpBackwardToLine: "backward"
                  else: "smart")))
  of caJumpToCall, caJumpForwardToCall, caJumpBackwardToCall:
    if target.token.len == 0:
      rt.note(if target.tokenError.len > 0:
                target.tokenError & " on line " & $target.line & "."
              else: NoWordSelected)
    else:
      outcome.requestClick(PaneClickRequest(
        kind: pcCallJump, path: target.path, line: target.line,
        text: target.token,
        behaviour: (case action
                    of caJumpForwardToCall: "forward"
                    of caJumpBackwardToCall: "backward"
                    else: "smart")))
  of caAddTracepoint:
    # The desktop opens its tracepoint editor on the line.
    rt.openTracepointEditorAt(target.path, target.line)
  of caTraceMacro, caTraceStaticBlock, caTraceConstant, caTraceEval:
    rt.runNimTrace(nimTraceActionOf(action).action, target.line,
                   target.column)
    outcome.repaint = true
  of caToggleMacroExpansion:
    rt.toggleMacroExpansionAt(target.path, target.line, outcome)
  of caToggleCallChildren:
    outcome.togglesCall = true
    outcome.callIndex = target.index
  of caCallJumpToDefinition, caCallJumpToCallSite, caCallExpandAllChildren,
     caCallCollapse:
    # D-117: the row menu's entries that need the session.
    outcome.requestClick(PaneClickRequest(kind: pcCallMenu, index: target.index,
                                          path: target.path, line: target.line,
                                          text: $action))
  of caCallAddArgumentsToScratchpad:
    outcome.requestClick(PaneClickRequest(kind: pcScratchpadAdd,
                                          values: target.values))
  of caCallCopyFunctionName:
    rt.copyToClipboard(target.text, "the function name")
    outcome.repaint = true
  of caToggleValueHistory:
    outcome.requestClick(PaneClickRequest(kind: pcValueHistory,
                                          path: target.path))
  of caShowValueOrigin:
    # The desktop's entry SHOWS the chain (its origin panel); `o` / `:origin`
    # walk it, which is a different act.
    outcome.requestClick(PaneClickRequest(kind: pcValueOrigin,
                                          path: target.path))
  of caAddValueToScratchpad, caAddAllValuesToScratchpad:
    outcome.requestClick(PaneClickRequest(
      kind: pcScratchpadAdd, values: target.scratchpadSamplesOf(action)))
  of caJumpToValue:
    rt.note(target.expression & " = " & target.text &
            " is the value at this step")
  of caFileCreate, caFileRename, caFileDelete, caFileEdit:
    # K19: the Files pane's entries, as the shared Files model decides them.
    rt.runFilesMenuAction(action, target, outcome)
  of caAgentAttachUpload, caAgentAttachFilesFolders:
    # PLAT-54 (§2.2.7): no system file dialog here — the omnibox, on a file
    # or folder to attach.
    rt.openOmnibar(AttachQuery)
  of caAgentAttachRecording:
    rt.openOmnibar(AttachRecordingQuery)
  of caAgentAttachEditorSelection:
    rt.attachAgentContext(target.path, outcome, mustExist = false)
  of caRequestGoToHandler, caRequestCopyUrl, caRequestFilterMethod,
     caRequestFilterStatus, caRequestClearFilters:
    # PLAT-58 (K59, K60): a Requests row's entry or a picker's option, as the
    # shared Requests model decides it now.
    discard rt.actOnRequests(RequestsAct(kind: rakMenuChoice, action: action,
                                         target: target), outcome)
  of caLowLevelGoToSourceLine, caLowLevelShowSourceLine,
     caLowLevelCopyInstruction, caLowLevelCopySourceLocation:
    # PLAT-60 (K62): an instruction's entry, as the shared listing model
    # decides it now.
    discard rt.actOnLowLevel(LowLevelAct(kind: llaMenuChoice, action: action,
                                         target: target), outcome)
  of caVerificationGoToSource, caVerificationOpenCounterexample,
     caVerificationCopyMessage, caVerificationCopyLocation,
     caVerificationCloseCounterexample:
    # PLAT-63 (K65): a line's entry, as the shared Verification model
    # decides it now.
    discard rt.actOnVerification(VerificationAct(kind: vrMenuChoice,
      action: action, target: target), outcome)
  of caConstraintGoToSource, caConstraintCopyName,
     caConstraintCopySourceLocation:
    # PLAT-62 (K68): a Constraints row's entry, as the shared model decides
    # it now.
    discard rt.actOnConstraints(ConstraintsAct(kind: cakMenuChoice,
                                               action: action,
                                               target: target), outcome)
  of caTestSmartOpenOrRecord, caTestRerecord, caTestEnterLastRecording,
     caTestRunWithoutRecording, caTestOpenInCurrentTab, caTestGoToSource,
     caTestDeleteRecording:
    # CTFEAT-M3: a Test Results row's context menu entry.
    discard rt.actOnTests(TestsAct(kind: takMenuChoice,
                                   action: action,
                                   target: target), outcome)
  of caPixelShowValueOrigin:
    # K76: the pixel's origin question; its answer (today the refusal by
    # name) on the status line.
    discard rt.actOnVisual(VisualAct(kind: vaHistoryValueOrigin,
                                     index: int(target.index)), outcome)
  of caOpenAgentHarborSession:
    # CTF-M3: an entry of the Agent Harbor session list; the session's id is
    # the entry's value, carried in `target.text`.
    let why = if rt.app.agentHarbor.open.isNil: "no Agent Harbor server is followed"
              else: rt.app.agentHarbor.open(target.text)
    if why.len > 0: rt.note(why)
    outcome.repaint = true
  of caActivateSessionTab:
    # CTF-M3 4e: an entry of the caption strip's `+N` menu; the tab's index
    # is the entry's value, carried in `target.text`.
    var index = -1
    try: index = parseInt(target.text)
    except ValueError: discard
    if index < 0:
      rt.note("no session tab " & target.text)
    else:
      if rt.operations.isNil:
        rt.buildOperationTables()
      let answer = rt.operations.invoke(TerminalCall(
        name: ContextActionOperations[caActivateSessionTab],
        target: ContextTarget(index: int64(index))), outcome)
      if answer.kind == oiDisabled: rt.note(answer.reason)
    outcome.repaint = true

proc routeOverlayMouse(rt: TuiRuntime; event: MouseEvent;
                       outcome: var RuntimeOutcome): bool =
  ## PLAT-50: an open context menu or content overlay owns the mouse: the
  ## pointer over an entry selects it, a press on an entry chooses it, a press
  ## anywhere else closes the menu (or the overlay) and does nothing else; the
  ## wheel scrolls the overlay's text.
  if rt.app.contextMenu.open:
    let screen = shellScreenOf(rt)
    let (inside, index) = rt.app.contextMenu.contextMenuHitAt(
      screen.contextMenuArea, event.row, event.col)
    case event.kind
    of mekMotion:
      if inside and index >= 0 and index != rt.app.contextMenu.selected:
        rt.app.contextMenu.hover(index)
        outcome.repaint = true
      return true
    of mekRelease:
      return true
    of mekPress:
      outcome.repaint = true
      if inside:
        if index >= 0 and event.button == mbLeft:
          let chosen = rt.app.contextMenu.choose(index)
          if chosen.chosen:
            rt.runContextAction(chosen.action, chosen.target, outcome)
          elif rt.app.contextMenu.open:
            rt.note(rt.app.contextMenu.menu.entries[index].label & ": " &
                    rt.app.contextMenu.menu.entries[index].reason)
        return true
      rt.app.contextMenu.close()
      return true
  # CTF-M3: the wheel over an Agent Harbor session's tab (below the top bar)
  # scrolls its activity, as it scrolls the content overlay below.
  let session = rt.shownAgentSession
  if session.len > 0 and event.kind == mekPress and
     event.button in {mbWheelUp, mbWheelDown} and event.row > 0 and
     not rt.app.content.open and not rt.app.agentHarbor.activityScroll.isNil:
    rt.app.agentHarbor.activityScroll(session,
      if event.button == mbWheelDown: 3 else: -3)
    outcome.repaint = true
    return true
  if rt.app.content.open:
    if event.kind == mekPress:
      if event.button in {mbWheelUp, mbWheelDown}:
        rt.app.content.scroll(if event.button == mbWheelDown: 3 else: -3)
      elif event.button in {mbWheelLeft, mbWheelRight}:
        # PLAT-70: a sideways swipe is not a press; the overlay stays.
        discard
      else:
        rt.app.content = ContentOverlay()
      outcome.repaint = true
    return event.kind != mekMotion
  false

proc routeMouseReport(rt: TuiRuntime; event: MouseEvent;
                      outcome: var RuntimeOutcome) =
  ## **PLAT-6's MOUSE HALF.** One decoded SGR-1006 report, as a layout gesture.
  ##
  ## This is the twin of `runPromptLine`'s layout-verb prefix and it closes the
  ## same kind of gap: `binding.onMouse`, `beginDrag`, `hoverAt` and `dropDrag`
  ## were reachable only from a test that constructed a `LayoutBinding`, so with
  ## `--layout-binding` on a typed `:dock bottom` rearranged a real terminal and
  ## a mouse drag did nothing. `host/terminal_driver` already enables SGR-1006
  ## when the capability was negotiated, already frames a whole report into one
  ## token, and `app/input/mouse.decodeMouse` already parses it; the only thing
  ## missing was this call.
  ##
  ## ## PRECEDENCE, WHICH IS THE PART THAT IS A DECISION RATHER THAN A WIRING
  ##
  ## (PLAT-47: the call trace now takes the wheel over its body, through the
  ## `lasNoGesture` seam described below.)
  ##
  ## **Nothing else in this front-end consumed a mouse report then**, and that
  ## is measured rather than assumed. CTUI-6's `input/call_stack_keys.applyMouse`
  ## and CTUI-8's `input/timeline_keys.applyMouse` exist and are asserted, and
  ## each is reached from exactly one place: its own module's `applyKey` /
  ## `applyToken`, which in turn is called only from `tests/apps/
  ## app_call_stack.nim` and `tests/apps/app_timeline.nim`. No path from this
  ## module reaches either. So there is no contest to resolve, and the rule
  ## below is written for when there is one:
  ##
  ##   * **The layout binding is offered the report first, and consumes it.**
  ##     Every cell of the body belongs to the layout — a dock strip, a tab
  ##     strip, a pane's title row, or a pane's body — and `onMouse` already
  ##     distinguishes them. In the last case what it does is FOCUS that pane,
  ##     which is what a pane-level consumer would need to have happened first
  ##     in any case.
  ##   * **`lasNoGesture` is the seam.** It is the value that means "the layout
  ##     did not act on this", and it is where a pane router belongs when a pane
  ##     grows a mouse contract — a wheel over a pane body already answers it by
  ##     name, precisely so scrolling can be handed on rather than stolen.
  ##
  ## ## THE TWO FOCUS NOTIONS ARE SYNCHRONISED IN BOTH DIRECTIONS
  ##
  ## `LayoutBinding.focus` is what a drop acts on and `PaneFocus` is what `Tab`
  ## and `Ctrl+w` move, exactly as in `runPromptLine` — so the binding is told
  ## where the keyboard's focus is BEFORE the gesture. Unlike a typed verb, a
  ## mouse press also MOVES the binding's focus (pressing in a pane's body is
  ## how a user focuses it with a pointer), so the answer is carried BACK
  ## afterwards. Without the return leg, clicking a pane and then pressing `Tab`
  ## would continue the ring from wherever the keyboard had left it and the
  ## status bar would name a pane the user is not on.
  let binding = rt.app.layoutBinding
  let (had, focused) = rt.focus.focusedPane()
  if had:
    binding.focus = focused
  # THE PRESS IS READ AGAINST THE SCREEN (`paintedGeometry`): while a pane
  # is maximized its one rectangle, not the arrangement under it. The
  # binding is still offered what is its own on that screen — the dock
  # strips and a docked pane shown open, which a maximize leaves where they
  # were — and nothing else: a tab drag or a divider has no meaning inside
  # a maximized pane, whose tab menu (`routePaneClick`) restores it.
  let geometry = rt.paintedGeometry()
  # Layout-Gestures §5.5, behind its setting (off by default):
  # `modifier-drag`: `Ctrl+Alt` + a left press in a pane's body starts that
  # pane's tab drag (`Shift` stays the terminal's selection modifier). The
  # wheel over a tab strip is the binding's (`LayoutBinding.tabStripWheel`).
  if rt.modifierDrag and event.kind == mekPress and event.button == mbLeft and
     event.ctrl and event.alt and not event.shift and
     binding.interaction.kind == ikNone and not rt.shownZoom.active:
    let idx = geometry.regionIndexAt(event.row, event.col)
    if idx >= 0:
      discard binding.beginDrag(geometry.projection.regions[idx].pane)
      outcome.repaint = true
      return
  # …and `Ctrl+Alt` + a right-drag holds the divider nearest the pointer
  # (i3's nearest border): the quadrant names the side — the vertical
  # divider on the pointer's half first, else the horizontal one.
  if rt.modifierResizing:
    var ev = event
    ev.button = mbLeft
    ev.ctrl = false
    ev.alt = false
    discard binding.onMouse(rt.layoutGeometry(), ev)
    if event.kind == mekRelease:
      rt.modifierResizing = false
      rt.afterLayoutCommit()
      rt.rebuildFocus()
    outcome.repaint = true
    return
  if rt.modifierDrag and event.kind == mekPress and event.button == mbRight and
     event.ctrl and event.alt and not event.shift and
     binding.interaction.kind == ikNone and not rt.shownZoom.active:
    let idx = geometry.regionIndexAt(event.row, event.col)
    if idx >= 0:
      let a = geometry.projection.regions[idx].area
      let right = event.col >= a.col + a.width div 2
      let below = event.row >= a.row + a.height div 2
      for (dr, dc) in [(event.row, (if right: a.col + a.width - 1 else: a.col - 1)),
                       ((if below: a.row + a.height - 1 else: a.row - 1), event.col)]:
        if dr >= 0 and dc >= 0 and
           binding.dividerAxisAt(geometry, dr, dc) != daNone:
          var press = event
          press.button = mbLeft
          press.ctrl = false
          press.alt = false
          press.pixel = false
          press.row = dr
          press.col = dc
          discard binding.onMouse(rt.layoutGeometry(), press)
          rt.modifierResizing = true
          break
      outcome.repaint = true
      return
  # Layout-Gestures §5.3: a click ends the arrange mode (and keeps a resize
  # session's steps, as one undo entry).
  if rt.arrange.isOpen and event.kind == mekPress:
    rt.arrangeEvent(aeLeave)
  # PLAT-55: a left press on a shown docked pane gives it the list keys.
  if event.kind == mekPress and event.button == mbLeft:
    let r = event.row
    let c = event.col
    if geometry.revealing and geometry.reveal.contains(r, c) and
       geometry.revealContributed.len == 0:
      rt.dockKeys = geometry.revealPane
      rt.hasDockKeys = true
    elif not geometry.openDock.isEmptyArea and
         geometry.openDock.contains(r, c) and
         geometry.openDockContributed.len == 0:
      rt.dockKeys = geometry.openDockPane
      rt.hasDockKeys = true
    else:
      rt.hasDockKeys = false
  # Layout-Gestures §6.2: the zoomed region keeps its tab strip, so a press
  # on one of its tabs shows that tab, and the zoom follows it (§6.4 rule 2).
  #
  # Read from the PAINTED geometry and the zoomed region's own node: the
  # painted geometry's paths are the zoomed subtree's, not the binding's
  # tree's, so the binding's own strip hit-test would look them up in the
  # wrong tree.
  if rt.shownZoom.active and event.kind == mekPress and
     event.button == mbLeft and binding.interaction.kind == ikNone:
    let idx = geometry.regionIndexAt(event.row, event.col)
    let zoomed = rt.zoomedTreeOf(binding.layout.tree)
    if idx >= 0 and not zoomed.isNil and zoomed.kind == lnStack:
      let region = geometry.projection.regions[idx]
      let at =
        if region.activeTab >= 0 and region.tabs.len > 0 and
           event.row == region.area.row:
          tabSpanAt(region.tabs, region.activeTab,
                    event.col - region.area.col)
        else: -1
      if at >= 0 and at < zoomed.children.len and
         zoomed.children[at].kind == lnPane:
        let id = zoomed.children[at].id
        discard binding.dispatch(cmdActivateTab(id))
        let kind = paneKind(id)
        if kind.isSome:
          discard rt.focus.focusPaneKind(kind.get)
        rt.zoomedTabPress = some(id)
        outcome.repaint = true
        return
  # §6.4 rule 4: a drag that starts on a zoomed strip's tab leaves the zoom
  # and proceeds as the tab drag, as GoldenLayout's maximised stack does.
  if rt.zoomedTabPress.isSome:
    let held = rt.zoomedTabPress.get
    if event.kind == mekMotion and binding.interaction.kind == ikNone:
      rt.zoomedTabPress = none(PaneId)
      discard binding.dispatch(cmdSetZoom(held, zmOff))
      discard binding.beginDrag(paneRefOf(held))
      rt.rebuildFocus()
    elif event.kind == mekRelease:
      rt.zoomedTabPress = none(PaneId)
      return
  # Layout-Gestures §5.5: a double-click on a divider equalizes that
  # container, one level. The first press starts the usual divider hold,
  # which its release commits as a no-op.
  if event.kind == mekRelease:
    rt.dividerClicks.noteRelease()
  if not rt.shownZoom.active and event.kind == mekPress and
     event.button == mbLeft and binding.interaction.kind == ikNone and
     binding.dividerAxisAt(geometry, event.row, event.col) != daNone:
    rt.dividerClicks.intervalMs = rt.multiClickIntervalMs
    let n = rt.dividerClicks.observe(ClickPress(
      timeMs: getMonoTime().ticks div 1_000_000, button: 0,
      element: "divider", line: event.row, position: event.col))
    if n.count == 2 and not n.duplicate:
      let acted = binding.equalizeAtDivider(geometry, event.row, event.col)
      if acted.status == lasRefused:
        rt.note(acted.message)
      if acted.status == lasApplied:
        rt.afterLayoutCommit()
      outcome.repaint = true
      return
  let before = binding.interaction.kind
  let bindingsOwn = not rt.shownZoom.active or
    geometry.stripIndexAt(event.row, event.col) >= 0 or
    (not geometry.openDock.isEmptyArea and
     geometry.openDock.contains(event.row, event.col)) or
    before in GestureInteractions
  binding.routeLabelClicks = true
  var acted =
    if bindingsOwn: binding.onMouse(rt.layoutGeometry(), event)
    else: LayoutAction(status: lasNoGesture,
                       message: "a maximized pane's own press")
  if acted.labelPress.isSome:
    # K8: the click on a docked pane's label is a press of that label, through
    # the router (Input-Routing §5.1); its operation reports what it did.
    let pane = acted.labelPress.get
    rt.labelAction = LayoutAction(status: lasNoGesture, message: acted.message)
    discard rt.pressElement(event, pane, ekButton, "layout.toggle-docked-pane",
                            ContextTarget(pane: pane), outcome)
    acted = rt.labelAction
  # PLAT-49 part B: a click on a label docked its pane open (or closed it)
  # — the preview and its timers end; an overlay closed any other way (an
  # outside press) is no longer the hover machine's either.
  if acted.command.isSome and acted.command.get.kind == lcSetAutoHide and
     acted.command.get.autoHideDirection in {ahOpen, ahClose}:
    rt.autoHide.clicked()
  elif binding.interaction.kind != ikRevealingDock:
    rt.autoHide.overlayClosed()
  let inGesture = before in GestureInteractions or
                  binding.interaction.kind in GestureInteractions
  outcome.detail = acted.message
  # PLAT-49 (the user, 2026-10-01): A PLAIN CLICK SAYS NOTHING. What the
  # layout did — a drag's progress, a drop, a resize, a reveal — goes on the
  # status line; a report that did nothing to the layout (`lasNoGesture`: a
  # click that only focused a pane, a press that marked a tab, a release
  # with no drag) does not, so clicking around a pane never shows drag
  # messages like "release with no drag in flight".
  #
  # PLAT-49 part B (the user's finding 2, followed through): A CLICK THAT
  # WORKED SAYS NOTHING EITHER. A tab click used to print the layout command
  # it ran ("activateTab(vcs) applied"), a dock label's click "revealing …" —
  # an echo of a click whose result is on the screen. Only a refusal and why
  # is written for a click (`MouseNoteStatuses`). A DRAG or a RESIZE keeps
  # its running commentary (where the drop would land, what it did): that is
  # a gesture's feedback, not a click's echo.
  if acted.status in MouseNoteStatuses or
     (inGesture and acted.status != lasNoGesture):
    rt.note(acted.message)
  # PLAT-47: A WHEEL OVER THE CALL TRACE'S BODY SCROLLS IT — the hand-off
  # `lasNoGesture` exists for (the binding takes a wheel only over a tab
  # strip).
  # PLAT-49 part B: A CLICK ON THE CALL TRACE — on a row, go to that call;
  # on its toggle, expand or collapse it — as the desktop's row does
  # (`isonim_calltrace_view.rowHandlers`).
  # PLAT-70 Part B (Horizontal-Overflow.md §5.3): a press on a cut cell's
  # `…` opens its row's detail, in every table pane.
  # A PRESS ON A PLUGIN PANE'S CONTENT acts on the row under it (a list
  # row activated, a checkbox toggled, a button pressed) through the
  # pane's view, and the plugin is sent the `view-event`.
  if acted.status == lasNoGesture and not inGesture and
     event.kind == mekPress and event.button == mbLeft and
     not rt.plugins.isNil and not rt.plugins.paneClick.isNil:
    # The plugin pane under the press: placed, shown open in its band, or
    # revealed over the body.
    var hitId = ""
    var hitArea = CellArea()
    if geometry.revealing and geometry.revealContributed.len > 0 and
       geometry.reveal.contains(event.row, event.col):
      hitId = geometry.revealContributed
      hitArea = geometry.reveal
    elif not geometry.openDock.isEmptyArea and
         geometry.openDockContributed.len > 0 and
         geometry.openDock.contains(event.row, event.col):
      hitId = geometry.openDockContributed
      hitArea = geometry.openDock
    else:
      let c = geometry.contributedIndexAt(event.row, event.col)
      if c >= 0:
        hitId = geometry.projection.contributed[c].id
        hitArea = geometry.projection.contributed[c].area
    if hitId.len > 0:
      if event.row > hitArea.row:
        var row = event.row - hitArea.row - 1
        if not rt.plugins.paneView.isNil and rt.plugins.paneView(hitId).stale:
          dec row   # the stale banner is the first row
        discard rt.plugins.paneClick(hitId, row)
      outcome.repaint = true
      return
  if acted.status == lasNoGesture and not inGesture and
     rt.routeEllipsisClick(event, outcome):
    return
  if acted.status == lasNoGesture and event.kind == mekPress and
     event.button == mbLeft and not rt.app.callTrace.isEmpty:
    let idx = geometry.regionIndexAt(event.row, event.col)
    if idx >= 0 and geometry.projection.regions[idx].pane == paneCalltrace:
      let region = geometry.projection.regions[idx]
      let frame = paneFrame(region.area, geometry.body)
      let area = CellArea(col: region.area.col, row: region.area.row,
                          width: frame.box.width, height: frame.box.height)
      let hit = rt.app.callTrace.callTraceHitAt(area, event.row, event.col)
      case hit.kind
      of cthRow:
        discard rt.runPointer(event, paneCalltrace, ekRow,
                              ContextTarget(pane: paneCalltrace, index: hit.index),
                              outcome)
        return
      of cthToggle:
        discard rt.runPointer(event, paneCalltrace, ekToggle,
                              ContextTarget(pane: paneCalltrace, index: hit.index),
                              outcome)
        return
      of cthTrack, cthThumb:
        # PLAT-70 Part H: the scrollbar's (`routeScrollbars`).
        return
      of cthNone:
        discard
  # PLAT-70: a horizontal wheel over a text pane moves its view sideways
  # (Horizontal-Overflow.md §4.3). (A press on any pane's scrollbar is the
  # bar's — `routeScrollbars`, before the panes.)
  if acted.status == lasNoGesture and rt.routeHorizontalWheel(event, outcome):
    return
  if acted.status == lasNoGesture and event.kind == mekPress and
     event.button in {mbWheelUp, mbWheelDown}:
    let idx = geometry.regionIndexAt(event.row, event.col)
    if idx >= 0 and geometry.projection.regions[idx].pane == paneCalltrace and
       not rt.app.callTrace.isEmpty:
      rt.scrollCallTrace(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-51: the wheel scrolls the Event Log by rows (it did not scroll).
    if idx >= 0 and geometry.projection.regions[idx].pane == paneEventLog and
       rt.app.eventLog.hasContent:
      rt.scrollEventLog(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-57: the wheel scrolls Find in Files' rows (a docked one shown
    # open or revealed included).
    let at = geometry.paneAt(event.row, event.col)
    if at.found and at.region.pane == paneSearch and rt.app.search.loaded:
      rt.scrollSearch(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-56: the wheel scrolls Build Output's lines.
    if at.found and at.region.pane == paneBuildOutput and
       rt.app.buildPane.loaded:
      rt.scrollBuild(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-63: the wheel scrolls the Verification list.
    if at.found and at.region.pane == paneVerification and
       rt.app.verification.loaded:
      rt.scrollVerification(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-59: the wheel scrolls the Pixel History's rows.
    if at.found and at.region.pane == panePixelHistory and
       rt.app.pixelHistory.loaded:
      rt.scrollPixelHistory(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-60: the wheel scrolls the Low Level Code listing.
    if at.found and at.region.pane == paneLowLevelCode and
       rt.app.lowLevel.loaded:
      rt.scrollLowLevel(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-55: the wheel scrolls Problems' list.
    if at.found and at.region.pane == paneProblems and rt.app.problems.loaded:
      rt.scrollProblems(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-62: the wheel scrolls the Constraints pane's list.
    if at.found and at.region.pane == paneConstraints and
       rt.app.constraints.loaded:
      rt.scrollConstraints(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-61: the wheel scrolls the Shell pane's scrollback.
    if at.found and at.region.pane == paneShell and rt.app.shellPane.loaded:
      discard rt.actOnShell(ShellAct(kind: shaScroll,
        delta: (if event.button == mbWheelDown: CallTraceWheelRows
                else: -CallTraceWheelRows)), outcome)
      return
    # PLAT-58: the wheel scrolls the Requests pane's list.
    if at.found and at.region.pane == paneRequests and
       rt.app.requests.loaded:
      rt.scrollRequests(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-53: the wheel scrolls Test Results' list.
    if at.found and at.region.pane == paneTestResults and rt.app.tests.loaded:
      rt.scrollTests(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-54: the wheel scrolls Agent Activity's lines.
    if at.found and at.region.pane == paneAgentActivity and
       rt.app.agent.loaded:
      rt.scrollAgent(
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # M71 (#838): the wheel scrolls the State, Files and VCS panes — the pane
    # beneath the pointer, focused or not (CodeTracer-TUI.md §4.4).
    if at.found and at.region.pane in InHandPanes and
       rt.inHandLoaded(at.region.pane):
      rt.scrollInHand(at.region.pane, at.under,
        (if event.button == mbWheelDown: CallTraceWheelRows
         else: -CallTraceWheelRows), outcome)
      return
    # PLAT-52: the wheel scrolls the Terminal Output's line view.
    if idx >= 0 and
       geometry.projection.regions[idx].pane == paneTerminalOutput and
       rt.app.terminalOutput.loaded and not rt.app.terminalOutput.screenShown:
      rt.scrollTerminalOutput(
        (if event.button == mbWheelDown: TerminalWheelRows
         else: -TerminalWheelRows), outcome)
      return
    # M73 (#840): THE WHEEL OVER THE EDITOR scrolls the recording's source —
    # CodeTracer-TUI.md §4.4, "the pane beneath the pointer ... without
    # requiring pane focus" (nor taking it). The rectangle is the one the
    # editor is PAINTED into (`paintedAreaOf`), so a maximized editor takes
    # it too. The pointer and the caret stay where they are.
    if rt.sourceWindowShown and
       rt.paintedAreaOf(paneEditor).contains(event.row, event.col):
      rt.requestSourceScroll(SourceScroll(
        kind: sskBy,
        delta: (if event.button == mbWheelDown: SourceWheelRows
                else: -SourceWheelRows)), outcome)
      return
  # PLAT-50: every other press the layout did not act on is the pane's —
  # the desktop's click behaviour there (`routePaneClick`).
  if acted.status == lasNoGesture and not inGesture and
     rt.routePaneClick(geometry, event, outcome):
    rt.rebuildFocus()
    discard rt.focus.focusPaneKind(binding.focus)
    return
  if acted.status == lasApplied:
    rt.afterLayoutCommit()
  # A gesture can take a pane off the screen (a drop on a dock strip) or put one
  # back, so the ring is re-derived from the arrangement the NEXT frame will
  # paint — the same reason `runPromptLine` rebuilds it after a layout command —
  # and only then is the gesture's own pane carried into it.
  rt.rebuildFocus()
  discard rt.focus.focusPaneKind(binding.focus)
  # EVERY REPORT THE BINDING WAS OFFERED REPAINTS: a click moves focus (and
  # the focus outline with it), a gesture moves a tint or a ghost.
  # `main.nim`'s write coalescing is what keeps a dragged pointer from
  # costing a frame per report.
  outcome.repaint = true


proc writeBuffers(rt: TuiRuntime; verb: string; all = false) =
  ## Write the open buffer — or, `all`, every buffer with unsaved changes —
  ## through the host's file worker: `:w`, and the `save` / `save-all` a base
  ## binds (`Ctrl+S` under CUA, `C-x C-s` under Emacs). ONE writer, whichever
  ## asked.
  let active = if rt.app.editSession.isNil: nil
               else: rt.app.editSession.activeBuffer()
  if active.isNil:
    rt.note(verb & " needs an open file")
    return
  if rt.editServices.writeFile.isNil and rt.editServices.submitFileJob.isNil:
    rt.note(verb & " has no writer in this session")
    return
  # PLAT-29: a WRITE IS A PRODUCER. The bytes of this version go to the
  # host's file worker; its acknowledgement arrives through `deliverFileJob`,
  # which marks the buffer saved as of exactly those bytes and says
  # "wrote …". A session with no worker runs it inline, down the same path.
  for buf in rt.app.editSession.buffers:
    if buf.readOnly:
      # A read-only virtual document (a CI log) has no file: `ct-ci://…` is
      # not a project path, and the project writer would be handed one.
      if buf == active:
        rt.note(VirtualDocumentReadOnlyReason)
      continue
    if buf == active or (all and buf.isDirty):
      rt.note("writing " & buf.path & "…")
      rt.runFileJob(fileJobFor(fjWrite, buf.doc, buf.path, buf.serial))

proc writeBuffersForRun*(rt: TuiRuntime): string =
  ## EMT-D17: the project's Run writes every buffer with unsaved changes
  ## FIRST, and unconditionally — a recording replays the source on disk. The
  ## writes run inline (not on the file worker) because the recording starts
  ## right after and must see them; each is delivered down `:w`'s path, so
  ## the buffer is marked saved as of the bytes written. "" when every write
  ## landed (or there was none), else why one did not.
  if rt.app.editSession.isNil:
    return ""
  var saved: seq[string] = @[]
  for buf in rt.app.editSession.buffers:
    if buf.readOnly:
      # A read-only virtual document (a CI log) is no file to write first.
      continue
    if not buf.isDirty:
      continue
    if rt.editServices.writeFile.isNil:
      return "cannot write " & buf.path & " before the run: this session " &
             "has no writer"
    let job = fileJobFor(fjWrite, buf.doc, buf.path, buf.serial)
    let w = rt.editServices.writeFile(job.path, job.text)
    discard rt.deliverFileJob(FileJobResult(job: job, ok: w.ok,
                                            message: w.message))
    if not w.ok:
      return "could not write " & buf.path & " before the run: " & w.message
    saved.add buf.path
  if saved.len > 0:
    rt.note("wrote " & saved.join(", ") & " before the run")
  ""

proc ensureEditWorkspace*(rt: TuiRuntime): string =
  ## Give this session an Edit-mode workspace if it has not got one: the file
  ## tree, and the first file open in a buffer. Returns the line to put on the
  ## status bar, or "" when there was nothing to do.
  ##
  ## ## WHY THIS EXISTS, AND WHAT IT CLOSES
  ##
  ## PLAT-16's landing pass found that **no shipped route had both a recording
  ## and an editable buffer**, so §2.1's stale-trace notice could not fire in
  ## the product at all:
  ##
  ##   * `ct edit --ui=tui <project>` (`main.editInteractive`) opens buffers and
  ##     has **no recording** — `app.traceName` is "" and `assessTrace` answers
  ##     `stvNoTrace`, correctly, because there is nothing for an edit to be
  ##     stale against. That is not a defect to fix; it is what `ct edit` IS.
  ##   * `ct replay --ui=tui <trace>` (`main.interactive`) has the recording and
  ##     used to reach `Ctrl+F5` with **no `EditServices` at all**, so the Edit
  ##     mode it switched into held an empty session, `activeBuffer()` was nil
  ##     and `:e` answered *"`:e` has no reader in this session"*.
  ##
  ## CodeTracer-TUI-Edit-Mode.md §6 is unambiguous about which of those two is
  ## wrong: *"`ct replay --ui=tui <trace>` opens in Debug mode. **The toggle
  ## moves between them within one session, as on the desktop.**"* So the
  ## notice belongs to the replay loop, and this is the function that gives
  ## that loop something to edit.
  ##
  ## ## IT IS CALLED FROM BOTH LOOPS, WHICH IS THE POINT (§14)
  ##
  ## One function, two callers: the toggle's `pmEdit` arm below, and
  ## `main.editInteractive` on startup. A second copy of "open the first file
  ## and fill the tree" in the entrypoint is exactly the duplicated predicate
  ## §14 is written about — and it is the copy nobody would mutate, because the
  ## entrypoint is not in any suite's module graph.
  ##
  ## ## IT RUNS ONCE PER SESSION
  ##
  ## `EditSession.furnished`, not `buffers.len > 0`: see that field. A second
  ## walk would also be a second chance to REPLACE an unsaved buffer, which
  ## Mode-Transitions.md §5 calls data loss by name.
  if rt.isNil or rt.app.isNil:
    return ""
  if rt.app.editSession.isNil:
    rt.app.editSession = rt.newEditSessionHere(rt.keymapModel)
  if rt.app.editSession.furnished or rt.editServices.listFiles.isNil:
    return ""
  rt.app.editSession.furnished = true
  let listing = rt.editServices.listFiles()
  rt.app.fileTree = FileTreeModel()
  rt.installProjectListing(listing)
  let where = if rt.app.projectRoot.len > 0: rt.app.projectRoot else: "."
  result = "editing " & where & " — " & $listing.files.len & " file(s)" &
    (if listing.truncated: " (truncated)" else: "")
  # If the project has a file, open the first one, so arriving in Edit mode
  # means arriving at something rather than at an empty pane. §7: "The editor
  # is never empty."
  if listing.files.len == 0 or rt.editServices.readFile.isNil:
    return
  let first = rt.editServices.readFile(listing.files[0])
  if first.ok:
    discard rt.app.editSession.openFile(listing.files[0], first.text,
                                        max(1, rt.sourcePaneRows()))
    rt.app.fileTree.openPath = listing.files[0]
    # A REFUSED KEYMAP PREFERENCE WINS TOO, on the same rule: the session is
    # running a model the user did not choose, and "editing …" reads as if
    # it were.
    if rt.keymapNotice.len > 0:
      result = rt.keymapNotice
      rt.keymapNotice = ""
  else:
    # THE REFUSAL WINS THE STATUS LINE. A user who arrived in Edit mode and got
    # an empty pane must be told why; "editing … — 12 file(s)" over an empty
    # editor is the message that reads as success.
    result = first.message

func layoutDirectionOf*(d: FocusDirection): Direction =
  case d
  of fdLeft: dirLeft
  of fdDown: dirDown
  of fdUp: dirUp
  of fdRight: dirRight

proc applyLocalAction(rt: TuiRuntime; action: KeyAction;
                      outcome: var RuntimeOutcome): bool =
  ## The actions this layer answers WITHOUT the backend: focus, maximize, the
  ## three prompt keys. Returns whether it handled `action`.
  ##
  ## Handled here rather than in `dispatchAction` because none of them is a
  ## debugger command — CTUI-10's dispatcher is about the ENGINE, and focus is
  ## about this screen.
  case action
  of kaFocusNextPane:
    let (moved, pane) = rt.focus.focusNextPane()
    if moved: rt.noteFocus(pane)
    outcome.repaint = moved
    true
  of kaFocusPrevPane:
    let (moved, pane) = rt.focus.focusPrevPane()
    if moved: rt.noteFocus(pane)
    outcome.repaint = moved
    true
  of kaFocusLeft, kaFocusDown, kaFocusUp, kaFocusRight:
    let (known, dir) = directionFor(action)
    if not known:
      return false
    let (moved, pane) = rt.focus.focusDirection(dir)
    if moved:
      rt.noteFocus(pane)
    elif not rt.nestedPass.isNil and rt.nestedPass(noFocus, layoutDirectionOf(dir)):
      # Nested-Tiling-Protocol §6.2: at the edge, the window manager goes on.
      rt.note("focus passed to the window manager")
    else:
      rt.note("no pane " & $dir & " of the focused one")
    outcome.repaint = true
    true
  of kaSelectCallStack, kaSelectSource, kaSelectVariables, kaSelectEventLog:
    let (known, pane) = directSelectPane(action)
    if not known:
      return false
    let moved = rt.focus.focusPaneKind(pane)
    rt.note(if moved: "focus " & $pane else: $pane & " is not on this screen")
    outcome.repaint = true
    true
  of kaMaximizePane:
    let (had, focused) = rt.focus.focusedPane()
    if not had:
      rt.note("nothing is focused, so nothing can be maximized")
      outcome.repaint = true
      return true
    if rt.caps.screenReader:
      # SR-D6: the screen already shows one pane, the focused one.
      rt.note("the screen-reader layout shows one pane at a time: the " &
              "focused one")
      outcome.repaint = true
      return true
    rt.note(rt.toggleLayoutZoom(focused, zmRegion))
    outcome.repaint = true
    true
  of kaOpenCommandPrompt:
    outcome.repaint = rt.openPrompt(pkCommand)
    true
  of kaSearchForward, kaSearchBackward:
    # PLAT-70 Part C: the find session, its field the status line's prompt.
    rt.openFindSession(backward = action == kaSearchBackward, symbol = false,
                       outcome)
    true
  of kaToggleInlineBreakpoint:
    # Shift+F9 at the primary caret (Editor-Pane.md § Inline breakpoints), in
    # both modes, and never a move of the replay.
    let buf = rt.pointerBuffer()
    if buf.isNil:
      rt.note("no file is open to place a breakpoint in")
      outcome.repaint = true
      return true
    rt.toggleInlineAt(buf.path, buf.caretLine, buf.caretColumn + 1, outcome)
    true
  of kaToggleBreakpoint:
    # EDIT MODE ANSWERS IT HERE; DEBUG MODE SENDS IT TO THE ENGINE. An edit
    # session has no engine — `ct edit` starts none — so `dispatchAction`'s
    # breakpoint service is absent and the key answered "unavailable" on the
    # one mode §3 of CodeTracer-TUI-Edit-Mode.md says it must work in. The
    # point goes on the edit session, at the caret of the file being edited,
    # and moves with that file's text (`edit_binding.applyEditKeyIn`).
    if rt.app.modes.product != pmEdit:
      return false
    let buf = if rt.app.editSession.isNil: nil
              else: rt.app.editSession.activeBuffer()
    if buf.isNil:
      rt.note("no file is open to place a breakpoint in")
    else:
      let line = buf.caretLine
      let placed = rt.app.editSession.togglePointAt(buf.path, line)
      rt.note((if placed: "breakpoint at " else: "removed the breakpoint at ") &
              buf.path & ":" & $line)
    outcome.detail = rt.app.notification
    outcome.repaint = true
    true
  of kaScrollLineDown, kaScrollLineUp, kaHalfPageDown, kaHalfPageUp,
     kaCenterOnPointer:
    # PLAT-47: THE CALL TRACE SCROLLS, and loads as it scrolls. These are
    # pane-local actions (`interpreter.paneLocal`); the call trace is the
    # pane that answers them here. Any other focused pane leaves them to the
    # dispatcher, exactly as before.
    let (had, focused) = rt.focus.focusedPane()
    # PLAT-52: the Terminal Output's line view scrolls the same way; `.`
    # follows the current position again.
    if had and focused == paneTerminalOutput and
       rt.app.terminalOutput.loaded and not rt.app.terminalOutput.screenShown:
      if action == kaCenterOnPointer:
        rt.app.terminalOutput.follow = true
        rt.app.terminalOutput.ensureShown(terminalPaneGeometry(
          rt.app.terminalOutput,
          rt.terminalOutputArea(rt.layoutGeometry())).contentRows)
        rt.note("terminal output follows the current position")
        outcome.repaint = true
        return true
      let area = rt.terminalOutputArea(rt.layoutGeometry())
      let rows = max(1, terminalPaneGeometry(rt.app.terminalOutput,
                                             area).contentRows)
      let (_, delta) = scrollDelta(action, rows)
      rt.scrollTerminalOutput(delta, outcome)
      return true
    # M73 (#840): THE FOCUSED EDITOR'S SOURCE SCROLLS — §4.2 Source
    # Navigation: `j` / `k` (and `Down` / `Up`, CUA's `Ctrl+Down` /
    # `Ctrl+Up`) a line, `Ctrl+d` / `Ctrl+u` half the pane, "without moving
    # execution pointer"; `.` "Reset source scroll so the current execution
    # pointer is centered". Before M73 these keys reached the dispatcher here,
    # which has no source window to move.
    if had and focused == paneEditor and rt.sourceWindowShown:
      if action == kaCenterOnPointer:
        rt.requestSourceScroll(SourceScroll(kind: sskCentreOnPointer), outcome)
      else:
        let (_, delta) = scrollDelta(action, max(1, rt.sourcePaneRows()))
        rt.requestSourceScroll(SourceScroll(kind: sskBy, delta: delta), outcome)
      return true
    if not had or focused != paneCalltrace or rt.app.callTrace.isEmpty:
      return false
    if action == kaCenterOnPointer:
      # `.`: follow the current call again.
      rt.app.callTraceScrolled = false
      rt.app.callTrace.follow = true
      outcome.pagesCallTrace = true
      outcome.repaint = true
      rt.note("call trace follows the current call")
      return true
    let (_, delta) = scrollDelta(action,
                                 max(1, rt.paneBodyRows(paneCalltrace)))
    rt.scrollCallTrace(delta, outcome)
    true
  of kaQuit:
    outcome.quit = true
    outcome.detail = QuitDetail
    true
  of kaNextSessionTab, kaPrevSessionTab:
    # CodeTracer-TUI.md §3.3.1: `g t` / `g T` (and `Ctrl+Tab` /
    # `Ctrl+Shift+Tab` where the terminal reports them) step the session
    # tabs, wrapping. With one session there is no other tab, and the status
    # line says so rather than the key doing nothing silently.
    let delta = if action == kaNextSessionTab: 1 else: -1
    if rt.app.shell.stepTab(delta):
      let tabs = rt.app.shell.tabsOf()
      let at = rt.app.shell.activeTabIndex()
      rt.note("session " & $(at + 1) & " of " & $tabs.len & ": " &
              tabs[at].title)
    else:
      rt.note("only one session is open; there is no other tab to switch to")
    outcome.detail = rt.app.notification
    outcome.repaint = true
    true
  of kaToggleProductMode:
    # PLAT-16 / Mode-Transitions.md. `Ctrl+F5`.
    #
    # HANDLED LOCALLY AND NOT BY `dispatchAction`, on exactly the rule this
    # procedure's docstring states: CTUI-10's dispatcher is about the ENGINE,
    # and a product-mode switch is about this session's workspace. It sends
    # nothing to a backend — §1 of Mode-Transitions.md: the transition proper
    # "is instant in both directions, because both modes' state is already in
    # memory".
    let profile = selectProfile(rt.width, rt.height)
    let changed =
      if rt.layoutBindingEnabled(): rt.toggleBoundArrangement(profile)
      else: rt.app.modes.toggle(rt.app.shellModel(rt.width, rt.height).layout,
                                profile)
    if not changed:
      # Unreachable through `toggled`, which never answers the current mode.
      # Reported rather than dropped so a future caller of `switchTo` with an
      # explicit target cannot make an idempotent switch look like a working
      # one.
      rt.note("already in " & $rt.app.modes.product & " mode")
      outcome.repaint = true
      return true
    # THE NOTICE IS THE DELIVERABLE, not the switch. §2.1 consequence 3: a user
    # who edits and then toggles back onto an EXISTING trace is looking at a
    # recording their own edits have outrun, and must be told once, plainly.
    # `rt.app.traceName` is what says a recording is open at all — the toggle
    # onto no trace has nothing to be stale about, which is `stvNoTrace`.
    var message = "switched to " & $rt.app.modes.product & " mode"
    if rt.app.modes.product == pmEdit:
      # ARRIVING IN EDIT MODE MEANS ARRIVING AT SOMETHING. Until PLAT-16's
      # landing pass this arm only allocated an empty `EditSession`, so a
      # `ct replay` session that pressed `Ctrl+F5` reached an editor with no
      # buffer, no file tree and no reader — and therefore no route on which
      # the notice below could ever be produced. See `ensureEditWorkspace`.
      let furnished = rt.ensureEditWorkspace()
      if furnished.len > 0:
        message = furnished
    elif not rt.app.editSession.isNil:
      let notice = rt.app.editSession.noticeForSwitchToDebug(
        rt.app.traceName.len > 0)
      if notice.len > 0:
        message = notice
    # A remembered arrangement that could not be read is a real loss and is
    # announced first: the status row truncates the tail (§4c).
    if rt.stagedLayoutNotice.len > 0:
      message = rt.stagedLayoutNotice & "; " & message
      rt.stagedLayoutNotice = ""
    rt.note(message)
    outcome.detail = message
    rt.rebuildFocus()
    # THE EDITOR TAKES THE FOCUS ON ARRIVAL, and it has to: a typed byte is
    # text only while the editor is on the scope path the router resolves
    # with, so a user who toggled into Edit mode and started typing would
    # otherwise be issuing keybindings at their own source. `rebuildFocus`
    # above re-derives the ring from the arrangement the next frame paints —
    # Edit mode's panes are not Debug's — and this names which of them wins.
    # Only when there is a buffer to type into: on an empty project the ring's
    # own answer is the honest one.
    if rt.app.modes.product == pmEdit and not rt.app.editSession.isNil and
       not rt.app.editSession.activeBuffer().isNil:
      discard rt.focus.focusPaneKind(paneEditor)
    outcome.repaint = true
    true
  else:
    false

# ---------------------------------------------------------------------------
# PLAT-48 — the top bar: the menu, the debugger controls, the omnibar, the
# session tabs, and the auto-hide strips' key
# ---------------------------------------------------------------------------

const
  MenuOperations = ["menu.open", "menu.toggle", "menu.open-folder"]
    ## The keymap's menu keys (CUA-Keymap.md §3.8: `` Alt+` ``,
    ## `Alt+<mnemonic>`, `F10` in Edit mode; Vim's `F12`). The menu is also a
    ## click on `≡` or a folder title.

proc refreshMenuAvailability*(rt: TuiRuntime)
  ## Forward-declared; defined beside the menu's action table below.

proc runMenuOperation(rt: TuiRuntime; operation, argument: string) =
  ## A menu key, whether the menu is open or not: `menu.open-folder(x)`
  ## opens folder x; `menu.open` and `menu.toggle` open the menu when it is
  ## closed and close it when it is open (VS Code's Alt and F10 both toggle).
  let vm = rt.app.menu
  # What is enabled is read for the state the menu opens in (codetracer#841).
  if not vm.isOpen or operation == "menu.open-folder":
    rt.refreshMenuAvailability()
  if operation == "menu.open-folder":
    let i = vm.folderIndexOf(argument)
    if i < 0:
      rt.note("menu: no " & argument & " folder")
      return
    vm.openFolder(i)
  elif vm.isOpen:
    vm.close()
    return
  else:
    vm.open(keyboard = true)
  rt.note("menu: arrows to move, Enter to choose, Esc to close")

proc transportKeyAction*(id: string): KeyAction =
  ## The terminal's action for a debugger control (`TransportControls` id).
  case id
  of "reverse-next": kaReverseStepOver
  of "next": kaStepOver
  of "reverse-step-in": kaReverseStepInto
  of "step-in": kaStepInto
  of "reverse-step-out": kaReverseStepOut
  of "step-out": kaStepOut
  of "reverse-continue": kaReverseContinue
  of "continue": kaContinue
  of "run-to-entry": kaJumpToStart
  else: kaNone

proc menuKeyAction*(action: string): KeyAction =
  ## The terminal's key action for a menu item's `ClientAction`, or `kaNone`.
  case action
  of "forwardContinue": kaContinue
  of "reverseContinue": kaReverseContinue
  of "forwardNext": kaStepOver
  of "reverseNext": kaReverseStepOver
  of "forwardStep": kaStepInto
  of "reverseStep": kaReverseStepInto
  of "forwardStepOut": kaStepOut
  of "reverseStepOut": kaReverseStepOut
  of "aBreakpoint": kaToggleBreakpoint
  of "aExit": kaQuit
  else: kaNone

proc menuPaneOf*(action: string): (bool, PaneKind) =
  ## The pane a View-menu item shows.
  case action
  of "aFilesystem": (true, paneFileTree)
  of "aFullCalltrace": (true, paneCalltrace)
  of "aState": (true, paneState)
  of "aEventLog": (true, paneEventLog)
  of "aTerminal": (true, paneTerminalOutput)
  of "aScratchpad": (true, paneScratchpad)
  of "aPointList": (true, panePointList)
  of "aAgentActivity": (true, paneAgentActivity)
  # PLAT-63: View › Verification.
  of "aVerification": (true, paneVerification)
  of "aConstraints": (true, paneConstraints)
  of "aShell": (true, paneShell)   # PLAT-61
  else: (false, paneEditor)

proc menuPromptLine*(action: string): string =
  ## The `:` line a menu item is, for the items that are one.
  case action
  of "aResetLayout": ":reset-layout"
  of "aTheme3": ":theme dark"
  of "aTheme1": ":theme light"
  else: ""

proc menuOmnibarQuery*(action: string): (bool, string) =
  case action
  of "findSymbol": (true, ":sym ")
  of "findInFiles": (true, ":grep ")
  else: (false, "")

type
  MenuRouteKind* = enum
    ## How the terminal performs a menu item (`menuRouteOf`).
    mrNone
      ## Not something the terminal does.
    mrKey
      ## A key action (`menuKeyAction`), through `performAction`.
    mrPane
      ## A View-menu pane brought forward (`menuPaneOf`).
    mrPromptLine
      ## A `:` line (`menuPromptLine`).
    mrFindInFiles
      ## Find in Files shown, its field open.
    mrOmnibar
      ## The omnibar opened on a query (`menuOmnibarQuery`).
    mrNewTab
      ## File › New Trace Tab: the strip's "+".
    mrWelcomeOption
      ## File › Open Trace… / Open Trace in New Tab… / Record New Trace…: a
      ## welcome tab's start option (`option`), in a new tab or the shown one.
    mrBuffer
      ## File › Close / Reopen / Next / Previous / Switch File: Edit mode's
      ## open buffers (`buffer`).
    mrStop
      ## M76 (codetracer#843): Debug › Stop — `stopDebugging`, the chord's and
      ## the toolbar control's performer too.
    mrPoint
      ## M76: a Debug-menu breakpoint or tracepoint item (`point`, the shared
      ## `point_menu_ops` table GPUI's menu reads too), at the editor caret.
    mrWordWrap
      ## View > Word Wrap: the shown file's soft wrap (`toggleWordWrap`).
    mrAbout
      ## Help > About CodeTracer: the shared About model (`about_vm`) in the
      ## content overlay (About-Dialog.md §5).
    mrExtensions
      ## View > Extensions: opens the Extensions Marketplace virtual page tab
      ## in the main editor pane (`ExtensionsPageVM`, EXT-AREQ1).
    mrEditorSetting
      ## An editor setting's item (`editor_menu`): View › Render Whitespace,
      ## View › Line Numbers, View › Indentation, File › Preferences › Editor.

  MenuBufferOp* = enum
    mboClose, mboReopen, mboNext, mboPrevious, mboSwitch

  MenuRoute* = object
    ## THE TERMINAL'S ANSWER FOR ONE MENU ITEM, NOW: how it is performed and,
    ## when it cannot be performed in the current state, why not.
    kind*: MenuRouteKind
    key*: KeyAction
    pane*: PaneKind
    line*: string
      ## `mrPromptLine`'s line; `mrOmnibar`'s query.
    option*: WelcomeStartOptionKind
    newTab*: bool
      ## `mrWelcomeOption`: always a new welcome tab (Open Trace in New Tab…),
      ## or the shown welcome tab when there is one.
    buffer*: MenuBufferOp
    point*: PointMenuOp
      ## `mrPoint`'s operation.
    reason*: string
      ## Non-empty when the item cannot run now — what the menu shows it
      ## disabled with and says when it is chosen (EMT-D14).

const
  NoMenuHostReason* =
    "this terminal has no host to open a recording or record a program in"
    ## The trace and tab items in a runtime no host has given a welcome flow
    ## (an in-process caller with no engine to spawn).
  BufferItemsInDebugReason* =
    "in Debug mode the editor shows the file the recording is at; the open " &
    "files are Edit mode's"
  NoFileOpenReason* = "no file is open"
  OneFileOpenReason* = "only one file is open"
  NoOtherFileShownReason* = "no other open file has been shown"
  NoClosedFileReason* = "no file has been closed"
  NoFileReaderReason* = "this session has no file reader to reopen it with"
  NoDebugSessionReason* = "there is no debugging session to stop"
    ## M76: Stop with no replay behind the runtime (`ct edit`, or after Stop).
  PointsNeedReplayReason* =
    "the breakpoint and tracepoint items act on a replay: open a recording " &
    "to debug it"
  PointsInEditModeReason* =
    "in Edit mode the breakpoint and tracepoint items act on the replay; " &
    "Ctrl+F5 switches to Debug mode"
  NoRecordingFileReason* = "the editor shows no file of the recording"

proc pointMenuReason(rt: TuiRuntime): string =
  ## M76: why a Debug-menu point item cannot run now, or "" when it can — it
  ## acts on the replay, at the caret of the recording file the editor shows.
  if not rt.app.hasDebugSession: PointsNeedReplayReason
  elif rt.app.modes.product != pmDebug: PointsInEditModeReason
  elif rt.app.source.path.len == 0: NoRecordingFileReason
  else: ""

func unsavedCloseReason(path: string): string =
  ## Close Current File on a buffer with unsaved changes. The desktop asks in a
  ## save dialog (`closeActiveTab`); the terminal has none, and closing would
  ## discard the changes — Mode-Transitions.md §5's data loss by name — so the
  ## item is refused, and says how to make it run.
  path & " has unsaved changes: write it (:w) or reload it (:e!) first"

proc menuBufferReason(rt: TuiRuntime; op: MenuBufferOp): string =
  ## Why buffer item `op` cannot run now, or "" when it can.
  if rt.app.modes.product != pmEdit:
    return BufferItemsInDebugReason
  let s = rt.app.editSession
  if op == mboReopen:
    if s.reopenCandidate().len == 0: return NoClosedFileReason
    if rt.editServices.readFile.isNil: return NoFileReaderReason
    return ""
  if s.isNil or s.activeBuffer().isNil:
    return NoFileOpenReason
  case op
  of mboClose:
    if s.activeBuffer().isDirty:
      return unsavedCloseReason(s.activeBuffer().path)
  of mboNext, mboPrevious:
    if s.buffers.len < 2: return OneFileOpenReason
  of mboSwitch:
    if s.previouslyShownBuffer() == NoBuffer: return NoOtherFileShownReason
  of mboReopen:
    discard
  ""

proc menuRouteOf*(rt: TuiRuntime; action: string): MenuRoute =
  ## THE ONE TABLE from a menu item's `ClientAction` to what the terminal does
  ## with it, read by BOTH `menuAvailability` (what the menu shows enabled)
  ## and `runMenuAction` (what choosing it does), so "enabled" and "can run"
  ## are one answer and cannot drift (codetracer#841: the enabled set was a
  ## second, static copy that had stopped listing what the terminal performs).
  ##
  ## STATE-AWARE: an item that depends on the session's state — a host to open
  ## a recording with, the files open in Edit mode — carries the reason it
  ## cannot run now, and the menu re-reads this whenever it opens.
  let ka = menuKeyAction(action)
  if ka != kaNone:
    return MenuRoute(kind: mrKey, key: ka)
  if isEditorMenuAction(action):
    return MenuRoute(kind: mrEditorSetting, line: action)
  let (isPane, pane) = menuPaneOf(action)
  if isPane:
    return MenuRoute(kind: mrPane, pane: pane)
  let line = menuPromptLine(action)
  if line.len > 0:
    return MenuRoute(kind: mrPromptLine, line: line)
  if action == "findInFiles":
    return MenuRoute(kind: mrFindInFiles)
  let (isOmni, query) = menuOmnibarQuery(action)
  if isOmni:
    return MenuRoute(kind: mrOmnibar, line: query)
  # File. The trace and tab items are the Welcome Screen's own flows
  # (Multi-Window-Tab-Management.md rule 3, Welcome-Screen.md § The native
  # front-ends): a new tab showing it, or one of its start options' forms —
  # the terminal's dialog — whose choice the host performs. A recording opens
  # in the welcome tab's place, so in a new session tab: the spec's default
  # (§ Which tab a replay opens in), never an automatic replacement.
  case action
  of "aNewTraceTab":
    # The "+" (`thTabAdd`): the welcome flow, or the `:open ` omnibar of a
    # host that opens recordings but has no welcome flow.
    result = MenuRoute(kind: mrNewTab)
    if rt.app.welcomeHost.isNil and rt.app.recordingOpener.isNil:
      result.reason = NoMenuHostReason
  of "aOpenTrace", "aOpenTraceInNewTab", "aRecordNewTrace":
    result = MenuRoute(kind: mrWelcomeOption,
                       option: (if action == "aRecordNewTrace": wsoRecordNewTrace
                                else: wsoOpenLocalTrace),
                       newTab: action == "aOpenTraceInNewTab")
    if rt.app.welcomeHost.isNil:
      result.reason = NoMenuHostReason
  of "closeTab", "reopenTab", "switchTabRight", "switchTabLeft",
     "switchTabHistory":
    let op = case action
             of "closeTab": mboClose
             of "reopenTab": mboReopen
             of "switchTabRight": mboNext
             of "switchTabLeft": mboPrevious
             else: mboSwitch
    result = MenuRoute(kind: mrBuffer, buffer: op)
    result.reason = rt.menuBufferReason(op)
  of ToggleWordWrapAction:
    result = MenuRoute(kind: mrWordWrap)
    if rt.wordWrapPath().len == 0:
      result.reason = NoWrapFileReason
  of AboutAction:
    result = MenuRoute(kind: mrAbout)
  of "aExtensions":
    result = MenuRoute(kind: mrExtensions)
  of StopMenuAction:
    # M76: Stop ends the session behind the tab; with none, it is disabled
    # and says so.
    result = MenuRoute(kind: mrStop)
    if not rt.app.hasDebugSession:
      result.reason = NoDebugSessionReason
  else:
    let op = pointMenuOpOf(action)
    if op != pmoNone:
      result = MenuRoute(kind: mrPoint, point: op, reason: rt.pointMenuReason())
    else:
      result = MenuRoute(kind: mrNone, reason: "not available in the terminal")

proc menuAvailability*(rt: TuiRuntime; action: string): MenuAvailability =
  ## Whether the terminal can perform menu item `action` now, and why not.
  let route = rt.menuRouteOf(action)
  if route.reason.len > 0: unavailable(route.reason) else: availableNow()

proc refreshMenuAvailability*(rt: TuiRuntime) =
  ## Mark the menu's items from `menuRouteOf` for the CURRENT state. Run
  ## whenever the menu is about to be shown or listed — it opens, the omnibar
  ## lists its commands — so what is enabled follows what the terminal can do
  ## now, not what it could do at start-up. The rest are drawn DISABLED, not
  ## dropped, so every front-end shows the same menu.
  if rt.isNil or rt.app.isNil or rt.app.menu.isNil:
    return
  rt.app.menu.setAvailability(proc(action: string): MenuAvailability =
    rt.menuAvailability(action))
  rt.syncWordWrapCheck()

proc chordOf*(rt: TuiRuntime; action: KeyAction): string =
  ## The chord that RUNS `action` where the focus is now — what the menu
  ## and a control's tooltip display (KL-8): resolved by the router from
  ## the active base and the user's `keybindings.json`, so a rebinding is
  ## shown the moment it loads and a shadowed row is never shown.
  let op = operationOfAction(action)
  if op.len == 0:
    return ""
  let (name, arg) = splitOperation(op)
  let path = rt.scopePath
  rt.router.chordFor(name, rt.sessionFacts, path, rt.navMode, arg)

proc refreshMenuForKeymap*(rt: TuiRuntime) =
  ## Enable the items the terminal performs and show the ACTIVE keymap's
  ## chords beside them. Run at start-up and after every keymap switch; what
  ## is enabled is read again whenever the menu opens
  ## (`refreshMenuAvailability`).
  var chords = initTable[string, string]()
  for (_, it) in rt.app.menu.root.actionItems():
    let chord = rt.chordOf(menuKeyAction(it.action))
    if chord.len > 0:
      chords[it.action] = chord
  let (hasPalette, _) = menuOmnibarQuery("findSymbol")
  if hasPalette:
    let chord = rt.chordOf(kaCommandPalette)
    if chord.len > 0:
      chords["findSymbol"] = chord
  # M76: Stop is an operation the router resolves (`debugger.stop`), not a
  # `KeyAction`; its chord is asked for by the operation's name.
  let stopChord = rt.router.chordFor("debugger.stop", rt.sessionFacts,
                                     rt.scopePath, rt.navMode, "")
  if stopChord.len > 0:
    chords[StopMenuAction] = stopChord
  rt.refreshMenuAvailability()
  rt.app.menu.setShortcuts(chords)
  rt.app.refreshOmnibarIndex()

proc performAction(rt: TuiRuntime; action: KeyAction;
                   outcome: var RuntimeOutcome) =
  ## One resolved action, end to end: its product-mode scope, its modal
  ## transition, a local answer, or the dispatcher — the path a key takes
  ## once `keymap.resolve` named its action, shared by the menu, the
  ## debugger controls and the omnibar so a click and a key cannot differ.
  outcome.action = action
  if not appliesIn(action, rt.app.modes.product):
    outcome.detail = inertReason(action, rt.app.modes.product)
    rt.note(outcome.detail)
    outcome.repaint = true
    return
  let (known, ev) = modalEventFor(action)
  if known:
    let transition = rt.modal.applyModalEvent(ev)
    if not transition.accepted:
      rt.note(describeTransition(transition))
      outcome.repaint = true
      return
  if rt.applyLocalAction(action, outcome):
    return
  if movesTheDebugger(action) and not rt.moveStarting.isNil:
    rt.moveStarting(action)
  let dispatch = dispatchAction(rt.dispatcher, rt.context, action)
  outcome.detail = dispatch.detail
  rt.note(dispatch.detail)
  outcome.repaint = true
  if dispatch.status == drDone and movesTheDebugger(action):
    if action == kaValueOrigin and dispatch.detail.startsWith(OriginPendingText):
      outcome.awaitsOrigin = true
    else:
      outcome.awaitsMove = true
  if dispatch.status == drDone and changesSessionState(action):
    outcome.refreshesSession = true

proc omnibarHit(rt: TuiRuntime; screen: ShellScreen;
                event: MouseEvent): (bool, int) =
  let bar = rt.app.shellModel(rt.width, rt.height).topBar
  omnibarHitAt(bar, screen.topBarLayout, rt.width, rt.height, event.row,
               event.col)

proc welcomeFolderDefault(rt: TuiRuntime): string =
  ## What "Open folder" offers first: this process's project root.
  if rt.app.projectRoot.len > 0: rt.app.projectRoot else: "."

proc runWelcomeIntent*(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## PLAT-51 deliverable 8: the shown welcome tab's choice, handed to the
  ## host (`welcomeHost`) — which turns the tab into the session it starts.
  ## A refusal stays on the screen, in its message line.
  let w = rt.app.shownWelcome()
  if w.isNil:
    return
  let intent = w.takeIntent()
  if intent.kind == niNone:
    return
  outcome.repaint = true
  if rt.app.welcomeHost.isNil:
    w.message = "this terminal cannot " & $intent.kind
    return
  let why = rt.app.welcomeHost(rt.app.welcomeTabs.active, intent)
  if why.len > 0:
    w.message = why

proc setProductMode(rt: TuiRuntime; product: ProductMode;
                    outcome: var RuntimeOutcome) =
  ## Bring the session to `product` (Debug or Edit) through the same toggle
  ## `Ctrl+F5` performs, when it is not there already.
  if rt.app.modes.product != product:
    discard rt.applyLocalAction(kaToggleProductMode, outcome)

proc enterProductMode*(rt: TuiRuntime; product: ProductMode) =
  ## The host's door to `setProductMode` (a welcome tab that became a
  ## folder arrives in Edit mode); the arrival's own furnishing runs.
  var o = RuntimeOutcome()
  if rt.app.modes.product != product:
    rt.setProductMode(product, o)
  elif product == pmEdit:
    discard rt.ensureEditWorkspace()

proc hasDebugSession*(rt: TuiRuntime): bool =
  ## Whether a replay session is behind this runtime — the host pointed the
  ## panes at one (`tui_session.refresh` installs its store) and *Stop* has
  ## not made the runtime forget it (`forgetSession`).
  not rt.app.store.isNil

proc forgetSession*(rt: TuiRuntime) =
  ## M76: the runtime's half of *Stop* ending a session — every handle the
  ## host gave it onto that session dropped, so the tab is an edit tab that
  ## is "indistinguishable from one that was never run" (Debugger-Controls.md
  ## § "Ending a session from inside it", requirement 3): no recording name
  ## (so a later `Ctrl+F5` onto the debugger is the empty debugger, with no
  ## stale-trace notice about a recording that is no longer open), no engine
  ## behind the dispatcher (a step answers "unavailable" instead of writing to
  ## a closed pipe), and the debugger's panes back to what a runtime with no
  ## session shows. The Edit-mode workspace — its buffers, the project's file
  ## tree — is the user's and is kept.
  # The panes' values with no session are READ from the one constructor that
  # defines them (`newTuiApp`), not restated here, so "what the empty
  # debugger shows" has one definition. Creating it opens nothing.
  let blank = newTuiApp()
  rt.app.store = nil
  rt.app.controls = nil
  rt.app.filesVM = nil
  rt.app.traceName = ""
  rt.app.tick = 0
  rt.app.totalTicks = 0
  rt.app.location = ""
  rt.app.viewedFile = ""
  rt.app.source = blank.source
  rt.app.callStack = blank.callStack
  rt.app.callTrace = blank.callTrace
  rt.app.callTraceLoaded = false
  rt.app.callTraceScrolled = false
  rt.app.callTraceAtEnd = false
  rt.app.variables = blank.variables
  rt.app.eventLog = blank.eventLog
  rt.app.points = blank.points
  rt.app.scratchpad = blank.scratchpad
  rt.app.terminalOutput = blank.terminalOutput
  rt.app.search = blank.search
  rt.app.openHistories.clear()
  rt.app.openOrigins = @[]
  rt.app.tracepointAt = ("", 0)
  rt.app.content = ContentOverlay()
  rt.editServices.readSource = nil
  rt.dispatcher = Dispatcher(services: CommandServices(
    setTheme: rt.themeService))
  rt.context = CommandContext()
  rt.app.refreshOmnibarIndex()

proc showWelcomeTab*(rt: TuiRuntime; index: int; outcome: var RuntimeOutcome) =
  ## Show welcome tab `index`: its Welcome Screen, or — a tab that became an
  ## Edit-mode session over a folder — Edit mode at that folder (the host
  ## re-roots the workspace when another folder was shown).
  if index < 0 or index >= rt.app.welcomeTabs.tabs.len:
    return
  rt.app.welcomeTabs.active = index
  outcome.repaint = true
  let tab = rt.app.welcomeTabs.tabs[index]
  if tab.kind == wtkFolder and not rt.app.welcomeHost.isNil:
    let why = rt.app.welcomeHost(index, NativeWelcomeIntent(kind: niOpenFolder,
                                                            path: tab.folder))
    if why.len > 0:
      rt.note(why)
    rt.setProductMode(pmEdit, outcome)

proc showSessionTab*(rt: TuiRuntime; index: int; outcome: var RuntimeOutcome) =
  ## Show session tab `index` — the welcome tabs step back, and a session is
  ## a replay: Debug mode.
  let wasFolder = rt.app.welcomeTabs.welcomeShown and
                  rt.app.welcomeTabs.shownTab.kind == wtkFolder
  rt.app.welcomeTabs.active = -1
  discard rt.app.shell.activateTab(index)
  if wasFolder:
    rt.setProductMode(pmDebug, outcome)
  outcome.repaint = true

proc openWelcomeTab*(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## The strip's "+" (Multi-Window-Tab-Management.md rule 3): a new tab
  ## showing the Welcome Screen, from the shared model, with the folders and
  ## recordings this process knows.
  var traces: seq[string] = @[]
  for e in rt.app.recordings:
    traces.add e.target
  let wasFolder = rt.app.welcomeTabs.welcomeShown and
                  rt.app.welcomeTabs.shownTab.kind == wtkFolder
  discard rt.app.welcomeTabs.addWelcomeTab()
  rt.app.welcomes.add newNativeWelcome(rt.app.recentFolders, traces)
  if wasFolder:
    rt.setProductMode(pmDebug, outcome)
  rt.note("new tab: open a folder, record a program or open a recording")
  outcome.repaint = true

proc closeWelcomeTabAt*(rt: TuiRuntime; index: int;
                        outcome: var RuntimeOutcome) =
  if index < 0 or index >= rt.app.welcomeTabs.tabs.len:
    return
  let closing = rt.app.welcomeTabs.tabs[index]
  if closing.kind == wtkAgentSession and not rt.app.agentHarbor.close.isNil:
    # CTF-M3: the session goes back to the Agent Harbor session list; it is
    # not stopped (only its tab closes).
    discard rt.app.agentHarbor.close(closing.agentSessionId)
  let wasShownFolder = rt.app.welcomeTabs.active == index and
                       rt.app.welcomeTabs.tabs[index].kind == wtkFolder
  rt.app.welcomeTabs.closeWelcomeTab(index)
  if index < rt.app.welcomes.len:
    rt.app.welcomes.delete(index)
  if wasShownFolder:
    rt.setProductMode(pmDebug, outcome)
  outcome.repaint = true

proc openAgentSessionTab*(rt: TuiRuntime; id, title, tooltip: string;
                          outcome: var RuntimeOutcome) =
  ## CTF-M3 (manager decision D88): shows Agent Harbor session `id`'s tab,
  ## adding it at the end of the strip when it has none. Kept with the
  ## welcome tabs, each of which has its `welcomes` entry (an agent tab's is
  ## never shown: `shownWelcome` answers only for a welcome tab).
  let wasFolder = rt.app.welcomeTabs.welcomeShown and
                  rt.app.welcomeTabs.shownTab.kind == wtkFolder
  let before = rt.app.welcomeTabs.tabs.len
  discard rt.app.welcomeTabs.openAgentSessionTab(id, title, tooltip)
  if rt.app.welcomeTabs.tabs.len > before:
    rt.app.welcomes.add newNativeWelcome(@[], @[])
  if wasFolder:
    rt.setProductMode(pmDebug, outcome)
  outcome.repaint = true

proc syncAgentSessionTabs*(rt: TuiRuntime; opened: openArray[AgentTabInfo];
                           outcome: var RuntimeOutcome) =
  ## CTF-M3: keeps the Agent Harbor tabs in step with the opened sessions
  ## (the Agent Harbor strip is the one authority): a tab whose session is
  ## not among them closes, through `closeWelcomeTabAt` so the welcome
  ## entries stay aligned, and the others take their current title and
  ## tooltip.
  var i = 0
  while i < rt.app.welcomeTabs.tabs.len:
    let tab = rt.app.welcomeTabs.tabs[i]
    if tab.kind != wtkAgentSession:
      inc i
      continue
    var found = -1
    for j, info in opened:
      if info.id == tab.agentSessionId: found = j
    if found < 0:
      # Not through the close hook: the session already left the strip.
      let hooks = rt.app.agentHarbor
      rt.app.agentHarbor.close = nil
      rt.closeWelcomeTabAt(i, outcome)
      rt.app.agentHarbor = hooks
      continue
    if tab.agentTitle != opened[found].title or
       tab.agentTooltip != opened[found].tooltip:
      rt.app.welcomeTabs.tabs[i].agentTitle = opened[found].title
      rt.app.welcomeTabs.tabs[i].agentTooltip = opened[found].tooltip
      outcome.repaint = true
    inc i

proc routeWelcomeKey(rt: TuiRuntime; token: string;
                     outcome: var RuntimeOutcome): bool =
  ## PLAT-51: a key while a Welcome Screen is shown. Its form takes every
  ## printable key; the screen takes the arrows, Tab and Enter; anything else
  ## (`q`, `:`, the chords) is the terminal's as everywhere.
  let w = rt.app.shownWelcome()
  if w.isNil or rt.app.menu.isOpen or rt.app.omnibar.isOpen or rt.prompt.open:
    return false
  if not w.applyKey(rt.keyOf(token), rt.welcomeFolderDefault()):
    return false
  outcome.repaint = true
  rt.runWelcomeIntent(outcome)
  true

proc routeWelcomeMouse(rt: TuiRuntime; event: MouseEvent;
                       outcome: var RuntimeOutcome): bool =
  ## PLAT-51: a press on the Welcome Screen's rows — a recent entry opens, an
  ## option opens its form (or says why it is refused). The body is the
  ## screen's; nothing under it is a layout gesture.
  let w = rt.app.shownWelcome()
  if w.isNil or event.row <= rt.topRows or event.row >= rt.height - 1:
    return false
  if event.kind != mekPress or event.button != mbLeft:
    return event.kind != mekMotion
  let screen = rt.shellScreenOf()
  let at = screen.welcomeLayout.welcomeRowAt(event.row, event.col)
  if at >= 0:
    w.activate(at, rt.welcomeFolderDefault())
    rt.runWelcomeIntent(outcome)
  outcome.repaint = true
  true

proc routeAgentTabMouse(rt: TuiRuntime; event: MouseEvent;
                         outcome: var RuntimeOutcome): bool =
  ## CTF-M13: a left press on a shown Agent Harbor session's tab body (its
  ## activity, held card and composer, where the shell painted them) reaches
  ## the control drawn there (`AgentHarborHooks.tabPress`): a button runs as
  ## its keys do, a field takes the focus. Taken (and repainted) only when a
  ## control was there; anything else goes on as before.
  let session = rt.shownAgentSession
  if session.len == 0 or rt.app.agentHarbor.tabPress.isNil or
     rt.app.content.open:
    return false
  if event.kind != mekPress or event.button != mbLeft:
    return false
  let a = rt.shellScreenOf().agentActivityArea
  if a.width <= 0 or a.height <= 0 or
     event.row < a.row or event.row >= a.row + a.height or
     event.col < a.col or event.col >= a.col + a.width:
    return false
  if not rt.app.agentHarbor.tabPress(session, event.row - a.row, event.col - a.col):
    return false
  outcome.repaint = true
  true

proc openOmnibar*(rt: TuiRuntime; query = "") =
  if rt.app.menu.isOpen:
    rt.app.menu.close()
  # The omnibar lists the menu's ENABLED commands: read them for now.
  rt.refreshMenuAvailability()
  rt.app.refreshOmnibarIndex()
  rt.app.omnibar.open(query)
  if query == OpenRecordingQuery:
    rt.note("new tab: choose a recording, or type its folder")
  elif query == AttachQuery:
    rt.note("attach to the agent's next prompt: choose a file or folder, " &
            "or type its path")
  elif query == AttachRecordingQuery:
    rt.note("attach to the agent's next prompt: choose a recording, or " &
            "type its folder")
  elif query == BuildTaskQuery:
    discard   # the picker's own note (`openBuildTaskPicker`)
  else:
    rt.note("omnibar: type a file, :sym <function>, :<command> or #<tick>")

proc addTab*(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## The strip's "+" and *File › New Trace Tab*, one performer
  ## (Multi-Window-Tab-Management.md rule 3: "The "+" button (and File › New
  ## Trace Tab) opens a new tab showing the Welcome Screen"). PLAT-49 part B
  ## opened the omnibar on `:open ` instead; a host with no welcome flow still
  ## does.
  if not rt.app.welcomeHost.isNil:
    rt.openWelcomeTab(outcome)
  else:
    rt.openOmnibar(OpenRecordingQuery)
    outcome.repaint = true

proc openWelcomeOption(rt: TuiRuntime; option: WelcomeStartOptionKind;
                       newTab: bool; outcome: var RuntimeOutcome) =
  ## *File › Open Trace…* / *Open Trace in New Tab…* / *Record New Trace…*:
  ## the Welcome Screen's start option `option`, chosen — its form opened, the
  ## terminal's dialog, whose choice the host performs (`runWelcomeIntent`).
  ## In the shown welcome tab unless `newTab` or none is shown, the desktop's
  ## *Open Trace in New Tab…* being a new tab and then the dialog.
  ##
  ## M76: chosen without `newTab` on a session tab whose session *Stop*
  ## ended, the welcome tab this opens stands in for THAT tab: what it opens
  ## starts its session in the stopped tab (`TuiApp.stoppedTabWelcome`,
  ## which the host reads). Debugger-Controls.md § "Ending a session from
  ## inside it", requirement 3.
  let fromStoppedTab = not newTab and not rt.app.welcomeTabs.welcomeShown and
                       not rt.app.shell.activeSlot().isNil and
                       not rt.hasDebugSession
  if newTab or rt.app.shownWelcome().isNil:
    rt.openWelcomeTab(outcome)
    if fromStoppedTab:
      let tabs = rt.app.welcomeTabs
      if tabs.active >= 0 and tabs.active < tabs.tabs.len:
        rt.app.stoppedTabWelcome = tabs.tabs[tabs.active].serial
  let w = rt.app.shownWelcome()
  if w.isNil:
    rt.note("there is no welcome tab to open the form in")
    outcome.repaint = true
    return
  w.chooseOption(option, rt.welcomeFolderDefault())
  rt.note(if w.form != nwfNone: formPrompt(w.form) & "type it, Enter to " &
            "choose, Esc to close"
          else: w.message)
  outcome.repaint = true

proc runBufferOp(rt: TuiRuntime; op: MenuBufferOp;
                 outcome: var RuntimeOutcome) =
  ## *File › Close / Reopen / Next / Previous / Switch File* over Edit mode's
  ## buffers (the session's `EditSession`). `menuRouteOf` has already said the
  ## operation can run; what it cannot know in advance — a reopened file that
  ## is no longer readable — is said here.
  let s = rt.app.editSession
  outcome.repaint = true
  case op
  of mboNext, mboPrevious:
    discard s.stepBuffer(if op == mboNext: 1 else: -1)
  of mboSwitch:
    s.activateBuffer(s.previouslyShownBuffer())
  of mboClose:
    let closed = s.closeActiveBuffer()
    rt.note("closed " & closed)
  of mboReopen:
    let path = s.reopenCandidate()
    let read = rt.editServices.readFile(path)
    if not read.ok:
      rt.note(read.message)
      return
    discard s.openFile(path, read.text, max(1, rt.sourcePaneRows()))
  let buf = s.activeBuffer()
  if not buf.isNil:
    rt.app.fileTree.openPath = buf.path
    if op != mboClose:
      rt.note("editing " & buf.path)
    discard rt.focus.focusPaneKind(paneEditor)

proc showPane(rt: TuiRuntime; pane: PaneKind; outcome: var RuntimeOutcome) =
  ## A View-menu item: bring `pane` forward — reveal it when it is docked,
  ## activate its tab and focus it when it is placed.
  if not rt.layoutBindingEnabled():
    rt.note($pane & ": the layout is not rearrangeable in this session")
    return
  let b = rt.app.layoutBinding
  let at = b.layout.dockedIndex(pane)
  if at >= 0 and b.layout.docked[at].open:
    # PLAT-58: DOCKED AND ALREADY OPEN at its edge — it is on screen, so it
    # is focused, not revealed again as a hover overlay over itself (a reveal
    # left a dock gesture live that took the next Esc).
    b.focus = pane
    rt.rebuildFocus()
    discard rt.focus.focusPaneKind(pane)
    rt.noteFocus(pane)
  elif at >= 0:
    let acted = b.beginRevealDock(pane)
    rt.note(acted.message)
  elif b.layout.tree.contains(pane):
    let acted = b.dispatch(cmdActivateTab(pane))
    if acted.status == lasApplied:
      rt.afterLayoutCommit()
    rt.rebuildFocus()
    discard rt.focus.focusPaneKind(pane)
    b.focus = pane
    rt.noteFocus(pane)
  else:
    # PLAT-50: A PANE THE ARRANGEMENT DOES NOT PLACE IS OPENED, as the
    # desktop's View menu opens its panel — a tab beside the event log
    # (the event stack); PLAT-63: in Edit mode, which has no event log, a
    # tab beside Tests or Build (a region added at the root of Edit mode's
    # tree was given one column); else at the root.
    var anchor = none(PaneKind)
    for candidate in [paneEventLog, paneTestResults, paneBuildOutput]:
      if b.layout.tree.contains(candidate):
        anchor = some(candidate)
        break
    let added = b.dispatch(cmdAddPane(pane, after = anchor))
    if added.status == lasApplied:
      rt.afterLayoutCommit()
      rt.rebuildFocus()
      discard rt.focus.focusPaneKind(pane)
      b.focus = pane
      rt.note("opened " & $pane)
    else:
      rt.note($pane & ": " & added.message)
  outcome.repaint = true

proc revealEditor*(rt: TuiRuntime) =
  ## M102 (#877): a file opened from the Files pane is the ACTIVE EDITOR —
  ## *"its tab is the one on screen and the one the editor's commands act
  ## on"* (codetracer-pm `spec/GUI/Core-Panes/Filesystem-Pane.md` § "Opening
  ## a file"). Loading the file into the source model or the edit session is
  ## not enough when no pane draws it: a tab's Close removes the editor from
  ## the arrangement (`lcRemovePane` does not protect it), and the
  ## arrangement is remembered across launches (`host/layout_store`), so a
  ## later start can have no editor at all. The editor is brought forward by
  ## `showPane`'s rule, as the View menu brings any pane forward: re-added
  ## when the arrangement does not place it (PLAT-50), its tab activated when
  ## it is behind another, then focused.
  ##
  ## The status line is the caller's (`opened <path>`, `editing <path>`):
  ## `showPane`'s own word (`focus editor`, `opened editor`) is dropped,
  ## except when the editor could NOT be placed, where its reason is the
  ## more useful thing to read.
  if not rt.layoutBindingEnabled():
    # A fixed arrangement always places the editor; only the focus moves.
    discard rt.focus.focusPaneKind(paneEditor)
    return
  let said = rt.app.notification
  var outcome: RuntimeOutcome
  rt.showPane(paneEditor, outcome)
  if rt.app.layoutBinding.layout.tree.contains(paneEditor) or
     rt.app.layoutBinding.layout.dockedIndex(paneEditor) >= 0:
    rt.app.notification = said

proc openFindInFiles(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `search.find-in-files` with no pattern — `Ctrl+Shift+F` under CUA, the
  ## Edit menu's Find in Files, `:grep` alone, a press on the pane's field:
  ## Find in Files shown (`showPane`'s rule) and its field opened. The
  ## terminal's field is the omnibox's `:grep` line. PLAT-70 Part D
  ## (Find-And-Incremental-Search.md §5.2): it opens on the editor's
  ## selection when that is one line, else on the pane's query
  ## (`SearchResultsVM.openField`), and the seed is SELECTED, so typing
  ## replaces it; `Enter` runs the search.
  let buf = rt.editorBuffer()
  let selection = if buf.isNil: "" else: selectionText(buf.doc)
  let seed = if rt.app.openFindInFilesField.isNil: rt.app.search.query
             else: rt.app.openFindInFilesField(selection)
  rt.showPane(paneSearch, outcome)
  rt.openOmnibar()
  rt.app.omnibar.openSelected(":grep ", seed)
  outcome.repaint = true

proc runFindInFiles(rt: TuiRuntime; pattern: string;
                    outcome: var RuntimeOutcome) =
  ## `:grep <pattern>` (§5.1): the host's search of the recording's sources
  ## into Find in Files, which is shown (`showPane`'s rule). Nothing opens:
  ## the user's OQ-F2, *"Only open the results panel"*.
  outcome.repaint = true
  if rt.app.findInFiles.isNil:
    rt.note("Find in Files needs a recording or a project to search")
    return
  let why = rt.app.findInFiles(pattern)
  rt.showPane(paneSearch, outcome)
  rt.note(if why.len > 0: why
          else: "searching the sources for \"" & pattern & "\"")

proc stepFindInFiles(rt: TuiRuntime; delta: int; outcome: var RuntimeOutcome) =
  ## `search.next-result` / `search.previous-result`: the host selects the
  ## next / previous result and opens it at its line (§5.3).
  outcome.repaint = true
  if rt.app.stepSearchResult.isNil:
    rt.note("there are no search results")
    return
  let why = rt.app.stepSearchResult(delta)
  if why.len > 0:
    rt.note(why)

proc stopDebugging(rt: TuiRuntime; outcome: var RuntimeOutcome)
proc runPointMenuItem(rt: TuiRuntime; op: PointMenuOp; action: string;
                      outcome: var RuntimeOutcome)

proc runMenuAction*(rt: TuiRuntime; action: string;
                    outcome: var RuntimeOutcome) =
  ## A chosen menu item (or omnibar command), in the terminal's terms.
  # Extensibility-Model.md §11: a plugin's palette entry is a command line
  # (`:plugins run …`, `:plugins show …`), run as typed.
  if action.startsWith(CommandLineTargetPrefix):
    discard rt.runCommandLine(action[CommandLineTargetPrefix.len .. ^1], outcome)
    outcome.repaint = true
    return
  # PLAT-71: **Terminal: Show Capabilities** (`:terminal-info`).
  if action == TerminalInfoCommandTarget:
    rt.openTerminalInfo()
    outcome.repaint = true
    return
  # PLAT-51: the omnibox's layout-setting commands (`:set …` without the
  # prompt, `omnibar_sources.layoutSettingCommands`).
  let setting = parseSettingCommandTarget(action)
  if setting.ok:
    rt.note(rt.applyLayoutSetting(setting.setting, setting.value))
    outcome.repaint = true
    return
  # PLAT-70: **View: Toggle Overflow Markers** flips the markers.
  let toggle = parseSettingToggleTarget(action)
  if toggle.ok and toggle.setting == lsOverflowMarkers:
    rt.note(rt.applyLayoutSetting(lsOverflowMarkers,
                                  rt.app.overflowMarkersOff))
    outcome.repaint = true
    return
  # Pointer-Affordances §5.6: **View: Toggle Pointer Shapes**.
  if toggle.ok and toggle.setting == lsPointerShapes:
    rt.note(rt.applyLayoutSetting(lsPointerShapes,
                                  rt.caps.pointer.dialect == pdOff))
    outcome.repaint = true
    return
  # PLAT-49 part B: the omnibar's event-log column commands
  # (`omnibar_sources.eventLogColumnCommands`), the `:column-*` verbs.
  let col = parseEventLogColumnCommand(action)
  if col.ok:
    let verb = case col.verb
               of "left": "column-left"
               of "right": "column-right"
               else: (if rt.app.eventLog.columns.isVisible(col.column):
                        "column-hide" else: "column-show")
    rt.note(rt.runColumnVerb(verb, eventLogColumnTitle(col.column)))
    outcome.repaint = true
    return
  # PLAT-70 Part B: the palette's operation entries (**Show Detail**,
  # **Widen Column**, **Narrow Column** — `omnibar_sources.tableCommands`).
  let operation = parseOperationCommand(action)
  if operation.ok:
    let (name, arg) = splitOperation(operation.operation)
    case name
    of "list.show-detail": rt.showDetail(outcome)
    of "table.resize-column": rt.resizeEventLogColumn(arg, outcome)
    of "view.scroll-left", "view.scroll-right":
      # PLAT-70 Part I: the focused output or table pane's view.
      discard rt.runViewOperation(name, outcome)
    of "find.cancel":
      # PLAT-70 Part C: **Find: Cancel and Return**.
      if rt.app.find.open: rt.cancelFind(outcome)
      else: rt.note("find: there is no find to cancel")
    of ToggleWordWrapOperation:
      # **View: Toggle Word Wrap** (`omnibar_sources.wordWrapCommands`).
      rt.toggleWordWrap(outcome)
    of ToggleRenderWhitespaceOperation:
      # **View: Toggle Render Whitespace** (`omnibar_sources`).
      rt.note(rt.editorSettingsChanged([
        rt.app.editorSettings.applyEditorMenuAction(emaToggleRenderWhitespace)]))
    else: rt.note(operation.operation & " is not available in the terminal")
    outcome.repaint = true
    return
  # Test-Results-Pane.md §9.3: **Tests: Open Recordings in …** — the
  # project's `replay-open-in`, written by the host.
  let openIn = parseReplayOpenCommandTarget(action)
  if openIn.ok:
    outcome.requestClick(PaneClickRequest(kind: pcTestsOpenIn,
                                          text: $openIn.policy))
    outcome.repaint = true
    return
  # §9.3's palette pair: **Tests: Run** / **Tests: Run in Current Tab** on
  # the pane's selected test, recorded and opened by the host.
  let runIn = parseRunTestCommandTarget(action)
  if runIn.ok:
    let sel = rt.app.tests.selected
    let testId = if sel >= 0 and sel < rt.app.tests.rows.len:
                   rt.app.tests.rows[sel].testId
                 else: ""
    outcome.requestClick(PaneClickRequest(kind: pcTestsRunIn, path: testId,
                                          text: $runIn.policy))
    outcome.repaint = true
    return
  # Edit-Mode-Toolbar.md §9.4: **Project: Run** / **Project: Run in Current
  # Tab** — the modified buffers written first (EMT-D17), then the project's
  # program recorded and opened by the host.
  let runProgram = parseRunProgramCommandTarget(action)
  if runProgram.ok:
    let unsaved = rt.writeBuffersForRun()
    if unsaved.len > 0:
      rt.note(unsaved)
    else:
      outcome.requestClick(PaneClickRequest(kind: pcRunProgramIn,
                                            text: $runProgram.policy))
    outcome.repaint = true
    return
  # PLAT-68: the palette's base-keymap commands
  # (`keymap_selection.baseKeymapCommandTargets`).
  let base = parseBaseKeymapCommand(action)
  if base.ok:
    rt.chooseKeymap($base.model)
    outcome.repaint = true
    return
  # THE SAME TABLE THE MENU WAS ENABLED FROM (`menuRouteOf`), read again for
  # now: a command the omnibar listed, or an item chosen after the state
  # moved, is refused with the reason the menu would show it disabled with.
  let route = rt.menuRouteOf(action)
  outcome.repaint = true
  if route.reason.len > 0:
    let at = rt.app.menu.pathOfAction(action)
    let label = if at.len > 0: rt.app.menu.itemAt(at).label else: action
    rt.note(label & ": " & route.reason)
    outcome.detail = rt.app.notification
    return
  case route.kind
  of mrKey:
    rt.performAction(route.key, outcome)
  of mrStop:
    rt.stopDebugging(outcome)
  of mrPoint:
    rt.runPointMenuItem(route.point, action, outcome)
  of mrPane:
    rt.showPane(route.pane, outcome)
  of mrPromptLine:
    rt.runPromptLine(route.line, outcome)
    if outcome.action != kaNone:
      discard rt.applyLocalAction(outcome.action, outcome)
    outcome.repaint = true
  of mrFindInFiles:
    rt.openFindInFiles(outcome)
  of mrOmnibar:
    rt.openOmnibar(route.line)
  of mrNewTab:
    rt.addTab(outcome)
  of mrWelcomeOption:
    rt.openWelcomeOption(route.option, route.newTab, outcome)
  of mrBuffer:
    rt.runBufferOp(route.buffer, outcome)
  of mrWordWrap:
    rt.toggleWordWrap(outcome)
  of mrAbout:
    let notices =
      if rt.aboutNotices.isNil:
        Notices(problem: "the license notices were not handed to the terminal")
      else: rt.aboutNotices()
    rt.showContent(AboutTitle, aboutText(aboutModel(afTerminal, notices)),
                   outcome = outcome)
  of mrExtensions:
    if rt.extensionsVM.isNil:
      rt.extensionsVM = createExtensionsPageVM()
    rt.extensionsVM.openExtensionsPage()
    outcome.repaint = true
  of mrEditorSetting:
    let (_, which) = parseEditorMenuAction(route.line)
    let o = rt.app.editorSettings.applyEditorMenuAction(which)
    rt.note(rt.editorSettingsChanged([o]))
    outcome.repaint = true
  of mrNone:
    # Unreachable: `menuRouteOf` gives `mrNone` a reason.
    rt.note(action & " is not available in the terminal")

proc acceptOmnibar(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `Enter` in the omnibar: act on the chosen entry. A tick and a symbol go
  ## to that point in time (`:goto`), a command runs its menu item, a file is
  ## selected in the Files pane (the debugger's source pane shows where the
  ## recording is; in Edit mode it is opened).
  ##
  ## A `:` QUERY IS A COMMAND LINE FIRST ("run a :command", the omnibar's own
  ## placeholder): under CUA and Emacs the palette is how the command line is
  ## reached (CodeTracer-TUI.md §4 — `Ctrl+Shift+P` / `F1`), so `:w`, `:q`,
  ## `:keymap` and `:break 12` run as typed. Only a line whose verb is no
  ## command takes the chosen palette entry, which is what fuzzy-picks one.
  let (mode, needle) = classifyOmnibarQuery(rt.app.omnibar.query)
  # PLAT-54: `/ai <text>` is the agent query — the desktop's: the omnibar
  # closes, Agent Activity is shown and the prompt goes to the agent.
  if mode == omAgent:
    rt.app.omnibar.close()
    if needle.len == 0:
      rt.showPane(paneAgentActivity, outcome)
      rt.note("type a prompt for the agent after /ai")
    else:
      rt.runAgentPrompt(needle, outcome)
    return
  # PLAT-54 (§2.2.7): `:attach …` / `:attach-recording …` — the prompt's
  # "add context" items: the chosen file, folder or recording is attached to
  # the agent's next prompt.
  if mode in {omAttach, omAttachRecording}:
    let (ok, entry) = rt.app.omnibar.accept()
    outcome.repaint = true
    if not ok:
      rt.note("nothing matches: type the path to attach")
      return
    rt.attachAgentContext(entry.target, outcome)
    return
  # PLAT-57: `:grep <text>` is Find in Files (§5.1): the omnibar closes and
  # the search runs into the pane; `:grep` alone keeps the field open.
  if mode == omProgram:
    if needle.len == 0:
      rt.openFindInFiles(outcome)
    else:
      rt.app.omnibar.close()
      rt.runFindInFiles(needle, outcome)
    return
  # Build-Output-Pane.md §3.11, §3.12: the task picker (`:build: …`) — the
  # chosen task or command, or (nothing chosen) the line as typed, so an
  # unknown task is named rather than silently ignored.
  if mode == omBuildTask:
    let c = rt.buildTaskConfig()
    let (ok, entry) = rt.app.omnibar.accept()
    rt.app.omnibar.close()
    outcome.repaint = true
    rt.note(if ok: runBuildChoice(rt.buildTaskHost, c, entry)
            else: runBuildVerb(rt.buildTaskHost, c,
                               parseBuildVerb(":build: " & needle)))
    return
  if mode == omCommand and
     rt.runCommandLine(":" & needle, outcome,
                       unknownFallsThrough = true):
    rt.app.omnibar.close()
    outcome.repaint = true
    return
  let (ok, entry) = rt.app.omnibar.accept()
  outcome.repaint = true
  if not ok:
    rt.note("nothing matches")
    return
  case entry.kind
  of omTick, omSymbol:
    if entry.target.len == 0:
      rt.note(entry.label & " has no tick to go to")
      return
    rt.runPromptLine(":goto " & entry.target, outcome)
  of omCommand:
    rt.runMenuAction(entry.target, outcome)
  of omFile:
    if rt.app.modes.product == pmEdit:
      rt.runPromptLine(":e " & entry.target, outcome)
    else:
      rt.app.fileTree.openPath = entry.target
      rt.note("file " & entry.target)
  of omRecording:
    # PLAT-49 part B: open it in a new session tab — the host's to do.
    if rt.app.recordingOpener.isNil:
      rt.note("this terminal cannot open another recording")
    else:
      let why = rt.app.recordingOpener(entry.target)
      if why.len > 0:
        rt.note(why)
  else:
    rt.note(entry.label)

proc sayRefusal(rt: TuiRuntime; chosen: MenuItem) =
  ## A DISABLED item was chosen: it does nothing (the menu stays open), and
  ## the status line says why — `"<label>: <reason>"` (EMT-D14: a disabled
  ## state carries a reason, and a choice that does nothing says so rather
  ## than nothing). Silent for a folder, which opened.
  let refusal = refusalOf(chosen)
  if refusal.len > 0:
    rt.note(refusal)

proc handleMenuKey(rt: TuiRuntime; token: string; nowMs: int64;
                   outcome: var RuntimeOutcome) =
  ## Every key while the menu is open belongs to it. The menu is the
  ## desktop's cascade (PLAT-49): `Up`/`Down` move within the open level,
  ## `Right` (or `Enter`) on a folder opens its submenu beside it, `Left`
  ## backs out of a submenu, `Esc` backs out and closes at the first level.
  let vm = rt.app.menu
  let name = rt.keyOf(token)
  outcome.repaint = true
  # The keymap's own menu keys keep their meaning inside it: another
  # mnemonic switches folder, `` Alt+` `` / `F10` close it.
  let res = rt.probeKey(name)
  if res.kind == erOperation and res.operation in MenuOperations:
    rt.runMenuOperation(res.operation, res.argument)
    return
  if rt.overlayTakes(name, MenuTable, nowMs, outcome):
    discard
  elif isTextKey(name):
    vm.typeToSelect(keyCharacter(name), nowMs)
  else:
    outcome.repaint = false
  if not vm.isOpen:
    rt.note(if outcome.detail.len > 0: outcome.detail else: rt.app.notification)

proc cycleReveal(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `Ctrl+o`: reveal the first docked pane, then the next; after the last,
  ## hide. The strips' key.
  outcome.repaint = true
  if not rt.layoutBindingEnabled():
    rt.note("no pane is docked")
    return
  let b = rt.app.layoutBinding
  let docked = b.layout.docked
  if docked.len == 0:
    rt.note("no pane is docked")
    return
  var next = 0
  if b.interaction.kind == ikRevealingDock:
    for i, d in docked:
      if sameSlot(d.paneRefOf, b.interaction.revealRef):
        next = i + 1
  if next >= docked.len:
    discard b.cancelGesture()
    rt.note("hid the auto-hide pane")
    return
  rt.note(b.beginRevealDock(docked[next].paneRefOf).message)

proc applyAutoHideReply(rt: TuiRuntime; reply: AutoHideReply): bool =
  ## Carry out what the hover machine said: open the preview overlay (the
  ## binding's `ikRevealingDock`) or close it. True when the screen changed.
  let b = rt.app.layoutBinding
  case reply.cue
  of ahcNone: false
  of ahcPreview:
    if b.interaction.kind in {ikDraggingTab, ikResizingSplit}:
      return false
    b.beginRevealDock(reply.paneRef).status == lasPending
  of ahcDismiss:
    if b.interaction.kind == ikRevealingDock and
       sameSlot(b.interaction.revealRef, reply.paneRef):
      b.interaction = b.interaction.cancel()
      return true
    false

proc autoHidePointer(rt: TuiRuntime; event: MouseEvent; nowMs: int64;
                     outcome: var RuntimeOutcome) =
  ## PLAT-49 part B (finding 9): the pointer over the screen, for the
  ## auto-hide labels — the desktop's hover: after a moment over a label its
  ## pane is previewed as an overlay; leaving the label and the overlay closes
  ## the preview a moment later (`auto_hide_hover`).
  let b = rt.app.layoutBinding
  let geom = rt.layoutGeometry()
  var label = none(PaneRef)
  var open = false
  let strip = geom.stripIndexAt(event.row, event.col)
  if strip >= 0:
    let slot = geom.strips[strip].slotAt(event.row, event.col)
    if slot >= 0:
      # The label's pane in its own namespace: an extension's docked pane is
      # previewed by the same rest-and-leave rule as a built-in one.
      let s = geom.strips[strip].slots[slot]
      let pane = if s.contributed.len > 0: contributedRef(s.contributed)
                 else: builtinRef(s.pane)
      label = some(pane)
      let at = b.layout.dockedIndex(pane)
      open = at >= 0 and b.layout.docked[at].open
  let inOverlay = b.interaction.kind == ikRevealingDock and
                  geom.reveal.contains(event.row, event.col)
  if rt.applyAutoHideReply(rt.autoHide.pointerAt(label, inOverlay, open,
                                                 nowMs)):
    outcome.repaint = true

proc tickAutoHide*(rt: TuiRuntime; nowMs: int64): bool =
  ## The loop's clock for the auto-hide hover (a preview due, a dismissal
  ## due). True when the screen changed and must be painted.
  if not rt.layoutBindingEnabled():
    return false
  rt.applyAutoHideReply(rt.autoHide.tick(nowMs))

proc autoHideDueMs*(rt: TuiRuntime): int64 =
  ## When `tickAutoHide` next has something to do, -1 for never.
  rt.autoHide.nextDueMs


proc pressEditCommand(rt: TuiRuntime; c: EditCommandView;
                      outcome: var RuntimeOutcome) =
  ## A press on one of Edit mode's toolbar buttons, as the desktop's
  ## (`desktop_edit_toolbar.desktopEditToolbarInvoke`): every modified
  ## buffer is written first (EMT-D17); Build runs its command line in the
  ## project folder, its output in the Build pane; Run is **Project: Run** —
  ## the project's program recorded and opened in a new tab. A disabled
  ## button says why it is off.
  outcome.repaint = true
  if not c.enabled:
    rt.note(c.label & ": " & c.title)
    return
  let unsaved = rt.writeBuffersForRun()
  if unsaved.len > 0:
    rt.note(unsaved)
    return
  case c.id
  of "run-image":
    outcome.requestClick(PaneClickRequest(kind: pcRunProgramIn,
                                          text: $topNewTab))
  of "build-image":
    if c.commandLine.len == 0:
      rt.note(c.label & ": " & c.title)
      return
    let host = rt.buildTaskHost()
    let why = host.start(c.commandLine, host.projectDir, c.label, "")
    rt.note(if why.len > 0: c.label & ": " & why
            else: "building: " & c.commandLine)
  else:
    rt.note(c.label & " is not available in the terminal")

proc routeTopBarMouse(rt: TuiRuntime; event: MouseEvent;
                      outcome: var RuntimeOutcome): bool =
  ## PLAT-48: a mouse report the top bar, an open menu or an open omnibar
  ## takes. Answers whether it was taken (the layout binding never sees it).
  ##
  ##   * the pointer passing over the row (no button, `?1003`): the control
  ##     under it shows its tooltip and key on the status line;
  ##   * with the menu open, a press in a dropdown clicks the item (a folder
  ##     opens, an item runs); a press outside the menu closes it;
  ##   * with the omnibar open, a press on a result chooses it; outside, it
  ##     closes;
  ##   * a press on the row: `≡` / a folder title opens the menu, a control
  ##     runs its action, the omnibar opens, a tab is activated.
  let vm = rt.app.menu
  if event.kind == mekRelease:
    if rt.topBarPressConsumed:
      rt.topBarPressConsumed = false
      return true
    return false
  if event.kind == mekMotion and event.button == mbLeft:
    # A drag: the binding's. Decided BEFORE the frame is built (PLAT-51): a
    # live divider drag reports every motion, and a whole screen per report
    # just to answer "not mine" doubled the cost of each reflowed frame.
    return false
  let screen = shellScreenOf(rt)
  let lay = screen.topBarLayout
  if event.kind == mekMotion:
    if event.button == mbLeft:
      return false   # a drag: the binding's
    # Hover: the row's controls, and the open menu's items.
    var hovered = -1
    var hoveredTab = -1
    var hoveredStop = false
    var hoveredExtra = TopBarHitKind.thNone
    var hoveredAdd = false
    var hoveredInbox = 0
    # The screen-reader mode (Terminal-Adaptation §9.4 SR-D4): no hover
    # speaks — a pointer crossing the top bar leaves the status line alone.
    if event.row <= lay.barRow and not rt.caps.screenReader:
      let hit = lay.topBarHitAt(event.col, row = event.row)
      if hit.kind == thControl:
        hovered = hit.index
      elif hit.kind == thStop:
        hoveredStop = true
      elif hit.kind in {thHistoryBack, thHistoryForward, thResetOperation,
                        thRunTests}:
        hoveredExtra = hit.kind
      elif hit.kind == thTab:
        hoveredTab = hit.index
      elif hit.kind == thTabAdd:
        hoveredAdd = true
      elif hit.kind in {thInboxBell, thInboxPrev, thInboxNext}:
        hoveredInbox = ord(hit.kind) - ord(thInboxBell) + 1
    # CTF-M7 4b: the inbox group's tooltips (the bell's, Previous's, Next's)
    # under the part while hovered, and said on the status line.
    if hoveredInbox != rt.app.hoveredInbox:
      rt.app.hoveredInbox = hoveredInbox
      if hoveredInbox > 0:
        let g = rt.app.agentHarborInbox
        rt.note(case hoveredInbox
                of 1: g.bellTitle
                of 2: g.prevTitle
                else: g.nextTitle)
      outcome.repaint = true
    # PLAT-49 part B: a session tab's tooltip (its title; with an agent in
    # the session, the task, its state and progress) under it while hovered;
    # the "+"'s ("New tab") under it.
    if hoveredTab != rt.app.hoveredTab:
      rt.app.hoveredTab = hoveredTab
      outcome.repaint = true
    if hoveredAdd != rt.app.hoveredTabAdd:
      rt.app.hoveredTabAdd = hoveredAdd
      outcome.repaint = true
    if vm.isOpen:
      let (inside, path) = menuHitAt(screen.menuDropdowns, event.row,
                                     event.col)
      if inside and path.len > 0:
        let before = vm.revision
        vm.hoverPath(path)
        if vm.revision != before:
          outcome.repaint = true
    if hoveredStop != rt.app.hoveredStop:
      # M76: Stop's tooltip — the desktop's words and the chord that runs
      # `debugger.stop` here (CUA's `Shift+F5`), as a transport's is.
      rt.app.hoveredStop = hoveredStop
      if hoveredStop:
        rt.app.hoveredTooltip = tooltipText(StopControl.label,
          rt.router.chordFor("debugger.stop", rt.sessionFacts, rt.scopePath,
                             rt.navMode, ""))
        rt.note(rt.app.hoveredTooltip)
      elif hovered < 0:
        rt.app.hoveredTooltip = ""
      outcome.repaint = true
    if hoveredExtra != rt.app.hoveredExtra:
      rt.app.hoveredExtra = hoveredExtra
      if hoveredExtra != TopBarHitKind.thNone:
        let part =
          case hoveredExtra
          of thHistoryBack: tpHistoryBack
          of thHistoryForward: tpHistoryForward
          of thResetOperation: tpResetOperation
          else: tpRunTests
        rt.app.hoveredTooltip = extraControlOf(part).label
        rt.note(rt.app.hoveredTooltip)
      elif not hoveredStop and hovered < 0:
        rt.app.hoveredTooltip = ""
      outcome.repaint = true
    if hovered != rt.app.hoveredControl:
      rt.app.hoveredControl = hovered
      # PLAT-49: the tooltip is the ViewModel's (`transportTooltip`: label
      # and key), drawn as a label under the control and said on the status
      # line.
      if hovered >= 0:
        let c = TransportControls[hovered]
        rt.app.hoveredTooltip = transportTooltip(
          c.id, rt.chordOf(transportKeyAction(c.id)))
        rt.note(rt.app.hoveredTooltip)
      elif not hoveredStop and hoveredExtra == TopBarHitKind.thNone:
        rt.app.hoveredTooltip = ""
      outcome.repaint = true
    return true
  if event.kind != mekPress or event.button != mbLeft:
    return vm.isOpen or rt.app.omnibar.isOpen or event.row <= lay.barRow
  # A left press.
  if vm.isOpen:
    let (inside, path) = menuHitAt(screen.menuDropdowns, event.row, event.col)
    if inside:
      rt.topBarPressConsumed = true
      outcome.repaint = true
      if path.len > 0:
        let chosen = vm.itemAt(path)
        let act = vm.clickPath(path)
        if act.ran:
          rt.runMenuAction(act.action, outcome)
        else:
          rt.sayRefusal(chosen)
      return true
    if event.row > lay.barRow:
      vm.close()
      rt.topBarPressConsumed = true
      outcome.repaint = true
      return true
  if rt.app.omnibar.isOpen:
    let (inside, index) = rt.omnibarHit(screen, event)
    if inside:
      rt.topBarPressConsumed = true
      outcome.repaint = true
      if index >= 0:
        rt.app.omnibar.select(index)
        rt.acceptOmnibar(outcome)
      return true
    if event.row != lay.barRow or lay.topBarHitAt(event.col).kind != thOmnibar:
      rt.app.omnibar.close()
      if event.row > lay.barRow:
        rt.topBarPressConsumed = true
        outcome.repaint = true
        return true
  if event.row > lay.barRow:
    return false
  rt.topBarPressConsumed = true
  outcome.repaint = true
  let hit = lay.topBarHitAt(event.col, rt.app.shell.stripTabsOf(
    rt.app.welcomeTabs, rt.app.editorTabTitle), row = event.row)
  # Each element of the bar is pressed through the router (Input-Routing §5.1):
  # a pointer row for the press decides first (a user's `keybindings.json`, the
  # base's session-tab row), else the element's own operation runs by name.
  # The procedures are the operation tables' (`elements`).
  template press(kind: ElementKind; operation: string; at = -1) =
    discard rt.pressElement(event, PaneKind.low, kind, operation,
                            ContextTarget(index: int64(at)), outcome,
                            scope = TopBarScope)
  case hit.kind
  of thMenuButton:
    press(ekButton, "menu.toggle")
  of thHistoryBack:
    if rt.app.controls.isNil or not rt.app.controls.canGoBack.val:
      rt.note("History back is not available here")
    else:
      rt.app.controls.invokeToolbarAction("history-back")
      rt.note("History back")
  of thHistoryForward:
    if rt.app.controls.isNil or not rt.app.controls.canGoForward.val:
      rt.note("History forward is not available here")
    else:
      rt.app.controls.invokeToolbarAction("history-forward")
      rt.note("History forward")
  of thResetOperation:
    if not rt.app.hasDebugSession or rt.app.controls.isNil:
      rt.note("Reset operation is not available here")
    else:
      rt.app.controls.invokeToolbarAction("reset-operation")
      rt.note("Reset operation")
  of thRunTests:
    if not rt.app.hasDebugSession or rt.app.controls.isNil or
       rt.app.controls.runTestsPending.val:
      rt.note("Run tests is not available here")
    else:
      rt.app.controls.invokeToolbarAction("run-tests")
      rt.note("Run tests")
  of thControl:
    # A toolbar button carries its operation (Input-Routing §5.1): the action
    # it names, by the one table.
    let c = TransportControls[hit.index]
    let enabled = hit.index < rt.app.controlsEnabledOf().len and
                  rt.app.controlsEnabledOf()[hit.index]
    if not enabled:
      rt.note(c.label & " is not available here")
    else:
      let (name, arg) = splitOperation(operationOfClientAction(c.clientAction))
      rt.runOperation(EditingResolution(kind: erOperation, operation: name,
                                        argument: arg), 0, outcome)
  of thEditCommand:
    let cmds = rt.app.editCommandsOf()
    if hit.index >= 0 and hit.index < cmds.len:
      rt.pressEditCommand(cmds[hit.index], outcome)
  of thOmnibar:
    press(ekInput, "palette.open-commands")
  of thStop:
    press(ekButton, "debugger.stop")
  of thTab:
    # CTF-M3 4e: where the chip gave way to the active tab (the fit's rule
    # 6), the active tab is where the `+N` menu opens from.
    if lay.menuFromActive and hit.index == lay.activeTab:
      rt.toggleOverflowMenu(lay, outcome)
    else:
      press(ekTab, "session-tabs.activate", hit.index)
  of thTabClose:
    press(ekButton, "session-tabs.close-tab", hit.index)
  of thTabAdd:
    press(ekButton, "session-tabs.new")
  of thAgentHarbor:
    press(ekButton, "agent-harbor.sessions")
  of thInboxPrev:
    press(ekButton, "inbox.previous")
  of thInboxNext:
    press(ekButton, "inbox.next")
  of thInboxBell:
    press(ekButton, "agent-harbor.inbox")
  of thTabMore:
    # CTF-M3 4e: the chip opens the `+N` menu, or closes it.
    rt.toggleOverflowMenu(lay, outcome)
  of thNone:
    discard
  true

# ---------------------------------------------------------------------------
# PLAT-68 — KEYS THROUGH THE ROUTER (Base-Keymaps-And-Layer-Stack.md §6)
#
# The terminal's half of the front-end contract: its SCOPE PATH (read off the
# focus tree, `motions.scopePathOf`: a node per pane and per overlay), the
# ViewModels' FACTS for `contextKeysOf`, and the DISPATCH of what the shared
# router resolved. What a key MEANS is the router's; nothing below has a
# `case` over key names.
# ---------------------------------------------------------------------------

proc navMode(rt: TuiRuntime): NavigationMode =
  ## The navigation mode the derived layers read (§5.5): an open prompt's —
  ## the command line's or the search field's, decided by what is OPEN, the
  ## fact the scope path is built from too, so the two cannot disagree —
  ## else the modal machine's.
  if rt.prompt.open:
    return if rt.prompt.kind == pkCommand: nmCommand else: nmSearch
  case rt.modal.mode
  of mmNormal, mmCommand: nmNormal
  of mmSearch:
    # PLAT-70 Part C: a COMMITTED search (`/foo Enter`) is §4.2's SEARCH
    # mode, browsing — `n` / `N` walk the matches until `Escape` returns to
    # NORMAL (where `n` steps). Before Part C nothing committed a search, so
    # the phase was never reached with a pattern to walk.
    if rt.modal.phase == spBrowsing and rt.router.base.isModal: nmSearch
    else: nmNormal
  of mmInspect: nmInspect

proc syncCaretFrom(rt: TuiRuntime; buf: EditBuffer) =
  ## The read-only editor's displayed caret IS its document's (PLAT-51's
  ## caret, now the head of a real selection).
  if buf.isNil: return
  rt.app.caret = (buf.path, buf.caretLine, buf.caretColumn + 1)

proc debugBuffer*(rt: TuiRuntime): EditBuffer =
  ## THE DEBUG-MODE EDITOR'S DOCUMENT: the file the source pane shows, opened
  ## from the recording (`EditServices.readSource`) as an `EditingDocument`
  ## with PLAT-33's read-only filter — so selection, the caret, copy and find
  ## act on a real document, edits are refused, and `editor.toggle-read-only`
  ## (`Ctrl+E`, the desktop's) makes the same document writable. Nil when
  ## there is no recording file to open.
  if rt.app.modes.product == pmEdit or rt.app.source.path.len == 0:
    return nil
  let path = rt.app.source.path
  if rt.app.editSession.isNil:
    rt.app.editSession = rt.newEditSessionHere(rt.keymapModel)
  let at = rt.app.editSession.indexOfPath(path)
  if at >= 0:
    return rt.app.editSession.buffers[at]
  if rt.editServices.readSource.isNil:
    return nil
  let read = rt.editServices.readSource(path)
  if not read.ok:
    return nil
  let keep = rt.app.editSession.active
  discard rt.app.editSession.openFile(path, read.text,
                                      max(1, rt.sourcePaneRows()))
  result = rt.app.editSession.buffers[^1]
  if keep >= 0: rt.app.editSession.active = keep
  result.doc.setReadOnly(true)
  # The caret starts where the user placed it, else on the execution line —
  # where Monaco's cursor is when a replay stops.
  let line = if rt.app.caret.line > 0 and rt.app.caret.path == path:
               rt.app.caret.line
             else: max(1, rt.app.source.executionLine)
  let column = if rt.app.caret.line > 0 and rt.app.caret.path == path:
                 rt.app.caret.column
               else: 1
  result.moveCaretTo(line - 1, column - 1)

proc editorBuffer(rt: TuiRuntime): EditBuffer =
  ## The document behind the `editor` pane: Edit mode's active buffer, or
  ## Debug mode's document of the shown file.
  if rt.app.modes.product == pmEdit:
    if rt.app.editSession.isNil: nil else: rt.app.editSession.activeBuffer()
  else: rt.debugBuffer()

proc editorCaretLine(rt: TuiRuntime): int =
  ## The line the editor's caret is on — the line the desktop's Debug-menu
  ## point items act at (Monaco's cursor, `pointsOperationsSetup`) and
  ## `editor.toggle-tracepoint`'s line: the document's caret, else the last
  ## caret placed, else the execution line.
  let buf = rt.editorBuffer()
  result = if not buf.isNil: buf.caretLine
           elif rt.app.caret.line > 0: rt.app.caret.line
           else: rt.app.source.executionLine
  result = max(1, result)

proc stopDebugging(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## M76 (codetracer#843): *Stop* — the Debug menu's item and the keymap's
  ## `debugger.stop` (CUA's `Shift+F5`). Debugger-Controls.md § "Ending a
  ## session from inside it": the workspace returns to Edit mode, the replay
  ## backend for the session is terminated, and the tab survives as an edit
  ## tab. The mode switch is this layer's and is made here, through the same
  ## transition `Ctrl+F5` makes (Mode-Transitions.md §1: Debug → Edit "cannot
  ## fail"); ending the backend is the host's, so the outcome asks for it
  ## (`stopsSession`) and `tui_session.stop` performs it.
  ##
  ## With no session behind the runtime — `ct edit`, or a second Stop — there
  ## is nothing to end, and the status line says so: not an error, the
  ## desktop's `stopAlreadyInEditMode`.
  outcome.repaint = true
  if not rt.hasDebugSession:
    rt.note(NoDebugSessionReason)
    outcome.detail = rt.app.notification
    return
  rt.setProductMode(pmEdit, outcome)
  outcome.stopsSession = true
  rt.note("stopping the debugging session")
  outcome.detail = rt.app.notification

proc runPointMenuItem(rt: TuiRuntime; op: PointMenuOp; action: string;
                      outcome: var RuntimeOutcome) =
  ## M76 (codetracer#843): a Debug-menu breakpoint or tracepoint item. The
  ## ones that name one point act at the editor caret's line in the file the
  ## editor shows — the desktop's semantics. "Add a Tracepoint" opens this
  ## terminal's tracepoint editor there (the command line, `:tracepoint `
  ## typed, as K13's "Add tracepoint" does); every other item is the host's,
  ## over the session (`PaneClickRequest(kind: pcPointMenu)` →
  ## `session_driver.performPointMenuOp`). Reached only through
  ## `menuRouteOf`, whose `pointMenuReason` refused it first when there is no
  ## replay, the workspace is in Edit mode or the editor shows no file of it.
  outcome.repaint = true
  let path = rt.app.source.path
  let line = rt.editorCaretLine()
  if op == pmoAddTracepoint:
    rt.openTracepointEditorAt(path, line)
    return
  outcome.requestClick(PaneClickRequest(kind: pcPointMenu, path: path,
                                        line: line, text: action))

proc editorFocused(rt: TuiRuntime): bool =
  let (had, focused) = rt.focus.focusedPane()
  had and focused == paneEditor

proc sessionFacts*(rt: TuiRuntime): SessionFacts =
  ## The ViewModels' facts `contextKeysOf` derives the context keys from —
  ## each the owning model's own answer (`editorFactsOf` of the document, the
  ## overlays' `open`), never a key spelled here.
  let buf = if rt.editorFocused: rt.editorBuffer() else: nil
  let editor =
    if not buf.isNil: editorFactsOf(buf.doc.state, rt.tabMovesFocus)
    elif rt.app.modes.product == pmDebug: sourceViewFacts()
    else: EditorFacts()
  let drag = rt.layoutBindingEnabled() and
             rt.app.layoutBinding.interaction.kind in {ikDraggingTab,
                                                       ikResizingSplit,
                                                       ikRevealingDock}
  SessionFacts(product: rt.app.modes.product,
               replayLoaded: rt.app.traceName.len > 0,
               editor: editor,
               findWidgetVisible: rt.prompt.open and rt.prompt.kind != pkCommand,
               paletteVisible: rt.app.omnibar.isOpen,
               contextMenuVisible: rt.app.contextMenu.open,
               dragActive: drag)

proc editorElementId(rt: TuiRuntime): string =
  ## The editor element the `editor` pane holds — always one: in Debug mode
  ## it is the read-only source view even when no document could be opened
  ## for it (no recording yet, an unreadable file), so the read-only editor's
  ## keys (§4's letters, `:`) are its keys there too.
  let buf = rt.editorBuffer()
  let path = if not buf.isNil: buf.path else: rt.app.source.path
  "editor:" & path

proc shownAgentSession(rt: TuiRuntime): string =
  ## CTF-M3: the Agent Harbor session whose tab is shown ("" when the shown
  ## tab is not a session's).
  let w = rt.app.welcomeTabs
  if w.welcomeShown and w.shownTab.kind == wtkAgentSession:
    w.shownTab.agentSessionId
  else: ""

proc agentFieldPath(rt: TuiRuntime): tuple[scope, input: string] =
  ## CTF-M13: the shown Agent Harbor session's focused field (its
  ## composer's, or its held card's answer field) as the focus path names
  ## it: its pane scope and its input; ("", "") for none.
  let session = rt.shownAgentSession
  if session.len == 0 or rt.app.agentHarbor.fieldPath.isNil: ("", "")
  else: rt.app.agentHarbor.fieldPath(session)

proc agentFieldInput(rt: TuiRuntime): string =
  ## CTF-M13: the input name of the shown session's focused field, "" for
  ## none.
  rt.agentFieldPath.input

proc scopePath*(rt: TuiRuntime): ScopePath =
  ## **THE TERMINAL'S SCOPE PATH**: window, session tab and focused pane
  ## from the focus tree, then what holds the focus inside — the editor and
  ## an open find widget's field, or a window-owned overlay (the palette,
  ## the command line, a context menu).
  rt.focus.dropInner()
  if rt.app.omnibar.isOpen:
    return rt.focus.scopePathOf([element(ekOverlay, "palette"),
                                 paletteFieldOf(rt.app.omnibar.query)],
                                atWindow = true)
  if rt.app.contextMenu.open:
    return rt.focus.scopePathOf([element(ekOverlay, "context-menu")],
                                atWindow = true)
  if rt.prompt.open and rt.prompt.kind == pkCommand:
    return rt.focus.scopePathOf([element(ekOverlay, "command-line"),
                                 element(ekInput, "prompt")],
                                atWindow = true)
  # CTF-M3: an Agent Harbor session's tab covers the panes, and its activity
  # takes the keys (the `sessionActivity` table), the window's after it.
  if rt.shownAgentSession.len > 0 and not rt.prompt.open:
    # CTF-M13: while one of the tab's fields has the focus, it is an input on
    # the path (the composer's, or the held card's answer field on the
    # inbox page's scope), as the command line's field is.
    let field = rt.agentFieldPath()
    if field.input.len > 0:
      return rt.focus.scopePathOf([element(ekPane, field.scope),
                                   element(ekInput, field.input)],
                                  atWindow = true)
    let scope = if rt.app.agentHarbor.activityScope.isNil: SessionActivityScope
                else: rt.app.agentHarbor.activityScope(rt.shownAgentSession)
    return rt.focus.scopePathOf([element(ekPane, scope)],
                                atWindow = true)
  # PLAT-55: a docked Problems pane a press gave the keys (`dockKeys`) is the
  # scope the keys resolve in — a list pane, so the shared list table.
  if rt.hasDockKeys and rt.dockKeys == paneProblems and not rt.prompt.open and
     rt.paneAreaOf(paneProblems).width > 0:
    return rt.focus.scopePathOf([element(ekPane, $paneProblems)],
                                atWindow = true)
  var inner: seq[ScopeElement] = @[]
  var focusOwner = "window"
  if rt.editorFocused:
    let id = rt.editorElementId()
    if id.len > 0:
      inner.add element(ekEditor, id)
      focusOwner = id
  else:
    let (had, focused) = rt.focus.focusedPane()
    if had: focusOwner = $focused
  # §5.3 / §5.4: the find field is ITS OWNER'S — on the path while the focus
  # is on the element that opened it (the editor, or the pane `/` was typed
  # in), not on whatever pane the focus moved to while it stayed open. So
  # `Escape` in another pane is that pane's, and find stays open.
  let owner = rt.app.findOwner
  if rt.prompt.open and (owner.len == 0 or owner == "window" or
                         owner == focusOwner):
    inner.add element(ekOverlay, "find")
    inner.add element(ekInput, (if rt.app.find.open: rt.app.find.focusedInputId
                                else: "find-query"))
  rt.focus.scopePathOf(inner)

proc focusOwnerId(rt: TuiRuntime): string =
  ## The element a mode opened now is owned by: the editor when it has the
  ## focus, else the focused pane.
  if rt.editorFocused and rt.editorElementId().len > 0:
    return rt.editorElementId()
  let (had, focused) = rt.focus.focusedPane()
  if had: $focused else: "window"

proc syncOverlayLayers(rt: TuiRuntime) =
  ## THE PUSHED LAYERS MIRROR THE OVERLAYS (§5.3). An overlay is opened by an
  ## operation or by a click, and closed by one or by a click elsewhere; the
  ## layer its mode pushes follows it here, by token, so the stack is never
  ## a second, disagreeing record of which mode is open.
  proc want(rt: TuiRuntime; table, owner, label: string; open: bool) =
    let at = rt.router.stack.indexOfLayer(table, owner)
    if open and at < 0:
      discard rt.router.pushLayer(table, owner, label)
    elif not open and at >= 0:
      discard rt.router.popLayer(rt.router.stack.layers[at].token)
  # Popped newest-first, so a pop is always of the top.
  let promptCommand = rt.prompt.open and rt.prompt.kind == pkCommand
  let promptFind = rt.prompt.open and rt.prompt.kind != pkCommand
  if not rt.app.contextMenu.open:
    rt.want(ContextMenuTable, "window", "MENU", false)
  let gesture = rt.layoutBindingEnabled() and
                rt.app.layoutBinding.interaction.kind in {ikDraggingTab,
                                                          ikResizingSplit,
                                                          ikRevealingDock}
  if not gesture:
    rt.want(LayoutGestureTable, "window", "", false)
  # Layout-Gestures §5.3: the resize sub-mode's layer above the mode's.
  if rt.arrange.state != asResizing:
    rt.want(ArrangeResizeTable, "window", "RESIZE", false)
  if not rt.arrange.isOpen:
    rt.want(ArrangeTable, "window", "ARRANGE", false)
  if not rt.app.menu.isOpen:
    rt.want(MenuTable, "window", "", false)
  if not rt.app.content.open:
    rt.want(ContentViewTable, "window", "", false)
  if not rt.terminalInfo.open:
    rt.want(TerminalInfoTable, "window", "", false)
  if not rt.app.omnibar.isOpen:
    rt.want(PaletteTable, "window", "PALETTE", false)
  if not promptCommand:
    rt.want(CommandLineTable, "window", "COMMAND", false)
  if not promptFind:
    for l in rt.router.stack.layers:
      if l.table == FindTable:
        rt.want(FindTable, l.owner, "FIND", false)
        break
  if promptFind and rt.router.stack.indexOfLayer(FindTable, rt.app.findOwner) < 0:
    rt.want(FindTable, rt.app.findOwner, "FIND", true)
  rt.want(CommandLineTable, "window", "COMMAND", promptCommand)
  rt.want(PaletteTable, "window", "PALETTE", rt.app.omnibar.isOpen)
  rt.want(ContextMenuTable, "window", "MENU", rt.app.contextMenu.open)
  rt.want(MenuTable, "window", "", rt.app.menu.isOpen)
  rt.want(LayoutGestureTable, "window", "", gesture)
  rt.want(ArrangeTable, "window", "ARRANGE", rt.arrange.isOpen)
  rt.want(ArrangeResizeTable, "window", "RESIZE", rt.arrange.state == asResizing)
  rt.want(ContentViewTable, "window", "", rt.app.content.open)
  rt.want(TerminalInfoTable, "window", "", rt.terminalInfo.open)
  rt.syncVideoPlayerLayers()

proc pendingPrefixDueMs*(rt: TuiRuntime): int64 =
  ## When the pending chord prefix times out under this base (Vim and
  ## Kakoune: 1000 ms, §3.7), or -1 — so the loop wakes for it.
  rt.router.pendingDueMs

proc tickPendingPrefix*(rt: TuiRuntime; nowMs: int64): bool =
  ## PLAT-68 (§3.7): a prefix whose timeout passed ENDS THEN, on the clock —
  ## its `g…` leaves the status line at the timeout, not at the next key.
  ## Answers whether the frame changed.
  if rt.router.expirePending(nowMs):
    rt.note("")
    return true
  false

proc showShortcutReference(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## PLAT-68 (Base-Keymaps-And-Layer-Stack.md §5.4, §5.6): THE SHORTCUT
  ## REFERENCE for where the focus is — every live binding, layer by layer in
  ## the order a key is asked of them (an open pushed layer first), each base
  ## row marked with the user row that shadows it — over the body, scrolled
  ## like any text there. The lines are `keymap_router.referenceLines` of
  ## `shortcutReference`, the one function every front-end shows.
  rt.syncOverlayLayers()
  let path = rt.scopePath
  let lines = referenceLines(rt.router.shortcutReference(
    rt.sessionFacts, path, rt.navMode))
  rt.showContent("Keyboard shortcuts — " & ($rt.router.base).toUpperAscii &
                 " at " & $path, lines.join("\n"), outcome = outcome)

proc unmountGoneOwners(rt: TuiRuntime) =
  ## §5.4: a layer's lifetime is bounded by its owner. After the panes are
  ## re-derived, a layer whose owner is no longer on screen is popped, and
  ## its mode told: the find widget closes.
  var present = @["window"]
  for r in rt.focus.regions: present.add $r.pane
  let editorId = rt.editorElementId()
  if editorId.len > 0 and paneEditor in rt.focus.focusOrder:
    present.add editorId
  var gone: seq[string] = @[]
  for l in rt.router.stack.layers:
    if l.owner notin present and l.owner notin gone: gone.add l.owner
  for owner in gone:
    for popped in rt.router.unmountOwner(owner):
      if popped.table == FindTable and rt.prompt.open and
         rt.prompt.kind != pkCommand:
        discard rt.prompt.cancel()
        discard rt.modal.applyModalEvent(meCancel)
      if popped.table == FindTable:
        # PLAT-70 Part C: the session ends with its owner; the pattern
        # stays the document's (`EditorState.search`).
        rt.app.find = FindVM()

proc arrangeEvent*(rt: TuiRuntime; ev: ArrangeEvent) =
  ## One arrange-mode event: the mode's policy (`layout_arrange_mode`)
  ## decides; the resize session is squashed or reverted on the binding's
  ## history here, and the layers follow the mode (`syncOverlayLayers`).
  let bound = rt.layoutBindingEnabled()
  let mark = if bound: rt.app.layoutBinding.history.mark else: 0
  let s = rt.arrange.step(ev, mark)
  for e in s.effects:
    case e
    of efSquashSession:
      if bound: rt.app.layoutBinding.history.squashSince(s.sessionMark)
    of efRevertSession:
      if bound:
        rt.app.layoutBinding.history.revertTo(s.sessionMark)
        rt.rebuildFocus()
    of efPushArrange, efPopArrange, efPushResize, efPopResize:
      discard
  rt.syncOverlayLayers()

func nestedOpOfOperation*(operation: string): Option[(NestedOp, Direction)] =
  ## The nested-tiling op a directional gesture is, for `pass`: move, swap,
  ## grow and shrink towards a side.
  for (prefix, op) in [("layout.move-", noMove), ("layout.swap-", noSwap),
                       ("layout.grow-", noResizeGrow),
                       ("layout.shrink-", noResizeShrink)]:
    if operation.startsWith(prefix):
      case operation[prefix.len .. ^1]
      of "left": return some((op, dirLeft))
      of "right": return some((op, dirRight))
      of "up": return some((op, dirUp))
      of "down": return some((op, dirDown))
      else: discard
  none((NestedOp, Direction))

proc nestedSettings*(rt: TuiRuntime): GestureSettings =
  ## What the nested-tiling decisions need that the layout does not hold.
  GestureSettings(stepPercent: float(rt.resizeStepPercent),
                  dockShare: DefaultDockOpenSharePercent,
                  vocabulary: CodeTracerPanes,
                  preferred: rt.focusHistory.preferredOf(0))

proc performGesture*(rt: TuiRuntime; operation: string;
                     edgeFallback = false): bool =
  ## A tiling-gesture operation (Layout-Gestures §5.2) on the focused pane:
  ## the ViewModel's answer (`layout_gesture_ops.gestureFor`) performed
  ## through the layout binding. False when `operation` is not a gesture.
  let (had, focused) = rt.focus.focusedPane()
  if not had:
    rt.note("nothing is focused")
    return true
  if not rt.layoutBindingEnabled():
    case operation
    of "layout.zoom": rt.note(rt.toggleLayoutZoom(focused, zmRegion))
    of "layout.zoom-window": rt.note(rt.toggleLayoutZoom(focused, zmWindow))
    else: rt.note(operation & " needs the layout binding (--layout-binding)")
    return true
  let b = rt.app.layoutBinding
  # Nested-Tiling-Protocol §6.2: a directional gesture at the layout's edge
  # goes on in the window manager when one is connected.
  let nested = nestedOpOfOperation(operation)
  if nested.isSome and not rt.nestedPass.isNil and not edgeFallback:
    let s = rt.nestedSettings
    let edge = edgeQuery(b.layout, toPaneId(focused), nested.get[0],
                         nested.get[1], s.dockShare, s.stepPercent,
                         s.vocabulary, s.preferred)
    if edge.kind == eaAtEdge and rt.nestedPass(nested.get[0], nested.get[1]):
      rt.note(operation & " passed to the window manager")
      return true
  var ctx = initGestureContext(toPaneId(focused), rt.focusHistory.preferredOf(0))
  ctx.stepPercent = float(rt.resizeStepPercent)
  ctx.edgeFallback = edgeFallback
  let a = gestureFor(operation, b.layout, ctx)
  case a.kind
  of gaCommand:
    let act = b.dispatch(a.command.get)
    rt.rebuildFocus()
    if act.status == lasRefused:
      rt.note(act.message)
  of gaZoom:
    rt.note(rt.toggleLayoutZoom(focused, a.zoomMode))
  of gaFocus:
    let kind = paneKind(a.focus.get)
    if kind.isSome and rt.focus.focusPaneKind(kind.get):
      rt.noteFocus(kind.get)
  of gaNote:
    rt.note(a.note)
  of gaNotGesture:
    return false
  true

proc nestedDecisionOf*(rt: TuiRuntime; ev: NestedEvent): GestureDecision =
  ## Nested-Tiling-Protocol §6.2: the window manager's `gesture` for this
  ## terminal, decided on the bound layout with the focused pane — `at-edge`
  ## when there is no bound layout or no focused pane. The host answers it
  ## (`tui/host/nested_tiling_host`) and, when the answer went out in time,
  ## hands it back to `actOnNestedDecision`.
  let (had, focused) = rt.focus.focusedPane()
  if not had or not rt.layoutBindingEnabled():
    return GestureDecision(result: ntrAtEdge)
  decideGesture(rt.app.layoutBinding.layout, toPaneId(focused), ev.message,
                rt.nestedSettings)

proc actOnNestedDecision*(rt: TuiRuntime; decision: GestureDecision): bool =
  ## Acts on a `handled` decision answered in time: the focus moves to its
  ## target, or its command is dispatched on the bound layout. True when the
  ## layout or the focus changed.
  if not rt.layoutBindingEnabled():
    return false
  let b = rt.app.layoutBinding
  if decision.edge.target.isSome:
    let kind = paneKind(decision.edge.target.get)
    if kind.isSome and rt.focus.focusPaneKind(kind.get):
      rt.noteFocus(kind.get)
      return true
    return false
  if decision.edge.command.isSome:
    let act = b.dispatch(decision.edge.command.get)
    rt.rebuildFocus()
    if act.status == lasRefused:
      rt.note(act.message)
      return false
    return true
  false

proc enterFromNested*(rt: TuiRuntime; ev: NestedEvent): bool =
  ## Nested-Tiling-Protocol §6.2 `enter`: focus came in from the window
  ## manager; the pane on that side, at `along`, takes it.
  if not rt.layoutBindingEnabled():
    return false
  let target = enterTargetOf(rt.app.layoutBinding.layout, ev.message,
                             DefaultDockOpenSharePercent,
                             rt.focusHistory.preferredOf(0))
  if target.isNone:
    return false
  let kind = paneKind(target.get)
  if kind.isSome and rt.focus.focusPaneKind(kind.get):
    rt.noteFocus(kind.get)
    return true
  false

proc routeKey*(rt: TuiRuntime; name: string; nowMs: int64): EditingResolution =
  ## One canonical key through the shared router, for THIS terminal's scope
  ## path and facts. The router keeps the pending prefix.
  rt.syncOverlayLayers()
  # The PATH FIRST: building it re-hangs the focus tree for what is open
  # now (a closed overlay's nodes come down), and the facts read that tree.
  let path = rt.scopePath
  result = rt.router.route(rt.sessionFacts, path, rt.navMode, name, nowMs)
  # Layout-Gestures §5.3: a key the arrange mode's layers do not bind ends
  # the mode, and is the resolution it already is — the layers below.
  if rt.arrange.isOpen and result.kind != erPending and
     not result.layer.endsWith(":" & ArrangeTable) and
     not result.layer.endsWith(":" & ArrangeResizeTable):
    rt.arrangeEvent(aeUnboundKey)

proc probeKey*(rt: TuiRuntime; name: string): EditingResolution =
  ## What `name` WOULD resolve to now, with no effect on the router.
  rt.syncOverlayLayers()
  let path = rt.scopePath
  var probe = rt.router
  probe.route(rt.sessionFacts, path, rt.navMode, name, 0)

func readOnlyReasonOf(buf: EditBuffer): string =
  ## What a refused edit of `buf`'s read-only document says: a CI log is
  ## read-only for good; any other document until Ctrl+E.
  if buf.readOnly: VirtualDocumentReadOnlyReason
  else: "the editor is read-only — Ctrl+E makes it writable"

proc readOnlyKeyRefusal(rt: TuiRuntime; name: string; nowMs: int64): string =
  ## Why a key that nothing took did not edit the focused editor's read-only
  ## document, or "" when it would not have edited it anyway. The editing
  ## rows want `!editorReadOnly`, and a read-only editor is no text input
  ## (`contextKeysOf`), so a typed character, Backspace or Delete resolves
  ## to nothing there and is otherwise inert without a word. This asks what
  ## the same key would be with the document writable: the same router
  ## (copied, as `probeKey` does, so nothing moves), the same facts with
  ## only the editor's `readOnly` off. Then the document is asked whether
  ## that would change the text (`wouldEditIfWritable`).
  if not rt.editorFocused:
    return ""
  let buf = rt.editorBuffer()
  if buf.isNil or not buf.doc.isReadOnly:
    return ""
  var facts = rt.sessionFacts
  facts.editor.readOnly = false
  var probe = rt.router
  let res = probe.route(facts, rt.scopePath, rt.navMode, name, nowMs)
  if res.kind == erOperation and '.' in res.operation:
    return ""          # a catalogued operation: not the document's to refuse
  if not buf.doc.wouldEditIfWritable(res, nowMs):
    return ""
  readOnlyReasonOf(buf)

proc offerClipboardTo(rt: TuiRuntime; buf: EditBuffer) =
  ## Paste reads the INTERNAL clipboard (what this session copied, or what
  ## the terminal answered to an OSC 52 read): the core performs no I/O
  ## (Editing-Operations §5.2), so the host hands the text in first.
  if rt.app.pasteBuffer.len > 0:
    buf.doc.offerClipboard(rt.app.pasteBuffer)

proc holdPaste(rt: TuiRuntime; target: PasteTarget;
               res: EditingResolution): bool =
  ## Hold a paste while the terminal is asked for its clipboard (OSC 52,
  ## written with the next frame), unless it is known not to answer or a
  ## paste is already held. Answers whether it was held.
  if not rt.caps.clipboardRead or not rt.clipboardRead.asks or
     rt.clipboardRead.pending.active:
    return false
  rt.clipboardRead.pending = PendingPaste(active: true, target: target,
                                          resolution: res)
  rt.clipboardRead.requested = true
  true

proc runEditorOperation(rt: TuiRuntime; buf: EditBuffer;
                        res: EditingResolution; nowMs: int64;
                        outcome: var RuntimeOutcome; askTerminal = true) =
  ## A vocabulary operation (or a character) on the editor's document,
  ## with the session's bookkeeping: an edit is recorded, the pane follows
  ## the caret, a copy reaches the clipboard, a save is written. A paste
  ## first asks the terminal for its clipboard (`holdPaste`), and is run
  ## again by `completePaste` once the answer — or the silence — is in.
  if res.operation == "clipboard-paste":
    if askTerminal and not buf.doc.isReadOnly and
       rt.holdPaste(ptEditor, res):
      outcome.repaint = true
      return
    rt.offerClipboardTo(buf)
  let caretBefore = (buf.caretLine, buf.caretColumn)
  # A page is the pane's height NOW: the document was opened with the height
  # of the pane at that moment, and the terminal (or the layout) may have
  # resized it since.
  let paneRows = max(1, rt.sourcePaneRows())
  buf.doc.viewportRows = paneRows
  # Overwrite mode (the Insert key): a typed character takes the place of
  # the one under the caret.
  if res.kind == erCharacter and not rt.app.editSession.isNil and
     rt.app.editSession.overwrite:
    discard buf.overwriteSpan()
  # Asked before the edit: a read-only document answers a refused edit as
  # one that did nothing (`wouldEditIfWritable`).
  let refusable = res.kind == erOperation and
                  buf.doc.wouldEditIfWritable(res, nowMs)
  let applied = rt.app.editSession.applyResolvedIn(buf, res, nowMs)
  if applied.outcome == eoChanged:
    rt.app.editSession.recordEdit(buf.path)
    rt.app.editSession.refreshEditedPaths()
  if res.operation in ["clipboard-copy", "clipboard-cut"]:
    let copied = buf.doc.clipboardText
    if copied.len > 0:
      rt.copyToClipboard(copied, $copied.countLines & " line(s)")
  if res.kind == erOperation and res.operation in PageOperations:
    # PageUp / PageDown scroll the view with the caret, which keeps its row
    # on the screen; the follow below then only acts on a caret that was
    # off-screen.
    buf.viewportTop = pagedViewportTop(buf.viewportTop, caretBefore[0],
                                       buf.caretLine, paneRows, buf.lineCount)
  buf.followCaret(paneRows, rt.app.editorSettings.scrollMarginOf)
  if rt.app.modes.product == pmDebug:
    rt.syncCaretFrom(buf)
    # M73 (#840): and the window the Debug pane DRAWS follows the caret too.
    rt.followCaretInSource(buf, caretBefore, outcome)
  if "save" in applied.operations or "save-all" in applied.operations:
    rt.writeBuffers(res.spelling, all = "save-all" in applied.operations)
  elif "save-as" in applied.operations:
    rt.note("Save As takes a path: `:w` writes " & buf.path)
  if refusable and applied.outcome != eoChanged:
    rt.note(readOnlyReasonOf(buf))
  outcome.repaint = true

proc pasteIntoField(rt: TuiRuntime; target: PasteTarget) =
  ## The internal clipboard into the open palette's or prompt's field, as
  ## typed text (a field is one line: the first line of a multi-line copy).
  let text = rt.app.pasteBuffer.splitLines()
  if text.len == 0 or text[0].len == 0:
    rt.note("the clipboard is empty")
    return
  case target
  of ptPalette:
    if rt.app.omnibar.isOpen: rt.app.omnibar.typeText(text[0])
  of ptPrompt:
    if rt.prompt.open: discard rt.prompt.insert(text[0])
  of ptAgentHarborField:
    let session = rt.shownAgentSession
    if session.len > 0 and not rt.app.agentHarbor.fieldText.isNil:
      discard rt.app.agentHarbor.fieldText(session, text[0])
  of ptEditor: discard

proc completePaste*(rt: TuiRuntime; answered: bool; text: string;
                    nowMs: int64): bool =
  ## The terminal's answer to the clipboard read (`answered`, its `text`),
  ## or the wait ran out: the answer becomes the internal clipboard, a
  ## terminal that stayed silent is not asked again, and the held paste is
  ## run. Answers whether there was one to run.
  rt.clipboardRead.open = false
  rt.clipboardRead.requested = false
  if answered:
    rt.clipboardRead.support = crsAnswers
    if text.len > 0: rt.app.pasteBuffer = text
  elif rt.clipboardRead.support == crsUnknown:
    rt.clipboardRead.support = crsSilent
  let held = rt.clipboardRead.pending
  rt.clipboardRead.pending = PendingPaste()
  if not held.active:
    return false
  case held.target
  of ptEditor:
    let buf = rt.editorBuffer()
    if not buf.isNil:
      var outcome = RuntimeOutcome()
      rt.runEditorOperation(buf, held.resolution, nowMs, outcome,
                            askTerminal = false)
  of ptPrompt, ptPalette, ptAgentHarborField:
    rt.pasteIntoField(held.target)
  true

proc focusedRowText(rt: TuiRuntime): (string, string) =
  ## What `list.copy` copies from the focused list: the row (or value) it
  ## has selected, and how to name it. Empty when the pane holds no
  ## selection.
  let (had, focused) = rt.focus.focusedPane()
  if not had: return ("", "")
  case focused
  of paneFileTree:
    let t = rt.app.fileTree
    if t.selected >= 0 and t.selected < t.files.len:
      return (t.files[t.selected], "the path")
  of paneState:
    # PLAT-70 Part B (Horizontal-Overflow.md §5.3): the variable's WHOLE
    # value, untruncated — what its detail and its tooltip show.
    let path = rt.app.variables.selected
    if path.len > 0:
      for r in rt.app.variables.paneRows():
        if r.kind == vrkVariable and r.node.path == path:
          return (rt.app.variables.fullValueOf(r.node),
                  "the value of " & r.node.name)
      return (path, "the variable")
  of paneEventLog:
    let (ok, ev) = rt.app.eventLog.rowAt(rt.app.eventLog.selected)
    if ok:
      return (ev.content, "event #" & $ev.index)
  of paneCalltrace:
    let (ok, r) = rt.app.callTrace.rowAt(rt.app.callTrace.currentTraceIndex)
    if ok:
      return (callRowText(r.callOf), "the call")
  else: discard
  ("", "")

# ---------------------------------------------------------------------------
# PLAT-70 Part C: THE FIND SESSION (Find-And-Incremental-Search.md §3, §4).
# The session is the shared `find_vm.FindVM` (`rt.app.find`), over the
# editor's document; its field is the status line's `/` / `?` prompt. This
# section only moves the pane's view where the session asks (`FindReveal`)
# and restores it on a cancel: what a match is, which one is current and what
# the count reads are the ViewModel's.
# ---------------------------------------------------------------------------

proc findPromptOpen(rt: TuiRuntime): bool =
  rt.prompt.open and rt.prompt.kind != pkCommand

proc findView(rt: TuiRuntime; buf: EditBuffer): tuple[top, leftCol: int] =
  ## Where the editor's view is now: the Debug-mode window's top while the
  ## read-only source is drawn, else the document's own; the horizontal
  ## view's left column.
  let top = if rt.sourceWindowShown and buf.path == rt.app.source.path:
              rt.app.source.viewportTop
            else: buf.viewportTop
  (max(1, top), buf.hview.leftCol)

proc setFindView(rt: TuiRuntime; buf: EditBuffer; top, leftCol: int;
                 outcome: var RuntimeOutcome) =
  ## Put the editor's view at `top` / `leftCol` EXACTLY (a cancel, §3.5):
  ## and record the caret as followed, so the next frame's caret-follow
  ## (§4.5: only a caret move moves the view) does not move it again.
  if rt.sourceWindowShown and buf.path == rt.app.source.path:
    rt.requestSourceScroll(SourceScroll(kind: sskTo, top: top), outcome)
  else:
    buf.viewportTop = top
  discard buf.hview.scrollBy(leftCol - buf.hview.leftCol)
  buf.follow = buf.doc.caretFollowOf

proc revealFind(rt: TuiRuntime; buf: EditBuffer; reveal: FindReveal;
                outcome: var RuntimeOutcome) =
  ## §3.3 step 3: the current match revealed — vertically centred when it
  ## was off-screen; horizontally by the caret-follow the next frame runs.
  rt.syncCaretFrom(buf)
  if reveal.line <= 0:
    return
  let rows = max(1, rt.sourcePaneRows())
  let (top, _) = rt.findView(buf)
  let want = revealTop(top, rows, reveal.line)
  if want == top:
    return
  if rt.sourceWindowShown and buf.path == rt.app.source.path:
    rt.requestSourceScroll(SourceScroll(kind: sskTo, top: want), outcome)
  else:
    buf.viewportTop = want

proc showFindStatus(rt: TuiRuntime; buf: EditBuffer) =
  ## §3.3 step 5 on the terminal: the count in the status line, beside the
  ## field (the prompt's message), or as a note once the field is closed.
  let text = rt.app.find.statusText(buf.doc)
  if rt.findPromptOpen:
    rt.prompt.message = text
  else:
    rt.note(if text.len > 0: "find: " & text else: "")

proc fillFieldWith(rt: TuiRuntime; text: string) =
  ## The prompt's text replaced by `text`, its caret at the end.
  discard rt.prompt.moveCursor(KeyEnd)
  while rt.prompt.buffer.len > 0:
    discard rt.prompt.backspace()
  if text.len > 0:
    discard rt.prompt.insert(text)

proc fillFindField(rt: TuiRuntime) =
  ## The prompt's text set to the session's field (a seed, a pulled word).
  rt.fillFieldWith(rt.app.find.field)

proc showFocusedField(rt: TuiRuntime) =
  ## The status line's one field shows the session's field that has the
  ## keyboard: `Replace: ` and the replacement, or the query behind the `/` /
  ## `?` it was opened with.
  if rt.app.find.focus == ffReplace:
    rt.prompt.kind = pkReplace
    rt.fillFieldWith(rt.app.find.memory.replaceText)
  else:
    rt.prompt.kind = (if rt.app.find.direction == sdBackward: pkSearchBackward
                      else: pkSearchForward)
    rt.fillFindField()

proc switchFindField(rt: TuiRuntime; field: FindField;
                     outcome: var RuntimeOutcome) =
  ## `Ctrl+H` / `Ctrl+F` on an open session: the keyboard moved between the
  ## query and the replacement, as VS Code's widget moves it between its
  ## two inputs.
  outcome.repaint = true
  rt.app.find.focusField(field)
  rt.showFocusedField()
  let buf = rt.editorBuffer()
  if not buf.isNil:
    rt.showFindStatus(buf)

proc openFindSession(rt: TuiRuntime; backward: bool; symbol: bool;
                     outcome: var RuntimeOutcome; replace = false) =
  ## `find.open` / `find.open-backward` / `find.open-symbol-at-caret` /
  ## `find.open-replace`: the field opened in the status line and the session
  ## over the editor's document (§3.6: Vim's and Kakoune's `/` in a list pane
  ## searches the editor too). CUA seeds from the selection or the word
  ## (§4.1); Vim's, Kakoune's and Emacs's prompts open empty. On an open
  ## session, `find.open-replace` gives the replacement the keyboard and
  ## `find.open` gives it back to the query.
  if rt.app.find.open and rt.findPromptOpen and not symbol:
    if replace:
      rt.app.find.replaceShown = true
      rt.switchFindField(ffReplace, outcome)
      return
    if rt.app.find.focus == ffReplace and not backward:
      rt.switchFindField(ffFind, outcome)
      return
  outcome.repaint = true
  let buf = rt.editorBuffer()
  if buf.isNil:
    rt.note("find: there is no document in the editor to search")
    return
  if replace and buf.doc.isReadOnly:
    rt.note("find: the editor is read-only; there is nothing to replace")
    return
  discard rt.prompt.open(if backward: pkSearchBackward else: pkSearchForward)
  rt.app.findOwner = rt.focusOwnerId()
  let (top, leftCol) = rt.findView(buf)
  let base = rt.router.base
  let reveal =
    if symbol:
      rt.app.find.openSymbolAtCaret(buf.doc, base, rt.app.findOwner, top,
                                    leftCol)
    else:
      rt.app.find.openFind(buf.doc, base, rt.app.findOwner, backward,
                           (if base == bkCua: fsSelectionOrWord else: fsNone),
                           top, leftCol, replace = replace)
  rt.fillFindField()
  rt.revealFind(buf, reveal, outcome)
  rt.showFindStatus(buf)

proc closeFindField(rt: TuiRuntime; event: ModalEvent) =
  if rt.findPromptOpen:
    discard rt.prompt.cancel()
    discard rt.modal.applyModalEvent(event)

proc acceptFind(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `find.accept` / CUA's `find.close`: closed, the current match kept
  ## selected (FS-5); the pattern stays the editor's.
  outcome.repaint = true
  let buf = rt.editorBuffer()
  # A modal base's committed search is SEARCH mode, browsing (`n` walks);
  # the others go back to their one mode.
  rt.closeFindField(if rt.router.base.isModal: meCommit else: meCancel)
  if buf.isNil or not rt.app.find.open:
    return
  let wasField = rt.app.find.field
  let reveal = rt.app.find.accept(buf.doc)
  rt.revealFind(buf, reveal, outcome)
  rt.note(if wasField.len == 0 and buf.doc.state.search.pattern.len == 0:
            "find: " & NoPreviousPatternText
          else: "")

proc cancelFind(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## `find.cancel`: closed, the selection and both scroll offsets put back
  ## exactly (FS-4).
  outcome.repaint = true
  let buf = rt.editorBuffer()
  rt.closeFindField(meCancel)
  if buf.isNil or not rt.app.find.open:
    return
  let (top, leftCol) = rt.app.find.cancel(buf.doc)
  rt.syncCaretFrom(buf)
  rt.setFindView(buf, top, leftCol, outcome)
  rt.note("")

proc walkFind(rt: TuiRuntime; next: bool; outcome: var RuntimeOutcome) =
  ## `find.next` / `find.previous` (§3.4): the open session's walk, or —
  ## closed — the last pattern from the caret (`F3`, `n`).
  outcome.repaint = true
  let buf = rt.editorBuffer()
  if buf.isNil:
    rt.note("find: there is no document in the editor to search")
    return
  if rt.app.find.open:
    let reveal = rt.app.find.step(buf.doc, next)
    rt.revealFind(buf, reveal, outcome)
    rt.showFindStatus(buf)
    return
  let walked = walkClosed(buf.doc, rt.router.base, next)
  rt.revealFind(buf, walked.reveal, outcome)
  if walked.message.len > 0:
    rt.note("find: " & walked.message)
  else:
    rt.note("find: `" & buf.doc.state.search.pattern & "` at line " &
            $buf.caretLine)

proc findSelectionMatch(rt: TuiRuntime; backward: bool; nowMs: int64;
                        outcome: var RuntimeOutcome) =
  ## CUA's `Ctrl+F3` / `Ctrl+Shift+F3` (§4.2): the word at the caret (or the
  ## selection) as the pattern, its next occurrence selected; the find
  ## widget stays closed.
  outcome.repaint = true
  let buf = rt.editorBuffer()
  if buf.isNil:
    rt.note("find: there is no document in the editor to search")
    return
  let ran = nextSelectionMatch(buf.doc, backward, nowMs)
  rt.revealFind(buf, ran.reveal, outcome)
  rt.note(if ran.message.len > 0: ran.message
          else: "find: `" & buf.doc.state.search.pattern & "` at line " &
                $buf.caretLine)

proc replaceFind(rt: TuiRuntime; op: string; nowMs: int64;
                 outcome: var RuntimeOutcome) =
  ## The replace field's operations: `Enter` replaces the current match and
  ## moves to the next, `Ctrl+Alt+Enter` replaces every match, `Alt+P`
  ## toggles Preserve Case (`AB` in the status line while it is on).
  outcome.repaint = true
  let buf = rt.editorBuffer()
  if buf.isNil or not rt.app.find.open:
    rt.note("find: open the replace field first")
    return
  case op
  of "find.replace-one":
    let reveal = rt.app.find.replaceOne(buf.doc, nowMs)
    rt.revealFind(buf, reveal, outcome)
    rt.showFindStatus(buf)
  of "find.replace-all":
    let n = rt.app.find.replaceAll(buf.doc, nowMs)
    rt.syncCaretFrom(buf)
    rt.showFindStatus(buf)
    if rt.findPromptOpen:
      rt.prompt.message = "replaced " & $n &
                          (if rt.prompt.message.len > 0: "  " & rt.prompt.message
                           else: "")
  else:
    rt.app.find.togglePreserveCase()
    rt.showFindStatus(buf)

proc changeFind(rt: TuiRuntime; op: string; outcome: var RuntimeOutcome) =
  ## The open session's toggles and Emacs's `C-w`.
  outcome.repaint = true
  let buf = rt.editorBuffer()
  if buf.isNil or not rt.app.find.open:
    rt.note("find: open the find field first")
    return
  let scopedBefore = rt.app.find.hasScope
  let reveal = case op
               of "find.toggle-case": rt.app.find.toggleCase(buf.doc)
               of "find.toggle-whole-word": rt.app.find.toggleWholeWord(buf.doc)
               of "find.toggle-regex": rt.app.find.toggleRegex(buf.doc)
               of "find.toggle-in-selection":
                 rt.app.find.toggleInSelection(buf.doc)
               else: rt.app.find.yankWord(buf.doc)
  if op == "find.yank-word":
    rt.fillFindField()
  rt.revealFind(buf, reveal, outcome)
  rt.showFindStatus(buf)
  # VS Code's `Alt+L` with nothing selected does nothing; here it says so.
  if op == "find.toggle-in-selection" and not scopedBefore and
     not rt.app.find.hasScope and rt.findPromptOpen:
    rt.prompt.message = NoSelectionScopeText

proc tickFind*(rt: TuiRuntime): bool =
  ## One frame of the find session's bounded scan of a large document
  ## (`find_dispatch.findScanFrame`, Find-And-Incremental-Search §3.11): the
  ## count and the highlights follow it, and a current match it decides is
  ## revealed as a typed character's is. True when the screen changed.
  let buf = rt.editorBuffer()
  if buf.isNil or not rt.app.find.open or not rt.app.find.scanning:
    return false
  let step = rt.app.find.findScanFrame(buf.doc)
  if step.changed:
    var outcome: RuntimeOutcome
    rt.revealFind(buf, step.reveal, outcome)
    rt.showFindStatus(buf)
  step.changed

proc findScanning*(rt: TuiRuntime): bool =
  ## The open find session's bounded scan has more of the document to read.
  rt.app.find.open and rt.app.find.scanning

proc findFieldEdited(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## The field's text changed (typed, deleted, pasted): §3.3 — the store
  ## written, the matches recomputed, the first at or after the origin
  ## selected and revealed.
  let buf = rt.editorBuffer()
  if buf.isNil or not rt.app.find.open:
    return
  if rt.app.find.focus == ffReplace:
    # The replacement is read when a match is replaced; nothing is searched.
    rt.app.find.setReplace(rt.prompt.buffer, rt.prompt.cursor)
    return
  let reveal = rt.app.find.setQuery(buf.doc, rt.prompt.buffer,
                                    rt.prompt.cursor)
  rt.revealFind(buf, reveal, outcome)
  rt.showFindStatus(buf)

proc runPromptKey(rt: TuiRuntime; key: string;
                  outcome: var RuntimeOutcome)
  ## The command line's own editing step, for the `input.*` operations the
  ## router resolved on it; defined beside `handleToken`.

proc filesPaneArea(rt: TuiRuntime): CellArea =
  ## The rectangle the Files pane is painted into (its strip row first), or
  ## an empty one when it is not on the screen.
  let geometry = rt.paintedGeometry()
  for i, region in geometry.projection.regions:
    if region.pane == paneFileTree:
      return paneUnderStrip(geometry, i)
  CellArea()

proc runStateEffect(rt: TuiRuntime; effect: StateKeyEffect; op: string;
                    body: int; outcome: var RuntimeOutcome): bool

proc runVariablesKeyOperation(rt: TuiRuntime; operation: string;
                              outcome: var RuntimeOutcome): bool =
  ## PLAT-70 Part E (Variable-State-Pane.md § Value origin from the keyboard)
  ## FROM THE KEYBOARD, while the Variables pane has the focus: the `list.*`
  ## moves walk the variables AND the hops of their open origin chains, `→` /
  ## `←` open and close a variable or a hop's operands, `Enter` on a hop
  ## seeks to it, `Escape` on a hop closes the chain and returns to the
  ## variable, `variables.show-value-origin` opens or closes the focused
  ## variable's chain, and `context-menu.open` opens its row menu. What each
  ## does to the cursor is the shared rule's (`state_pane_keys.stateKey`);
  ## this applies it. Answers whether `operation` was the pane's.
  let op =
    case operation
    # The modal bases' `j` / `k` / `Down` / `Up` and half-pages, as the Files
    # pane takes them.
    of "editor.scroll-line-down": "list.focus-next"
    of "editor.scroll-line-up": "list.focus-previous"
    of "editor.scroll-half-page-down": "list.focus-page-down"
    of "editor.scroll-half-page-up": "list.focus-page-up"
    # Vim's and Kakoune's `Escape` in NORMAL; it closes a chain only from
    # one of its hops (below), and is the machine's otherwise.
    of "modal.return-to-normal": "list.clear-selection"
    else: operation
  let model = rt.app.variables
  let rows = model.paneRows()
  if op == "context-menu.open":
    let path = model.selected
    if path.len == 0:
      rt.note("no variable is selected in the Variables pane")
      outcome.repaint = true
      return true
    let under = rt.paneAreaOf(paneState)
    var g = newStyledGrid(under.col + under.width, under.row + under.height)
    let screen = paintVariables(g, under, model)
    var row = screen.bodyRowForPath(path)
    if row < 0: row = under.row + 1
    rt.openContextMenu(variablesContextMenu(path), row, under.col + 2,
                       outcome)
    return true
  let body = max(1, rt.paneBodyRows(paneState) - 1)
  rt.runStateEffect(stateKey(model.stateKeyRows(rows), model.cursorOf, op,
                             page = body), op, body, outcome)

proc runStateEffect(rt: TuiRuntime; effect: StateKeyEffect; op: string;
                    body: int; outcome: var RuntimeOutcome): bool =
  ## What the shared rule answered, applied to the terminal's Variables pane.
  let rows = rt.app.variables.paneRows()
  case effect.kind
  of skeUnhandled:
    return false
  of skeNone:
    if op == ShowValueOriginOperation:
      rt.note("select a variable to show where its value came from")
  of skeMoved:
    rt.app.variables.selected = effect.cursor.path
    rt.app.variables.focused = effect.cursor.path
    rt.app.variables.selectedHop = effect.cursor.hop
    # `o` acts on the selected variable (`CommandContext.selectedVariable`).
    rt.context.selectedVariable = variablePathOf(effect.cursor.path)
    # Keep the cursor's row in view.
    let at = rt.app.variables.stateKeyRows(rows).cursorIndex(effect.cursor)
    if at >= 0:
      var top = clamp(rt.app.variables.scrollTop, 0, max(0, rows.len - body))
      if at < top: top = at
      elif at >= top + body: top = at - body + 1
      rt.app.variables.scrollTop = top
  of skeExpand, skeCollapse:
    discard rt.app.variables.toggleNode(effect.path)
  of skeToggleOperands:
    let key = operandKey(effect.path, effect.hop)
    let i = rt.app.variables.openOperands.find(key)
    if i >= 0: rt.app.variables.openOperands.delete(i)
    else: rt.app.variables.openOperands.add key
  of skeSeek:
    outcome.requestClick(PaneClickRequest(kind: pcSeek, tick: effect.tick))
  of skeCloseChain, skeToggleChain:
    rt.app.variables.selectedHop = effect.cursor.hop
    rt.context.selectedVariable = variablePathOf(effect.path)
    outcome.requestClick(PaneClickRequest(kind: pcValueOrigin,
                                          path: effect.path))
  outcome.repaint = true
  true

proc runStateRowClick(rt: TuiRuntime; at: StateCursor;
                      outcome: var RuntimeOutcome) =
  ## A press on a row of the open chain: the shared rule's answer to it.
  let model = rt.app.variables
  let rows = model.paneRows()
  let effect = stateRowClick(model.stateKeyRows(rows), at)
  if effect.kind == skeSeek:
    # The cursor rests on the clicked hop, as `Enter` on it would leave it.
    rt.app.variables.selected = effect.cursor.path
    rt.app.variables.focused = effect.cursor.path
    rt.app.variables.selectedHop = effect.cursor.hop
    rt.context.selectedVariable = variablePathOf(effect.cursor.path)
  discard rt.runStateEffect(effect, "list.activate", 1, outcome)

proc runFilesKeyOperation(rt: TuiRuntime; operation: string;
                          outcome: var RuntimeOutcome): bool =
  ## K17 / K18 / K19 FROM THE KEYBOARD, while the Files pane has the focus:
  ## Up / Down (and the modal bases' `j` / `k`) move the selected row, Home /
  ## End go to the ends, Enter opens the file or opens or closes the folder,
  ## and `context-menu.open` (CUA's `Shift+F10` in Edit mode; the palette's
  ## "Show Context Menu" everywhere) opens the selected row's menu beside it.
  ## Answers whether `operation` was the pane's.
  let n = rt.app.fileTree.rowCount
  let sel = rt.app.fileTree.selected
  proc select(rt: TuiRuntime; i: int) =
    rt.app.fileTree.selected = i
    # Keep the selected row in view (the pane scrolls, M71).
    let body = max(1, rt.paneBodyRows(paneFileTree))
    var top = rt.app.fileTree.clampScrollTop(rt.app.fileTree.scrollTop, body)
    if i < top: top = i
    elif i >= top + body: top = i - body + 1
    rt.app.fileTree.scrollTop = top
  case operation
  of "list.focus-next", "list.focus-previous", "editor.scroll-line-down",
     "editor.scroll-line-up", "list.focus-first", "list.focus-last",
     "list.focus-page-down", "list.focus-page-up":
    outcome.repaint = true
    if n == 0:
      rt.note("the Files pane lists nothing")
      return true
    let page = max(1, rt.paneBodyRows(paneFileTree) - 1)
    let next =
      case operation
      of "list.focus-first": 0
      of "list.focus-last": n - 1
      of "list.focus-page-down": (if sel < 0: 0 else: sel + page)
      of "list.focus-page-up": (if sel < 0: 0 else: sel - page)
      of "list.focus-next", "editor.scroll-line-down":
        (if sel < 0: 0 else: sel + 1)
      else: (if sel < 0: n - 1 else: sel - 1)
    rt.select(clamp(next, 0, n - 1))
    true
  of "list.activate", "list.expand", "list.toggle-expand":
    if sel < 0 or sel >= n:
      rt.note("no row of the Files pane is selected")
      outcome.repaint = true
      return true
    rt.activateFilesRow(sel, outcome)
    true
  of "context-menu.open":
    if sel < 0 or sel >= n:
      rt.note("no row of the Files pane is selected")
      outcome.repaint = true
      return true
    let area = rt.filesPaneArea()
    let top = rt.app.fileTree.clampScrollTop(rt.app.fileTree.scrollTop,
                                             max(1, area.height - 1))
    let row = if area.width > 0: area.row + 1 + (sel - top) else: 1
    let col = if area.width > 0: area.col + 2 else: 0
    rt.openFilesMenu(sel, row, col, outcome)
    true
  else: false

proc runRequestsKeyOperation(rt: TuiRuntime; operation: string;
                             outcome: var RuntimeOutcome): bool =
  ## PLAT-58 FROM THE KEYBOARD, while the Requests pane has the focus
  ## (Request-Panel.md § N.4): the `list.*` moves select a request (kept in
  ## view), `list.activate` goes to its handler, `list.filter` opens the URL
  ## field, `list.copy` copies its URL, `list.clear-selection` clears it.
  ## Answers whether `operation` was the pane's.
  case operation
  of "list.focus-next", "list.focus-previous", "list.focus-first",
     "list.focus-last", "list.focus-page-down", "list.focus-page-up",
     "editor.scroll-line-down", "editor.scroll-line-up":
    let op = case operation
             of "editor.scroll-line-down": "list.focus-next"
             of "editor.scroll-line-up": "list.focus-previous"
             else: operation
    discard rt.actOnRequests(RequestsAct(kind: rakKey, operation: op,
      page: max(1, rt.paneBodyRows(paneRequests) - 4)), outcome)
    rt.keepRequestSelected(outcome)
    true
  of "list.activate":
    discard rt.actOnRequests(RequestsAct(kind: rakGoToHandler), outcome)
    true
  of "list.filter":
    rt.openRequestsField(outcome)
    true
  of "list.copy":
    discard rt.actOnRequests(RequestsAct(kind: rakCopy), outcome)
    true
  of "list.clear-selection":
    discard rt.actOnRequests(RequestsAct(kind: rakClearSelection), outcome)
    true
  else: false

proc runConstraintsKeyOperation(rt: TuiRuntime; operation: string;
                                outcome: var RuntimeOutcome): bool =
  ## PLAT-62 FROM THE KEYBOARD, while the Constraints pane has the focus: the
  ## `list.*` moves select a row (kept in view), `list.activate` opens its
  ## source, `list.copy` copies its name. Answers whether `operation` was the
  ## pane's.
  case operation
  of "list.focus-next", "list.focus-previous", "list.focus-first",
     "list.focus-last", "list.focus-page-down", "list.focus-page-up",
     "editor.scroll-line-down", "editor.scroll-line-up":
    let op = case operation
             of "editor.scroll-line-down": "list.focus-next"
             of "editor.scroll-line-up": "list.focus-previous"
             else: operation
    discard rt.actOnConstraints(ConstraintsAct(kind: cakKey, operation: op,
      page: max(1, rt.paneBodyRows(paneConstraints) - 3)), outcome)
    rt.keepConstraintSelected()
    true
  of "list.activate":
    let at = rt.app.constraints.selected
    if at < 0:
      rt.note("no row of the Constraints pane is selected")
      outcome.repaint = true
    else:
      discard rt.actOnConstraints(ConstraintsAct(kind: cakOpen, index: at),
                                  outcome)
    true
  of "list.copy":
    discard rt.actOnConstraints(ConstraintsAct(kind: cakCopy), outcome)
    true
  else: false

proc runCiKeyOperation(rt: TuiRuntime; operation: string;
                       outcome: var RuntimeOutcome): bool =
  ## CTFEAT-M4 FROM THE KEYBOARD, while the CI pane has the focus: the
  ## `list.*` moves select a row (kept in view); Enter acts on it by its kind
  ## (a run expands, a log opens, a trace is downloaded and opened). Answers
  ## whether `operation` was the pane's.
  let n = rt.app.ci.rows.len
  let sel = rt.app.ci.selected
  case operation
  of "list.focus-next", "list.focus-previous", "editor.scroll-line-down",
     "editor.scroll-line-up", "list.focus-first", "list.focus-last",
     "list.focus-page-down", "list.focus-page-up":
    outcome.repaint = true
    if n == 0:
      rt.note("the CI pane lists no run")
      return true
    let page = max(1, rt.paneBodyRows(paneCi) - 2)
    let next =
      case operation
      of "list.focus-first": 0
      of "list.focus-last": n - 1
      of "list.focus-page-down": (if sel < 0: 0 else: sel + page)
      of "list.focus-page-up": (if sel < 0: 0 else: sel - page)
      of "list.focus-next", "editor.scroll-line-down":
        (if sel < 0: 0 else: sel + 1)
      else: (if sel < 0: n - 1 else: sel - 1)
    rt.app.ci.selected = clamp(next, 0, n - 1)
    rt.keepCiSelected()
    true
  of "list.activate":
    if sel < 0 or sel >= n:
      rt.note("no row of the CI pane is selected")
      outcome.repaint = true
      return true
    discard rt.actOnCi(CiAct(kind: ciaActivate, index: sel,
                             rowId: rt.app.ci.rows[sel].id), outcome)
    true
  else: false

proc runSequenceDiagramKeyOperation(rt: TuiRuntime; operation: string;
                                    outcome: var RuntimeOutcome): bool =
  ## The Sequence Diagram FROM THE KEYBOARD, while it has the focus: the keys
  ## the desktop's component takes (`ui/sequence_diagram.nim`) — the next and
  ## previous message (`onDown` / `onUp`, and the modal bases' `j` / `k`,
  ## which arrive as the editor's line scrolls), the first and last
  ## (`onGotoStart` / `onGotoEnd`), each by the desktop's own rule
  ## (`moveSequenceSelection`: from the loaded window's first message when
  ## none is selected, clamped to the loaded window) and then kept in view;
  ## and Enter (`onEnter`), which jumps to the selected message's sender —
  ## that process, at that moment (`handleTuiSequenceKey`). Answers whether
  ## `operation` was the pane's; nothing else is.
  if rt.sequenceDiagram.isNil:
    return false
  let vm = rt.sequenceDiagram.vm
  let moved =
    case operation
    of "list.focus-next", "editor.scroll-line-down":
      vm.moveSequenceSelection(1)
    of "list.focus-previous", "editor.scroll-line-up":
      vm.moveSequenceSelection(-1)
    of "list.focus-first":
      vm.moveSequenceSelection(0, absolute = true)
    of "list.focus-last":
      if vm.totalCount.val > 0:
        vm.moveSequenceSelection(vm.totalCount.val - 1, absolute = true)
      else: none(int)
    of "list.activate":
      if not handleTuiSequenceKey(rt.sequenceView, vm, "Enter"):
        return false
      outcome.repaint = true
      return true
    else:
      return false
  if moved.isNone:
    return false
  # Kept in view as the view keeps its own moves (`handleTuiSequenceKey`).
  let rows = max(1, rt.sequenceView.viewportRows)
  let at = moved.get
  if at < rt.sequenceView.scrollTop:
    rt.sequenceView.scrollTop = at
  elif at >= rt.sequenceView.scrollTop + rows:
    rt.sequenceView.scrollTop = at - rows + 1
  vm.onViewportScroll(rt.sequenceView.scrollTop * SequenceRowHeightPx,
                      rows * SequenceRowHeightPx)
  outcome.repaint = true
  true

proc runTestsKeyOperation(rt: TuiRuntime; operation: string;
                          outcome: var RuntimeOutcome): bool =
  ## PLAT-53 FROM THE KEYBOARD, while Test Results has the focus (§8.4): Up /
  ## Down (and the modal bases' `j` / `k`), Home / End and the pages move the
  ## selected row; Enter is its `⏵`. Answers whether `operation` was the
  ## pane's.
  let n = rt.app.tests.rows.len
  let sel = rt.app.tests.selected
  case operation
  of "list.focus-next", "list.focus-previous", "editor.scroll-line-down",
     "editor.scroll-line-up", "list.focus-first", "list.focus-last",
     "list.focus-page-down", "list.focus-page-up":
    outcome.repaint = true
    if n == 0:
      rt.note("the Test Results pane lists no test")
      return true
    let page = max(1, rt.paneBodyRows(paneTestResults) - 2)
    let next =
      case operation
      of "list.focus-first": 0
      of "list.focus-last": n - 1
      of "list.focus-page-down": (if sel < 0: 0 else: sel + page)
      of "list.focus-page-up": (if sel < 0: 0 else: sel - page)
      of "list.focus-next", "editor.scroll-line-down":
        (if sel < 0: 0 else: sel + 1)
      else: (if sel < 0: n - 1 else: sel - 1)
    rt.selectTestRow(clamp(next, 0, n - 1))
    true
  of "context-menu.open":
    if sel < 0 or sel >= n:
      rt.note("no test of the Test Results pane is selected")
      outcome.repaint = true
      return true
    let r = rt.app.tests.rows[sel]
    let res = rt.actOnTests(TestsAct(kind: takRowMenu, testId: r.testId),
                            outcome)
    if res.menu.entries.len > 0:
      let (area, screen) = rt.testsPaneScreen()
      let rowIdx = screen.listRowOf(sel)
      let first = clampTestsTop(screen.wrapped.len, rt.app.tests.scrollTop,
                                screen.listRows)
      let anchorRow = if rowIdx >= 0: screen.listTop + max(0, rowIdx - first)
                      else: area.row + 1
      rt.openContextMenu(res.menu, anchorRow, area.col + 2, outcome)
    true
  of "list.activate", "list.activate-redirected":
    if sel < 0 or sel >= n:
      rt.note("no test of the Test Results pane is selected")
      outcome.repaint = true
      return true
    let r = rt.app.tests.rows[sel]
    # §9.3: `Ctrl+Enter` is Ctrl on the press — the destination inverted for
    # this one open.
    let redirected = operation == "list.activate-redirected"
    rt.pressTestsControl(r.open, PaneClickRequest(kind: pcTestsOpen,
                         text: r.testId,
                         behaviour: (if redirected: TestsRedirectBehaviour
                                     else: "")), outcome)
    true
  of "tests.smart-open-or-record", "tests.rerecord-test",
     "tests.enter-last-recording", "tests.run-without-recording",
     "tests.open-test-in-current-tab", "tests.go-to-source",
     "tests.delete-recording":
    if sel < 0 or sel >= n:
      rt.note("no test of the Test Results pane is selected")
      outcome.repaint = true
      return true
    let r = rt.app.tests.rows[sel]
    discard rt.actOnTests(TestsAct(kind: takKeyOp, testId: r.testId,
                                   operation: operation), outcome)
    true
  else: false

proc runProblemsKeyOperation(rt: TuiRuntime; operation: string;
                             outcome: var RuntimeOutcome): bool =
  ## PLAT-55 FROM THE KEYBOARD, while Problems has the focus (Build-Output-
  ## Pane.md §3.3: "Arrow key navigation with Enter to jump"): Up / Down (and
  ## the modal bases' `j` / `k`), Home / End and the pages move the selected
  ## diagnostic; Enter opens it. Answers whether `operation` was the pane's.
  let order = rt.app.problems.listedIndices()
  let n = order.len
  let at = order.find(rt.app.problems.selected)
  case operation
  of "list.focus-next", "list.focus-previous", "editor.scroll-line-down",
     "editor.scroll-line-up", "list.focus-first", "list.focus-last",
     "list.focus-page-down", "list.focus-page-up":
    outcome.repaint = true
    if n == 0:
      rt.note("the Problems pane lists no problem")
      return true
    let page = max(1, rt.paneBodyRows(paneProblems) - 2)
    let next =
      case operation
      of "list.focus-first": 0
      of "list.focus-last": n - 1
      of "list.focus-page-down": (if at < 0: 0 else: at + page)
      of "list.focus-page-up": (if at < 0: 0 else: at - page)
      of "list.focus-next", "editor.scroll-line-down":
        (if at < 0: 0 else: at + 1)
      else: (if at < 0: n - 1 else: at - 1)
    rt.problemsCommand(pcmSelect, order[clamp(next, 0, n - 1)], outcome)
    true
  of "list.activate":
    if at < 0:
      rt.note("no problem of the Problems pane is selected")
      outcome.repaint = true
      return true
    rt.problemsCommand(pcmOpen, order[at], outcome)
    true
  else: false

template act(body: untyped): TerminalAction =
  ## An entry's action procedure, reading the call and the dispatch's outcome.
  ## It answers `true` unless the body returns `false` ("not this table's").
  (proc(c {.inject.}: TerminalCall; outcome {.inject.}: var RuntimeOutcome): bool =
     result = true
     body)

template ask(answer: untyped): TerminalAction =
  ## An entry whose procedure itself answers whether the operation was its own.
  (proc(c {.inject.}: TerminalCall; outcome {.inject.}: var RuntimeOutcome): bool =
     answer)

func inert(c: TerminalCall; outcome: var RuntimeOutcome): bool =
  ## Taken and nothing done: an open overlay keeps its whole namespace.
  true

func fullName(c: TerminalCall): string =
  if c.argument.len > 0: c.name & "(" & c.argument & ")" else: c.name

func resolutionOf(c: TerminalCall): EditingResolution =
  EditingResolution(kind: erOperation, operation: c.name, argument: c.argument,
                    args: c.args)

const
  InboxPopoverCols* = 45
    ## The inbox popover's width: CTF-P3's `sidebar` size of the Inbox panel
    ## (45 cells, 360 px at 8 px a cell), as CTF-P1d step 8 D34 asks.
  InboxPopoverRows* = 24
    ## Its height where the screen has it: the panel's head and the first
    ## rows of the inbox; the panel scrolls the rest.

proc openInboxPopover*(rt: TuiRuntime; outcome: var RuntimeOutcome) =
  ## CTF-M7 4b: opens the inbox popover under the top bar's bell (CTF-P1d
  ## step 8 D34), at the Inbox panel's sidebar width where the screen has it,
  ## its right edge at the bell's. With no Agent Harbor server it says why.
  outcome.repaint = true
  if rt.app.agentHarbor.inboxPanel.isNil:
    rt.note("no Agent Harbor server is followed")
    outcome.refused = rt.app.notification
    return
  var bell = TopBarSegment()
  for seg in shellScreenOf(rt).topBarLayout.segments:
    if seg.part == tpInboxBell: bell = seg
  let width = min(InboxPopoverCols, rt.width)
  let height = max(1, min(InboxPopoverRows, rt.height - 2))
  let right = if bell.width > 0: bell.col + bell.width else: rt.width
  let col = clamp(right - width, 0, max(0, rt.width - width))
  rt.app.inboxPopover = (open: true, area: CellArea(row: 1, col: col,
                                                     width: width, height: height))

proc buildOperationTables(rt: TuiRuntime) =
  ## **THE TERMINAL'S OPERATION TABLES** (Input-Routing §3), innermost first:
  ## the overlays and their fields, the focused pane, the command line, the
  ## session. What each entry names is the procedure that performs it; which
  ## entry a resolved operation reaches is `operation_table.invoke`'s walk.
  let hub = newOperationHub[ContextTarget, RuntimeOutcome]()
  rt.operations = hub

  # --- What a context menu's entry runs, on the element it was opened on -----
  # (§5.1: the entries are operation references, `ContextActionOperations`.) From
  # a key there is no such element, and the walk goes on to the operation's other
  # tables.
  let chosenEntries = newOperationTable[ContextTarget, RuntimeOutcome]("context-menu-entry")
  for action in ContextAction:
    closureScope:
      let chosen = action
      if ContextActionOperations[chosen].len > 0:
        chosenEntries.bindOp(ContextActionOperations[chosen], act do:
          if not c.menu:
            return false
          rt.runContextAction(chosen, c.target, outcome))
  hub.add chosenEntries

  # --- The palette and its field --------------------------------------------
  let palette = newOperationTable[ContextTarget, RuntimeOutcome]("palette",
    proc(): bool = rt.app.omnibar.isOpen)
  palette.bindOp("palette.focus-previous", act(rt.app.omnibar.moveSelection(-1)))
  palette.bindOp("palette.focus-next", act(rt.app.omnibar.moveSelection(1)))
  palette.bindOp("palette.focus-page-up", act(rt.app.omnibar.moveSelection(-10)))
  palette.bindOp("palette.focus-page-down", act(rt.app.omnibar.moveSelection(10)))
  palette.bindOp("palette.accept", act(rt.acceptOmnibar(outcome)))
  palette.bindOp("palette.close", act do:
    rt.app.omnibar.close()
    rt.note(""))
  palette.bindOp("input.move-left", act(rt.app.omnibar.moveCursor(-1)))
  palette.bindOp("input.move-right", act(rt.app.omnibar.moveCursor(1)))
  palette.bindOp("input.move-start", act(rt.app.omnibar.cursorHome()))
  palette.bindOp("input.move-end", act(rt.app.omnibar.cursorEnd()))
  palette.bindOp("input.delete-backward", act(rt.app.omnibar.backspace()))
  palette.bindOp("input.delete-forward", act(rt.app.omnibar.deleteForward()))
  palette.bindOp("input.toggle-overwrite", act(rt.app.omnibar.toggleOverwrite()))
  palette.onEach(["input.copy", "input.cut"], act do:
    # A field holds no selection: the whole of it is what is copied.
    if rt.app.omnibar.query.len > 0:
      rt.copyToClipboard(rt.app.omnibar.query, "the query")
      if c.name == "input.cut": rt.app.omnibar.setQuery(""))
  palette.bindOp("input.paste", act do:
    if not rt.holdPaste(ptPalette, resolutionOf(c)): rt.pasteIntoField(ptPalette))
  palette.bindOp("input.commit", act(rt.acceptOmnibar(outcome)))
  palette.bindOp("input.cancel", act do:
    rt.app.omnibar.close()
    rt.note(""))
  for o in Catalogue:
    if palette.holds(o.name): continue
    if o.name.startsWith("palette."):
      # An open palette takes its namespace whole: another palette chord while
      # it is open does not stack a second one.
      palette.bindOp(o.name, inert)
    elif o.name.startsWith("input."):
      palette.bindOp(o.name, act(rt.note("`" & c.fullName & "` is not available in the palette")))
  hub.add palette

  # --- The overlays every base shares (`overlay_rows`) -----------------------
  let terminalInfo = newOperationTable[ContextTarget, RuntimeOutcome]("terminal-info",
    proc(): bool = rt.terminalInfo.open)
  terminalInfo.bindOp("terminal-info.close", act do:
    rt.terminalInfo.open = false)
  terminalInfo.bindOp("terminal-info.scroll-up", act do:
    rt.terminalInfo.scroll = max(0, rt.terminalInfo.scroll - 1))
  terminalInfo.bindOp("terminal-info.scroll-down", act do:
    rt.terminalInfo.scroll = min(max(0, rt.terminalInfoBody().len - 1),
                                 rt.terminalInfo.scroll + 1))
  terminalInfo.bindOp("terminal-info.ask-again", act do:
    let service = rt.terminalService
    rt.terminalInfo.note =
      if service.isNil or service.rerun.isNil: "no terminal to ask"
      else: service.rerun())
  # §10.3: the answer to "do the Legacy Computing glyphs look right?" sets
  # modern-unicode for THIS terminal only (OQ-T6).
  terminalInfo.onEach(["terminal-info.glyphs-look-right",
                       "terminal-info.glyphs-look-wrong"], act do:
    let service = rt.terminalService
    let value = if c.name == "terminal-info.glyphs-look-right": "on" else: "off"
    rt.terminalInfo.note =
      if service.isNil or service.setForThisTerminal.isNil:
        "this session keeps no state"
      else: service.setForThisTerminal(lsModernUnicode, value))
  terminalInfo.bindOp("terminal-info.copy-test", act do:
    rt.copyToClipboard(TerminalInfoCopyText, "an OSC 52 test string")
    rt.terminalInfo.note = "copied '" & TerminalInfoCopyText &
      "' (" & rt.caps.clipboard & "): paste it to check")
  hub.add terminalInfo

  let contentView = newOperationTable[ContextTarget, RuntimeOutcome]("content-view",
    proc(): bool = rt.app.content.open)
  contentView.bindOp("content-view.close", act do:
    rt.app.content = ContentOverlay())
  contentView.bindOp("content-view.scroll-up", act(rt.app.content.scroll(-1)))
  contentView.bindOp("content-view.scroll-down", act(rt.app.content.scroll(1)))
  contentView.bindOp("content-view.page-up", act(rt.app.content.scroll(-10)))
  contentView.bindOp("content-view.page-down", act(rt.app.content.scroll(10)))
  hub.add contentView

  let programMenu = newOperationTable[ContextTarget, RuntimeOutcome]("menu",
    proc(): bool = rt.app.menu.isOpen)
  programMenu.bindOp("menu.focus-previous", act(rt.app.menu.moveHighlight(-1)))
  programMenu.bindOp("menu.focus-next", act(rt.app.menu.moveHighlight(1)))
  programMenu.bindOp("menu.enter-folder", act do:
    discard rt.app.menu.enterFolder())
  programMenu.bindOp("menu.leave-folder", act do:
    discard rt.app.menu.leaveFolder())
  programMenu.bindOp("menu.close", act(rt.app.menu.escape()))
  programMenu.bindOp("menu.accept", act do:
    let vm = rt.app.menu
    let chosen = vm.highlightedItem()
    let picked = vm.activate()
    if picked.ran:
      rt.runMenuAction(picked.action, outcome)
    else:
      rt.sayRefusal(chosen))
  hub.add programMenu

  # --- The context menu -----------------------------------------------------
  let menu = newOperationTable[ContextTarget, RuntimeOutcome]("context-menu",
    proc(): bool = rt.app.contextMenu.open)
  menu.bindOp("context-menu.focus-previous", act(rt.app.contextMenu.move(-1)))
  menu.bindOp("context-menu.focus-next", act(rt.app.contextMenu.move(1)))
  menu.bindOp("context-menu.focus-first", act(rt.app.contextMenu.moveToEnd(last = false)))
  menu.bindOp("context-menu.focus-last", act(rt.app.contextMenu.moveToEnd(last = true)))
  menu.bindOp("context-menu.accept", act do:
    let chosen = rt.app.contextMenu.choose(-1)
    if chosen.chosen and ContextActionOperations[chosen.action].len > 0:
      discard rt.operations.invoke(
        TerminalCall(name: ContextActionOperations[chosen.action],
                     target: chosen.target, pointer: true, menu: true), outcome))
  menu.bindOp("context-menu.close", act(rt.app.contextMenu.close()))
  for o in Catalogue:
    if o.name.startsWith("context-menu.") and not menu.holds(o.name):
      menu.bindOp(o.name, inert)
  hub.add menu

  # --- The focused pane -----------------------------------------------------
  proc focusedOn(pane: PaneKind): bool =
    if rt.prompt.open: return false
    let (had, focused) = rt.focus.focusedPane()
    had and focused == pane

  let files = newOperationTable[ContextTarget, RuntimeOutcome]("pane:fileTree",
    proc(): bool = focusedOn(paneFileTree))
  files.onEach(ListMoveOperations, ask(rt.runFilesKeyOperation(c.name, outcome)))
  files.onEach(["list.activate", "list.expand", "list.toggle-expand",
                "context-menu.open"],
               ask(rt.runFilesKeyOperation(c.name, outcome)))
  hub.add files

  # The editor's overwrite mode (`Insert`): the next typed character replaces
  # the one under the caret, and the caret turns from a bar into a block.
  let editor = newOperationTable[ContextTarget, RuntimeOutcome]("pane:editor",
    proc(): bool = focusedOn(paneEditor) and not rt.app.omnibar.isOpen and
                   not rt.editorBuffer().isNil and
                   not rt.app.editSession.isNil)
  editor.bindOp("input.toggle-overwrite", act do:
    let s = rt.app.editSession
    s.overwrite = not s.overwrite
    rt.note(if s.overwrite: "overwrite: typing replaces the character " &
                            "under the caret (Insert to insert again)"
            else: "insert: typing inserts at the caret"))
  hub.add editor

  let state = newOperationTable[ContextTarget, RuntimeOutcome]("pane:state",
    proc(): bool = focusedOn(paneState) and not rt.app.variables.isEmpty)
  state.onEach(ListMoveOperations & @["editor.scroll-half-page-down",
                                      "editor.scroll-half-page-up",
                                      "modal.return-to-normal",
                                      "list.clear-selection", "list.activate",
                                      "list.expand", "list.collapse",
                                      "list.toggle-expand", "context-menu.open",
                                      ShowValueOriginOperation],
               ask(rt.runVariablesKeyOperation(c.name, outcome)))
  hub.add state

  let tests = newOperationTable[ContextTarget, RuntimeOutcome]("pane:testResults",
    proc(): bool = focusedOn(paneTestResults) and rt.app.tests.loaded)
  tests.onEach(ListMoveOperations &
               @["list.activate", "list.activate-redirected",
                 "context-menu.open",
                 "tests.smart-open-or-record",
                 "tests.rerecord-test",
                 "tests.enter-last-recording",
                 "tests.run-without-recording",
                 "tests.open-test-in-current-tab",
                 "tests.go-to-source",
                 "tests.delete-recording"],
               ask(rt.runTestsKeyOperation(c.name, outcome)))
  hub.add tests

  # CTFEAT-M4: the CI pane's rows.
  let ciTable = newOperationTable[ContextTarget, RuntimeOutcome]("pane:ci",
    proc(): bool = focusedOn(paneCi) and rt.app.ci.loaded)
  ciTable.onEach(ListMoveOperations & @["list.activate"],
                 ask(rt.runCiKeyOperation(c.name, outcome)))
  hub.add ciTable

  # The Sequence Diagram's messages: the desktop component's keys.
  let sequenceTable = newOperationTable[ContextTarget, RuntimeOutcome](
    "pane:sequenceDiagram",
    proc(): bool = focusedOn(paneSequenceDiagram) and
                   not rt.sequenceDiagram.isNil)
  sequenceTable.onEach(@["list.focus-next", "list.focus-previous",
                        "list.focus-first", "list.focus-last",
                        "list.activate", "editor.scroll-line-down",
                        "editor.scroll-line-up"],
                       ask(rt.runSequenceDiagramKeyOperation(c.name, outcome)))
  hub.add sequenceTable

  proc problemsTable(owner: string; active: proc(): bool {.closure.}) =
    let t = newOperationTable[ContextTarget, RuntimeOutcome](owner, active)
    t.onEach(ListMoveOperations & @["list.activate"],
             ask(rt.runProblemsKeyOperation(c.name, outcome)))
    hub.add t
  problemsTable("pane:problems",
    proc(): bool = focusedOn(paneProblems) and rt.app.problems.loaded)

  let requests = newOperationTable[ContextTarget, RuntimeOutcome]("pane:requests",
    proc(): bool = focusedOn(paneRequests) and rt.app.requests.loaded)
  requests.onEach(ListMoveOperations & @["list.activate", "list.filter",
                                         "list.copy", "list.clear-selection"],
                  ask(rt.runRequestsKeyOperation(c.name, outcome)))
  hub.add requests

  let lowLevel = newOperationTable[ContextTarget, RuntimeOutcome]("pane:lowLevelCode",
    proc(): bool = focusedOn(paneLowLevelCode) and rt.app.lowLevel.loaded)
  lowLevel.onEach(ListMoveOperations & @["list.activate", "list.copy",
                                         "list.clear-selection",
                                         "debugger.step-over", "debugger.step-into",
                                         "debugger.reverse-step-over",
                                         "debugger.reverse-step-into"],
                  ask(rt.runLowLevelKeyOperation(c.name, outcome)))
  hub.add lowLevel

  let verification = newOperationTable[ContextTarget, RuntimeOutcome]("pane:verification",
    proc(): bool = focusedOn(paneVerification) and rt.app.verification.loaded)
  verification.onEach(ListMoveOperations & @["list.activate"],
                      ask(rt.runVerificationKeyOperation(c.name, outcome)))
  hub.add verification

  # PLAT-59: Pixel History and the Shader Debugger's rows.
  let visual = newOperationTable[ContextTarget, RuntimeOutcome]("pane:visual",
    proc(): bool = focusedOn(panePixelHistory) or focusedOn(paneShaderDebug))
  visual.onEach(["list.focus-next", "list.focus-previous", "list.focus-first",
                 "list.focus-last", "list.focus-page-down", "list.focus-page-up",
                 "list.activate", "context-menu.open"], ask do:
    let (_, focused) = rt.focus.focusedPane()
    rt.runVisualKeyOperation(focused, c.name, outcome))
  visual.bindOp("pixel-history.show-value-origin", act do:
    # K76 by name (the palette, a user's key): the pressed row, else the
    # selected one.
    let at = if c.pointer: int(c.target.index)
             else: rt.app.pixelHistory.selected
    rt.runContextAction(caPixelShowValueOrigin,
                        ContextTarget(pane: panePixelHistory,
                                      index: int64(at)), outcome))
  visual.bindOp("pixel-history.activate", act do:
    if not c.pointer:
      return false
    discard rt.actOnVisual(VisualAct(kind: vaHistoryActivate,
                                     index: int(c.target.index)), outcome))
  visual.bindOp("shader-debug.step", act do:
    var button: ShaderButton
    try: button = parseEnum[ShaderButton](c.target.text)
    except ValueError: return false
    discard rt.actOnVisual(VisualAct(kind: vaShaderStep, button: button),
                           outcome))

  let constraints = newOperationTable[ContextTarget, RuntimeOutcome]("pane:constraints",
    proc(): bool = focusedOn(paneConstraints) and rt.app.constraints.loaded)
  constraints.onEach(ListMoveOperations & @["list.activate", "list.copy"],
                     ask(rt.runConstraintsKeyOperation(c.name, outcome)))
  hub.add constraints
  hub.add visual

  # PLAT-59: the Video Player's own keys while it is focused (its rows and its
  # picker's and magnifier's layers are `overlay_rows`').
  let player = newOperationTable[ContextTarget, RuntimeOutcome]("pane:videoPlayer",
    proc(): bool = rt.videoPlayerFocused)
  for action in VpaTogglePlay .. VpaJumpEnd:
    closureScope:
      let playerAct = action
      player.bindOp(VideoPlayerOperations[playerAct],
                    act(rt.playerAction(playerAct, outcome)))
  player.bindOp("video-player.toggle-picker", act(rt.togglePicker(outcome)))
  player.bindOp("video-player.cancel-picker", ask do:
    if not (rt.app.frameViewer.magnified or rt.app.frameViewer.transport.picker):
      return false
    rt.cancelPicker(outcome)
    true)
  for (name, dx, dy) in [("video-player.move-magnifier-left", -1, 0),
                         ("video-player.move-magnifier-right", 1, 0),
                         ("video-player.move-magnifier-up", 0, -1),
                         ("video-player.move-magnifier-down", 0, 1)]:
    closureScope:
      let (mx, my) = (dx, dy)
      player.bindOp(name, ask do:
        if not rt.app.frameViewer.magnified:
          return false
        let step = try: max(1, parseInt(c.argument)) except ValueError: 1
        rt.moveMagnifier(mx * step, my * step, outcome)
        true)
  player.bindOp("video-player.select-pixel", act do:
    if not c.pointer:
      return false
    rt.selectPixelAtCell(c.target.column, c.target.line, outcome))
  player.bindOp("video-player.commit-pick", ask do:
    if not rt.app.frameViewer.magnified:
      return false
    rt.commitMagnifier(outcome)
    true)
  hub.add player

  # PLAT-52: the Terminal Output pane's own keys while it is focused.
  let terminalOutput = newOperationTable[ContextTarget, RuntimeOutcome]("pane:terminalOutput",
    proc(): bool = focusedOn(paneTerminalOutput) and rt.terminalOutputFocused)
  terminalOutput.bindOp("terminal-output.toggle-view", act(rt.toggleTerminalView(outcome)))
  terminalOutput.onEach(["view.scroll-left", "view.scroll-right"], act do:
    if not rt.app.terminalOutput.screenShown:
      return false
    rt.stepTerminalWrite((if c.name == "view.scroll-left": -1 else: 1), outcome))
  hub.add terminalOutput

  # PLAT-55: the docked Problems pane, pressed while shown, takes the list
  # keys too (`dockKeys`).
  problemsTable("dock:problems",
    proc(): bool = not rt.prompt.open and rt.hasDockKeys and
      rt.dockKeys == paneProblems and rt.app.problems.loaded and
      rt.paneAreaOf(paneProblems).width > 0)

  # --- The command line's field ---------------------------------------------
  let prompt = newOperationTable[ContextTarget, RuntimeOutcome]("command-line",
    proc(): bool = rt.prompt.open)
  prompt.onEach(["input.copy", "input.cut"], act do:
    if rt.prompt.buffer.len > 0:
      rt.copyToClipboard(rt.prompt.buffer, "the command line")
      if c.name == "input.cut":
        discard rt.prompt.moveCursor(KeyEnd)
        while rt.prompt.buffer.len > 0:
          discard rt.prompt.backspace())
  prompt.bindOp("input.paste", act do:
    if not rt.holdPaste(ptPrompt, resolutionOf(c)): rt.pasteIntoField(ptPrompt))
  const PromptEdits = [("input.commit", "Enter"), ("input.cancel", "Esc"),
                       ("input.delete-backward", "Backspace"),
                       ("input.delete-forward", "Delete"),
                       ("input.move-left", "Left"), ("input.move-right", "Right"),
                       ("input.move-start", "Home"), ("input.move-end", "End"),
                       ("input.history-previous", "Up"),
                       ("input.history-next", "Down"), ("input.complete", "Tab")]
  for (name, key) in PromptEdits:
    closureScope:
      let editKey = key
      prompt.bindOp(name, act(rt.runPromptKey(editKey, outcome)))
  for o in Catalogue:
    if o.name.startsWith("input.") and not prompt.holds(o.name):
      prompt.bindOp(o.name, act(rt.note("`" & c.fullName & "` is not available in the command line")))
  hub.add prompt

  # --- What an element's press runs (`pointer_rows`), and a hosted pane's row ---
  let elements = newOperationTable[ContextTarget, RuntimeOutcome]("elements")
  template onTarget(name: string; body: untyped) =
    ## An operation that acts on an element: the row a press hit-tested, or a
    ## hosted pane's row. From a key there is no element here: it says so.
    elements.bindOp(name, act do:
      if not c.pointer or c.menu:
        return false
      body)
  onTarget("calltrace.go-to-call"):
    outcome.jumpsToCall = true
    outcome.callIndex = c.target.index
    rt.rebuildFocus()
    discard rt.focus.focusPaneKind(paneCalltrace)
  onTarget("calltrace.toggle-call"):
    outcome.togglesCall = true
    outcome.callIndex = c.target.index
  onTarget("event-log.jump"):
    outcome.requestClick(PaneClickRequest(kind: pcEventJump, index: c.target.index,
                                          tick: c.target.tick, path: c.target.path,
                                          line: c.target.line, text: c.target.text))
  onTarget("event-log.show-content"):
    rt.showContent("event #" & $c.target.index & " at tick " & $c.target.tick &
                     (if c.target.path.len > 0:
                        "  " & c.target.path & ":" & $c.target.line
                      else: ""),
                   c.target.text, outcome = outcome)
  onTarget("event-log.sort"):
    outcome.requestClick(PaneClickRequest(
      kind: pcEventOrder,
      order: rt.app.eventLog.order.clickedHeader(EventLogColumn(c.target.index))))
  onTarget("variables.toggle-expand"):
    discard rt.app.variables.toggleNode(c.target.path)
  onTarget("variables.value-history"):
    outcome.requestClick(PaneClickRequest(kind: pcValueHistory, path: c.target.path))
  onTarget("variables.value-origin"):
    outcome.requestClick(PaneClickRequest(kind: pcValueOrigin, path: c.target.path))
  onTarget("variables.load-more"):
    discard rt.app.variables.expandMore(c.target.path)
  onTarget("history.seek-to-tick"):
    outcome.requestClick(PaneClickRequest(kind: pcSeek, tick: c.target.tick))
  onTarget("file-tree.open"):
    outcome.requestClick(PaneClickRequest(kind: pcOpenFile, path: c.target.path))
  onTarget("file-tree.toggle-folder"):
    outcome.requestClick(PaneClickRequest(kind: pcToggleFolder, path: c.target.path))
  onTarget("file-tree.activate"):
    rt.activateFilesRow(c.target.index.int, outcome)
  # What the other panes' elements run (`pointer_rows`, and the operation a
  # button carries), the procedures their presses always ran.
  onTarget("scratchpad.add-value"):
    outcome.requestClick(PaneClickRequest(kind: pcScratchpadAdd,
                                          values: @[(c.target.expression,
                                                     c.target.text)]))
  onTarget("point-list.select"):
    rt.app.points.selected = int(c.target.index)
  onTarget("scratchpad.remove"):
    outcome.requestClick(PaneClickRequest(kind: pcScratchpadRemove,
                                          index: int(c.target.index)))
  onTarget("vcs.open-file-diff"):
    outcome.requestClick(PaneClickRequest(kind: pcVcsDiff, path: c.target.path,
                                          text: c.target.text,
                                          behaviour: c.target.token))
  onTarget("vcs.toggle-commit"):
    outcome.requestClick(PaneClickRequest(kind: pcVcsCommit,
                                          index: int(c.target.index)))
  onTarget("search.open-result"):
    outcome.requestClick(PaneClickRequest(kind: pcSearchResult,
                                          index: int(c.target.index),
                                          path: c.target.path))
  onTarget("terminal-output.jump-to-write"):
    discard rt.terminalWriteJump(int(c.target.index), outcome)
  onTarget("requests.select"):
    discard rt.actOnRequests(RequestsAct(kind: rakPress,
      position: int(c.target.index), nowMs: rt.scrollbars.clockMs), outcome)
    rt.keepRequestSelected(outcome)
  onTarget("requests.go-to-handler"):
    discard rt.actOnRequests(RequestsAct(kind: rakGoToHandler), outcome)
  for (name, which) in [("requests.filter-method", "method"),
                        ("requests.filter-status", "status")]:
    closureScope:
      let picker = which
      onTarget(name):
        let r = rt.actOnRequests(RequestsAct(kind: rakPickerMenu, text: picker),
                                 outcome)
        if r.menu.entries.len > 0:
          rt.openContextMenu(r.menu, c.target.line, c.target.column, outcome)
  onTarget("low-level.go-to-source-line"):
    discard rt.actOnLowLevel(LowLevelAct(kind: llaPress,
                                         index: int(c.target.index)), outcome)
  onTarget("low-level.toggle-sync"):
    discard rt.actOnLowLevel(LowLevelAct(kind: llaToggleSync), outcome)
  onTarget("verification.go-to-source"):
    discard rt.actOnVerification(VerificationAct(kind: vrPress,
                                                 key: c.target.token), outcome)
  onTarget("verification.run"):
    discard rt.actOnVerification(VerificationAct(kind: vrRun), outcome)
  onTarget("verification.stop"):
    discard rt.actOnVerification(VerificationAct(kind: vrStop), outcome)
  onTarget("constraints.go-to-source"):
    discard rt.actOnConstraints(ConstraintsAct(kind: cakOpen,
                                               index: int(c.target.index)), outcome)
  # The top bar's elements (`routeTopBarMouse`, K1 - K4) and a docked pane's
  # label (K8): what their presses always ran. From a key these decline, and
  # the walk goes on to the session's own entries.
  onTarget("menu.toggle"):
    if rt.app.menu.isOpen:
      rt.app.menu.close()
    else:
      rt.refreshMenuAvailability()
      rt.app.menu.open(keyboard = false)
  onTarget("palette.open-commands"):
    if not rt.app.omnibar.isOpen:
      rt.openOmnibar()
  onTarget("debugger.stop"):
    # M76: the toolbar's Stop — the same proc the menu item and the chord
    # run (`stopDebugging`); with no session it answers so.
    rt.app.hoveredStop = false
    if not rt.hasDebugSession:
      rt.note("Stop: " & NoDebugSessionReason)
    else:
      rt.stopDebugging(outcome)
  onTarget("session-tabs.activate"):
    # A click on a session tab switches to it; the switch is on the screen,
    # so nothing is echoed (PLAT-49 part B). PLAT-51: a welcome tab (or a
    # folder it became) is shown the same way.
    let at = rt.app.shell.stripTabAt(rt.app.welcomeTabs, int(c.target.index),
                                     rt.app.editorTabTitle)
    if at.isEditor:
      # D91: back to the editor; the Agent Harbor tabs stay open.
      rt.app.welcomeTabs.active = -1
      outcome.repaint = true
    elif at.isWelcome: rt.showWelcomeTab(at.welcomeIndex, outcome)
    else: rt.showSessionTab(at.sessionIndex, outcome)
  onTarget("session-tabs.close-tab"):
    # PLAT-49 part B: the tab's close control — the desktop's
    # `.session-tab-close` (Multi-Window-Tab-Management.md, rule 4: "Closing
    # a tab stops its backend and removes it"). The HOST closes a session it
    # opened — its engine with it (`sessionCloser`).
    let at = rt.app.shell.stripTabAt(rt.app.welcomeTabs, int(c.target.index),
                                     rt.app.editorTabTitle)
    if at.isEditor:
      discard   # D91: the editor's tab is never closed
    elif at.isWelcome:
      rt.closeWelcomeTabAt(at.welcomeIndex, outcome)
      rt.app.hoveredTab = -1
    else:
      let closed =
        if not rt.app.sessionCloser.isNil: rt.app.sessionCloser(at.sessionIndex)
        else: rt.app.shell.closeTab(at.sessionIndex)
      if closed:
        rt.app.hoveredTab = -1
  onTarget("agent-harbor.sessions"):
    # CTF-M3: the top bar's Agent Harbor item (and the palette's "Agent
    # Harbor: Sessions") opens the session list under the item.
    if not rt.app.agentHarbor.installed:
      rt.note("no Agent Harbor server is followed")
    else:
      var col = 0
      for seg in shellScreenOf(rt).topBarLayout.segments:
        if seg.part == tpAgentHarbor: col = seg.col
      rt.openContextMenu(rt.app.agentHarbor.menu(), 1, col, outcome)
  onTarget("agent-harbor.inbox"):
    # CTF-M7 4b: the top bar's bell (and the palette's "Agent Harbor: Inbox")
    # opens the inbox popover under the bell, or closes it.
    if rt.app.inboxPopover.open:
      rt.app.inboxPopover.open = false
      outcome.repaint = true
    else:
      rt.openInboxPopover(outcome)
  onTarget("agent-harbor.open-session"):
    # CTF-M3: a session list entry opens that session as a tab.
    let why = if rt.app.agentHarbor.open.isNil: "no Agent Harbor server is followed"
              else: rt.app.agentHarbor.open(c.target.text)
    if why.len > 0: rt.note(why)
    outcome.repaint = true
  onTarget("session-tabs.new"):
    # PLAT-51 deliverable 8 (Multi-Window-Tab-Management.md rule 3): the
    # strip's "+" opens a new tab showing the WELCOME SCREEN, as the
    # desktop's does — the performer File › New Trace Tab shares.
    rt.app.hoveredTabAdd = false
    rt.addTab(outcome)
  onTarget("layout.toggle-docked-pane"):
    # PLAT-49 part B: a click on a docked pane's label docks it open, or
    # closes it again (`LayoutBinding.toggleDockOpen`).
    rt.labelAction = rt.app.layoutBinding.toggleDockOpen(c.target.pane)
  hub.add elements

  # --- The session ----------------------------------------------------------
  let session = newOperationTable[ContextTarget, RuntimeOutcome]("session")
  # PLAT-70 Part C (Find-And-Incremental-Search.md §3, §4): the find session's
  # operations, onto the shared `FindVM`.
  session.onEach(["find.next", "find.previous"],
                 act(rt.walkFind(c.name == "find.next", outcome)))
  session.onEach(["find.close", "find.accept"], act(rt.acceptFind(outcome)))
  session.bindOp("find.cancel", act(rt.cancelFind(outcome)))
  session.bindOp("find.open-symbol-at-caret",
             act(rt.openFindSession(backward = false, symbol = true, outcome)))
  session.onEach(["find.next-selection-match", "find.previous-selection-match"],
                 act(rt.findSelectionMatch(c.name == "find.previous-selection-match",
                                           c.nowMs, outcome)))
  session.bindOp("find.open-replace",
             act(rt.openFindSession(backward = false, symbol = false, outcome,
                                    replace = true)))
  session.onEach(["find.replace-one", "find.replace-all",
                  "find.toggle-preserve-case"],
                 act(rt.replaceFind(c.name, c.nowMs, outcome)))
  session.onEach(["find.toggle-case", "find.toggle-whole-word",
                  "find.toggle-regex", "find.toggle-in-selection",
                  "find.yank-word"],
                 act(rt.changeFind(c.name, outcome)))
  session.bindOp("editor.toggle-read-only", act do:
      let buf = rt.editorBuffer()
      if buf.readOnly:
        # A CI log stays read-only, as the desktop's CI log tab does.
        rt.note(VirtualDocumentReadOnlyReason)
      else:
        buf.doc.setReadOnly(not buf.doc.isReadOnly)
        rt.note(if buf.doc.isReadOnly: "the editor is read-only"
                else: "the editor is writable — Ctrl+E makes it read-only again"),
    proc(): Enablement =
      if rt.editorBuffer().isNil:
        operationDisabled("there is no document in the editor to make writable")
      elif rt.editorBuffer().readOnly:
        operationDisabled(VirtualDocumentReadOnlyReason)
      else: AlwaysEnabled)
  session.bindOp("editor.toggle-tracepoint",
             act(rt.openTracepointEditorAt(rt.app.source.path, rt.editorCaretLine())))
  # Nim's compile-time tracing at the caret (`nim_tracing_vm`).
  session.onEach([TraceMacroOperation, TraceStaticBlockOperation,
                  TraceConstantOperation, TraceEvalOperation], act do:
    rt.runNimTrace(nimTraceActionOfOperation(c.name).action)
    outcome.repaint = true)
  # M76: the keymap's Stop (CUA's `Shift+F5`) — the menu item's proc.
  session.bindOp("debugger.stop", act(rt.stopDebugging(outcome)),
                 proc(): Enablement =
                   if rt.hasDebugSession: AlwaysEnabled
                   else: operationDisabled("Stop: " & NoDebugSessionReason))
  # The toolbar's run-to-entry: this terminal's jump to the recording's start.
  session.bindOp("debugger.run-to-entry", act(rt.performAction(kaJumpToStart, outcome)))
  # Soft word wrap: `Alt+Z` under CUA, View > Word Wrap, the palette.
  session.bindOp(ToggleWordWrapOperation, act(rt.toggleWordWrap(outcome)))
  # CTF-M7: the Agent Harbor inbox from anywhere in the window (the keymap's
  # global `Alt+]` / `Alt+[` rows), over the host's live inbox: the press
  # switches at once and opens the item's session tab; the server is told
  # behind it. With no Agent Harbor server, or nothing waiting, it is inert
  # and says why.
  for (name, next) in [("inbox.next", true), ("inbox.previous", false)]:
    closureScope:
      let forward = next
      session.bindOp(name, act do:
          let why = rt.app.agentHarbor.step(forward)
          if why.len > 0:
            rt.note(why)
            outcome.refused = why
          outcome.repaint = true,
        proc(): Enablement =
          if rt.app.agentHarbor.step.isNil:
            operationDisabled("no Agent Harbor server is followed")
          elif not rt.app.agentHarbor.canStep(forward):
            operationDisabled("nothing waits in the Agent Harbor inbox")
          else: AlwaysEnabled)
  session.bindOp(ToggleRenderWhitespaceOperation, act do:
    rt.note(rt.editorSettingsChanged([
      rt.app.editorSettings.applyEditorMenuAction(emaToggleRenderWhitespace)])))
  session.bindOp("editor.toggle-tab-moves-focus", act do:
    rt.tabMovesFocus = not rt.tabMovesFocus
    rt.note(if rt.tabMovesFocus: "Tab moves the focus (Ctrl+M again to indent)"
            else: "Tab indents"))
  session.bindOp("list.toggle-expand", ask(rt.callTraceTreeKey(c.name, outcome)))
  session.bindOp("list.expand", act do:
    if not rt.callTraceTreeKey(c.name, outcome):
      rt.performAction(kaExpandNode, outcome))
  session.bindOp("list.collapse", act do:
    if not rt.callTraceTreeKey(c.name, outcome):
      rt.performAction(kaCollapseNode, outcome))
  # PLAT-70 Part B (Horizontal-Overflow.md §5.3).
  session.bindOp("list.show-detail", act(rt.showDetail(outcome)))
  # PLAT-70 Part E: the focused Variables pane takes it above; from anywhere
  # else (the palette) it says where it works.
  session.bindOp(ShowValueOriginOperation, act do:
    rt.note("Show Value Origin works on the variable selected in the " &
            "Variables pane"))
  # PLAT-70 Part B (§5.2): the Event Log is the table whose columns resize.
  session.bindOp("table.resize-column",
             act(rt.resizeEventLogColumn(c.argument, outcome)))
  session.bindOp("list.copy", act do:
    let (text, what) = rt.focusedRowText()
    if text.len == 0: rt.note("nothing is selected here to copy")
    else: rt.copyToClipboard(text, what))
  session.bindOp("list.focus-previous", act(rt.performAction(kaScrollLineUp, outcome)))
  session.bindOp("list.focus-next", act(rt.performAction(kaScrollLineDown, outcome)))
  session.bindOp("list.focus-page-up", act(rt.performAction(kaHalfPageUp, outcome)))
  session.bindOp("list.focus-page-down", act(rt.performAction(kaHalfPageDown, outcome)))
  # PLAT-70 (Horizontal-Overflow.md §4.4): the output panes' view.
  session.onEach(["view.scroll-left", "view.scroll-right", "view.scroll-left-half",
                  "view.scroll-right-half", "view.scroll-to-line-start"],
                 act do:
                   discard rt.runViewOperation(c.name, outcome))
  session.bindOp("help.keyboard-shortcuts", act(rt.showShortcutReference(outcome)))
  # K37: the status line's location, copied (its press carries this name).
  session.bindOp("status.copy-path", act do:
    let colon = rt.app.location.rfind(':')
    if colon <= 0:
      rt.note("there is no current file to copy the path of")
    else:
      let path = rt.app.location[0 ..< colon]
      rt.copyToClipboard(path, "the path " & path))
  session.bindOp("help.check-key-delivery", act do:
    rt.keyCheck = startCheck()
    rt.note("keys check: press keys to see how they arrive; Esc ends the check"))
  session.onEach(["menu.open", "menu.toggle", "menu.open-folder"], act do:
    rt.runMenuOperation(c.name, c.argument))
  session.bindOp("layout.reveal-next-docked", act(rt.cycleReveal(outcome)))
  # Layout-Gestures §5.2–§5.3: the tiling gestures and the arrange mode.
  proc gestureOp(rt: TuiRuntime; name: string): TerminalAction =
    (proc(c: TerminalCall; outcome: var RuntimeOutcome): bool =
       result = rt.performGesture(name, edgeFallback = c.argument == "edge")
       outcome.repaint = true)
  for name in LayoutGestureOperations:
    session.bindOp(name, gestureOp(rt, name))
  proc arrangeOp(rt: TuiRuntime; ev: ArrangeEvent): TerminalAction =
    (proc(c: TerminalCall; outcome: var RuntimeOutcome): bool =
       rt.arrangeEvent(ev)
       outcome.repaint = true
       true)
  for (name, ev) in [("layout.arrange-mode", aeEnter),
                     ("layout.arrange-resize", aeResize),
                     ("layout.arrange-resize-keep", aeKeep),
                     ("layout.arrange-resize-cancel", aeCancel),
                     ("layout.arrange-leave", aeLeave)]:
    session.bindOp(name, arrangeOp(rt, ev))
  session.bindOp("layout.undo", act do:
    if not rt.layoutBindingEnabled():
      return false
    rt.note(rt.app.layoutBinding.undoLayout().message)
    rt.rebuildFocus())
  session.bindOp("layout.redo", act do:
    if not rt.layoutBindingEnabled():
      return false
    rt.note(rt.app.layoutBinding.redoLayout().message)
    rt.rebuildFocus())
  session.bindOp("layout.move-pane-to-new-window", act do:
    rt.note("the terminal has one window; a pane cannot move to another"))
  # PLAT-47: `Esc` CANCELS A GESTURE IN FLIGHT — a drag's drop tint and ghost
  # go, a held divider snaps back, and nothing is committed.
  session.bindOp("layout.cancel-drag", act do:
    if not rt.layoutBindingEnabled():
      return false
    let cancelled = rt.app.layoutBinding.cancelGesture()
    rt.rebuildFocus()
    rt.note(cancelled.message)
    outcome.detail = cancelled.message)
  # PLAT-57: `search.find-in-files(query?)` — with a pattern, the search;
  # without, the pane and its field (`Ctrl+Shift+F`).
  session.bindOp("search.find-in-files", act do:
    if c.argument.len > 0: rt.runFindInFiles(c.argument, outcome)
    else: rt.openFindInFiles(outcome))
  # Build-Output-Pane.md §3.11: `Ctrl+Shift+B` — the build task picker.
  session.bindOp("build.run", act(rt.note(rt.openBuildTaskPicker())))
  # PLAT-60: Alt+1, the desktop's `aLowLevel1` — the Low Level Code pane
  # beside the source.
  session.bindOp("view.low-level-code", act(rt.openLowLevelCode(outcome)))
  # Generated-Code-Listing §13.4: the View menu's "View Disassembly" is the
  # same pane — the stop's machine code, the generated C's for a Nim
  # recording — and "View Generated C Source" the listing of the C the
  # source under the caret compiled to, in that pane, cross-referenced with
  # the source. Both did nothing on every surface until 2026-11-12.
  session.bindOp("view.disassembly",
    act do:
      # The machine code, not the generated C listing a View Generated C
      # Source left in the pane: until 2026-11-26 this only opened the pane,
      # so after the C the listing stayed C (in the terminal and in both
      # editors).
      if not rt.editServices.showDisassembly.isNil:
        rt.editServices.showDisassembly()
      rt.openLowLevelCode(outcome))
  session.bindOp("view.generated-c-source",
    act do:
      let (path, line) = rt.generatedCodeSubject()
      if rt.app.modes.product == pmEdit and
         not rt.editServices.compileGeneratedCode.isNil:
        # HSF-E11: Edit mode's C is the compiler's, made now. The pane opens
        # at once, saying it is compiling; the listing follows when the
        # compile settles (the host's poll), its anchored row in view.
        let why = rt.editServices.compileGeneratedCode(GeneratedCTarget,
                                                       path, line)
        if why.len > 0:
          rt.note(why)
          outcome.refused = why
        else:
          rt.openLowLevelCode(outcome)
          rt.note("compiling " & path.extractFilename & " to C (the saved " &
                  "file) beside the source")
        return
      if rt.editServices.showGeneratedCode.isNil:
        rt.note("View Generated C Source: this window has no recording to " &
                "read the generated C from")
        outcome.refused = rt.app.notification
        return
      let why = rt.editServices.showGeneratedCode(GeneratedCTarget, path, line)
      if why.len > 0:
        rt.note(why)
      else:
        rt.openLowLevelCode(outcome)
        # The rows the caret's line compiled to, in view: the row the listing
        # anchored to the caret (`showGeneratedListing`'s active row).
        let m = rt.app.lowLevel
        if m.activeRow >= 0:
          rt.revealAnchoredRow(m.activeRow)
        else:
          rt.revealLowLevelRow(if m.executionRow >= 0: m.executionRow
                               else: m.linkedRow)
        rt.note("Generated C of " & path.extractFilename & " beside the source"),
    proc(): Enablement =
      let path = rt.generatedCodeSubject().path
      let editing = rt.app.modes.product == pmEdit and
                    not rt.editServices.compileGeneratedCode.isNil
      if not editing and rt.editServices.showGeneratedCode.isNil:
        operationDisabled("View Generated C Source: this window has no " &
                          "recording to read the generated C from")
      elif not path.endsWith(".nim"):
        operationDisabled("View Generated C Source: " &
          (if path.len == 0: "there is no file in the editor"
           else: path.extractFilename & " is not a Nim source"))
      else: AlwaysEnabled)
  # Editor-Hosted-Front-Ends §E15: Toggle Macro Expansion — on the call a
  # menu or a hosted pane's heading names (`c.target`), else at the command
  # context's line (an editor's cursor, the caret, the stop). It has no
  # default chord, as on the desktop: the source's right-click menu offers it
  # (`caToggleMacroExpansion`), and a user's row or the `:` line reach it.
  session.bindOp("editor.toggle-macro-expansion",
    act do:
      if c.target.path.len > 0 and c.target.line > 0:
        rt.toggleMacroExpansionAt(c.target.path, c.target.line, outcome)
      else:
        let (path, line) = rt.generatedCodeSubject()
        rt.toggleMacroExpansionAt(path, line, outcome),
    proc(): Enablement =
      if rt.app.toggleMacroExpansion.isNil:
        operationDisabled("Toggle Macro Expansion: this window has no " &
                          "recording to expand a macro of")
      else: AlwaysEnabled)
  session.bindOp("view.source-code", act do:
    discard rt.focus.focusPaneKind(paneEditor)
    # The layout binding is the terminal's own arrangement; a session hosted
    # by an editor has none (the editor owns the source window, and the pane
    # server answers this operation with `source/show`). Writing through it
    # unguarded took the pane server down (codetracer-pm issue 2026-11-12).
    if rt.layoutBindingEnabled():
      rt.app.layoutBinding.focus = paneEditor
    rt.note("the source"))
  # PLAT-55 (EMT-D22): `F8` / `Shift+F8` in Edit mode, `Ctrl+Alt+N` /
  # `Ctrl+Alt+P` — the desktop's `aGotoNextError` / `aGotoPreviousError`.
  session.onEach(["problems.next", "problems.previous"], act do:
    rt.problemsCommand((if c.name == "problems.next": pcmNext else: pcmPrevious),
                       -1, outcome))
  # PLAT-57 (§5.3): `F4` / `Shift+F4`, `Alt+G N` / `Alt+G P`.
  session.onEach(["search.next-result", "search.previous-result"], act do:
    rt.stepFindInFiles((if c.name == "search.next-result": 1 else: -1), outcome))
  # PLAT-57: `Alt+C` / `Alt+W` / `Alt+R` in Find in Files' field (the omnibox
  # on `:grep`, `searchInputFocus`) — the toggle flips and a search that ran
  # runs again.
  session.onEach(["search.toggle-case", "search.toggle-whole-word",
                  "search.toggle-regex"], act do:
    rt.note(if rt.app.toggleSearchOption.isNil:
              "Find in Files needs a recording or a project to search"
            else: rt.app.toggleSearchOption(c.name)))
  # The palette's openers (`Ctrl+P`, `Ctrl+Shift+P`, `Ctrl+Shift+O`, `Ctrl+T`).
  for o in Catalogue:
    if paletteQueryOf(o.name).ok:
      session.bindOp(o.name, act do:
        outcome.action = kaCommandPalette
        rt.openOmnibar(paletteQueryOf(c.name).query))
  # Everything the terminal's action vocabulary has.
  for (operation, _) in OperationActions:
    let (name, _) = splitOperation(operation)
    if not session.holds(name):
      session.bindOp(name, act do:
        let action = actionOfOperation(c.fullName)
        if action == kaNone: return false
        rt.performAction(action, outcome))
  hub.add session

proc runOperation(rt: TuiRuntime; res: EditingResolution; nowMs: int64;
                  outcome: var RuntimeOutcome) =
  ## **THE TERMINAL'S DISPATCH** of a resolved operation: the editing vocabulary
  ## onto the editor's document, everything else through the operation tables.
  ## An operation the terminal does not perform, or one that is disabled now, is
  ## INERT AND SAYS SO (Input-Routing IR-6).
  outcome.repaint = true
  if '.' notin res.operation:
    let buf = rt.editorBuffer()
    if buf.isNil:
      rt.note("`" & res.operation & "` needs a document in the editor")
    else:
      rt.runEditorOperation(buf, res, nowMs, outcome)
    return
  if rt.operations.isNil:
    rt.buildOperationTables()
  let call = TerminalCall(name: res.operation, argument: res.argument,
                          args: res.args, nowMs: nowMs)
  let answer = rt.operations.invoke(call, outcome)
  case answer.kind
  of oiRan: discard
  of oiDisabled:
    rt.note(answer.reason)
    outcome.refused = answer.reason
  of oiAbsent:
    rt.note("`" & call.fullName & "` (" & operationLabelOf(res.operation) &
            ") is not available in the terminal")
    outcome.refused = rt.app.notification

proc runResolution(rt: TuiRuntime; res: EditingResolution; nowMs: int64;
                   outcome: var RuntimeOutcome) =
  ## What a resolution does on this terminal: an operation is dispatched, a
  ## character goes into the focused text element, a pending prefix and the
  ## reason for nothing are shown (§6.1 step 5).
  case res.kind
  of erPending:
    rt.note(rt.router.pendingLabel)
    outcome.repaint = true
  of erNothing:
    case res.reason
    of nrPrefixAbandoned:
      rt.note("")
      outcome.repaint = true
    of nrPrefixTimedOut:
      rt.note("")
      outcome.repaint = true
    of nrDisabled:
      # Mode-Transitions §8.1: inert in this product mode, and SAID — the
      # operation, the mode it needs, the chord that switches.
      rt.note(rt.router.inertNote(res, rt.sessionFacts, rt.scopePath,
                                  rt.navMode))
      outcome.repaint = true
    else: discard
  of erCharacter:
    outcome.repaint = true
    if rt.app.omnibar.isOpen:
      rt.app.omnibar.typeText(res.character)
    elif rt.prompt.open:
      rt.runPromptKey(res.character, outcome)
    elif rt.agentFieldInput().len > 0:
      # CTF-M13: typed into the shown session's focused field.
      discard rt.app.agentHarbor.fieldText(rt.shownAgentSession, res.character)
    else:
      let buf = rt.editorBuffer()
      if not buf.isNil and rt.editorFocused:
        rt.runEditorOperation(buf, res, nowMs, outcome)
  of erOperation:
    # CTF-M3: an operation of the shown session's activity runs on it.
    let session = rt.shownAgentSession
    # CTF-M13: first its fields' (the composer's focus key, and while a
    # field has the focus, the input table's: Enter sends, the cancel key
    # leaves, a paste takes the clipboard's first line).
    if session.len > 0 and not rt.app.agentHarbor.fieldOperation.isNil:
      if res.operation == "input.paste" and rt.agentFieldInput().len > 0:
        if not rt.holdPaste(ptAgentHarborField, res):
          rt.pasteIntoField(ptAgentHarborField)
        outcome.repaint = true
        return
      if rt.app.agentHarbor.fieldOperation(session, res.operation):
        outcome.repaint = true
        return
    if session.len > 0 and not rt.app.agentHarbor.activityOperation.isNil and
       rt.app.agentHarbor.activityOperation(session, res.operation):
      outcome.repaint = true
      return
    rt.runOperation(res, nowMs, outcome)

proc runPromptKey(rt: TuiRuntime; key: string;
                  outcome: var RuntimeOutcome) =
  ## One editing step of the open command line or find field: `key` is a
  ## canonical name of one of the keys `command_line.applyKey` reads
  ## (`Enter`, `Esc`, `Backspace`, the arrows, `Tab`) or a character. The
  ## router decided the key is this; the prompt's model performs it.
  let before = rt.prompt.buffer
  let cursorBefore = rt.prompt.cursor
  let findField = rt.findPromptOpen and rt.app.find.open
  if findField and rt.app.find.fieldSelected:
    # §3.2: a seed is selected in the field, so the first typed character
    # replaces it (and a delete removes it).
    if isFieldDeleteKey(key):
      rt.fillFieldWith("")
      rt.findFieldEdited(outcome)
      outcome.repaint = true
      return
    if key.len > 0 and not isFieldMoveKey(key):
      rt.fillFieldWith("")
    rt.app.find.fieldSelected = false
  let line = if isFieldCommitKey(key): rt.prompt.buffer else: ""
  let cla = rt.prompt.applyKey(key, rt.promptCandidates())
  outcome.repaint = true
  if findField and rt.prompt.open and
     (rt.prompt.buffer != before or rt.prompt.cursor != cursorBefore):
    rt.findFieldEdited(outcome)
  case cla
  of claUnhandled:
    discard
  of claSubmitted:
    rt.runPromptLine(line, outcome)
    # A §4.3 COMMAND MAY RESOLVE TO A LOCAL ACTION, and `quit` does. Routed
    # through the SAME `applyLocalAction` the key path uses rather than
    # answered here, so `:quit` and `Ctrl+Q` cannot end a session
    # differently.
    if outcome.action != kaNone:
      discard rt.applyLocalAction(outcome.action, outcome)
    discard rt.modal.applyModalEvent(meCommit)
    # K19: a refused Files name keeps its field open, with the name typed.
    if rt.filesReprompt.len > 0:
      discard rt.openPrompt(pkCommand)
      discard rt.prompt.insert(rt.filesReprompt)
      rt.prompt.message = rt.app.notification
      rt.filesReprompt = ""
  of claCancelled:
    discard rt.modal.applyModalEvent(meCancel)
    # K19: Escape on a Files name field or Delete question cancels it.
    rt.note(rt.cancelFilesField())
    if findField:
      # The field's own `Esc`: each base's native exit (§3.5) — CUA's keeps
      # the match (OQ-F1), the others restore.
      let buf = rt.editorBuffer()
      if not buf.isNil:
        if rt.router.base == bkCua:
          rt.revealFind(buf, rt.app.find.accept(buf.doc), outcome)
        else:
          let (top, leftCol) = rt.app.find.cancel(buf.doc)
          rt.syncCaretFrom(buf)
          rt.setFindView(buf, top, leftCol, outcome)
  else:
    discard before

proc handleTokenUnwatched(rt: TuiRuntime; token: string;
                          nowMs: int64): RuntimeOutcome =
  ## ONE input token, end to end.
  ##
  ## The order is the §4.1/§4.2 order and each step is here because leaving it
  ## out changes an observable behaviour:
  ##
  ##   0. **A mouse report is not a key, and it goes to the layout binding.**
  ##      PLAT-6, and only when a binding is enabled — see `routeMouseReport`
  ##      for the precedence rule and `enableLayoutBinding` for the opt-in.
  ##      Ahead of the keys because a report is not one: `keyName` answers ""
  ##      for it, so taking it here removes nothing from the router or from an
  ##      open prompt.
  ##   1. **The terminal's own widgets, outside the keymap**: a gesture in
  ##      flight takes `Esc` (PLAT-47), a new tab's Welcome Screen its form
  ##      (PLAT-51), an event's content overlay and the program menu every key
  ##      while open (PLAT-48/49/50), the focused terminal output its few keys
  ##      (PLAT-52), and `:keys check` reports keys instead of running them.
  ##   2. **Every other key goes through the router** (PLAT-68, Base-Keymaps
  ##      §6.1): `routeKey` resolves the key's canonical name against this
  ##      terminal's scope path (`scopePath`, read off the `isonim-tui` focus
  ##      tree) and facts, and `runResolution` runs the answer. An open prompt
  ##      is a pushed layer of that same router, so its keys — `Esc`, `Enter`,
  ##      `Backspace`, the arrows, every printable character (CTUI-10: `Space`
  ##      included, or `:goto 4500` lost its spaces) — resolve to the prompt's
  ##      operations or to characters typed into it, and the router owns the
  ##      pending-chord timeout.
  result = RuntimeOutcome(repaint: false, quit: false, awaitsMove: false,
                          action: kaNone, detail: "")
  rt.lastToken = token
  rt.lastKey = rt.keyOf(token)
  # PLAT-61: THE FOCUSED SHELL TAKES EVERY KEY (CodeTracer-Shell.md §7.5),
  # Alt chords whole, ahead of everything that would read the key as
  # CodeTracer's — except after its prefix (`Ctrl+]`), whose next key falls
  # through to the rest of this proc.
  if rt.shellOwnsToken(token) and rt.routeTokenToShell(token, result):
    return
  # PLAT-51: ALT + A KEY arrives as ONE `ESC <byte>` token (the framer,
  # `host/terminal_driver.feed`). An Alt chord the router resolves to
  # something here (the desktop's `Alt+T`, Emacs's `M-f`, CUA's `Alt+Up`, a
  # user's row) is taken as the chord; any other is the key alone, which is
  # what the framer delivered before it framed Alt.
  # A PLUGIN'S Alt chord (`Ctrl+Alt+k`, the `ESC 0x0b` a terminal sends for
  # it) is a chord the terminal binds too, through the plugin pass.
  if token.len == 2 and token[0] == '\x1b' and token[1] != '\x1b' and
     not rt.app.menu.isOpen and not rt.app.content.open and
     not rt.terminalInfo.open and
     rt.probeKey(rt.lastKey).kind == erNothing and
     (rt.plugins.isNil or rt.plugins.claimsKey.isNil or
      not rt.plugins.claimsKey(rt.lastKey)):
    return rt.handleTokenUnwatched(token[1 .. 1], nowMs)
  # PLAT-71: `:terminal-info` takes every token while it is open.
  if rt.terminalInfo.open:
    rt.handleTerminalInfoToken(token, nowMs, result)
    return

  # PLAT-6's MOUSE HALF, ROUTED HERE AND ONLY WHEN A BINDING IS ENABLED. The
  # decoder is not even CALLED without one, so with the flag off this is one
  # predicate on a nil field and the token takes exactly the path it has always
  # taken: `keyName` answers "" for a mouse report and `keymap.resolve` reports
  # `krNone`, which is why a mouse has been inert in this front-end until now.
  # PLAT-48: THE TOP BAR, AN OPEN MENU AND AN OPEN OMNIBAR TAKE THE MOUSE
  # FIRST — a press on row 0 or in a dropdown is never a layout gesture —
  # and the pointer merely passing over the screen (`?1003` motion, no
  # button) is theirs or nobody's: it never repaints a frame for nothing.
  block:
    let (isMouse, event) = decodeMouse(token)
    if isMouse:
      rt.pointerClockMs = nowMs
      # MC.1: every release ends a press, whichever widget takes the report.
      if event.kind == mekRelease and not rt.app.textDrag:
        rt.app.editorPointer.counter.noteRelease()
    # PLAT-51 (Native-Front-End-Parity.md §1, CodeTracer-TUI.md §4.4): SHIFT
    # IS THE TERMINAL'S. Most terminals bypass mouse reporting while Shift is
    # held, so their own selection and menu work; one that DELIVERS a
    # Shift-modified report finds the TUI standing down exactly as the
    # browser build's handlers do on Shift — no menu, no drag, no focus, no
    # repaint. (`--no-mouse` stays the whole-session escape.)
    #
    # THE ONE EXCEPTION IS THE WHEEL (Horizontal-Overflow.md §4.3): a
    # delivered Shift + vertical wheel scrolls sideways, as it does on the
    # desktop and GPUI — best effort, because many terminals keep that
    # gesture for their own scrollback and never report it.
    if isMouse and event.shift:
      if event.kind == mekPress and event.button in {mbWheelUp, mbWheelDown}:
        var sideways = event
        sideways.shift = false
        sideways.button = if event.button == mbWheelUp: mbWheelLeft
                          else: mbWheelRight
        if rt.routeHorizontalWheel(sideways, result):
          return
      rt.lastToken = token
      return
    if isMouse:
      # PLAT-49 part B: the pointer's passing is the auto-hide hover's too.
      if event.kind == mekMotion and event.button != mbLeft and
         rt.layoutBindingEnabled():
        rt.autoHidePointer(event, nowMs, result)
      # PLAT-70 Part B (Horizontal-Overflow.md §5.3): and a truncated table
      # cell's tooltip clock; a press hides a shown tooltip.
      if event.kind == mekMotion and event.button != mbLeft:
        rt.cellHoverPointer(event, nowMs, result)
      elif event.kind == mekPress and rt.dismissCellHover():
        result.repaint = true
      # Test-Results-Pane.md §9.6: a Test Results control's title on the
      # status line while the pointer is over it; a press ends the hover.
      if event.kind == mekMotion and event.button != mbLeft:
        rt.testsHoverPointer(event, result)
        if not (rt.app.menu.isOpen or rt.app.omnibar.isOpen or rt.prompt.open or
                rt.app.textDrag):
          rt.routeGutterHover(event, result)
      elif event.kind == mekPress and rt.app.testsHover.len > 0:
        rt.app.testsHover = ""
        result.repaint = true
      # PLAT-50: an open right-click menu or content overlay first — it is
      # over everything, the top bar included.
      if rt.routeOverlayMouse(event, result):
        return
      # PLAT-52: a press held on a Terminal Output scrubber, likewise.
      if rt.routeTerminalDrag(event, result):
        return
      # PLAT-51: the open frame viewer's own scrubber (it is over the panes).
      if rt.routeFrameViewerMouse(event, result):
        return
      # PLAT-59: a press held on one of the Video Player's scrubbers.
      if rt.routeVideoPlayerDrag(event, result):
        return
      # PLAT-70 Part H: every pane's scrollbars — a held thumb or paging
      # press, a press on a bar, and the hover states and fade wakes of any
      # motion (Scrollbar-Scrubbers.md §7.4).
      if rt.layoutBindingEnabled() and
         rt.routeScrollbars(event, nowMs, result):
        return
      # PLAT-51: and on the Variables pane's column separator.
      if rt.routeVariablesResize(event, result):
        return
      # PLAT-70 Part B: and on an Event Log column separator.
      if rt.routeEventLogResize(event, result):
        return
      if rt.routeTextDrag(event, result):
        return
      if rt.routeTopBarMouse(event, result):
        return
      # PLAT-51: a new tab's Welcome Screen owns the body.
      if rt.routeWelcomeMouse(event, result):
        return
      # CTF-M13: and an Agent Harbor session's tab its controls.
      if rt.routeAgentTabMouse(event, result):
        return
      if event.kind == mekMotion and event.button != mbLeft:
        return
    elif rt.dismissCellHover():
      # PLAT-70 Part B (Horizontal-Overflow.md §5.3): a key hides a shown
      # tooltip.
      result.repaint = true
  if rt.layoutBindingEnabled():
    let (isMouse, event) = decodeMouse(token)
    if isMouse:
      rt.routeMouseReport(event, result)
      return
  # PLAT-51: a new tab's Welcome Screen takes its keys (its form, the
  # arrows, Enter); everything else falls through.
  if rt.routeWelcomeKey(token, result):
    return

  # PLAT-50: an event's content overlay and the program menu (PLAT-48/49) are
  # the terminal's own widgets over their ViewModels: their rows are pushed
  # layers (`overlay_rows`), and the menu owns every key while open, with its
  # type-to-select.
  if rt.app.content.open and
     rt.overlayTakes(rt.keyOf(token), ContentViewTable, nowMs, result):
    return
  if rt.app.menu.isOpen:
    rt.handleMenuKey(token, nowMs, result)
    return

  # PLAT-68: `:keys check` — every key is reported, none is run, until Esc.
  let name = rt.keyOf(token)
  if rt.keyCheck.active:
    if endsKeyCheck(name):
      var bound: seq[string] = @[]
      for b in rt.router.effective.rows:
        if b.chords.len == 1: bound.add b.chords[0]
      for b in rt.router.user.rows:
        if b.chords.len == 1: bound.add b.chords[0]
      rt.note(rt.keyCheck.report(bound))
      rt.keyCheck = KeyCheck()
    elif name.len > 0:
      rt.keyCheck.note(name)
      let res = rt.probeKey(name)
      rt.note(arrivalLine(name, case res.kind
        of erOperation: (if res.argument.len > 0:
                           res.operation & "(" & res.argument & ")"
                         else: res.operation)
        of erCharacter: "types `" & res.character & "`"
        of erPending: "starts " & res.spelling & "…"
        of erNothing: ""))
    result.repaint = true
    return

  # EXTENSIBILITY-MODEL §11.7: PLUGINS, DECIDED FROM WHAT THEY PUSHED. The
  # recovery chord is observed before any layer is resolved, so no binding
  # can take it; each `Escape` is still delivered as usual. Host modal
  # layers — the prompt, the omnibar, an overlay — rank above every plugin
  # layer, so a plugin sees no key while one is open. A key routed to a
  # plugin is consumed here, in this turn; the plugin answers it later.
  var recovery = false
  if not rt.plugins.isNil and name.len > 0:
    let lower = name.toLowerAscii
    if lower in ["escape", "esc"] and not rt.escapeCounted:
      recovery = rt.plugins.observeEscape(
        if rt.keyArrivedMs > 0: rt.keyArrivedMs else: -1'i64)
    if not recovery and not rt.prompt.open and not rt.app.omnibar.isOpen and
       not rt.app.content.open:
      # THE CANONICAL NAME, NOT ITS LOWER CASE: `J` and `j` are two keys
      # here (`G` is a command, `g` is not), and a plugin's binding names one
      # of them (`key_names.bindingKeyName`).
      var route = rt.plugins.routeLayerKey(name)
      if not route.consumed:
        var userBound = false
        for b in rt.router.user.rows:
          if b.chords.len == 1 and b.chords[0] == name:
            userBound = true
        if not userBound:
          route = rt.plugins.routeStaticKey(name)
      if route.consumed:
        if route.note.len > 0: rt.note(route.note)
        result.repaint = true
        return
  # A FOCUSED PLUGIN PANE'S VIEW takes the keys its vocabulary entry reads
  # (a list's arrows and Enter, a checkbox's Space): `applyKey` runs on the
  # pushed tree in the host and the plugin is sent the `view-event`. Every
  # other key is the terminal's, and one that moves the focus off the pane
  # gives the focus back to the built-in panes.
  let pluginPane = rt.contributedFocus()
  if pluginPane.len > 0 and not rt.plugins.isNil and
     not rt.plugins.paneKey.isNil and name.len > 0 and
     not rt.prompt.open and not rt.app.omnibar.isOpen and
     not rt.app.content.open and
     name.toLowerAscii notin ["tab", "shift+tab", "backtab", ":"]:
    if rt.plugins.paneKey(pluginPane, name):
      result.repaint = true
      return
  let focusBefore = rt.focus.focusedPane()
  # EVERY OTHER KEY GOES THROUGH THE ROUTER (Base-Keymaps §6.1): the
  # canonical name, this terminal's scope path and facts, the shared
  # resolver; the answer is dispatched by `runResolution`.
  let resolved = rt.routeKey(name, nowMs)
  if resolved.kind == erNothing and resolved.reason == nrUnbound:
    let why = rt.readOnlyKeyRefusal(name, nowMs)
    if why.len > 0:
      rt.note(why)
      result.repaint = true
  rt.runResolution(resolved, nowMs, result)
  if pluginPane.len > 0 and rt.layoutBindingEnabled() and
     (rt.focus.focusedPane() != focusBefore or
      name.toLowerAscii in ["tab", "shift+tab", "backtab"]):
    rt.app.layoutBinding.focusContributed = ""
  if recovery:
    # §11.7.6: the third `Escape` within a second popped every plugin layer;
    # the recovery dialog says which plugins held the keyboard.
    let (title, body) = rt.plugins.control(@["recovery-dialog"])
    rt.showContent(title, body, false, result)
    result.repaint = true

proc observeEscapePress*(rt: TuiRuntime; arrivedMs = -1'i64): RuntimeOutcome =
  ## An `Escape` press that is not a key (`terminal_driver.dekEscapePress`):
  ## the second `ESC` of a pair read in one burst, which the keymap reads as
  ## one `Esc`. Counted towards the plugins' recovery chord, as every `Esc`
  ## key is (`handleTokenUnwatched`), and nothing else: three Escapes pressed
  ## while the loop was busy are still the chord.
  if rt.plugins.isNil or rt.plugins.observeEscape.isNil:
    return
  if rt.plugins.observeEscape(arrivedMs):
    let (title, body) = rt.plugins.control(@["recovery-dialog"])
    rt.showContent(title, body, false, result)
    result.repaint = true

proc inboxPopoverTakes(rt: TuiRuntime; token: string;
                       outcome: var RuntimeOutcome): bool =
  ## CTF-M7 4b: while the inbox popover is open it takes Esc (it closes) and
  ## every mouse press: one inside it reaches the panel (a row opens its
  ## session and closes the popover), one outside closes it. Everything else
  ## goes on as usual, so the window's keys, Alt+] and Alt+[ among them,
  ## still work.
  if not rt.app.inboxPopover.open: return false
  if token == "\e":
    rt.app.inboxPopover.open = false
    outcome.repaint = true
    return true
  let (isMouse, event) = decodeMouse(token)
  if not isMouse: return false
  if event.kind != mekPress: return true
  let a = rt.app.inboxPopover.area
  outcome.repaint = true
  if event.row >= a.row and event.row < a.row + a.height and
     event.col >= a.col and event.col < a.col + a.width and
     not rt.app.agentHarbor.inboxPress.isNil:
    if rt.app.agentHarbor.inboxPress(event.row - a.row, event.col - a.col) == ipOpened:
      rt.app.inboxPopover.open = false
  else:
    rt.app.inboxPopover.open = false
  true

proc handleToken*(rt: TuiRuntime; token: string; nowMs: int64): RuntimeOutcome =
  ## ONE input token, end to end (`handleTokenUnwatched`), noting whether it
  ## wrote a status-line message of its own: in the screen-reader mode that
  ## message is what the keystroke had to say, and the focus announcement
  ## does not replace it (Terminal-Adaptation §9.4 SR-D7).
  if rt.inboxPopoverTakes(token, result):
    return
  let before = rt.app.notification
  result = rt.handleTokenUnwatched(token, nowMs)
  if rt.app.notification != before and rt.app.notification.len > 0:
    rt.eventWroteNote = true

# ---------------------------------------------------------------------------
# The screen
# ---------------------------------------------------------------------------

proc scheduleHighlights*(rt: TuiRuntime) =
  ## Before a frame: bring the active buffer's held spans up to its current
  ## version, and ask for a parse of that version if none is current or in
  ## flight. Never waits — §11's third rule — so the frame draws whatever is
  ## known, and the answer arrives through `deliverHighlight`.
  if rt.app.modes.product != pmEdit or rt.app.editSession.isNil:
    return
  let buf = rt.app.editSession.activeBuffer()
  if buf.isNil:
    return
  # The buffer's own viewport height, not `sourcePaneRows`: that one builds
  # the whole shell model to find a rectangle, and this runs every frame.
  let rows = buf.doc.viewportRows + HighlightWindowSlack
  buf.highlights.refreshHeld(buf.doc, buf.viewportTop, rows)
  if buf.highlights.needsRequest(buf.doc):
    let req = highlightRequestFor(buf.doc, buf.serial)
    buf.highlights.noteRequested(req)
    if rt.editServices.requestHighlight.isNil:
      buf.highlights.installHighlight(buf.doc, computeHighlight(req),
                                      buf.viewportTop, rows)
    else:
      rt.editServices.requestHighlight(req)

proc deliverFileJob*(rt: TuiRuntime; res: FileJobResult): bool =
  ## A file answer arrived. Reconciled against the buffer it was made for
  ## (`file_io_producer.answerFor`); a read the buffer's edits made stale is
  ## discarded rather than installed over them, and a write marks the buffer
  ## saved as of the bytes that were written. `true` when a frame should be
  ## drawn.
  if rt.app.editSession.isNil:
    return false
  for buf in rt.app.editSession.buffers:
    if buf.path == res.job.path and buf.serial == res.job.bufferSerial:
      if buf.doc.version < res.job.version:
        return false
      let answer = buf.doc.answerFor(res, buf.fileReport)
      if answer.install:
        discard buf.doc.applyChangeSet(answer.change, 0)
      if answer.saved:
        # `loadedText` is "the bytes on disk" — the ones this answer is
        # about, never the buffer's current text, which may have moved while
        # the write ran. See `markSaved`.
        #
        # THE BUFFER STOPS BEING DIRTY AND GOES ON OUTRUNNING THE RECORDING,
        # and those are two predicates rather than one: `recordedText` is NOT
        # touched, because §2.1's staleness is about whether the bytes differ
        # from what was RECORDED, and a save makes a recording MORE stale.
        # Asserted in `test_edit_mode_source.nim` ("a saved edit is still an
        # edit the recording predates") and through the shipped binary in
        # `tests/real_terminal/test_real_edit_mode.nim`.
        buf.markSaved(answer.savedText)
      if answer.install:
        rt.app.editSession.refreshEditedPaths()
      rt.note(answer.note)
      return true
  false

proc runFileJob(rt: TuiRuntime; job: FileJob) =
  ## Submit to the host's worker, or — with none — do the job inline and
  ## deliver it, down the same path.
  if not rt.editServices.submitFileJob.isNil:
    rt.editServices.submitFileJob(job)
    return
  var res = FileJobResult(job: job)
  case job.kind
  of fjRead:
    if rt.editServices.readFile.isNil:
      res.message = ":e! has no reader in this session"
    else:
      let r = rt.editServices.readFile(job.path)
      res.ok = r.ok
      res.text = r.text
      res.message = r.message
  of fjWrite:
    if rt.editServices.writeFile.isNil:
      res.message = ":w has no writer in this session"
    else:
      let w = rt.editServices.writeFile(job.path, job.text)
      res.ok = w.ok
      res.message = w.message
  discard rt.deliverFileJob(res)

proc deliverHighlight*(rt: TuiRuntime; res: HighlightResult): bool =
  ## A parse arrived from the host's worker. Installed into the buffer it
  ## was asked for — reconciled against that buffer's timeline when the
  ## document moved while it was in flight — and `true` when a frame should
  ## be drawn. A result for a buffer that is gone, or for an earlier opening
  ## of the same file, is refused: it names a timeline this session no longer
  ## has.
  if rt.app.editSession.isNil:
    return false
  for buf in rt.app.editSession.buffers:
    if buf.path == res.request.path and buf.serial == res.request.bufferSerial:
      if buf.doc.version < res.request.version:
        return false
      buf.highlights.installHighlight(buf.doc, res, buf.viewportTop,
                                      buf.doc.viewportRows +
                                        HighlightWindowSlack)
      return true
  false

proc contributedFocus*(rt: TuiRuntime): string =
  ## The plugin pane that has the keyboard, or "" — read off the binding
  ## (`LayoutBinding.focusContributed`), and only while that pane is on
  ## screen.
  if not rt.layoutBindingEnabled(): return ""
  let id = rt.app.layoutBinding.focusContributed
  if id.len == 0: return ""
  let g = rt.layoutGeometry()
  if not g.projection.regionForContributed(id).isEmptyArea or
     (not g.openDock.isEmptyArea and g.openDockContributed == id) or
     (g.revealing and g.revealContributed == id):
    return id
  ""

proc syncContributedPanes*(rt: TuiRuntime): bool =
  ## A plugin's panes go into the layout when the plugin first activates and
  ## the layout does not hold them (`LayoutBinding.placeContributedPane`): a
  ## tab beside a core pane, the user's tabs left showing. Whether the layout
  ## changed. A pane the layout already holds — placed, docked, or restored
  ## from a saved arrangement — is left where it is, and one the user closed
  ## stays closed.
  if rt.plugins.isNil or rt.plugins.panes.isNil or
     not rt.layoutBindingEnabled():
    return false
  let b = rt.app.layoutBinding
  # THE USER'S REMOVALS, BOTH WAYS: remembered ones read in once, new ones
  # (`:close-pane` on a plugin pane) written back.
  if not rt.plugins.closedPanes.isNil and not rt.closedPanesLoaded:
    rt.closedPanesLoaded = true
    for id in rt.plugins.closedPanes():
      rt.closedPanesPersisted.add id
      if id notin b.closedContributed: b.closedContributed.add id
  if not rt.plugins.setPaneClosed.isNil:
    for id in b.closedContributed:
      if id notin rt.closedPanesPersisted:
        rt.closedPanesPersisted.add id
        rt.plugins.setPaneClosed(id, true)
  if b.interaction.kind in GestureInteractions:
    return false
  # NOT WHILE A HOST MODAL IS OPEN: placing re-derives the focus ring, and a
  # ring rebuilt under an open prompt took the prompt's pushed layer with it
  # (measured: Enter and Esc stopped reaching `:`, every later key was typed
  # into a prompt that could not be submitted). The next frame after it
  # closes places the pane.
  if rt.prompt.open or rt.app.omnibar.isOpen or rt.app.content.open or
     rt.app.menu.isOpen:
    return false
  for pane in rt.plugins.panes():
    if not pane.running: continue
    if b.placeContributedPane(pane.id, pane.title).status == lasApplied:
      result = true
  if result:
    rt.afterLayoutCommit()
    rt.rebuildFocus()

proc showContributedPane(rt: TuiRuntime; id: string): bool =
  ## `:plugins show <id>` with a layout: the pane is placed if it is not,
  ## its tab is selected and it takes the focus.
  if not rt.layoutBindingEnabled() or rt.plugins.isNil or
     rt.plugins.panes.isNil:
    return false
  var known = false
  var title = id
  for p in rt.plugins.panes():
    if p.id == id:
      known = true
      title = p.title
  if not known: return false
  let b = rt.app.layoutBinding
  let r = contributedRef(id)
  var kept: seq[string] = @[]
  for c in b.closedContributed:
    if c != id: kept.add c
  b.closedContributed = kept
  # SHOWN AGAIN, SO NO LONGER CLOSED — in later sessions either.
  if id in rt.closedPanesPersisted:
    var still: seq[string] = @[]
    for c in rt.closedPanesPersisted:
      if c != id: still.add c
    rt.closedPanesPersisted = still
  if not rt.plugins.setPaneClosed.isNil:
    rt.plugins.setPaneClosed(id, false)
  if b.layout.dockedIndex(r) >= 0:
    discard b.dispatch(cmdRestoreDocked(r))
  elif not b.layout.tree.contains(r):
    discard b.placeContributedPane(id, title)
  discard b.dispatch(cmdActivateTab(r))
  b.focusOn(r)
  rt.afterLayoutCommit()
  rt.rebuildFocus()
  true

proc contributedPaneModel(rt: TuiRuntime; model: var ShellModel) =
  ## The plugin panes' rows and the decorations on the source document, from
  ## what the plugins last pushed (`PluginsService`). A contributed pane the
  ## layout holds whose extension is not loaded gets no view, and the shell
  ## says so in its slot.
  model.focusedContributed = rt.contributedFocus()
  if rt.plugins.isNil:
    return
  if not rt.plugins.panes.isNil and not rt.plugins.paneView.isNil:
    var loaded: seq[string] = @[]
    for p in rt.plugins.panes(): loaded.add p.id
    var ids = allContributedPanes(model.layout)
    if rt.layoutBindingEnabled():
      # A docked extension pane is drawn too when it is shown open or
      # revealed, so every pane the arrangement knows gets its view.
      for id in allContributedPanes(rt.app.layoutBinding.layout):
        if id notin ids: ids.add id
    for id in ids:
      if id in loaded:
        let v = rt.plugins.paneView(id)
        model.contributedViews[id] = ContributedPaneView(
          lines: v.lines, cursor: v.cursor, stale: v.stale)
  if not rt.plugins.decorations.isNil and model.source.path.len > 0:
    # §11.4.5: a source the user made writable and edited is reconciled
    # against its edit timeline; one never edited is at `InitialVersion`.
    let buf = rt.editorBuffer()
    let marks =
      if not buf.isNil and buf.path == model.source.path and
         buf.doc.timeline.version != InitialVersion and
         not rt.plugins.decorationsIn.isNil:
        rt.plugins.decorationsIn(model.source.path, buf.doc.timeline)
      else:
        rt.plugins.decorations(model.source.path)
    for d in marks:
      model.sourceDecorations.add SourceDecorationMark(
        line: d.line, glyph: d.glyph, text: d.text, plugin: d.plugin)
  if not rt.plugins.markers.isNil and model.source.path.len > 0:
    for d in rt.plugins.markers(model.source.path):
      model.sourceMarkers.add SourceDecorationMark(
        line: d.line, glyph: d.glyph, text: d.text, plugin: d.plugin)

proc sequenceDiagramArea(rt: TuiRuntime): CellArea =
  ## The Sequence Diagram below its strip, or an empty rectangle when the
  ## pane is not on screen.
  let under = rt.paneAreaOf(paneSequenceDiagram)
  CellArea(col: under.col, row: under.row + 1, width: under.width,
           height: rt.paneBodyRows(paneSequenceDiagram))

proc syncSequenceDiagram(rt: TuiRuntime) =
  ## Bind the Sequence Diagram to the active session while the pane is on
  ## screen, as the desktop binds it when `Content.SequenceDiagram` mounts
  ## (`ui/panel_host.nim`): once per session ViewModel, so a switch to
  ## another session binds that one, and a session not launched yet (no
  ## ViewModel) leaves it unbound.
  let area = rt.sequenceDiagramArea()
  if area.width <= 0 or area.height <= 0:
    return
  let slot = rt.app.shell.activeSlot()
  if slot.isNil or not slot.sequenceDiagramIsLive():
    rt.sequenceDiagram = nil
    return
  if rt.sequenceDiagram.isNil or
     rt.sequenceDiagram.vm != slot.sequenceDiagramVM():
    rt.sequenceDiagram = slot.mountSequenceDiagramPane()
    rt.sequenceView = initTuiSequenceViewState(area.height)

proc sequenceDiagramLines*(rt: TuiRuntime): seq[string] =
  ## The Sequence Diagram's frame for the pane's current rectangle
  ## (`renderTuiSequenceDiagram` over the bound ViewModel), binding the
  ## session first when the pane has just come on screen. Empty when the
  ## pane is not on screen or has nothing to draw from. The view's viewport
  ## takes the number of messages the frame showed, so the keys keep the
  ## selected one in it.
  rt.syncSequenceDiagram()
  if rt.sequenceDiagram.isNil:
    return
  let area = rt.sequenceDiagramArea()
  if area.width <= 0 or area.height <= 0:
    return
  let frame = renderTuiSequenceDiagram(rt.sequenceDiagram.vm, rt.sequenceView,
                                       area.width, area.height)
  if frame.visibleEnd >= frame.visibleStart:
    rt.sequenceView.viewportRows =
      max(1, frame.visibleEnd - frame.visibleStart + 1)
  frame.lines

proc shellScreenOf*(rt: TuiRuntime): ShellScreen =
  ## The whole frame for this runtime, at its current size.
  ##
  ## The MODE reaches the status bar through `modal_state.statusMode`, and the
  ## LAYOUT through `motions.layoutFor` — so `z` really replaces the tree with a
  ## single-pane one rather than merely noting that it was pressed.
  rt.scheduleHighlights()
  # PLAT-60: the editor's caret, told to the Low Level Code listing.
  rt.syncLowLevelCursor()
  # PLAT-70: the output panes' widths before the model is taken from them.
  rt.syncOutputViews()
  # PLAT-70 Part I: the table panes' views over this frame's fit.
  rt.syncTableViews()
  # Extensibility-Model.md §6: a plugin's panes are placed when it first
  # activates, before the frame is taken from the layout.
  discard rt.syncContributedPanes()
  var model = rt.app.shellModel(rt.width, rt.height)
  model.status.mode = statusMode(rt.modal.mode)
  # PLAT-68: the indicator's text is the router's (a pending prefix, a
  # pushed mode, the modal mode under Vim / Kakoune, else the base).
  rt.syncOverlayLayers()
  model.status.label = rt.router.statusLabel(rt.scopePath, rt.navMode)
  # Extensibility-Model.md §11.7.3: a plugin layer above the base names its
  # plugin in the indicator (host modal layers rank above it and keep theirs).
  if not rt.plugins.isNil and not rt.prompt.open and
     not rt.app.omnibar.isOpen and not rt.app.content.open:
    let layer = rt.plugins.layerLabel()
    if layer.len > 0: model.status.label = layer
  # PLAT-68: the Debug-mode editor's document — painted as the Edit pane
  # once writable, and its selection over the recording's source while not;
  # PLAT-70: its horizontal view, the caret followed.
  rt.editorPaneModel(model, follow = true)
  # The multi-process Sequence Diagram, rendered from the session's
  # `SequenceDiagramVM` for the rectangle it is painted into.
  model.sequenceLines = rt.sequenceDiagramLines()
  if rt.shownZoom.active or rt.hostingPane:
    # `layout.zoom`: the zoomed pane's region of the SAME tree, so
    # `projectLayout`'s totality checks apply to the zoomed screen unchanged.
    model.layout = rt.zoomedTreeOf(model.layout)
    model.docked = rt.zoomedDocked(model.docked)
  # §11.7.3: the plugins' status items, beside the last note rather than
  # under it: a note stays until the next one, so items shown only without
  # one were gone after the first command of a session.
  let pluginStatus = if rt.plugins.isNil: "" else: rt.plugins.statusText()
  if rt.app.notification.len > 0:
    model.status.notification = rt.app.notification
    if pluginStatus.len > 0:
      model.status.notification.add "  " & pluginStatus
  elif not rt.plugins.isNil:
    model.status.notification = pluginStatus
  # Test-Results-Pane.md §9.6: the hovered control's title, over the
  # notification while the pointer is on the control (the notification is
  # kept, and is what the line says again when it leaves).
  if rt.app.testsHover.len > 0:
    model.status.notification = rt.app.testsHover
  # PLAT-46: the focused pane gets the focused border role.
  let (hasFocus, focused) = rt.focus.focusedPane()
  model.hasFocus = hasFocus
  model.focused = focused
  # The plugin panes and decorations (Extensibility-Model.md §6, §11.4.4).
  rt.contributedPaneModel(model)
  if not rt.app.source.isEmpty:
    # A decoration on the CURRENT line says what it says on the status line
    # too, where a reader of the code can see it whatever the pane's width.
    for d in model.sourceDecorations & model.sourceMarkers:
      if d.line == rt.app.source.executionLine and d.text.len > 0:
        let note = d.plugin & ": " & d.text
        model.status.notification =
          if model.status.notification.len > 0:
            model.status.notification & "  " & note
          else: note
        break
  model.scrollbars = rt.scrollbarFrame()
  model.glyphs = glyphProfileOf(rt.caps)
  model.ambiguous = ambiguousPolicyOf(rt.caps)
  model.topBar.glyphs = model.glyphs
  model.topBar.mode = rt.caps.mode
  result = shellScreen(model, rt.width, rt.height)
  rt.topRows = result.topBarLayout.barRow
  rt.noteBarsPainted(result.bars)
  if rt.terminalInfo.open and result.styledRows.len == rt.height:
    # PLAT-71: `:terminal-info` over the body, top bar and status kept.
    var g = newStyledGrid(rt.width, rt.height)
    g.glyphs = model.glyphs
    g.ambiguous = model.ambiguous
    let area = terminalInfoArea(rt.width, rt.height)
    paintTerminalInfo(g, area, rt.terminalInfo, rt.terminalInfoBody())
    for r in area.row ..< area.row + area.height:
      result.styledRows[r] = g.rowSpans(r)
      result.rows[r] = g.rowText(r)
  if rt.prompt.open and result.rows.len > 0:
    # §3.3.6's prompt replaces the status row while it is open. Painted over the
    # finished screen rather than folded into `ShellModel`, because
    # `app/views/shell.nim` is CTUI-3's and knows nothing about a prompt; the
    # row is the one the status bar occupies, so nothing else moves.
    let last = result.rows.len - 1
    let text = promptText(rt.prompt, rt.width)
    result.rows[last] = text
    result.styledRows[last] = @[StyledSpan(text: text, style: PromptStyle)]

proc paneBodyRows*(rt: TuiRuntime; pane: PaneKind): int =
  ## How many rows `pane` has for its content on the CURRENT screen, under
  ## its tab strip (every pane has one since PLAT-49, and no title row
  ## below it): the rectangle `shell.paintPane` hands its painter, less the
  ## divider row a pane with a neighbour below gives up (`shell.paneFrame`).
  ## Zero when the pane is not on the screen.
  if rt.hostedRows.len > 0:
    return rt.hostedRows.getOrDefault(pane)
  let model = rt.app.shellModel(rt.width, rt.height)
  let layout = rt.zoomedTreeOf(model.layout)
  let body = bodyArea(rt.width, rt.height, rt.topRows)
  let projection = projectLayout(layout, body)
  for region in projection.regions:
    if region.pane == pane:
      let frame = paneFrame(region.area, body)
      return max(0, frame.box.height - 1)
  0

proc paneBodyCols*(rt: TuiRuntime; pane: PaneKind): int =
  ## How many columns `pane` has for its content on the CURRENT screen: the
  ## rectangle `shell.paintPane` hands its painter, less a right divider
  ## (`shell.paneFrame`). Zero when the pane is not on the screen. With the
  ## pane server, the editor window's width (`hostedCols`).
  if rt.hostedRows.len > 0:
    return rt.hostedCols.getOrDefault(pane)
  let model = rt.app.shellModel(rt.width, rt.height)
  let layout = rt.zoomedTreeOf(model.layout)
  let body = bodyArea(rt.width, rt.height, rt.topRows)
  let projection = projectLayout(layout, body)
  for region in projection.regions:
    if region.pane == pane:
      return max(0, paneFrame(region.area, body).box.width)
  0

proc editorBarShown*(rt: TuiRuntime): bool =
  ## PLAT-70: whether the editor's document is wider than its pane, so its
  ## horizontal bar takes the last row. The buffer is looked up, never
  ## opened: opening one asks `sourcePaneRows` for its height.
  if rt.app.editSession.isNil:
    return false
  let at = if rt.app.modes.product == pmEdit: rt.app.editSession.active
           else: rt.app.editSession.indexOfPath(rt.app.source.path)
  at >= 0 and at < rt.app.editSession.buffers.len and
    rt.app.editSession.buffers[at].hview.overflows

proc sourcePaneRows*(rt: TuiRuntime): int =
  ## How many rows the `editor` rectangle has on the CURRENT screen, minus its
  ## own title row.
  ##
  ## THE NUMBER `SourceVM.setViewport` HAS TO BE GIVEN, and it is a property of
  ## the projection rather than of the terminal.
  ## `SourceVM.followExecutionPointer` scrolls the window it was TOLD about, so
  ## a viewport taller than the pane's rectangle puts the execution line on a row
  ## the pane never draws. Measured on `calc` at 120x40 with the viewport taken
  ## from the terminal's height: the engine was on line 55 and the pane was
  ## showing lines 23-51, with no pointer anywhere on the screen.
  ##
  ## Zero when no profile gives the editor a rectangle, which the caller must
  ## clamp — `setViewport(0)` would hold no lines at all.
  if rt.hostedRows.len > 0:
    return rt.hostedRows.getOrDefault(paneEditor)
  let model = rt.app.shellModel(rt.width, rt.height)
  let layout = rt.zoomedTreeOf(model.layout)
  let projection = projectLayout(layout, bodyArea(rt.width, rt.height, rt.topRows))
  # PLAT-70: the horizontal bar takes the pane's last row while the
  # document is wider than the pane (Horizontal-Overflow.md §4.7) — a window
  # one row taller would put the execution line under it.
  let bar = rt.editorBarShown()
  # A CI log's toolbar takes the row under the title (`EditPaneModel.headRows`).
  let head = if rt.app.modes.product == pmEdit and
                rt.app.ciLogToolbars.len > 0: rt.app.editPaneModel().headRows
             else: 1
  for region in projection.regions:
    if region.pane == paneEditor:
      let rows = max(0, region.area.height - head)
      return if bar and rows >= 2: rows - 1 else: rows
  0

proc sourcePaneRowsFor(rt: TuiRuntime; path: string): int =
  ## `sourcePaneRows` for the document `path` rather than the shown one: the
  ## rows its lines get in the editor's rectangle, under its title and, for
  ## a CI log, its toolbar (`TuiApp.ciLogToolbars`) — whichever document is
  ## shown now. What a log followed in the background is placed by.
  if rt.hostedRows.len > 0:
    return rt.hostedRows.getOrDefault(paneEditor)
  let shownHead = if rt.app.modes.product == pmEdit and
                     rt.app.ciLogToolbars.len > 0:
                    rt.app.editPaneModel().headRows
                  else: 1
  let head = if rt.app.modes.product == pmEdit and
                rt.app.ciLogToolbars.getOrDefault(path).len > 0: 2
             else: 1
  max(0, rt.sourcePaneRows() + shownHead - head)

proc promptCursor*(rt: TuiRuntime): (bool, int, int) =
  ## Where the terminal should park its cursor: `(visible, row, col)`, 0-based.
  ##
  ## `(false, …)` when no prompt is open, in which case the driver leaves the
  ## cursor on the frame barrier — `docs/tui-testing.md` records why an app that
  ## moves it needs `waitForCursorAt` instead of `waitForCompleteFrame`, and a
  ## front-end with no prompt open should not pay that.
  if not rt.prompt.open:
    return (false, 0, 0)
  (true, max(0, rt.height - 1), cursorColumn(rt.prompt))

proc describe*(rt: TuiRuntime): string =
  ## One line for a diagnostic: mode, focus, size, negotiated capabilities.
  let (had, pane) = rt.focus.focusedPane()
  "mode=" & $rt.modal.mode &
    " focus=" & (if had: $pane else: "-") &
    " size=" & $rt.width & "x" & $rt.height &
    " " & describe(rt.caps)

proc retryOrigin*(rt: TuiRuntime; line: string): RuntimeOutcome =
  ## PLAT-50: run `o` (`line` "") or `:origin X` again, now that the host
  ## put the chain it asked for into the Origin ViewModel — the walk then
  ## moves (`awaitsMove`), or says why it cannot.
  if line.len > 0:
    rt.runPromptLine(line, result)
  else:
    rt.performAction(kaValueOrigin, result)
  result.repaint = true

# ---------------------------------------------------------------------------
# HSF-E1: a pane hosted by an editor (Editor-Hosted-Front-Ends §E5, §E6)
# ---------------------------------------------------------------------------
#
# The pane server shows each pane in an editor window of the editor's size.
# A pane's content is the terminal's own painting of that pane MAXIMIZED at
# that size (`z`'s one-pane layout), less the header, the pane's tab strip and
# the status row — the window's own frame names the pane. So the editor gets
# exactly the rows the terminal would draw at that size, from the same
# painters, and a click is read against the same rectangle the rows were
# painted into.

type
  PaneOpArgs* = object
    ## The arguments of a pane operation (`runPaneOperation`): whichever of
    ## them the operation names.
    index*: int64
    tick*: uint64
    path*: string
    line*: int
    text*: string

  PaneHotspot* = object
    ## A cell range of a hosted pane's row that does something when clicked
    ## (§E6): `[startCol, endCol)` in cells, the pane operation and its
    ## arguments.
    startCol*, endCol*: int
    operation*: string
    args*: PaneOpArgs

const
  PaneOperations* = [
    ("calltrace.go-to-call", "Go to this call"),
    ("calltrace.toggle-call", "Expand or collapse this call"),
    ("event-log.jump", "Go to this event"),
    ("variables.toggle-expand", "Expand or collapse this value"),
    ("variables.value-history", "Show this value's history"),
    ("variables.value-origin", "Show this value's origin"),
    ("variables.load-more", "Load more members"),
    ("history.seek-to-tick", "Go to this moment"),
    ("file-tree.open", "Open this file"),
    ("file-tree.toggle-folder", "Expand or collapse this folder"),
    ("tests.run-suite", "Run the project's tests"),
    ("tests.refresh-test", "Record this test again"),
    ("tests.open-test", "Open this test's recording"),
    ("low-level.go-to-source-line", "Go to this instruction's source line"),
    ("low-level.toggle-sync", "Turn source syncing on or off")]
    ## The operations a hosted pane's rows offer: what a click on the same
    ## cells of the terminal's pane does (`routeMouseReport`,
    ## `routePaneClick`), named so an editor can bind them.

proc hostedArea(height, width: int): CellArea =
  ## The rectangle a hosted pane's painter is handed: its heading row (row 0,
  ## which the terminal's tab strip covers and the editor does not show) and
  ## the `height` content rows under it.
  CellArea(col: 0, row: 0, width: width, height: height + 1)

proc hostedPaneRows*(rt: TuiRuntime; pane: PaneKind;
                     width, height: int): seq[StyledRow] =
  ## The `height` content rows of `pane` at `width` cells: the terminal's own
  ## screen with that pane maximized, without the header, the pane's strip
  ## and the status row.
  if width <= 0 or height <= 0:
    return @[]
  let savedZoom = rt.zoom
  let savedWidth = rt.width
  let savedHeight = rt.height
  rt.zoom = LayoutZoom(mode: zmRegion, pane: toPaneId(pane))
  rt.hostingPane = true
  rt.width = width
  rt.height = height + ChromeRows + 1
  try:
    let screen = rt.shellScreenOf()
    for r in HeaderRows + 1 .. HeaderRows + height:
      result.add (if r < screen.styledRows.len: screen.styledRows[r] else: @[])
  finally:
    rt.zoom = savedZoom
    rt.hostingPane = false
    rt.width = savedWidth
    rt.height = savedHeight

proc addRun(spots: var seq[PaneHotspot]; col: int; operation: string;
            args: PaneOpArgs) =
  ## Extend the hotspot ending at `col` when it is the same operation on the
  ## same target, else start one.
  if spots.len > 0 and spots[^1].endCol == col and
     spots[^1].operation == operation and spots[^1].args == args:
    spots[^1].endCol = col + 1
  else:
    spots.add PaneHotspot(startCol: col, endCol: col + 1,
                          operation: operation, args: args)

proc hostedHotspots*(rt: TuiRuntime; pane: PaneKind;
                     width, height: int): seq[seq[PaneHotspot]] =
  ## What a click on each cell of `pane`'s `height` content rows does, as
  ## hotspots per row — read off the same hit tests the terminal's mouse
  ## uses, against the rectangle `hostedPaneRows` painted.
  result = newSeq[seq[PaneHotspot]](max(0, height))
  if width <= 0 or height <= 0:
    return
  let area = hostedArea(height, width)
  case pane
  of paneFileTree:
    # K17 / K18: a row opens its file or opens or closes its folder, as a
    # press on the terminal's row does (`routePaneClick`).
    let tree = rt.app.fileTree
    if tree.isEmpty:
      return
    var g = newStyledGrid(area.col + area.width, area.row + area.height)
    let screen = paintFileTree(g, area, tree)
    if tree.entries.len == 0:
      # Edit mode's project listing (`installProjectListing`): a row is a
      # project file, which a press opens (`filesRowPath`, the path the
      # terminal's Files menu acts on). Until 2026-11-12 these rows offered
      # nothing, so an editor's click on Edit mode's Files pane did nothing.
      for r in 0 ..< height:
        let i = screen.entryIndexAt(r + 1)
        if i >= 0 and i < tree.files.len:
          result[r].add PaneHotspot(startCol: 0, endCol: width,
            operation: "file-tree.open", args: PaneOpArgs(path: rt.filesRowPath(i)))
      return
    for r in 0 ..< height:
      let i = screen.entryIndexAt(r + 1)
      if i < 0 or i >= tree.entries.len:
        continue
      let e = tree.entries[i]
      result[r].add PaneHotspot(startCol: 0, endCol: width,
        operation: (if e.isFolder: "file-tree.toggle-folder" else: "file-tree.open"),
        args: PaneOpArgs(path: e.path))
  of paneCalltrace:
    if rt.app.callTrace.isEmpty:
      return
    # Every cell is hit-tested against ONE measurement of the pane: measuring
    # it again per cell (width × height times) was half a second of every
    # publish — every resize, step and scroll the editor sent.
    let trace = rt.app.callTrace
    let geo = trace.callTraceGeometry(area)
    let lines = trace.bodyLines(area)
    for r in 0 ..< height:
      for c in 0 ..< width:
        let hit = trace.callTraceHitAt(area, geo, lines, r + 1, c,
                                       wantArg = false)
        case hit.kind
        of cthRow:
          result[r].addRun(c, "calltrace.go-to-call", PaneOpArgs(index: hit.index))
        of cthToggle:
          result[r].addRun(c, "calltrace.toggle-call", PaneOpArgs(index: hit.index))
        else: discard
  of paneEventLog:
    if not rt.app.eventLog.hasContent:
      return
    # One paint for every row: painting the log again per row (`height`
    # times) was a third of every publish.
    let screen = eventLogScreenIn(rt.app.eventLog, area)
    for r in 0 ..< height:
      let (ok, row) = screen.eventRowAtScreen(r + 1)
      if ok:
        let ev = row.event
        result[r].add PaneHotspot(startCol: 0, endCol: width,
          operation: "event-log.jump",
          args: PaneOpArgs(index: int64(ev.index), tick: ev.tick,
                           path: ev.file, line: ev.line, text: ev.content))
  of paneTestResults:
    # PLAT-53's controls — the ▶, each row's `⟳` and `⏵` — where its painter
    # drew them. The pane paints its rows from its area's first row (the
    # terminal hands it the rows under its strip, `testsPaneScreen`), so the
    # hosted rows are that area's from row 0.
    if not rt.app.tests.loaded:
      return
    let rows = CellArea(col: 0, row: 0, width: width, height: height)
    var g = newStyledGrid(width, height)
    let screen = paintTestResults(g, rows, rt.app.tests)
    for r in 0 ..< height:
      for c in 0 ..< width:
        let t = rt.app.tests.testsTargetAt(screen, rows, r, c)
        case t.kind
        of tpRun:
          result[r].addRun(c, "tests.run-suite", PaneOpArgs())
        of tpOpen:
          result[r].addRun(c, "tests.open-test",
                           PaneOpArgs(path: rt.app.tests.rows[t.row].testId))
        else: discard
  of paneLowLevelCode:
    # PLAT-60 / §E13: an instruction goes to the source line it came from,
    # as a press on the terminal's row does (`routePaneClick`) — the
    # debugger's move in Debug mode, the edited file's caret in Edit mode's
    # compiled C, which the editor is told with its position
    # (`source/show`); the header's `sync on` toggles syncing. Like Test
    # Results, the pane paints from its area's first row
    # (`lowLevelPaneScreen` hands it the rows under its strip). Until
    # 2026-11-13 these rows offered nothing, so a press in an editor's Low
    # Level Code pane did nothing.
    if not rt.app.lowLevel.loaded:
      return
    let rows = CellArea(col: 0, row: 0, width: width, height: height)
    var g = newStyledGrid(width, height)
    let screen = paintLowLevelCode(g, rows, rt.app.lowLevel)
    for r in 0 ..< height:
      for c in 0 ..< width:
        let t = rt.app.lowLevel.lowLevelTargetAt(screen, rows, r, c)
        case t.kind
        of ltInstruction:
          result[r].addRun(c, "low-level.go-to-source-line",
                           PaneOpArgs(index: int64(t.index)))
        of ltSync:
          result[r].addRun(c, "low-level.toggle-sync", PaneOpArgs())
        else: discard
  of paneMacroExpansion:
    # §E15: an expansion's heading closes it, as a press on the terminal's
    # heading does (`routePaneClick`): Toggle Macro Expansion on its call,
    # whose `{path, line}` the hotspot carries.
    if not rt.app.macroExpansion.loaded:
      return
    let rows = CellArea(col: 0, row: 0, width: width, height: height)
    var g = newStyledGrid(width, height)
    let screen = paintMacroExpansion(g, rows, rt.app.macroExpansion)
    for r in 0 ..< height:
      let i = rt.app.macroExpansion.macroExpansionRowAt(screen, rows, r, 0)
      if i < 0 or rt.app.macroExpansion.rows[i].kind != mpHeading:
        continue
      let heading = rt.app.macroExpansion.rows[i]
      for c in 0 ..< width:
        result[r].addRun(c, "editor.toggle-macro-expansion",
                         PaneOpArgs(path: heading.callPath,
                                    line: heading.callLine))
  of paneState:
    if rt.app.variables.isEmpty:
      return
    var g = newStyledGrid(width, height + 1)
    let screen = paintVariables(g, area, rt.app.variables)
    for r in 0 ..< height:
      let (anyRow, prow) = screen.rowAtScreenRow(r + 1)
      if not anyRow:
        continue
      case prow.kind
      of vrkHistory:
        result[r].add PaneHotspot(startCol: 0, endCol: width,
          operation: "history.seek-to-tick", args: PaneOpArgs(tick: prow.ticks))
      of vrkMore:
        result[r].add PaneHotspot(startCol: 0, endCol: width,
          operation: "variables.load-more", args: PaneOpArgs(path: prow.node.path))
      of vrkVariable:
        for c in 0 ..< width:
          case screen.controlAt(rt.app.variables, r + 1, c)
          of vcHistory:
            result[r].addRun(c, "variables.value-history",
                             PaneOpArgs(path: prow.node.path))
          of vcOrigin:
            result[r].addRun(c, "variables.value-origin",
                             PaneOpArgs(path: prow.node.path))
          of vcNone:
            if prow.expandable:
              result[r].addRun(c, "variables.toggle-expand",
                               PaneOpArgs(path: prow.node.path))
          else: discard
      else: discard
  else:
    discard

type
  HostedControl* = object
    ## One debugger control as an editor draws it (Editor-Hosted-Front-Ends
    ## §E11, `controls/state`): the terminal's top-bar control, its
    ## enablement and its tooltip, and the operation a press runs.
    id*, label*, tooltip*, operation*: string
    enabled*: bool
    nerd*, unicode*, text*: string
      ## Its three glyph renderings (`transport_icons`): the editor picks.

proc hostedControls*(rt: TuiRuntime): seq[HostedControl] =
  ## The debugger controls in the desktop toolbar's order, then Stop — what
  ## the terminal's top bar draws (`top_bar`), with the enablement it greys
  ## them by (`controlsEnabledOf`) and the tooltip it says on hover. A press
  ## is the operation the top bar's press runs (`operationOfClientAction`),
  ## so an editor's strip and the terminal's cannot differ.
  let enabled = rt.app.controlsEnabledOf()
  for i, c in TransportControls:
    result.add HostedControl(id: c.id, label: c.label,
      tooltip: transportTooltip(c.id, rt.chordOf(transportKeyAction(c.id))),
      operation: operationOfClientAction(c.clientAction),
      enabled: i < enabled.len and enabled[i],
      nerd: c.nerd, unicode: c.unicode, text: c.text)
  result.add HostedControl(id: StopControl.id, label: StopControl.label,
    tooltip: tooltipText(StopControl.label, rt.chordOfOperation("debugger.stop")),
    operation: "debugger.stop", enabled: rt.hasDebugSession,
    nerd: StopControl.nerd, unicode: StopControl.unicode, text: StopControl.text)

proc runTestsPaneOperation(rt: TuiRuntime; operation: string;
                           args: PaneOpArgs; outcome: var RuntimeOutcome) =
  ## PLAT-53's three controls pressed from an editor's hotspot: what a press
  ## on the terminal's ▶, a row's `⟳` or its `⏵` does (`routePaneClick`) —
  ## the control's own enablement and title included. The row is named by its
  ## test, since the editor's rows may be stale by the time it is pressed.
  outcome.repaint = true
  if not rt.app.tests.loaded:
    outcome.refused = "the Test Results pane has not read the project's tests"
    return
  if operation == "tests.run-suite":
    rt.pressTestsControl(rt.app.tests.run, PaneClickRequest(kind: pcTestsRun),
                         outcome)
    return
  for i, r in rt.app.tests.rows:
    if r.testId == args.path:
      rt.app.tests.selected = i
      if operation == "tests.refresh-test":
        rt.pressTestsControl(r.refresh, PaneClickRequest(kind: pcTestsRefresh,
                             text: r.testId), outcome)
      else:
        # §9.3: `args.text == "redirect"` is the terminal's Ctrl on the press
        # — the destination inverted for this press (the editor's
        # Ctrl+click on a test's sign).
        rt.pressTestsControl(r.open, PaneClickRequest(kind: pcTestsOpen,
                             text: r.testId,
                             behaviour: (if args.text == "redirect":
                                           TestsRedirectBehaviour
                                         else: "")), outcome)
      return
  outcome.refused = "that test is no longer listed"

proc runPaneOperation*(rt: TuiRuntime; operation: string; args: PaneOpArgs;
                       outcome: var RuntimeOutcome): bool =
  ## A hosted pane's operation (`PaneOperations`), as the outcome the same
  ## click on the terminal's pane produces; the host applies it as it applies
  ## a click's (`tui_session.applyOutcome`). False for an unknown operation.
  if rt.operations.isNil:
    rt.buildOperationTables()
  outcome.repaint = true
  if operation in ["tests.run-suite", "tests.refresh-test", "tests.open-test"]:
    rt.runTestsPaneOperation(operation, args, outcome)
    return true
  let call = TerminalCall(name: operation, pointer: true, target: ContextTarget(
    index: args.index, tick: args.tick, path: args.path, line: args.line,
    text: args.text))
  if not isCatalogued(operation) or
     rt.operations.invoke(call, outcome).kind != oiRan:
    outcome.repaint = false
    return false
  true

proc runNamedOperation*(rt: TuiRuntime; operation, argument: string;
                        nowMs: int64): RuntimeOutcome =
  ## A catalogued operation (`operation_catalogue`) by name — what a key bound
  ## to it runs, through the same dispatch (`runOperation`).
  result = RuntimeOutcome(action: kaNone)
  rt.runOperation(EditingResolution(kind: erOperation, operation: operation,
                                    argument: argument), nowMs, result)

proc focusHostedPane*(rt: TuiRuntime; pane: PaneKind): bool =
  ## Give `pane` the keyboard focus, as a click in it does: the operations
  ## that act on the focused pane then act on it.
  rt.rebuildFocus()
  rt.focus.focusPaneKind(pane)

proc paneShortcutReference*(rt: TuiRuntime; pane: PaneKind): seq[ReferenceEntry] =
  ## Every binding live while `pane` has the focus (the router's shortcut
  ## reference at that scope path): the bindings an editor installs in the
  ## pane's buffer (§E6). The focus is put back afterwards.
  let saved = rt.focus
  discard rt.focusHostedPane(pane)
  result = rt.router.shortcutReference(rt.sessionFacts, rt.scopePath, rt.navMode)
  rt.focus = saved

# ---------------------------------------------------------------------------
# The pointer's shape (Pointer-Affordances.md §3, §5)
# ---------------------------------------------------------------------------
#
# The terminal's half of the hit-test (cells), in the order the mouse routes
# above take a report, each answering a `HitTarget` through the same *TargetAt
# functions a press goes through. Every shape comes from `pointerShapeOf`.

proc pointerGesture(rt: TuiRuntime): PointerGesture =
  ## §3.3: the gesture in flight, read from the machines that hold it.
  let b = rt.app.layoutBinding
  if rt.scrollbars.grab.active or rt.scrollbars.paging.hold.active or
     rt.app.terminalDrag != tdNone:
    return PointerGesture(kind: pgScrubberDrag)
  if rt.app.variablesResize.active or rt.app.eventLogResize.active:
    return PointerGesture(kind: pgColumnDrag)
  if not b.isNil:
    case b.interaction.kind
    of ikDraggingTab:
      return PointerGesture(kind: pgTabDrag,
                          legalDrop: b.interaction.hover.isSome)
    of ikResizingSplit:
      return PointerGesture(kind: (if b.resizingAcrossRows: pgRowDrag
                                 else: pgColumnDrag))
    else: discard
  if rt.app.textDrag:
    return PointerGesture(kind: pgTextSelection)
  PointerGesture()

func paneTarget(kind: HitKind; id = ""): HitTarget =
  HitTarget(kind: kind, id: id)

proc variablesTargetAt(rt: TuiRuntime; under: CellArea;
                       event: MouseEvent): HitTarget =
  if rt.app.variables.isEmpty:
    return
  var g = newStyledGrid(under.col + under.width, under.row + under.height)
  let screen = paintVariables(g, under, rt.app.variables)
  let (anyRow, row) = screen.rowAtScreenRow(event.row)
  if not anyRow:
    return
  case row.kind
  of vrkHistory, vrkOrigin: paneTarget(hkRow, row.node.path)
  of vrkAddWatch: paneTarget(hkControl, "add-watch")
  of vrkMore: paneTarget(hkLoadMore, row.node.path)
  of vrkVariable:
    case screen.controlAt(rt.app.variables, event.row, event.col)
    of vcHistory, vcOrigin, vcRemoveWatch: paneTarget(hkControl, row.node.path)
    of vcNameSeparator: paneTarget(hkColumnSeparator, "variables")
    of vcNone: paneTarget(hkRow, row.node.path)
  else: HitTarget()

proc paneBodyTargetAt(rt: TuiRuntime; pane: PaneKind; under: CellArea;
                      event: MouseEvent): HitTarget =
  ## A pane's body: what a press there would be on (`routePaneClick`).
  let (r, c) = (event.row, event.col)
  case pane
  of paneFileTree:
    var g = newStyledGrid(under.col + under.width, under.row + under.height)
    let i = paintFileTree(g, under, rt.app.fileTree).entryIndexAt(r)
    if i >= 0 and i < rt.app.fileTree.rowCount: paneTarget(hkRow) else: HitTarget()
  of paneEditor:
    let src = rt.sourceWithView()
    if rt.app.modes.product == pmEdit or rt.app.source.isEmpty:
      return paneTarget(hkEditorText)
    let target = src.sourceClickTargetAt(under, r, c)
    if target.onGutter: paneTarget(hkGutterGlyph)
    elif target.line > 0: paneTarget(hkEditorText)
    else: HitTarget()
  of paneCalltrace:
    if rt.app.callTrace.isEmpty: return
    case rt.app.callTrace.callTraceHitAt(under, r, c).kind
    of cthRow: paneTarget(hkRow)
    of cthToggle: paneTarget(hkExpander)
    of cthTrack, cthThumb: paneTarget(hkScrubber)
    of cthNone: HitTarget()
  of paneEventLog:
    let (ok, _, screen) = eventRowAt(rt.app.eventLog, under, r)
    if ok: return paneTarget(hkRow)
    if screen.separatorAt(r, c)[0]: return paneTarget(hkColumnSeparator)
    if screen.headerColumnAt(r, c)[0]: paneTarget(hkControl) else: HitTarget()
  of paneState:
    rt.variablesTargetAt(under, event)
  of panePointList:
    let i = r - under.row - 1
    if rt.app.points.loaded and i >= 0 and i < rt.app.points.rows.len:
      paneTarget(hkRow)
    else: HitTarget()
  of paneScratchpad:
    if rt.app.scratchpad.loaded and
       rt.app.scratchpad.scratchpadHitAt(under, r, c).close:
      paneTarget(hkControl)
    else: HitTarget()
  of paneAgentActivity:
    if not rt.app.agent.loaded: return
    let (area, screen) = rt.agentPaneScreen()
    case rt.app.agent.agentTargetAt(screen, area, r, c).kind
    of atRow: paneTarget(hkRow)
    of atButton, atSend, atAddContext, atStop: paneTarget(hkControl)
    of atPrompt: paneTarget(hkTextInput)
    of atTrack: paneTarget(hkScrubber)
    of atNone: HitTarget()
  of paneSearch:
    if not rt.app.search.loaded: return
    let (area, screen) = rt.searchPaneScreen()
    case rt.app.search.searchTargetAt(screen, area, r, c).kind
    of stMatch: paneTarget(hkRow)
    of stOption: paneTarget(hkControl)
    of stQuery: paneTarget(hkTextInput)
    of stTrack: paneTarget(hkScrubber)
    of stFile, stNone: HitTarget()
  of paneBuildOutput:
    if not rt.app.buildPane.loaded: return
    let (area, model, screen) = rt.buildPaneScreen()
    case model.buildTargetAt(screen, area, r, c).kind
    of btControl: paneTarget(hkControl)
    of btHistoryItem, btLine: paneTarget(hkRow)
    of btTrack: paneTarget(hkScrubber)
    of btText, btNone: HitTarget()
  of paneProblems:
    if not rt.app.problems.loaded: return
    let (area, screen) = rt.problemsPaneScreen()
    case rt.app.problems.problemsTargetAt(screen, area, r, c).kind
    of pbRow: paneTarget(hkRow)
    of pbFilter, pbGroup: paneTarget(hkControl)
    of pbTrack: paneTarget(hkScrubber)
    of pbHeader, pbText, pbNone: HitTarget()
  of paneMacroExpansion:
    if not rt.app.macroExpansion.loaded: return
    let (area, screen) = rt.macroExpansionPaneScreen()
    let i = rt.app.macroExpansion.macroExpansionRowAt(screen, area, r, c)
    if i >= 0 and rt.app.macroExpansion.rows[i].kind == mpHeading:
      paneTarget(hkControl)
    else: HitTarget()
  of paneLowLevelCode:
    if not rt.app.lowLevel.loaded: return
    let (area, screen) = rt.lowLevelPaneScreen()
    case rt.app.lowLevel.lowLevelTargetAt(screen, area, r, c).kind
    of ltInstruction: paneTarget(hkRow)
    of ltSync: paneTarget(hkControl)
    of ltTrack: paneTarget(hkScrubber)
    of ltSource, ltHeader, ltNone: HitTarget()
  of paneVerification:
    if not rt.app.verification.loaded: return
    let (area, screen) = rt.verificationPaneScreen()
    case rt.app.verification.verificationTargetAt(screen, area, r, c).kind
    of vtLine: paneTarget(hkRow)
    of vtRun, vtStop: paneTarget(hkControl)
    of vtTrack: paneTarget(hkScrubber)
    of vtHeader, vtNone: HitTarget()
  of paneTestResults:
    let (area, screen) = rt.testsPaneScreen()
    case rt.app.tests.testsTargetAt(screen, area, r, c).kind
    of tpRow, tpOpen: paneTarget(hkRow)
    of tpRun: paneTarget(hkControl)
    of tpTrack: paneTarget(hkScrubber)
    of tpText, tpNone: HitTarget()
  of paneCi:
    if rt.app.ci.loaded: paneTarget(hkRow) else: HitTarget()
  of paneRequests:
    let (area, screen) = rt.requestsPaneScreen()
    case rt.app.requests.requestsTargetAt(screen, area, r, c).kind
    of rqRow, rqHandler: paneTarget(hkRow)
    of rqMethod, rqStatus: paneTarget(hkControl)
    of rqField: paneTarget(hkTextInput)
    of rqTrack: paneTarget(hkScrubber)
    of rqNone, rqHeader, rqDetail, rqMessage: HitTarget()
  of paneConstraints:
    if not rt.app.constraints.loaded: return
    let (area, screen) = rt.constraintsPaneScreen()
    case rt.app.constraints.constraintsTargetAt(screen, area, r, c).kind
    of cgRow: paneTarget(hkRow)
    of cgTrack: paneTarget(hkScrubber)
    of cgText, cgNone: HitTarget()
  of paneShell:
    # A shell's scrollback and prompt: text, as the terminal it is drawn in.
    paneTarget(hkTextInput)
  of paneTerminalOutput:
    case rt.app.terminalOutput.terminalOutputHitAt(under, r, c).kind
    of thViewLines, thViewScreen, thFragment: paneTarget(hkControl)
    of thLineTrack, thLineThumb, thScreenTrack, thScreen: paneTarget(hkScrubber)
    else: HitTarget()
  else:
    HitTarget()

proc pointerTargetAt(rt: TuiRuntime; event: MouseEvent): HitTarget =
  ## What the element under the pointer is, in the order the routes take a
  ## press (`handleToken`): what is drawn on top first.
  let (r, c) = (event.row, event.col)
  if rt.app.contextMenu.open:
    let screen = shellScreenOf(rt)
    let (inside, index) = rt.app.contextMenu.contextMenuHitAt(
      screen.contextMenuArea, r, c)
    if inside and index >= 0:
      return HitTarget(kind: hkControl,
                       disabled: not rt.app.contextMenu.menu.entries[index].enabled)
    return
  if rt.app.menu.isOpen:
    let screen = shellScreenOf(rt)
    let (inside, path) = menuHitAt(screen.menuDropdowns, r, c)
    if inside and path.len > 0:
      return HitTarget(kind: hkControl,
                       disabled: not rt.app.menu.itemAt(path).enabled)
  if rt.app.omnibar.isOpen:
    let screen = shellScreenOf(rt)
    if rt.omnibarHit(screen, event)[0]:
      return paneTarget(hkRow)
    if r == 0:
      return paneTarget(hkTextInput)
    return
  if rt.prompt.open and r >= rt.height - 1:
    return paneTarget(hkTextInput)
  if r == 0:
    let model = rt.app.shellModel(rt.width, rt.height).topBar
    let hit = shellScreenOf(rt).topBarLayout.topBarHitAt(c, model.tabs)
    return case hit.kind
           of thMenuButton, thTabClose, thTabAdd, thTabMore, thAgentHarbor,
              thInboxBell, thInboxPrev, thInboxNext:
             paneTarget(hkControl)
           of thControl:
             HitTarget(kind: hkControl,
                       disabled: not (hit.index < model.controlsEnabled.len and
                                      model.controlsEnabled[hit.index]))
           of thHistoryBack:
             HitTarget(kind: hkControl, disabled: not model.historyBackEnabled)
           of thHistoryForward:
             HitTarget(kind: hkControl, disabled: not model.historyForwardEnabled)
           of thResetOperation:
             HitTarget(kind: hkControl, disabled: not model.resetOperationEnabled)
           of thRunTests:
             HitTarget(kind: hkControl, disabled: not model.runTestsEnabled)
           of thStop: HitTarget(kind: hkControl, disabled: not model.stopEnabled)
           of thEditCommand:
             HitTarget(kind: hkControl,
                       disabled: not (hit.index < model.editCommands.len and
                                      model.editCommands[hit.index].enabled))
           of thOmnibar: paneTarget(hkTextInput)
           of thTab: paneTarget(hkTab)
           of thNone: HitTarget()
  if rt.scrollbars.paintedValid:
    for bar in rt.scrollbars.painted:
      if bar.contains(r, c):
        return paneTarget(hkScrubber)
  let shownWelcome = rt.app.shownWelcome()
  if not shownWelcome.isNil:
    if r >= rt.height - 1 or
       rt.shellScreenOf().welcomeLayout.welcomeRowAt(r, c) < 0:
      return
    return paneTarget(hkRow)
  if not rt.layoutBindingEnabled():
    return
  let geometry = rt.paintedGeometry()
  let binding = rt.app.layoutBinding
  if not rt.shownZoom.active:
    case binding.dividerAxisAt(geometry, r, c)
    of daNone: discard
    of daAcrossColumns: return paneTarget(hkDividerVertical)
    of daAcrossRows: return paneTarget(hkDividerHorizontal)
  if binding.tabUnder(geometry, r, c):
    return paneTarget(hkTab)
  if geometry.stripIndexAt(r, c) >= 0:
    return
  let (onPane, region, under) = geometry.paneAt(r, c)
  if not onPane or not under.contains(r, c):
    return
  let cell = rt.tableCellAt(r, c)
  if cell.found and [cell.cut].ellipsisAt(r, c) >= 0:
    return HitTarget(kind: hkCell, truncated: true)
  rt.paneBodyTargetAt(region.pane, under, event)

proc pointerShapeAt*(rt: TuiRuntime; event: MouseEvent): PointerShape =
  ## Pointer-Affordances §5.3: the shape the terminal should show after this
  ## report. A gesture's shape needs no hit-test, which keeps a live drag's
  ## reports as cheap as they were.
  let gesture = rt.pointerGesture()
  if gesture.kind != pgNone:
    return pointerShapeOf(HitTarget(), gesture)
  pointerShapeOf(rt.pointerTargetAt(event))

# ---------------------------------------------------------------------------
# The screen-reader mode: the cursor follows focus, focus changes are said
# (CodeTracer-TUI-Terminal-Adaptation.md §9.4, SR-D5 and SR-D7)
# ---------------------------------------------------------------------------

proc followFocus*(rt: TuiRuntime; screen: ShellScreen): bool =
  ## Find the focused element on `screen` (`focus_locator`), remember it in
  ## `focusSpot` for the cursor, and — when focus has moved since the last
  ## frame — write the announcement on the status line. True when it wrote
  ## one, so the caller paints the frame again with it. Nothing outside the
  ## screen-reader mode.
  if not rt.caps.screenReader:
    rt.focusSpot = FocusSpot()
    return false
  let (had, pane) = rt.focus.focusedPane()
  let wrote = rt.eventWroteNote
  rt.eventWroteNote = false
  if not had:
    rt.focusSpot = FocusSpot()
    return false
  var spot = focusSpotIn(screen.styledRows, rt.paintedAreaOf(pane),
                         ambiguousPolicyOf(rt.caps))
  spot.pane = pane
  let last = rt.focusSpot
  rt.focusSpot = spot
  if not spot.found:
    return false
  if not last.found or last.pane != pane:
    rt.paneNamed = false
  let entered = not rt.paneNamed
  if last.found and last.pane == pane and last.row == spot.row and
     last.text == spot.text:
    return false
  if wrote:
    return false
  rt.note(announcementOf(spot, entered, paneTitle(pane, "")))
  if entered and spot.text.len > 0:
    rt.paneNamed = true
  true
