## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/shell.nim — CTUI-3. The root view: top bar, multi-pane body,
## status bar.
##
## ## The screen is composed ROW BY ROW, and that is a measured decision
##
## isonim-tui's compositor is a flatten-to-rows walk: `walkLayoutImpl`
## increments one row counter per emitted entry, and `tests/apps/app_overlay.nim`
## records the consequence in its own header — "what it does NOT do today is put
## two entries on the same ROW". So a component tree of nested boxes cannot
## produce two panes side by side, whatever styles it carries.
##
## The geometry therefore comes from `app/layout/project.nim` — which is a real
## Yoga tree over the real `LayoutNode` — and this module paints each pane into
## its rectangle on a cell grid, then emits one `div` per screen row. That is
## the same construction `tests/apps/app_borders.nim` uses, and it keeps the
## claim honest in both directions: the layout arithmetic is Yoga's and is
## asserted against the cell grid, and the painting is a pure function from a
## model to `height` strings of exactly `width` cells.
##
## `shellRows` is that pure function, and it is what makes the Tier-1 half of
## this milestone assertable: a row is a string, a string can be compared
## exactly, and `tests/real_terminal/test_real_shell_geometry.nim` then compares
## the SAME strings against what a terminal actually shows.
##
## ## A degraded projection is DRAWN AS DEGRADED
##
## CTUI-3: never a silently misdrawn screen. When `projectLayout` reports
## anything but `prOk` the body carries a banner saying so, naming the status,
## and the status bar carries it as a notification. A fallback that looked like
## an ordinary single-pane layout would be indistinguishable from a deliberate
## one, which is the failure the rule is written against.

import std/[options, sets, strutils, tables, unicode, wordwrap]

import isonim_tui

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../layout/binding
import ../layout/profile
import ../layout/project
import ../layout/tab_strip
import ../syntax/highlighter
# PLAT-16. `ProductMode` from the core, through the sanctioned facade. The
# shell needs it for two things and only two: which pane set to project, and
# which model the `editor` rectangle is painted from.
import codetracer_embed
import ./build_output
import ./call_stack
import ./call_trace
import ./edit_pane
import ./file_tree
import ./event_log
import ./frame_viewer
import ./header
import ./point_list
import ./source_pane
import ./status_bar
import ./styled_row
import ./top_bar
import ./tracepoint_manager
import ./vcs_pane
import ./search_results_pane
import ./test_results_pane
import ./ci_panel_pane
import ./agent_activity_pane
import ./problems_pane
import ./requests_pane
import ./low_level_code_pane
import ./macro_expansion_pane   # Editor-Hosted-Front-Ends §E15
import ./verification_pane   # PLAT-63
import ./constraints_pane
import ./shell_session_pane   # PLAT-61
import ./visual_replay_panes
import ./frame_overlay
import ./variables
import ./context_menu
import ./scratchpad_pane
import ./terminal_output_pane
import ./welcome_view
import ./agent_session_view
import ./extensions_view
import ./tooltip   # PLAT-70 Part B: a truncated cell's tooltip

export header, status_bar, profile, project, source_pane, styled_row
# PLAT-48: the top bar is painted by this module from a `ShellModel` field.
export top_bar
# PLAT-6 moved `tabRow` to `app/layout/tab_strip.nim`, so
# the painter and the binding's hit-test read ONE answer about where tab `i`
# sits. Re-exported here because this module declared both before, and every
# CTUI-3 call site must keep resolving.
export tab_strip
export binding
export call_stack, call_trace, variables
export event_log, tracepoint_manager
export ci_panel_pane
# PLAT-15's frame viewer, on exactly the rule the four lines above follow: a
# `ShellModel` field is painted by this module, so every consumer that builds
# one needs the model type in scope from this one import.
export frame_viewer
# PLAT-16's two Edit-mode panes, on exactly that rule: both are `ShellModel`
# fields painted by this module.
export edit_pane, file_tree, build_output
# PLAT-50: the right-click menu and the event-content overlay are
# `ShellModel` fields painted by this module.
export context_menu
export scratchpad_pane
# PLAT-52: the Terminal Output pane is a `ShellModel` field painted here.
export terminal_output_pane
# PLAT-70 Part B: the tooltip (`cellTooltip`) is a `ShellModel` field painted
# here; its type and placement are `tooltip.nim`'s.
export tooltip

type
  ContributedPaneView* = object
    ## What a plugin pane shows this frame: the rows of the tree its plugin
    ## last pushed (`PluginsService.paneView`) — never plugin code.
    lines*: seq[string]
    cursor*: int
      ## The row the reader's attention is on (a list's highlighted option),
      ## or -1.
    stale*: bool
      ## The tree was computed at an earlier stop (§11.4.5): kept, and marked.

  SourceDecorationMark* = object
    ## One plugin decoration on the source document (§11.4.4 `decorations`).
    line*: int
    glyph*: string
    text*: string
    plugin*: string

  ShellModel* = object
    ## Everything the screen shows, as a value. Constructed by
    ## `app/tui_app.nim` from a `HeadlessApp`; this module never learns that a
    ## debugger exists.
    cellTooltip*: CellTooltip
      ## PLAT-70 Part B: a truncated table cell's full text, shown after the
      ## pointer rested on it (Horizontal-Overflow.md §5.3); no lines, none.
    scrollbars*: ScrollbarFrame
      ## PLAT-70 Part H: how this frame's scrollbars are drawn — the
      ## options, the bar the pointer is on, each pane's fade (handed to the
      ## pane painters on the grid, `StyledGrid.scrollbars`).
    glyphs*: GlyphProfile
      ## PLAT-71: the glyph table column this frame's chrome is drawn from
      ## (Terminal-Adaptation §6), handed to the painters on the grid.
    ambiguous*: AmbiguousWidth
      ## PLAT-71: the width policy for East Asian Width `A` (§6.6).
    extensionsVM*: ExtensionsPageVM
      ## EXT-AREQ1: when non-nil and `isOpen.val`, renders the Extensions
      ## Marketplace virtual page inside the main editor pane.
    sequenceLines*: seq[string]
      ## The multi-process Sequence Diagram's frame, one string per row, as
      ## the runtime rendered it for the pane's rectangle
      ## (`runtime.sequenceDiagramLines`); empty while the pane has nothing
      ## to draw from.
    fileInfo*: string
      ## The status bar's file info — the current file's language and
      ## encoding (`headless_app/footer_info`), drawn first on the status row
      ## as the desktop draws it; the bottom labels follow it.
    topBar*: TopBarModel
      ## PLAT-48. Row 0: the program menu, the debugger controls, the
      ## omnibar and the session tabs (`views/top_bar`). Its menu and omnibar are the shared
      ## ViewModels the runtime holds; a shell built with none (a Tier-1
      ## suite's) draws the row with a closed menu button and omnibar icon.
    status*: StatusBarModel
    layout*: LayoutNode
      ## THE SAME TREE THE DESKTOP PERSISTS. Held rather than derived, because
      ## `Alt+1/2/3` is `LayoutNode.activate` on this node — the milestone's
      ## load-bearing contract — and a tree rebuilt from the profile on every
      ## frame would throw the active tab away on the next repaint.
    profile*: LayoutProfile
    source*: SourcePaneModel
      ## CTUI-5's source pane, as a value.
      ##
      ## EMPTY BY DEFAULT, and that is what keeps CTUI-3's screen unchanged:
      ## `paintPane` delegates the `editor` rectangle to
      ## `app/views/source_pane.nim` only when `source.path` is non-empty, so
      ## a shell built with no session open paints exactly the title row it
      ## painted before this milestone. `app_shell.nim`'s cross-tier golden is
      ## therefore the same screen it was, and CTUI-3's suites still read it.
    variables*: VariablesModel
      ## CTUI-7's variables pane, as a value.
      ##
      ## EMPTY BY DEFAULT, on exactly the same rule as `source` and
      ## `callStack` below and for exactly the same reason: `paintPane`
      ## delegates the `state` rectangle to `app/views/variables.nim` only when
      ## the model has scopes, so a shell with no session open paints the tab
      ## strip CTUI-3 painted, `app_shell.nim`'s cross-tier golden is unchanged,
      ## and every CTUI-3, CTUI-5 and CTUI-6 assertion that reads that row still
      ## reads it.
    callTraceLoaded*: bool
      ## Whether a session asked for the call trace (so an empty `callTrace`
      ## means "this recording has none", not "nothing asked yet").
    callTrace*: CallTraceModel
      ## PLAT-47. The recording's call TRACE, as the desktop's calltrace pane
      ## lists it. When it has rows the `calltrace` rectangle draws it; when
      ## the recording provides none, the rectangle falls back to `callStack`
      ## below and says so (`call_trace.StackFallbackTitle`).
    callStack*: CallStackModel
      ## CTUI-6's call stack pane, as a value.
      ##
      ## EMPTY BY DEFAULT, on exactly the same rule as `source` above and for
      ## exactly the same reason: `paintPane` delegates the `calltrace`
      ## rectangle to `app/views/call_stack.nim` only when the model has
      ## frames, so a shell with no session open paints the plain
      ## `CALL STACK ────` title row CTUI-3 painted, `app_shell.nim`'s
      ## cross-tier golden is unchanged, and every CTUI-3 and CTUI-5 assertion
      ## that reads that row still reads it.
    eventLog*: EventLogModel
      ## CTUI-8's event log, as a value: the Event Log pane's own rectangle
      ## (the Timeline that shared it is removed, 2026-10-05), its scrollbar a
      ## scrubber over the whole log (PLAT-51).
    agent*: AgentPaneModel
      ## PLAT-54. THE AGENT ACTIVITY pane, as a value: the session's
      ## `AgentActivityVM` the desktop's panel draws too, as the shared feed's
      ## rows (`tui_session.agentModelOf`). Not loaded by default.
    search*: SearchResultsPaneModel
      ## PLAT-57. FIND IN FILES, as a value: the session's `SearchResultsVM`
      ## the desktop's panel draws too, read by `tui_session.searchModelOf`.
      ## Not loaded by default.
    tests*: TestResultsPaneModel
      ## PLAT-53. TEST RESULTS, as a value: the window's `TestResultsVM`,
      ## read by `test_results_source.paneModelOf`. Not loaded by default.
    problems*: ProblemsPaneModel
      ## PLAT-55. PROBLEMS, as a value: the window's `ErrorsVM`, read by
      ## `problems_source.paneModelOf`. Not loaded by default.
    requests*: RequestsPaneModel
    shellPane*: ShellPaneModel
      ## PLAT-61. SHELL, as a value: the session's `ShellVM` the desktop's
      ## Shell pane draws too, read by `tui_session.shellModelOf`. Not loaded
      ## by default.
      ## PLAT-58. REQUESTS, as a value: the session's `RequestPanelVM` the
      ## desktop's panel draws too, read by `tui_session.requestsModelOf`.
      ## Not loaded by default.
    lowLevel*: LowLevelPaneModel
      ## PLAT-60. LOW LEVEL CODE, as a value: the session's `LowLevelCodeVM`
      ## the desktop's view draws too, read by `tui_session.lowLevelModelOf`.
    macroExpansion*: MacroExpansionPaneModel
      ## Editor-Hosted-Front-Ends §E15. The open macro expansions, as a value
      ## (`tui_session.refreshMacroExpansion`).
      ## Not loaded by default.
    ci*: CiPaneModel
      ## CTFEAT-M4 (CIP-AREQ3). Narrow-sidebar CodeTracer CI pane projected
      ## from headless `CiPanelVM` via `host/ci_source.ciPaneModelOf`.
    verification*: VerificationPaneModel
      ## PLAT-63. VERIFICATION, as a value: the window's `VerificationVM`,
      ## read by `verification_source.paneModelOf`. Not loaded by default.
    constraints*: ConstraintsPaneModel
      ## PLAT-62. CONSTRAINTS, as a value: the window's `ConstraintsVM` the
      ## desktop's panel draws too, read by `constraints_source.paneModelOf`.
      ## Not loaded by default.
    pixelHistory*: PixelHistoryPaneModel
    shaderDebug*: ShaderDebugPaneModel
      ## PLAT-59. PIXEL HISTORY and SHADER DEBUG, as values: the session's
      ## `VisualReplayPanesVM` the desktop's panes draw too. Not loaded by
      ## default. The Video Player pane is `frameViewer` with `pane` set.
    vcs*: VcsPaneModel
      ## PLAT-47 deliverable 4. The VCS pane, as a value: the shared `VCSVM`
      ## the desktop's VCS panel draws, read by `host/vcs_source.nim`. Not
      ## loaded by default, so a shell with no repository read paints the
      ## generic title it always did.
    points*: PointListPaneModel
      ## PLAT-40. The Points pane, as a value. NOT LOADED BY DEFAULT, so a shell
      ## with no session paints the plain `POINTS ────` title row it always did.
    scratchpad*: ScratchpadPaneModel
      ## PLAT-50: the scratchpad pane's rows.
    terminalOutput*: TerminalOutputPaneModel
      ## PLAT-52: the recorded program's terminal output — its lines, its
      ## screen and their scrubbers.
    tracepoints*: TracepointManagerModel
      ## CTUI-8's post-hoc tracepoint dialog. An OVERLAY: when `open` it is
      ## painted over the middle of the body, after every pane, so it is not
      ## one of `projectLayout`'s rectangles and no profile has to make room for
      ## it. Closed by default, so a shell that never opens it paints exactly
      ## the screen it painted before.
    frameViewer*: FrameViewerModel
      ## PLAT-15's frame viewer, magnifier and pixel history. AN OVERLAY, on
      ## exactly `tracepoints`' rule and for the reason
      ## `CodeTracer-TUI-Graphics.md` §8 decision 1 gives: *"a pane that is
      ## available and not placed by default, appearing when a recording
      ## carries graphics events — which is a `Layout-ViewModel` capability (a
      ## pane added programmatically) rather than a graphics one."* Making it
      ## one of `projectLayout`'s rectangles would give every profile a pane
      ## that is meaningless for the programs that draw nothing, which is most
      ## of them.
      ##
      ## CLOSED BY DEFAULT (`initFrameViewerModel`), so a shell that never
      ## opens it paints exactly the screen it painted before this milestone
      ## and every golden written against CTUI-3, CTUI-5, CTUI-6, CTUI-8 and
      ## PLAT-6 is byte-identical.
    highlighting*: HighlighterCache
      ## CTUI-5's risk mitigation, carried on the model rather than created per
      ## frame: "parse once per (path, generation) and cache the token spans".
      ## `nil` means parse every frame, which is what the cold-parse benchmark
      ## measures.
    docked*: seq[DockedPane]
      ## PLAT-6. The auto-hidden panes beside `layout`, which together with it
      ## are the `Layout` this screen is a rendering of.
      ##
      ## A SECOND FIELD RATHER THAN A `Layout`, and that is not squeamishness:
      ## `layout` is a `LayoutNode` because CTUI-3 made it the SESSION'S OWN
      ## tree — the very node `HeadlessApp` created and `saveLayouts`
      ## persists — and replacing it with a `Layout` value would copy the tree
      ## per frame and break that identity. `binding.geometryOf` recombines the
      ## two, and an empty `docked` recombines to exactly the projection CTUI-3
      ## drew, so every golden written before PLAT-6 is byte-identical.
    dragPointer*: Option[(int, int)]
      ## PLAT-47: the pointer's cell during a drag (row, column) — the
      ## binding's measurement, where the ghost label is drawn. `none` when no
      ## drag is in flight or no pointer is known.
    interaction*: Interaction
      ## PLAT-6. The gesture in flight, READ and never stored: §5's third
      ## obligation is that a binding draws transient state from `Interaction`,
      ## and this field is that reading. Its zero value is `ikNone`, so a shell
      ## that never starts a gesture paints the screen it painted before.
    product*: ProductMode
      ## PLAT-16. Which PRODUCT mode this screen is of.
      ##
      ## `pmDebug` is the zero value, so a shell nobody switched paints exactly
      ## the screen CTUI-3 painted. It is a field of its own beside
      ## `status.mode`, which is the INPUT mode: the two indicators are true at
      ## once and neither is derivable from the other
      ## (CodeTracer-TUI-Edit-Mode.md §1.2).
    fileTree*: FileTreeModel
      ## PLAT-16. Edit mode's `paneFileTree`, as a value. EMPTY BY DEFAULT, on
      ## the rule every pane above follows.
    build*: BuildPaneModel
      ## PLAT-16. Edit mode's `paneBuildOutput`, as a value. Its zero verdict is
      ## `bvIdle`, which is what a project nobody has built is in.
    focused*: PaneKind
    focusedContributed*: string
      ## The CONTRIBUTED pane that has the focus, or `""` (then `focused`).
    contributedViews*: Table[string, ContributedPaneView]
      ## A view for every contributed pane whose extension IS loaded. A
      ## contributed region with no entry here is a pane from an extension
      ## that is not loaded, and says so (`UnloadedExtensionText`).
    sourceDecorations*: seq[SourceDecorationMark]
      ## The plugins' decorations for the file the source pane shows.
    sourceMarkers*: seq[SourceDecorationMark]
      ## The plugins' declared MARKERS for that file: a glyph in the
      ## gutter's mark column (`paintSourceMarkers`), distinct from the
      ## end-of-line decoration.
    hasFocus*: bool
    focusHighlightOff*: bool
      ## PLAT-51 (Native-Front-End-Parity.md §2): the focus highlight — the
      ## focused pane's strip on the ring's colour, and the ring — is OFF
      ## (`--focus-highlight=off`, `:set focus-highlight off`, the
      ## remembered preference). The zero value is ON.
    welcome*: WelcomeView
      ## PLAT-51 deliverable 8: a new tab's Welcome Screen, painted over the
      ## whole body in place of the panes when `shown`.
    agentSession*: AgentSessionView
      ## CTF-M3: an Agent Harbor session's tab, painted over the whole body
      ## in place of the panes when `shown`, as a Welcome Screen is.
    agentActivity*: proc(width, height: int): StyledGrid {.closure.}
      ## CTF-M3: the shown session's activity, drawn below its facts (nil:
      ## none).
    tabPlaceholder*: tuple[found: bool; stackPath: string; index: int;
                           cells: int]
      ## PLAT-51: during a drag, GoldenLayout's tab-drop placeholder
      ## (`binding.placeholderOf`): the gap the strip of the stack at
      ## `stackPath` opens before tab `index`.
    dividers*: DividerChoice
      ## PLAT-50: which colour a pane divider is drawn in (`--dividers`).
    contextMenu*: ContextMenuState
      ## PLAT-50: the open right-click menu (`headless_app/pane_clicks`),
      ## painted over everything at the cell it was opened at.
    inboxPopoverArea*: CellArea
      ## CTF-M7 4b: where the inbox popover is open (zero area: closed).
    inboxPopoverGrid*: StyledGrid
      ## Its drawing, the host's (CTF-P3's Inbox panel), `area`'s size.
    content*: ContentOverlay
      ## PLAT-50: an event's full content (a right-click on an event-log
      ## row), over the body.
      ## PLAT-46. The pane the keyboard's focus is in (the runtime's
      ## `PaneFocus`), so the shell can give it the FOCUSED border role —
      ## the focused pane is distinguished by its border's colour and weight,
      ## not only by the glyphs every pane shares. `hasFocus` false (the zero
      ## value) paints every pane with the ordinary border role.
    editorWritable*: bool
      ## PLAT-68: Debug mode with the editor's document made writable
      ## (`Ctrl+E`, `editor.toggle-read-only`): the `editor` rectangle paints
      ## `edit` — the document the keys now type into — as Edit mode does.
    edit*: EditPaneModel
      ## PLAT-16. Edit mode's Source pane, as a value.
      ##
      ## EMPTY BY DEFAULT, on exactly the rule `source`, `callStack`,
      ## `variables` and `timeline` are built on: `paintPane` delegates the
      ## `editor` rectangle to `views/edit_pane.nim` only in `pmEdit` AND only
      ## with a file open, so a Debug shell paints the pane it always painted.
      ##
      ## A SECOND FIELD BESIDE `source` RATHER THAN A REPLACEMENT FOR IT, which
      ## is §2.1 consequence 1 in the model: the two modes show different
      ## sources through different models, and a screen cannot hold both at
      ## once but a SESSION can — the Debug pane's window survives a trip
      ## through Edit mode because nothing overwrote it.

  EditCaret* = object
    ## Where the editable editor's caret is on a frame, and its shape — what
    ## the host puts the terminal's own cursor on (`main.paint`). `shown` is
    ## false unless the editor has the focus and nothing is painted over the
    ## caret's cell.
    shown*: bool
    row*, col*: int
    blockShape*: bool
      ## A block (overwrite mode, a modal keymap's normal mode), else a bar.

  ShellScreen* = object
    ## One painted frame, plus the geometry it was painted from, so a test that
    ## reads a row can say which pane owns it without projecting again.
    rows*: seq[string]
    styledRows*: seq[StyledRow]
      ## The same rows, carrying the style CTUI-5's panes paint with. `rows` is
      ## the text of exactly these, so a suite that asserts on text and one
      ## that asserts on colour are reading one screen rather than two.
    body*: CellArea
    projection*: Projection
    overlay*: CellArea
      ## Where the tracepoint dialog was painted, or a zero rectangle when it
      ## was closed. Reported rather than recomputed by the caller, for
      ## `frame_item.FrameItem`'s reason.
    frameViewerOverlay*: CellArea
      ## PLAT-15. Where the frame viewer was painted, or a zero rectangle when
      ## it was closed. A SECOND FIELD rather than a reuse of `overlay`,
      ## because both can be open at once and a single field would report one
      ## of two rectangles with nothing saying which.
    frameViewer*: FrameViewerScreen
      ## PLAT-15. What the frame viewer painted: the tier it drew at, how many
      ## picture rows, how many pixel-history rows, and the candidate masks the
      ## per-cell argmin evaluated. Reported for `projection`'s reason — a test
      ## asserting that the picture degraded while the rest of the pane did not
      ## reads the counts the paint produced rather than recomputing them and
      ## agreeing with itself.
    geometry*: LayoutGeometry
      ## PLAT-6. The dock strips, the inner area the tree was projected into,
      ## and the pane->path resolution — reported for the same reason
      ## `projection` is, so a hit-test in a test reads the coordinates the
      ## paint used rather than recomputing them and agreeing with itself.
    decorations*: seq[LayoutDecoration]
      ## What was painted over the panes: the strips, and whatever the gesture
      ## in flight asked for. Empty when there is no gesture and nothing docked.
    topBarLayout*: TopBarLayout
      ## PLAT-48. Where row 0's parts are, so a click is hit-tested against
      ## the cells the paint used (`top_bar.topBarHitAt`).
    topBar*: TopBarModel
      ## PLAT-49: the top bar's model as painted, so the host can place the
      ## omnibar's caret without rebuilding it.
    menuDropdowns*: seq[MenuDropdown]
    welcomeLayout*: WelcomeLayout
    agentActivityArea*: CellArea
      ## CTF-M13: where the shown Agent Harbor session's tab body (its
      ## activity, held card and composer) was painted, when shown — what a
      ## press on the tab is hit-tested against.
      ## PLAT-51: where the Welcome Screen's rows were painted, when shown —
      ## what a click on it is hit-tested against.
    contextMenuArea*: CellArea
      ## PLAT-50: where the open right-click menu was painted.
    contentArea*: CellArea
      ## PLAT-50: where the event-content overlay was painted.
      ## PLAT-48. The open menu's dropdowns, over everything else.
    frameOverlays*: seq[FrameOverlay]
    editCaret*: EditCaret
      ## The focused editor's caret, for the terminal's cursor.
    bars*: seq[BarSpot]
      ## PLAT-70 Part H: every scrollbar painted, with its pane — what the
      ## runtime hit-tests the pointer against.
      ## PLAT-47 deliverable 6: what the compositor draws OVER this frame's
      ## cells — a drag's drop tint and insertion caret (re-colouring, never
      ## replacing, the cells of the region the drop would occupy) and the
      ## ghost label following the pointer. Derived from `decorations`.

const
  TracepointOverlayWidth* = 64
  TracepointOverlayHeight* = 14
    ## The tracepoint dialog's ceiling. Clamped to the body, so an 80x24
    ## terminal gets a smaller one rather than a clipped one.

  FrameViewerOverlayWidth* = 72
  FrameViewerOverlayHeight* = 18
    ## The frame viewer's ceiling, clamped to the body on the same rule.
    ##
    ## WIDER AND TALLER THAN THE TRACEPOINT DIALOG because what it holds is a
    ## PICTURE, and the picture's fidelity is the pane's whole purpose: at the
    ## default 1:2 cell a square frame occupies twice as many columns as rows
    ## (`aspect.fitToCells`), so a rectangle as tall as it is wide would waste
    ## half of itself. 72x18 is 72 columns of picture over 36 source-pixel rows
    ## at tier 1, which is enough for a magnifier at two cells per pixel to show
    ## a 36x16-pixel neighbourhood.

func bodyTaken*(model: ShellModel): bool =
  ## The whole body is a tab's own screen, not the panes: a new tab's
  ## Welcome Screen, or an Agent Harbor session's tab (CTF-M3).
  model.welcome.shown or model.agentSession.shown

proc paneTitle*(kind: PaneKind; fallback: string): string =
  ## What a pane calls itself. The `LayoutNode`'s own title wins — it is what a
  ## saved layout carries — and `cells.terminalPaneName` is only the default
  ## `layout_model` documents as "use the pane's own default, which this module
  ## does not decide either". Every pane of the shared default (PLAT-45) takes
  ## that default: its titles are empty on purpose.
  if fallback.len > 0:
    return fallback
  terminalPaneName(kind)

const TerminalCaps = terminalCapability()
  ## PLAT-45 deliverable 2: what this front-end can draw, evaluated once. A
  ## placed pane outside it is painted as a REPORT (`paintReport`), never as an
  ## empty rectangle.

proc newShellModel*(width, height: int; mode = umNormal; notification = "";
                    product = pmDebug): ShellModel =
  ## A shell sized for this terminal, with a fresh layout for the profile that
  ## size selects and the product mode it was asked for.
  ##
  ## `product` is LAST and defaults to `pmDebug`, so every call site written
  ## before PLAT-16 builds exactly the shell it built.
  let selected = selectProfile(width, height)
  result = ShellModel(
    status: initStatusBarModel(mode = mode, profile = selected,
                               notification = notification,
                               product = product,
                               fold = foldNote(product, selected)),
    layout: layoutForMode(product, selected),
    profile: selected,
    product: product)






proc reprofile*(model: var ShellModel; width, height: int): bool =
  ## Re-derive the default for a new terminal size, replacing the layout tree
  ## only when the DEFAULT actually changed — i.e. when the new size needs a
  ## different fold depth (PLAT-45).
  ##
  ## Returns whether it changed, and the guard is the point: a resize that
  ## needs the same depth must NOT throw away which tab the user selected, and
  ## a reflow that rebuilt the tree unconditionally would silently reset
  ## `activeIndex` to 0 on every column of a drag.
  let selected = selectProfile(width, height)
  let before = depthFor(model.product, model.profile)
  let after = depthFor(model.product, selected)
  model.status.profile = selected
  model.status.fold = foldNote(model.product, selected)
  model.profile = selected
  if before == after:
    resizeShares(model.layout, model.product, selected)
    return false
  model.layout = layoutForMode(model.product, selected)
  true

# ---------------------------------------------------------------------------
# PLAT-16 — the mode register
# ---------------------------------------------------------------------------

type
  ModeRegister* = object
    ## Mode-Transitions.md §4b tier 1: *"the arrangement as the user left this
    ## mode **in this session**"*, plus which mode the session is in.
    ##
    ## ADDRESSED BY THE MODE, and that is the whole design. §4b: *"Not one slot
    ## per direction — a slot filled on the way out of a mode and consumed on
    ## the way back is §6's failure, and it is the shape this section exists to
    ## forbid. A register keyed by the mode makes the nth switch read the cell
    ## the first one wrote."* An `array[ProductMode, LayoutNode]` is that
    ## sentence as a type: there is no cell that is not a mode's, and no mode
    ## without a cell, so the "works once" implementation is not expressible.
    ##
    ## `nil` in a cell means "this mode has not been left in this session
    ## yet", and `switchTo` then falls to §4b's third tier — the mode's own
    ## default. Distinguishing the two matters for §4c obligation 3: *"Only a
    ## real loss is announced. A first visit to a mode is not a degradation."*
    ##
    ## ## A STORED CELL HOLDS THE NODE, NOT A COPY OF IT
    ##
    ## `switchTo` is handed the tree that was on screen and stores that very
    ## `LayoutNode` ref. For Debug mode that node is the SESSION's own — the
    ## one `HeadlessApp` created and `saveLayouts` persists — so returning to
    ## Debug returns the session's tree rather than a snapshot of it, and
    ## `tui_app.shellModel`'s existing rule and this register cannot become two
    ## authorities over one arrangement. Copying here is what would have made
    ## them two, and it is the same hazard PLAT-6 recorded about
    ## `newLayoutHistory` cloning.
    product*: ProductMode
    layouts*: array[ProductMode, LayoutNode]
    bound*: array[ProductMode, BoundCell]
      ## THE CELLS A BOUND RUNTIME SWITCHES THROUGH (`switchBound`), one per
      ## mode, kept apart from `layouts` on purpose. With a layout binding
      ## enabled the binding is the single authority over the arrangement on
      ## screen — it is what is drawn AND what a click is hit-tested against —
      ## so the register holds only the mode that is NOT on screen, and holds
      ## all of it: the tree, the docked panes, whether it is the user's, and
      ## the size it was left at. `layouts` is the unbound runtime's register
      ## (`switchTo`), whose cell for the current mode IS what is drawn; mixing
      ## the two would let a stored snapshot be drawn over the binding, which is
      ## the defect codetracer-pm issue 2026-10-21's fix closed: after a round
      ## trip the frame drew the snapshot and every gesture moved only the
      ## hit-test.

  BoundCell* = object
    ## One mode's arrangement as a bound runtime left it.
    stored*: bool
      ## False until the mode has been LEFT once in this session; the mode's
      ## default (`layoutValueForMode`) is then the arrangement to enter.
    layout*: Layout
    userModified*: bool
      ## The binding's own flag for this arrangement (`LayoutBinding.
      ## userModified`): it is what decides whether a resize re-flows it and
      ## whether the replay loop's exit writes it or removes the document.
    profile*: LayoutProfile
      ## The size it was left at, so entering it at another size applies the
      ## binding's own re-flow rule (`binding.resize`) rather than a second one.

proc initModeRegister*(product = pmDebug): ModeRegister =
  ModeRegister(product: product)

proc switchTo*(reg: var ModeRegister; leaving: LayoutNode;
               target: ProductMode; profile: LayoutProfile): bool =
  ## Move the register into `target`, preserving the mode it leaves.
  ##
  ## `leaving` is the tree currently on screen, whatever produced it. Returns
  ## whether anything changed.
  ##
  ## ## THE FOUR REQUIREMENTS THIS IS, LINE BY LINE
  ##
  ##   * §6 — *"Switching to the mode the session is already in changes
  ##     nothing."* The guard, and it returns BEFORE the save, so an idempotent
  ##     switch cannot overwrite the other mode's cell either. §6 asks for
  ##     exactly that: *"In particular it must not overwrite the other mode's
  ##     saved arrangement with the current one."*
  ##   * §4 requirement 2 — *"A switch preserves the leaving mode's layout, so
  ##     that returning restores it."*
  ##   * §4 requirement 1 — *"A switch restores the entering mode's layout as
  ##     the user last left it"*: this session's register, then the mode's
  ##     default. *"It never rebuilds from the default when a user arrangement
  ##     exists."*
  ##   * §4 requirement 4 — *"Mode and layout are changed together or not at
  ##     all."* There is no path through this procedure that writes `product`
  ##     without also settling `layouts[product]`.
  ##
  ## §4b's SECOND tier — the device-level store — is not this unbound
  ## register's: a bound runtime reads a mode's store before its first entry
  ## (`runtime.modeDocumentWanted`, one document per mode under
  ## `host/layout_store.nim`) and enters it through `switchBound`.
  if target == reg.product:
    return false
  reg.layouts[reg.product] = leaving
  reg.product = target
  if reg.layouts[target].isNil:
    reg.layouts[target] = layoutForMode(target, profile)
  true

proc toggle*(reg: var ModeRegister; leaving: LayoutNode;
             profile: LayoutProfile): bool =
  ## `Ctrl+F5`. ONE command in both directions — Mode-Transitions.md §1 — so it
  ## is `switchTo` applied to `product_mode.toggled`, never a pair of one-way
  ## commands that can get out of step.
  reg.switchTo(leaving, toggled(reg.product), profile)

proc switchBound*(reg: var ModeRegister; leaving: BoundCell;
                  target: ProductMode): tuple[changed: bool; entering: BoundCell] =
  ## The BOUND runtime's switch: `switchTo`'s four requirements, over whole
  ## arrangements and with the binding as the only thing on screen.
  ##
  ## `leaving` is the binding's arrangement as it is now; it is stored in the
  ## cell for the mode being left (§4 requirement 2). The answer is the
  ## entering mode's cell, which the caller loads INTO the binding (§4
  ## requirement 1); `stored = false` there means a first visit, and the
  ## caller enters the mode's default. Switching to the current mode changes
  ## nothing and overwrites no cell (§6). `product` and the cell move together
  ## (§4 requirement 4).
  ##
  ## The entering cell is NOT cleared: it is storage, and the next switch out
  ## of that mode overwrites it with the binding's arrangement before anything
  ## could read it again. `tui_app.shellModel` never draws a `bound` cell.
  if target == reg.product:
    return (false, leaving)
  reg.bound[reg.product] = leaving
  reg.product = target
  (true, reg.bound[target])

proc activeLayout*(reg: ModeRegister): LayoutNode =
  ## The tree this register says is on screen, or `nil` when the current mode
  ## has never been entered through a switch — in which case the caller's own
  ## rule decides, which for Debug mode is the session's tree.
  reg.layouts[reg.product]

# ---------------------------------------------------------------------------
# The cell grid
# ---------------------------------------------------------------------------

# CTUI-5 REPLACED THIS GRID'S CELL TYPE, AND KEPT ITS TEXT.
#
# CTUI-3's grid held one-cell STRINGS; `app/views/styled_row.StyledGrid` holds
# a string AND a `CellStyle` per cell, for the reason that module's header
# gives: a string cannot say that column 4 is a red breakpoint dot. Its
# `rowText` is byte-identical to the one this file used to carry, so every
# CTUI-3 assertion written against `shellRows` reads the same screen, and a
# screen with no styled pane on it still fuses into one `LayoutEntry` per row
# and emits the same bytes.

# ---------------------------------------------------------------------------
# Pane painting
# ---------------------------------------------------------------------------

# `tabRow` MOVED to `app/layout/tab_strip.nim` in PLAT-6, unchanged in
# behaviour, and is now ASSEMBLED FROM `tabSpans` — the same table the terminal
# binding's hit-test reads — so a column on screen and a tab index cannot come
# apart. (PLAT-6 landed it as a second traversal that only shared `tabLabel`
# and `TabGapCells`, so the agreement was asserted rather than constructed;
# that sentence was corrected in the module header before the code caught up
# with it.) This module re-exports it (see the `export` above), so `paintPane`'s
# three call sites below are the same call they were.

const
  NoGraphicsText* = "this recording carries no graphics"
    ## PLAT-59: a Visual Replay pane in a layout whose recording drew nothing.

proc frameViewerOverlayArea*(body: CellArea): CellArea =
  ## The rectangle PLAT-15's frame viewer occupies: centred in the body, at
  ## most `FrameViewerOverlayWidth` x `FrameViewerOverlayHeight`, never larger
  ## than the body itself. `tracepointOverlayArea`'s shape, with this pane's
  ## own ceiling — a second function rather than a parameterised one, because
  ## the two ceilings are two product decisions and a shared function would
  ## make changing one look like changing both.
  let w = min(FrameViewerOverlayWidth, max(0, body.width))
  let h = min(FrameViewerOverlayHeight, max(0, body.height))
  CellArea(col: body.col + (body.width - w) div 2,
           row: body.row + (body.height - h) div 2,
           width: w, height: h)

proc tracepointOverlayArea*(body: CellArea): CellArea =
  ## The rectangle the tracepoint dialog occupies: centred in the body, at most
  ## `TracepointOverlayWidth` x `TracepointOverlayHeight`, never larger than the
  ## body itself.
  let w = min(TracepointOverlayWidth, max(0, body.width))
  let h = min(TracepointOverlayHeight, max(0, body.height))
  CellArea(col: body.col + (body.width - w) div 2,
           row: body.row + (body.height - h) div 2,
           width: w, height: h)

const
  DividerGlyph* = canonical(grDividerV)
    ## PLAT-50: a pane divider is U+258F LEFT ONE EIGHTH BLOCK — a line at
    ## the divider cell's left edge, its foreground the divider's colour and
    ## its background the fill beside it (the user's direction, 2026-10-02),
    ## so it joins the tab strips it meets as a box-drawing `│` on its own
    ## ground could not. Monochrome keeps the glyph (a visible line where
    ## colour is gone, CTUI-11); the ASCII tier draws `|`.

proc paintTabRow(g: var StyledGrid; row, col: int; tabs: seq[string];
                 active, width: int; focused = false;
                 gapAt = -1; gapCells = 0) =
  ## A tab strip: the strip on its own surface, the active tab lifted onto the
  ## pane's surface and every other tab on the strip's — PLAT-46 deliverable 4,
  ## the desktop's GoldenLayout strip in cells. The TEXT is `tabRow`'s,
  ## unchanged, so every column the hit-test reads is where it was.
  ##
  ## PLAT-51: `focused` — the FOCUSED pane's strip shows the focus by its
  ## active tab's ground alone (`srTabActiveFocused`; the user, 2026-11-30):
  ## the strip's ground and its other tabs are an unfocused strip's, and the
  ## active tab keeps its foreground and weight. `gapAt` — during a
  ## drag, GoldenLayout's tab-drop PLACEHOLDER is in this strip before tab
  ## `gapAt` (`tabs.len`: after the last): `gapCells` blank cells open there
  ## and the tabs after it move right, as GoldenLayout's do.
  ##
  ## When all tabs exceed `width` the strip scrolls so the active tab is always
  ## visible: `‹` appears at the left when earlier tabs are hidden, `›` at the
  ## right when later ones are.
  let barRole = srTabBar
  let activeRole = if focused: srTabActiveFocused else: srTabActive
  let inactiveRole = srTabInactive
  g.fillSurface(row, col, width, 1, barRole)
  # Overflow: show only the tabs that fit, keeping the active one visible.
  # Drag-and-drop (gapAt >= 0) uses the original full layout unchanged.
  let totalW = tabStripCells(tabs, active)
  let overflow = gapAt < 0 and totalW > width and width >= 4
  let first = if overflow: tabStripFirst(tabs, active, width - 2) else: 0
  if not overflow:
    if gapAt < 0 or gapCells <= 0:
      let text = tabRow(tabs, active, width)
      g.paint(row, col, text, CellStyle(role: barRole))
    else:
      g.paint(row, col, spaces(width), CellStyle(role: barRole))
    let shift = if gapAt >= 0 and gapCells > 0: gapCells + TabGapCells else: 0
    for span in tabSpans(tabs, active):
      let start = col + span.startCol + (if span.index >= gapAt and shift > 0:
                                           shift else: 0)
      let w = min(span.width, col + width - start)
      if w <= 0:
        continue
      let tabRole = if span.index == active: activeRole else: inactiveRole
      if shift > 0:
        g.paint(row, start,
                fitCells(tabLabel(tabs[span.index], span.index == active), w),
                CellStyle(role: barRole))
      g.fillSurface(row, start, w, 1, tabRole)
      g.restyleRole(row, start, w, barRole, tabRole)
  else:
    # Overflow rendering: left indicator, visible tabs, right indicator.
    let leftW = if first > 0: 1 else: 0
    let visSpans = tabSpansFrom(tabs, active, first, width)
    # Build the text row for this scrolled view.
    var line = if first > 0: g.glyphText(grOverflowLeft) else: ""
    var cursor = leftW
    for span in visSpans:
      while cursor < span.startCol:
        line.add ' '
        inc cursor
      line.add tabLabel(tabs[span.index], span.index == active)
      cursor = span.startCol + span.width
    # Right indicator when any tab is clipped on the right.
    let allSpans = tabSpans(tabs, active)
    let lastEnd = if allSpans.len > first:
      allSpans[^1].startCol - allSpans[first].startCol + leftW + allSpans[^1].width
    else: 0
    let hasRight = lastEnd > width
    if hasRight:
      g.paint(row, col, fitCells(line, width - 1), CellStyle(role: barRole))
      # In the bar's role, as the left indicator is (part of `line`): the
      # muted fill and restyle below give it its own surface and ink.
      g.paint(row, col + width - 1, g.glyphText(grOverflowRight),
              CellStyle(role: barRole))
    else:
      g.paint(row, col, fitCells(line, width), CellStyle(role: barRole))
    # Style each visible tab span.
    for span in visSpans:
      let start = col + span.startCol
      if start < col or start >= col + width:
        continue
      let w = min(span.width, col + width - start)
      if w <= 0:
        continue
      let tabRole = if span.index == active: activeRole else: inactiveRole
      g.fillSurface(row, start, w, 1, tabRole)
      g.restyleRole(row, start, w, barRole, tabRole)
    # Style the overflow indicators with the muted chrome role.
    if first > 0:
      g.fillSurface(row, col, 1, 1, srChromeMuted)
      g.restyleRole(row, col, 1, barRole, srChromeMuted)
    if hasRight:
      g.fillSurface(row, col + width - 1, 1, 1, srChromeMuted)
      g.restyleRole(row, col + width - 1, 1, barRole, srChromeMuted)

type
  PaneFrame* = object
    ## Where a pane's own box ends and its divider begins (PLAT-47).
    box*: CellArea
      ## The cells the pane's painters get: its rectangle minus its divider.
    rightDivider*: bool
      ## The rectangle's last column is a divider: another pane is to the
      ## right. A pane flush with the body's right edge has none.
      ##
      ## PLAT-50: THERE IS NO BOTTOM DIVIDER. PLAT-47 put a `─` row between
      ## vertically adjacent panes; since PLAT-49 every pane opens with its tab
      ## strip, and the user (2026-10-02) asked for the row above a tab bar to
      ## go — the strip IS the separator, as GoldenLayout's header is. A pane
      ## keeps its whole height; a vertical resize is picked up on the lower
      ## pane's strip, off its tabs (`binding.dividerAt`).

proc paneFrame*(area, body: CellArea): PaneFrame =
  ## A pane's frame inside `body`. A rectangle one cell wide keeps that cell
  ## for its content rather than giving it to a divider.
  let right = area.col + area.width < body.col + body.width and area.width > 1
  PaneFrame(
    box: CellArea(col: area.col, row: area.row,
                  width: area.width - (if right: 1 else: 0),
                  height: area.height),
    rightDivider: right)

proc dividerCells*(regions: seq[PaneRegion]; body: CellArea): HashSet[(int, int)] =
  ## Every divider cell of the screen, as `(row, col)`.
  result = initHashSet[(int, int)]()
  for region in regions:
    let a = region.area
    if a.width <= 0 or a.height <= 0:
      continue
    let f = paneFrame(a, body)
    if f.rightDivider:
      for row in a.row ..< a.row + a.height:
        result.incl (row, a.col + a.width - 1)

proc stripCells*(regions: seq[PaneRegion]; body: CellArea): HashSet[(int, int)] =
  ## PLAT-50: every cell of every pane's TAB STRIP row (a pane's first row,
  ## its box's width), as `(row, col)` — where a divider takes the strip's
  ## ground instead of drawing its line.
  result = initHashSet[(int, int)]()
  for region in regions:
    let a = region.area
    if a.width <= 0 or a.height <= 0:
      continue
    let f = paneFrame(a, body)
    for col in a.col ..< a.col + f.box.width:
      result.incl (a.row, col)

proc focusRing*(focused: CellArea; body: CellArea): HashSet[(int, int)] =
  ## The cells beside the focused pane's box — the column left of it and the
  ## column right of it — whichever pane's divider happens to be in each.
  ## Intersected with the divider cells by the caller, this is the focused
  ## pane's outline, symmetric whichever neighbour OWNS a shared divider (the
  ## defect the user reported on 2026-09-27). Since PLAT-50 there are no
  ## horizontal dividers, so the outline is the two sides.
  result = initHashSet[(int, int)]()
  let box = paneFrame(focused, body).box
  let left = box.col - 1
  let right = box.col + box.width
  for row in box.row ..< box.row + box.height:
    result.incl (row, left)
    result.incl (row, right)

proc groundOf(regions: seq[PaneRegion]; row, col: int): SemanticRole =
  ## PLAT-50: the BASE fill of the pane at `(row, col)` — the editor's ground
  ## below its strip, every other pane's panel — not whatever a row painted
  ## over it (a selected row's highlight must not bleed into a divider).
  for region in regions:
    if region.area.contains(row, col):
      if region.pane == paneEditor and row > region.area.row:
        return srSurfaceEditor
      return srSurfacePanel
  srSurfacePanel

proc paintDividers(g: var StyledGrid; regions: seq[PaneRegion];
                   body: CellArea; focused: CellArea; hasFocus: bool;
                   choice: DividerChoice) =
  ## Settle every divider cell once all panes are painted (PLAT-50):
  ##
  ## * in a TAB-STRIP ROW — the cell beside it, either side, is a strip — the
  ##   divider is the strip's own ground, so two strips side by side run on
  ##   as one bar (the user, 2026-10-02: "the vertical divider cell inside a
  ##   tab-bar row gets the inactive-tab background"); its glyph is drawn in
  ##   that same ground, invisible in colour and a separator in monochrome;
  ## * in a BODY ROW it is `DividerGlyph`, a one-eighth line at the cell's
  ##   left edge in the chosen colour (`dividerLineRole`; the focused pane's
  ##   sides in `srBorderFocused`), on the ground of the pane to its right —
  ##   so the two fills either side meet at the line.
  let cells = dividerCells(regions, body)
  let strips = stripCells(regions, body)
  var ring = initHashSet[(int, int)]()
  if hasFocus and focused.width > 0 and focused.height > 0:
    ring = focusRing(focused, body)
  let line = dividerLineRole(choice)
  for cell in cells:
    let (row, col) = cell
    if row < 0 or row >= g.height or col < 0 or col >= g.width:
      continue
    # THE FOCUSED PANE'S SIDES STAY UNBROKEN: beside its body rows the
    # outline is drawn even where the neighbour's strip begins (a pane whose
    # side faces two stacked panes meets the lower one's strip mid-side).
    # Only the focused pane's own strip row keeps the strip's ground.
    # PLAT-51: the focused strip's row. A divider cell's fill is what lies
    # RIGHT of its left-aligned line, so the cell belongs to the pane on its
    # right: the cell LEFT of the focused pane is on the strip's ground — an
    # unfocused strip's since 2026-11-30, when only the active tab shows the
    # focus — its line in the strip colour (the divider rule); the cell RIGHT
    # of it is the next pane's, an ordinary strip-row divider below. (The
    # user, 2026-10-09: the focus ground leaked one cell into the next pane,
    # and the line was drawn in its own ground.)
    if cell in ring and row == focused.row and col < focused.col:
      g.paint(row, col, g.glyphText(grDividerV),
              CellStyle(role: srDividerStrip, surface: srTabBar))
      continue
    let focusSide = cell in ring and row != focused.row
    let stripBeside = (row, col - 1) in strips or (row, col + 1) in strips
    if stripBeside and not focusSide:
      g.paint(row, col, g.glyphText(grDividerV),
              CellStyle(role: srDividerStrip, surface: srTabBar))
      continue
    let role = if focusSide: srBorderFocused else: line
    let ground = if (row, col + 1) in strips: srTabBar
                 else: groundOf(regions, row, col + 1)
    g.paint(row, col, g.glyphText(grDividerV), CellStyle(role: role, surface: ground))

const
  UnloadedExtensionText* =
    "This pane is provided by an extension that is not loaded: "
    ## A saved contributed pane whose extension is not loaded keeps its slot
    ## and says this, with the id (Extensibility-Model.md §10 decision 2's
    ## typed "pane from an extension that is not loaded").
  StalePaneText* = "(stale: computed at an earlier stop)"

proc paintContributedPane*(g: var StyledGrid; region: ContributedRegion;
                           model: ShellModel; body: CellArea;
                           focusedStrip = false) =
  ## One CONTRIBUTED pane, into its own rectangle: its tab strip (its stack's
  ## tabs, or its own title) and the rows of the tree its plugin pushed —
  ## or, for an extension that is not loaded, the sentence naming it.
  let full = region.area
  if full.width <= 0 or full.height <= 0:
    return
  let frame = paneFrame(full, body)
  let inner = frame.box.width
  g.fillSurface(full.row, full.col, full.width, full.height, srSurfacePanel)
  let stacked = region.activeTab >= 0 and region.tabs.len > 0
  let lone = if region.title.len > 0: region.title
             else: contributedTabName(region.id)
  let tabs = if stacked: region.tabs else: @[lone]
  let active = if stacked: region.activeTab else: 0
  var lines: seq[string] = @[]
  var cursor = -1
  if model.contributedViews.hasKey(region.id):
    let v = model.contributedViews[region.id]
    if v.stale:
      lines.add StalePaneText
    let offset = lines.len
    lines.add v.lines
    if v.cursor >= 0: cursor = v.cursor + offset
  else:
    for piece in wrapWords(UnloadedExtensionText & region.id,
                           max(1, inner)).splitLines():
      lines.add piece
  for i, line in lines:
    let row = full.row + 1 + i
    if row >= full.row + full.height:
      break
    if i == cursor:
      g.fillSurface(row, full.col, inner, 1, srTabActive)
      g.paint(row, full.col, fitCells(line, inner),
              CellStyle(role: srTabActive, surface: srTabActive))
    else:
      g.paint(row, full.col, fitCells(line, inner))
  paintTabRow(g, full.row, full.col, tabs, active, inner,
              focused = focusedStrip)

proc dividerStandIns(projection: Projection): seq[PaneRegion] =
  ## The regions the dividers are settled over: the built-in ones, and a
  ## PANEL-GROUND stand-in for each contributed one. Used ONLY for the
  ## divider geometry (`paintDividers` reads areas and whether a pane is the
  ## editor, for its ground), never to paint, focus or hit-test a pane — a
  ## contributed region is otherwise only ever read from `contributed`.
  result = projection.regions
  for c in projection.contributed:
    result.add PaneRegion(pane: paneState, title: c.title, area: c.area,
                          tabs: c.tabs, activeTab: c.activeTab)

proc paintSourceDecorations*(g: var StyledGrid; under: CellArea;
                             model: ShellModel; screen: SourcePaneScreen) =
  ## The plugins' decorations on the source pane: on each decorated line in
  ## view, the plugin's glyph and text drawn at the end of the code column —
  ## a marker beside the line it is about — so the line and what the plugin
  ## says of it are read together. The status line carries the text of the
  ## one on the current line too (`runtime`).
  if model.sourceDecorations.len == 0 or under.height <= 1:
    return
  let bodyRows =
    if screen.barRow >= 0: screen.barRow - under.row - 1
    else: under.height - 1
  let width = screen.gutterWidth + screen.codeWidth
  for d in model.sourceDecorations:
    let i = d.line - model.source.viewportTop
    if i < 0 or i >= bodyRows:
      continue
    let label = " " & d.glyph & " " & d.text & " "
    let cells = min(textCells(label), max(0, width - screen.gutterWidth))
    if cells <= 0:
      continue
    let col = under.col + width - cells
    g.paint(under.row + 1 + i, col, fitCells(label, cells),
            CellStyle(role: srSourceVerified, reverse: true))

proc paintSourceMarkers*(g: var StyledGrid; under: CellArea;
                         model: ShellModel; screen: SourcePaneScreen) =
  ## The plugins' `marker` surfaces on the source pane: each marked line in
  ## view gets the plugin's glyph in the gutter's MARK COLUMN — the pane's
  ## first column, where a breakpoint's `●` goes (`gutter.GutterMark`). A
  ## line that carries a breakpoint or tracepoint keeps it: the debugger's
  ## own mark is not covered by an extension's.
  if model.sourceMarkers.len == 0 or under.height <= 1 or
     screen.gutterWidth <= 0:
    return
  let bodyRows =
    if screen.barRow >= 0: screen.barRow - under.row - 1
    else: under.height - 1
  for m in model.sourceMarkers:
    let i = m.line - model.source.viewportTop
    if i < 0 or i >= bodyRows:
      continue
    var taken = false
    for entry in model.source.marks:
      if entry[0] == m.line: taken = true
    if taken:
      continue
    let glyph = if m.glyph.len > 0: m.glyph else: g.glyphs.glyph(grPluginMarker)
    g.paint(under.row + 1 + i, under.col, fitCells(glyph, 1),
            CellStyle(role: srSourceVerified, bold: true))

proc paintPane(g: var StyledGrid; region: PaneRegion; model: ShellModel;
               body: CellArea; focusedStrip = false;
               gapAt = -1; gapCells = 0): EditCaret =
  ## One pane, into its own rectangle and no other. Answers where the
  ## editable editor put its caret (`EditCaret`), when this pane is it.
  ##
  ## THE RECTANGLE'S LAST COLUMN IS A DIVIDER when another pane is beyond it
  ## (`paneFrame`; PLAT-50: there is no divider row). `a` below is the pane's
  ## own box — the rectangle without it — and is what every painter is
  ## handed.
  let full = region.area
  if full.width <= 0 or full.height <= 0:
    return
  g.painting = region.pane
  let frame = paneFrame(full, body)
  let flushRight = not frame.rightDivider
  let inner = frame.box.width
  let a = CellArea(col: full.col, row: full.row, width: full.width,
                   height: frame.box.height)
  # PLAT-46: THE PANE'S SURFACE FIRST, under every cell of its rectangle, so
  # whatever the painter below leaves blank is the pane's body and not the
  # terminal's background. The editor rectangle is the editor surface.
  #
  # The editor's first row — its tab strip — stays on the strip's surface:
  # the desktop's editor tab sits on its strip, not in the editor.
  g.fillSurface(full.row, full.col, full.width, full.height, srSurfacePanel)
  if region.pane == paneEditor and a.height > 1:
    g.fillSurface(a.row + 1, a.col, inner, a.height - 1, srSurfaceEditor)

  # PLAT-49 (the user, 2026-10-01): NO TITLE ROW INSIDE A PANE. Every pane's
  # first row is a TAB STRIP — a stack's tabs, or a lone pane's one tab with
  # its name — and the strip is what identifies the pane, as the desktop's
  # GoldenLayout header does. The `FILES ─────` / `CALL TRACE 28 call(s) ───`
  # rows the painters below draw first are their own headings; each painter is
  # handed the rectangle FROM THE STRIP'S ROW (`underStrip`), so its heading
  # lands on that row and the strip, painted last, takes its place. Their
  # unit-level output (and every CTUI suite that reads a painter on its own)
  # keeps the heading; the shell never shows it. A painter with NO heading of
  # its own (the build pane and the VCS pane, whose first row is
  # content — the build verdict, the branch) is handed the rows BELOW the
  # strip instead (`belowStrip`).
  let stacked = region.activeTab >= 0 and region.tabs.len > 0
  # A LONE EDITOR'S TAB IS ITS FILE, as the desktop's editor tab is: the open
  # file's name (`●` after it while an Edit-mode buffer is modified). A lone
  # pane's strip is not hit-tested tab by tab (pressing anywhere on it picks
  # the pane up, `binding.onMouse`), so the label's width moves nothing.
  var lone = paneTitle(region.pane, region.title)
  if region.pane == paneEditor:
    if not model.extensionsVM.isNil and model.extensionsVM.isOpen.val:
      lone = ExtensionsVirtualTabTitle
    else:
      let file =
        if model.product == pmEdit: editorTabLabel(model.edit.path,
                                                   model.edit.dirty)
        else: editorTabLabel(model.source.path, false)
      if file.len > 0:
        lone = file
  let stripTabs = if stacked: region.tabs else: @[lone]
  let stripActive = if stacked: region.activeTab else: 0
  let under = CellArea(col: a.col, row: a.row, width: inner, height: a.height)
  let content = CellArea(col: a.col, row: a.row + 1, width: inner,
                         height: max(0, a.height - 1))
  template underStrip(body: untyped) =
    if under.height > 1:
      body
  template belowStrip(body: untyped) =
    if content.height > 0:
      body
  # PLAT-16: WHICH MODEL THE `editor` RECTANGLE IS PAINTED FROM IS DECIDED BY
  # THE PRODUCT MODE, AND BY NOTHING ELSE (CodeTracer-TUI-Edit-Mode.md §2):
  # Debug shows the recording's source through `SourceVM`'s window, Edit the
  # working tree through a whole mutable buffer — two models, two painters,
  # and the branch is on `model.product`, never on "is there an edit buffer".
  if region.pane == paneEditor and not model.extensionsVM.isNil and model.extensionsVM.isOpen.val:
    belowStrip:
      paintExtensionsPage(g, content, model.extensionsVM)
  elif region.pane == paneEditor and
     (model.product == pmEdit or model.editorWritable):
    underStrip:
      let painted = paintEditPane(g, under, model.edit, model.highlighting)
      if painted.caretRow >= 0 and painted.caretCol >= 0:
        result = EditCaret(shown: true, row: painted.caretRow,
                           col: painted.caretCol,
                           blockShape: model.edit.caretBlock)
  elif region.pane == paneFileTree and not model.fileTree.isEmpty:
    underStrip:
      discard paintFileTree(g, under, model.fileTree)
  elif region.pane == paneVcs and model.vcs.loaded:
    belowStrip:
      discard paintVcsPane(g, content, model.vcs)
  # PLAT-57. FIND IN FILES — its field is content, so below the strip.
  elif region.pane == paneSearch and model.search.loaded:
    belowStrip:
      discard paintSearchResults(g, content, model.search)
  # PLAT-53. TEST RESULTS — its headline is content, so below the strip.
  elif region.pane == paneTestResults and model.tests.loaded:
    belowStrip:
      discard paintTestResults(g, content, model.tests)
  # PLAT-54. AGENT ACTIVITY — its prompt is content, so below the strip.
  elif region.pane == paneAgentActivity and model.agent.loaded:
    belowStrip:
      discard paintAgentActivity(g, content, model.agent)
  # PLAT-55. PROBLEMS — its counts and buttons are content, so below the strip.
  elif region.pane == paneProblems and model.problems.loaded:
    belowStrip:
      discard paintProblems(g, content, model.problems)
  # PLAT-61. SHELL — its header row is content, so below the strip.
  elif region.pane == paneShell and model.shellPane.loaded:
    belowStrip:
      discard paintShellPane(g, content, model.shellPane)
  # PLAT-58. REQUESTS — its filter bar is content, so below the strip.
  elif region.pane == paneRequests and model.requests.loaded:
    belowStrip:
      discard paintRequests(g, content, model.requests)
  # PLAT-60. LOW LEVEL CODE — its controls row is content, so below the strip.
  elif region.pane == paneLowLevelCode and model.lowLevel.loaded:
    belowStrip:
      discard paintLowLevelCode(g, content, model.lowLevel)
  # Editor-Hosted-Front-Ends §E15. MACRO EXPANSION — below the strip.
  elif region.pane == paneMacroExpansion and model.macroExpansion.loaded:
    belowStrip:
      discard paintMacroExpansion(g, content, model.macroExpansion)
  # CTFEAT-M4 (CIP-AREQ3). CI — narrow-sidebar CodeTracer CI pane.
  elif region.pane == paneCi and model.ci.loaded:
    belowStrip:
      discard paintCiPane(g, content, model.ci)
  # The multi-process Sequence Diagram — its counters and lifeline headers
  # are content, so below the strip.
  elif region.pane == paneSequenceDiagram and model.sequenceLines.len > 0:
    belowStrip:
      for i, line in model.sequenceLines:
        if i >= content.height:
          break
        g.paint(content.row + i, content.col, fitCells(line, content.width),
                CellStyle(role: srChromeText))
  # PLAT-63. VERIFICATION — its status and controls are content, so below
  # the strip.
  elif region.pane == paneVerification and model.verification.loaded:
    belowStrip:
      discard paintVerification(g, content, model.verification)
  # PLAT-62. CONSTRAINTS — its headline is content, so below the strip.
  elif region.pane == paneConstraints and model.constraints.loaded:
    belowStrip:
      discard paintConstraints(g, content, model.constraints)
  # PLAT-59. THE VISUAL REPLAY PANES — the frame with its transport and its
  # two scrubbers, the pixel history, the shader debugger; below the strip.
  elif region.pane == paneVideoPlayer and model.frameViewer.pane:
    belowStrip:
      discard paintFrameViewer(g, content, model.frameViewer)
  elif region.pane == panePixelHistory and model.pixelHistory.loaded:
    belowStrip:
      discard paintPixelHistory(g, content, model.pixelHistory)
  elif region.pane == paneShaderDebug and model.shaderDebug.loaded:
    belowStrip:
      discard paintShaderDebug(g, content, model.shaderDebug)
  elif region.pane in {paneVideoPlayer, panePixelHistory, paneShaderDebug}:
    # A remembered layout can hold them for a recording that draws nothing:
    # the slot says so (PLAT-41's data-or-report rule).
    belowStrip:
      g.paint(content.row, content.col,
              fitCells(NoGraphicsText, content.width),
              CellStyle(role: srChromeMuted))
  elif region.pane == paneBuildOutput:
    # NO EMPTINESS GUARD: an idle BUILD pane is a statement — `[idle] build:
    # not started` — and a user who has just pressed `:build` needs to see the
    # verdict change from it.
    belowStrip:
      discard paintBuildOutput(g, content, model.build)
  elif region.pane == paneEditor and not model.source.isEmpty:
    # CTUI-5's provenance marker stays visible: the gutter carries it on
    # every line (`gutter.initGutterLineSpec`'s `provenance`).
    underStrip:
      let screen = paintSourcePane(g, under, model.source, model.highlighting)
      paintSourceDecorations(g, under, model, screen)
      paintSourceMarkers(g, under, model, screen)
  elif region.pane == paneCalltrace and not model.callTrace.isEmpty:
    underStrip:
      discard paintCallTrace(g, under, model.callTrace)
  elif region.pane == paneCalltrace and not model.callStack.isEmpty:
    # THE FALLBACK SAYS SO (PLAT-47): the pane where the desktop lists the
    # recording's calls is showing only the stack, because this recording
    # carries no call trace — once a session is open (`callTraceLoaded` is
    # the session's statement that it asked and got nothing). The note is
    # the pane's first content row, in place of the stack's heading.
    if model.callTraceLoaded:
      belowStrip:
        discard paintCallStack(g, content, model.callStack)
        paintFallbackCaption(g, content)
    else:
      underStrip:
        discard paintCallStack(g, under, model.callStack)
  elif region.pane == paneState and not model.variables.isEmpty:
    underStrip:
      discard paintVariables(g, under, model.variables)
  elif region.pane == paneEventLog and model.eventLog.hasContent:
    underStrip:
      discard paintEventLog(g, under, model.eventLog)
  # PLAT-40. THE POINTS PANE, when a session has supplied its rows.
  elif region.pane == panePointList and model.points.loaded:
    underStrip:
      discard paintPointList(g, under, model.points)
  # PLAT-50. THE SCRATCHPAD — the values a click pinned.
  elif region.pane == paneScratchpad and model.scratchpad.loaded:
    underStrip:
      discard paintScratchpad(g, under, model.scratchpad)
  # PLAT-52. THE TERMINAL OUTPUT — lines, or a TUI program's screen.
  # Unloaded (no session supplied it yet) it says it is loading, as the
  # desktop's pane does — never an empty rectangle.
  elif region.pane == paneTerminalOutput:
    underStrip:
      discard paintTerminalOutput(g, under, model.terminalOutput)
  elif not TerminalCaps.canDraw(region.pane):
    # PLAT-45: A REPORT LEAF. The shared default places this pane and the
    # terminal has no view for it, so the slot says which pane it is and why
    # it is not drawn — never an empty rectangle that looks like a pane with
    # nothing in it (PLAT-41's data-or-report rule).
    let report = reportText(
      ReportLeaf(pane: region.pane, frontEnd: feTerminal,
                 reason: TerminalCaps.reasons[region.pane]),
      terminalPaneName(region.pane))
    var line = 0
    if inner > 0:
      for piece in wrapWords(report, max(1, inner)).splitLines():
        if content.row + line >= a.row + a.height:
          break
        g.paint(content.row + line, a.col, fitCells(piece, inner))
        inc line
  paintTabRow(g, a.row, a.col, stripTabs, stripActive, inner,
              focused = focusedStrip, gapAt = gapAt, gapCells = gapCells)
  # THE EDITOR SAYS WHICH SOURCE IT SHOWS, ALWAYS (CodeTracer-TUI-Edit-Mode
  # §2's Requirement; Mode-Transitions §7): with no title row to carry it, the
  # mode's source statement (`product_mode.sourceStatementFor` — "the working
  # tree" in Edit mode) stands on the strip, right-aligned in the inactive
  # tabs' tier, beside the file's tab — never in a row of the pane.
  if region.pane == paneEditor and not stacked:
    let statement =
      if model.product == pmEdit and model.edit.sourceStatement.len > 0:
        model.edit.sourceStatement
      else: sourceStatementFor(model.product)
    let spans = tabSpans(stripTabs, stripActive)
    let tabEnd = if spans.len > 0: spans[^1].startCol + spans[^1].width else: 0
    let w = textCells(statement) + 1
    if statement.len > 0 and tabEnd + 2 + w <= inner:
      # On the strip's own ground, focused or not (the user, 2026-11-30:
      # only the active tab shows the focus).
      g.paint(a.row, a.col + inner - w, statement & " ",
              CellStyle(role: srTabInactive, surface: srTabBar))

  # THE DIVIDER is settled once every pane is painted (`paintDividers`):
  # its ground and line depend on the NEIGHBOURS — a strip beside it, the
  # pane to its right.

proc paintDockStrips*(g: var StyledGrid; geometry: LayoutGeometry) =
  ## PLAT-48 deliverable 6: every auto-hide strip, the terminal's spelling of
  ## the desktop's footer. The strip is a run of cells on the tab-strip
  ## surface; each docked pane's label is a tab on it — the revealed one in
  ## the active tab's colour and weight, the others in the inactive tier. A
  ## top or bottom strip's labels read across; a LEFT or RIGHT strip's read
  ## DOWN, one character per row (a terminal cannot rotate text).
  for strip in geometry.strips:
    let a = strip.area
    if a.isEmptyArea:
      continue
    for row in a.row ..< a.row + a.height:
      g.paint(row, a.col, spaces(a.width), CellStyle(role: srTabBar))
    g.fillSurface(a.row, a.col, a.width, a.height, srTabBar)
    for slot in strip.slots:
      let s = slot.area
      if s.isEmptyArea:
        continue
      # PLAT-49 part B: a label is lit while its pane is PREVIEWED (the hover
      # overlay) or DOCKED OPEN (the click), as the desktop's strip tab is
      # `active` in both states.
      # In each slot's OWN namespace: an extension's label is lit for the
      # extension's pane, never because a built-in pane shares its zero value.
      let shown =
        if slot.contributed.len > 0:
          (geometry.revealing and geometry.revealContributed == slot.contributed) or
            (not geometry.openDock.isEmptyArea and
             geometry.openDockContributed == slot.contributed)
        else:
          (geometry.revealing and geometry.revealContributed.len == 0 and
           geometry.revealPane == slot.pane) or
            (not geometry.openDock.isEmptyArea and
             geometry.openDockContributed.len == 0 and
             geometry.openDockPane == slot.pane)
      let role = if shown: srTabActive else: srTabInactive
      g.fillSurface(s.row, s.col, s.width, s.height, role)
      if strip.edge in {leTop, leBottom}:
        g.paint(s.row, s.col, fitCells(" " & slot.title & " ", s.width),
                CellStyle(role: role, bold: shown))
      else:
        var r = s.row
        for rune in runes(slot.title):
          if r >= s.row + s.height:
            break
          g.paint(r, s.col, fitCells($rune, s.width),
                  CellStyle(role: role, bold: shown))
          inc r

proc paintRevealedPane*(g: var StyledGrid; geometry: LayoutGeometry;
                        model: ShellModel) =
  ## PLAT-48 deliverable 6: A REVEALED DOCK IS THE DOCKED PANE ITSELF, painted
  ## over the body against its edge — its title row and its content, by the
  ## same painter that draws it when it is placed — never a fill glyph, and
  ## never reflowing the arrangement behind it (the rectangle is an overlay,
  ## not one of the projection's regions). Its edge toward the body takes
  ## the focus ring's colour, so where the overlay ends is visible without a
  ## drawn border.
  let a = geometry.reveal
  let contributed = geometry.revealContributed
  var title = ""
  for strip in geometry.strips:
    for slot in strip.slots:
      if (contributed.len > 0 and slot.contributed == contributed) or
         (contributed.len == 0 and slot.contributed.len == 0 and
          slot.pane == geometry.revealPane):
        title = slot.title
  # AN OVERLAY REPLACES WHAT IS UNDER IT: the cells are cleared first, so no
  # glyph of the panes behind shows through the rows the painter leaves
  # blank. The arrangement behind is not reflowed — it is simply covered.
  for row in a.row ..< a.row + a.height:
    g.paint(row, a.col, spaces(a.width), DefaultCellStyle)
  if contributed.len > 0:
    # An extension's docked pane, from its plugin's pushed tree.
    paintContributedPane(g, ContributedRegion(id: contributed, title: title,
                                              area: a, activeTab: -1),
                         model, a)
  else:
    let region = PaneRegion(pane: geometry.revealPane, title: title, area: a,
                            tabs: @[], activeTab: -1)
    discard paintPane(g, region, model, a)
  g.restyle(a.row, a.col, a.width,
            proc(s: CellStyle): CellStyle =
              var r = s
              if r.role in {srChromeTitle, srBorderPane}:
                r.role = srBorderFocused
              r)

proc degradedBanner(status: ProjectionStatus; width: int): string =
  ## What a non-`prOk` projection puts on the first body row. It names the
  ## status, so a screenshot of a degraded run is self-describing.
  fitCells("LAYOUT DEGRADED (" & $status & ") — showing a single pane", width)

# ---------------------------------------------------------------------------
# The screen
# ---------------------------------------------------------------------------

const
  DragGhostStyle* = CellStyle(role: srTabActive, surface: srTabActive,
                              bold: true, reverse: true)
    ## The ghost label: an active tab, lifted off the strip by reverse video.

proc frameOverlaysOf*(decorations: seq[LayoutDecoration]): seq[FrameOverlay] =
  ## The decorations a frame draws as OVERLAYS (`OverlayDecorations`), in
  ## paint order: the tint, the caret over it, the ghost over both.
  for kind in [ldDropTarget, ldDropCaret, ldDragGhost]:
    for d in decorations:
      if d.kind != kind or d.area.isEmptyArea:
        continue
      case kind
      of ldDropTarget:
        result.add FrameOverlay(kind: foTint, row: d.area.row, col: d.area.col,
                                width: d.area.width, height: d.area.height)
      of ldDropCaret:
        result.add FrameOverlay(kind: foCaret, row: d.area.row, col: d.area.col,
                                width: d.area.width, height: d.area.height)
      else:
        result.add FrameOverlay(kind: foLabel, row: d.area.row, col: d.area.col,
                                width: d.area.width, height: 1,
                                text: d.label, style: DragGhostStyle)


proc shellScreen*(model: ShellModel; width, height: int;
                  policy = DefaultProjectionPolicy): ShellScreen =
  ## The whole frame: `height` rows of exactly `width` cells, plus the geometry
  ## they were painted from.
  # CTF-M3 4e: the top bar is laid out first: where its session tabs are on
  # rows above it, the body starts below them.
  let bar = model.topBar
  let barLayout = topBarLayout(bar, width, screenRows = height)
  let body = bodyArea(width, height, barLayout.barRow)
  # PLAT-6: the dock strips come out of the body first and the tree is
  # projected into what is left. With nothing docked, `geometry.inner == body`
  # and `geometry.projection` is exactly `projectLayout(model.layout, body)` —
  # so this is the same call CTUI-3 made, and every golden written before
  # PLAT-6 is byte-identical.
  let composed = initLayout(model.layout, model.docked)
  var geometry = geometryOf(composed, body, model.interaction, policy,
                            footerLeadCells(model.fileInfo))
  # Align lone-editor tab title in `geometry` with the filename `paintPane`
  # actually draws so `dropIndicationCells` places the tab-bar drop indicator
  # right where the new tab will be inserted.
  for i in 0 ..< geometry.projection.regions.len:
    if geometry.projection.regions[i].pane == paneEditor and
       geometry.projection.regions[i].activeTab < 0:
      let file =
        if model.product == pmEdit: editorTabLabel(model.edit.path,
                                                   model.edit.dirty)
        else: editorTabLabel(model.source.path, false)
      if file.len > 0:
        geometry.projection.regions[i].title = file
  let projection = geometry.projection
  let decorations = decorationsFor(
    composed, geometry, model.interaction, policy,
    pointerRow = (if model.dragPointer.isSome: model.dragPointer.get[0] else: -1),
    pointerCol = (if model.dragPointer.isSome: model.dragPointer.get[1] else: -1),
    placeholderCells = (if model.tabPlaceholder.found: model.tabPlaceholder.cells
                        else: 0))
  result = ShellScreen(rows: @[], styledRows: @[], body: body,
                       projection: projection,
                       overlay: (if model.tracepoints.open:
                                   tracepointOverlayArea(body)
                                 else: CellArea()),
                       frameViewerOverlay: (if model.frameViewer.open:
                                              frameViewerOverlayArea(body)
                                            else: CellArea()),
                       geometry: geometry, decorations: decorations,
                       frameOverlays: frameOverlaysOf(decorations))
  if width <= 0 or height <= 0:
    return

  var g = newStyledGrid(width, height)
  g.scrollbars = model.scrollbars
  g.glyphs = model.glyphs
  g.ambiguous = model.ambiguous
  # PLAT-46 deliverable 8: EVERY CELL HAS A SURFACE. The canvas under all of
  # it, the top bar on a card; each pane fills its own rectangle in `paintPane`
  # and the status line its row below.
  g.fillSurface(0, 0, width, height, srSurfaceCanvas)
  g.fillSurface(0, 0, width, HeaderRows + barLayout.barRow, srSurfaceTopBar)
  # PLAT-48: ROW 0 IS THE TOP BAR — the menu, the debugger controls, the
  # omnibar and the session tabs (`views/top_bar`). It carries no session
  # header (removed 2026-11-29: `views/header`'s note).
  result.topBarLayout = barLayout
  result.topBar = bar
  paintTopBar(g, bar, barLayout)

  # PLAT-51: THE FOCUS HIGHLIGHT is the focused pane's strip on the ring's
  # colour as well as the ring, and a runtime flag turns both off
  # (`focusHighlightOff`: `--focus-highlight=off`, `:set focus-highlight
  # off`, the remembered preference) — focus is then shown by the cursor and
  # where the keys go, not by colour.
  let highlight = model.hasFocus and not model.focusHighlightOff
  let contributedFocused = model.focusedContributed.len > 0 and
    not projection.regionForContributed(model.focusedContributed).isEmptyArea
  for region in projection.regions:
    var gapAt = -1
    var gapCells = 0
    if model.tabPlaceholder.found:
      let p = geometry.pathOfPane(region.pane)
      if p.isSome:
        let stacked = region.activeTab >= 0 and region.tabs.len > 0
        let stackPath = if stacked: parentPath(p.get).get("") else: p.get
        if stackPath == model.tabPlaceholder.stackPath:
          gapAt = model.tabPlaceholder.index
          gapCells = model.tabPlaceholder.cells
    let caret = paintPane(g, region, model, geometry.inner,
                          focusedStrip = highlight and
                                         region.pane == model.focused and
                                         not contributedFocused,
                          gapAt = gapAt, gapCells = gapCells)
    # THE CARET IS THE FOCUSED EDITOR'S: another pane with the focus, or a
    # plugin's pane, and the editor shows none.
    if caret.shown and model.hasFocus and model.focused == paneEditor and
       region.pane == paneEditor and not contributedFocused:
      result.editCaret = caret
  # An extension's panes, from their own list (`project.ContributedRegion`).
  for region in projection.contributed:
    paintContributedPane(g, region, model, geometry.inner,
                         focusedStrip = highlight and
                                        region.id == model.focusedContributed)
  var focusedArea = CellArea()
  if highlight:
    if contributedFocused:
      focusedArea = projection.regionForContributed(model.focusedContributed)
    else:
      for region in projection.regions:
        if region.pane == model.focused:
          focusedArea = region.area
  paintDividers(g, dividerStandIns(projection), geometry.inner, focusedArea,
                highlight, model.dividers)
  if projection.status != prOk and body.height > 0:
    g.paint(body.row, body.col, degradedBanner(projection.status, width))
  # PLAT-51 deliverable 8: A NEW TAB'S WELCOME SCREEN takes the whole body —
  # the panes belong to a session, and this tab has none yet.
  if model.welcome.shown:
    result.welcomeLayout = paintWelcome(g, model.welcome, body)
  elif model.agentSession.shown:
    result.agentActivityArea = paintAgentSessionView(g, model.agentSession, body,
                                                     model.agentActivity)

  # THE TRACEPOINT DIALOG IS AN OVERLAY, painted AFTER every pane and over
  # whichever ones it covers. It is deliberately not one of `projectLayout`'s
  # rectangles: a modal that took a share of the layout would shrink the source
  # pane on a profile that has no room to spare, and every profile would have to
  # be re-measured to add it. `tracepointOverlayArea` is the rectangle, derived
  # from the body, and it is REPORTED on `ShellScreen` so a test reads the same
  # coordinates the paint used.
  # PLAT-15's frame viewer, on the same rule and BELOW the tracepoint dialog in
  # paint order: the dialog is modal and takes text input, so a picture painted
  # over it would obscure the field a user is typing into. The frame viewer is
  # painted first and the dialog, when both are open, is on top.
  if model.frameViewer.open:
    let area = frameViewerOverlayArea(body)
    g.fillSurface(area.row, area.col, area.width, area.height, srSurfaceCard)
    result.frameViewer = paintFrameViewer(g, area, model.frameViewer)

  if model.tracepoints.open:
    let area = tracepointOverlayArea(body)
    g.fillSurface(area.row, area.col, area.width, area.height, srSurfaceCard)
    discard paintTracepointManager(g, area, model.tracepoints)

  # PLAT-6's transient state, painted LAST over the body, on exactly the rule
  # above: the drag ghost, the highlighted drop target, the resize guide, the
  # dock strips and a revealed dock are all chrome over the arrangement rather
  # than a share of it. `decorations` is empty when nothing is docked and no
  # gesture is in flight, so this call paints nothing on a screen CTUI-3 would
  # have painted and the goldens do not move.
  if not model.bodyTaken:
    paintDecorations(g, decorations)
  # PLAT-49 part B: A DOCKED PANE SHOWN OPEN, in the band the tree gave up
  # (`geometry.openDock`) — a pane of the tiled screen, painted as a placed
  # pane is, with its one-tab strip.
  if not geometry.openDock.isEmptyArea and not model.bodyTaken:
    if geometry.openDockContributed.len > 0:
      # An extension's docked pane shown open, from its plugin's pushed tree.
      paintContributedPane(g, ContributedRegion(
        id: geometry.openDockContributed, title: geometry.openDockTitle,
        area: geometry.openDock, activeTab: -1), model, geometry.openDock,
        focusedStrip = model.focusedContributed == geometry.openDockContributed)
    else:
      let open = PaneRegion(pane: geometry.openDockPane,
                            title: geometry.openDockTitle,
                            area: geometry.openDock, tabs: @[], activeTab: -1)
      discard paintPane(g, open, model, geometry.openDock)
  # PLAT-48: the dock strips as labels on the tab-strip surface, and a
  # revealed dock as the docked pane itself, over the body. (The bottom
  # strip is on the status row since PLAT-49 part B and is painted with it,
  # below.)
  if not model.bodyTaken:
    paintDockStrips(g, geometry)
  if geometry.revealing and not geometry.reveal.isEmptyArea and
     not model.bodyTaken:
    paintRevealedPane(g, geometry, model)

  # PLAT-48: the menu's dropdowns and the omnibar's results are over
  # EVERYTHING — the panes, the dialogs, the strips — as the desktop's are.
  paintControlTooltip(g, bar, barLayout, width)
  result.menuDropdowns = menuDropdowns(bar, barLayout, width, height)
  paintMenuDropdowns(g, result.menuDropdowns)
  paintOmnibarDropdown(g, bar, barLayout, width, height)
  # CTF-M7 4b: the inbox popover under the bell, over the panes and the
  # menus, under the right-click menu.
  if model.inboxPopoverArea.width > 0 and model.inboxPopoverArea.height > 0:
    g.blit(model.inboxPopoverGrid, model.inboxPopoverArea.row,
           model.inboxPopoverArea.col)
  # PLAT-50: the event-content overlay over the body, and the right-click
  # menu over everything.
  result.contentArea = contentOverlayArea(model.content, body)
  paintContentOverlay(g, model.content, result.contentArea)
  paintCellTooltip(g, model.cellTooltip, width, height)
  result.contextMenuArea = contextMenuArea(model.contextMenu, width, height)
  paintContextMenu(g, model.contextMenu, result.contextMenuArea)

  # Anything painted over the caret's cell takes it away: a dialog, the
  # Welcome screen, a revealed dock, an open dock, a menu, the omnibar's
  # results, the content overlay, the right-click menu.
  if result.editCaret.shown:
    let at = result.editCaret
    proc covers(a: CellArea): bool =
      not a.isEmptyArea and at.row >= a.row and at.row < a.row + a.height and
        at.col >= a.col and at.col < a.col + a.width
    var covered = model.welcome.shown or model.contextMenu.open or
                  (not model.topBar.omnibar.isNil and
                   model.topBar.omnibar.isOpen) or
                  covers(result.overlay) or
                  covers(result.frameViewerOverlay) or
                  covers(result.contentArea) or
                  (not model.welcome.shown and
                   ((geometry.revealing and covers(geometry.reveal)) or
                    covers(geometry.openDock)))
    for d in result.menuDropdowns:
      if covers(d.area): covered = true
    if covered:
      result.editCaret = EditCaret()
    elif model.topBar.caretDrawn:
      # A terminal not known to shape or show its cursor (`caretDrawn`): the
      # caret is DRAWN into its cell, on the omnibar's rule — reverse for a
      # block, underline for a bar — and the cursor stays hidden.
      let blockShape = at.blockShape
      g.restyle(at.row, at.col, 1,
                proc(c: CellStyle): CellStyle =
                  var r = c
                  if blockShape: r.reverse = true
                  else: r.underline = true
                  r)

  var status = model.status
  if projection.status != prOk and status.notification.len == 0:
    status.notification = "layout " & $projection.status
  if height > HeaderRows:
    # PLAT-49 part B (finding 9): THE BOTTOM AUTO-HIDE LABELS ARE IN THIS ROW,
    # as the desktop renders them inside its status bar (Auto-Hide-Panes.md
    # §3.1, "Bottom strip integration"), IN THE DESKTOP'S ORDER (measured,
    # `plat49-panes-capture.spec.ts`): the file info first — language and
    # encoding — then the labels, then the status bar's own text.
    let lead = footerLeadCells(model.fileInfo)
    var footerEnd = min(width, lead)
    for strip in geometry.strips:
      if strip.edge == leBottom and strip.area.row == height - 1 and
         not strip.area.isEmptyArea:
        footerEnd = strip.area.col + strip.area.width + 1
    let sc = min(width, footerEnd)
    let sw = width - sc
    g.fillSurface(height - 1, 0, width, 1, srSurfaceStatusLine)
    if lead > 0:
      # In the status line's own text colour, as the rest of its text.
      g.paint(height - 1, 1, fitCells(model.fileInfo, max(0, min(width - 1,
              lead - 3))))
    if sw > 0:
      g.paint(height - 1, sc, statusBarText(status, sw, g.glyphs))
      # The two indicators in their own roles: the input mode, then the
      # product mode, exactly where `statusBarText` put them (it never drops
      # them).
      let modeCells = min(sw, textCells(status.modeText))
      g.paint(height - 1, sc, fitCells(status.modeText, modeCells),
              modeStyle(status.mode))
      let productText = productIndicator(status.product)
      let productCol = sc + textCells(status.modeText) + 1
      if productCol < width:
        g.paint(height - 1, productCol,
                fitCells(productText, min(textCells(productText),
                                          width - productCol)),
                productStyle(status.product))
      # PLAT-56: the build indicator in its verdict's colour, where
      # `statusBarText` put it.
      let buildCol = status.buildColumn
      if buildCol >= 0 and sc + buildCol < width:
        g.paint(height - 1, sc + buildCol,
                fitCells(status.build, min(textCells(status.build),
                                           width - sc - buildCol)),
                statusStyle(status.buildState))
    # The labels over the row's left, after the status line's ground.
    for strip in geometry.strips:
      if strip.edge == leBottom:
        paintDockStrips(g, LayoutGeometry(strips: @[strip],
                                          revealing: geometry.revealing,
                                          revealPane: geometry.revealPane,
                                          openDock: geometry.openDock,
                                          openDockPane: geometry.openDockPane))
    # The screen-reader mode (Terminal-Adaptation §9.4 SR-D7): THE MESSAGE
    # LEADS THE ROW. A screen reader reads the line from its start, and a
    # focus announcement right-aligned behind the file info and the bottom
    # labels was cut, or read last. The labels keep their cells for the
    # pointer (the strips are hit-tested from the geometry, not the text).
    if g.glyphs.quiet and status.notification.len > 0:
      let said = asciiProse(status.notification)
      g.fillSurface(height - 1, 0, width, 1, srSurfaceStatusLine)
      g.paint(height - 1, 0, repeat(' ', width))
      g.paint(height - 1, 1, fitCells(said & "   " & status.modeText & " " &
                                      productIndicator(status.product),
                                      max(0, width - 1)))

  for row in 0 ..< height:
    result.rows.add g.rowText(row)
    result.styledRows.add g.rowSpans(row)
  result.bars = g.bars

proc shellRows*(model: ShellModel; width, height: int;
                policy = DefaultProjectionPolicy): seq[string] =
  ## Just the rows, as text. The shape every CTUI-3 assertion is written
  ## against, unchanged by CTUI-5.
  shellScreen(model, width, height, policy).rows

proc frameTree*(r: TerminalRenderer; screen: ShellScreen): TerminalNode =
  ## A composed frame as a component tree: its rows, then (PLAT-47) its
  ## overlays over them — the drop tint and caret, the drag ghost — at the
  ## 16-colour Dark rung `styledRowNode` resolves an undegraded row at (see
  ## `styled_row`'s header).
  result = styledRowsTree(r, screen.styledRows)
  if screen.frameOverlays.len > 0:
    for node in overlayNodes(r, screen.frameOverlays, HarnessOverlayCaps):
      r.appendChild(result, node)

proc visibleRows*(screen: ShellScreen): seq[string] =
  ## The frame's rows as a terminal SHOWS them: `rows` with the label
  ## overlays (PLAT-47's drag ghost) written over the cells they cover. Tints
  ## change colours only, so they move no character.
  var grid: seq[seq[string]] = @[]
  for line in screen.rows:
    var row: seq[string] = @[]
    for r in runes(line):
      row.add $r
    grid.add row
  for o in screen.frameOverlays:
    if o.kind != foLabel or o.row < 0 or o.row >= grid.len:
      continue
    var c = o.col
    for r in runes(o.text):
      if c >= 0 and c < grid[o.row].len:
        grid[o.row][c] = $r
      inc c
  for row in grid:
    result.add row.join("")

proc renderShellTree*(model: ShellModel; r: TerminalRenderer;
                      width, height: int;
                      policy = DefaultProjectionPolicy): TerminalNode =
  ## The component tree for one frame: one `div` per screen row.
  ##
  ## Built through the renderer's own element API rather than the `ui` DSL, for
  ## the reason `app/tui_app.nim` records — this milestone's compile must not
  ## depend on `isonim`'s tailwind style map being generated.
  frameTree(r, shellScreen(model, width, height, policy))
