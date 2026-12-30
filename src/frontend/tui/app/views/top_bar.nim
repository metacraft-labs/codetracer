## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/top_bar.nim — PLAT-48 deliverables 1–5, the terminal's
## rendering. THE DESKTOP'S TOP BAR IN ONE ROW: the program menu, the
## debugger controls, the omnibar and the session tabs — and nothing else.
## The row once ended in a session header (`[ct] | trace: … | tick: …
## [PAUSED]`) that no other front-end has; the user removed it on
## 2026-11-29 (`views/header`'s note says where its facts went).
##
## ## Logical state in, cells out
##
## Nothing here owns state. The menu is the shared `MenuVM`, the omnibar the
## shared `OmnibarVM`, the tabs `session_tabs.tabsOf` over `HeadlessApp`,
## the controls `transport_icons.TransportControls` with the ViewModel's
## availability — the desktop renders the same models its own way. This
## module decides only what a TERMINAL decides: which cells each part gets,
## what a dropdown looks like, and which part a cell belongs to.
##
## ## Laid out by priority when the row is short
##
## `topBarLayout` hands out the row in this order (each part takes what it
## needs if it still fits):
##
##   1. the menu's ONE root button `≡`, and the omnibar as one `⌕` button
##      (the omnibar collapses to an icon, deliverable 5) — or, while it is
##      OPEN, as a field wide enough to type in;
##   2. the debugger controls: every control that fits, dropping from the
##      end of `transport_icons.TextPriority` first (text mode keeps exactly
##      a priority prefix; the icon modes use the same rule when even glyphs
##      do not fit);
##   3. the omnibar's field, replacing `⌕`;
##   4. the session tabs, scrolled so the active tab shows.
##
## ## The menu is the desktop's: one root button, cascading submenus
##
## PLAT-49 (the user, 2026-10-01). The desktop has a single root menu button;
## its first-level menus (File, Edit, …) are a list INSIDE it, and each opens
## its items as a submenu beside it. This row used to draw the first level as
## a flat menu bar of folder titles. Now the row holds only `≡`; opening it
## drops the first level below the button, and every entered folder cascades
## to the right of the item that opened it (`menuDropdowns`).
##
## ## Shaped by colour, not glyphs (PLAT-47's rule)
##
## No brackets around the active tab or the open menu, no rules through the
## row: a part is a run of cells on its role's surface.

import std/[options, strutils, unicode]

import isonim_tui

import codetracer_embed   # the Menu / Omnibar ViewModels, the controls
import headless_app/session_tabs

import ../layout/cells
import ../layout/project
import ../theme/roles
import ./header
import ./styled_row
from ./pie_glyph import pieText
import ../../../../common/view_vocabulary/sessions_bar_fit
export sessions_bar_fit
from ../../../styles/agent_harbor_palette import ahPalette, pieInks

export session_tabs

type
  TopBarPart* = enum
    tpMenuButton = "menu"
    tpHistoryBack = "history-back"
      ## Desktop parity: navigation history back (`#history-back-image`).
    tpHistoryForward = "history-forward"
      ## Desktop parity: navigation history forward (`#history-forward-image`).
    tpControl = "control"
    tpResetOperation = "reset-operation"
      ## Desktop parity: reset current operation (`#reset-operation-image`).
    tpRunTests = "run-tests"
      ## Desktop parity: record and replay tests (`#run-tests-image`).
    tpStop = "stop"
      ## M76: the toolbar's Stop, at its tail (`StopControl`).
    tpEditCommand = "edit-command"
      ## Edit mode's toolbar: the project's Build and Run, in place of the
      ## debugger controls (`TopBarModel.editSurface`).
    tpOmnibar = "omnibar"
    tpTab = "tab"
    tpTabMore = "tab-more"
    tpTabAdd = "tab-add"
      ## PLAT-49 part B: the strip's "+" (`NewSessionTabGlyph`).
    tpAgentHarbor = "agent-harbor"
      ## CTF-M3: `[N Agent Harbor sessions]`, which opens the session list.
    tpInboxBell = "inbox-bell"
      ## CTF-M7 4b: the inbox group's bell and the inbox's count; it opens
      ## the inbox popover.
    tpInboxPrev = "inbox-prev"
      ## Previous (`inbox.previous`, the window's `Alt+[`).
    tpInboxNext = "inbox-next"
      ## Next (`inbox.next`, the window's `Alt+]`).
    tpInboxAuto = "inbox-auto"
      ## The mark shown while auto-switch is on.

  TopBarInboxGroup* = object
    ## CTF-M7 4b: the inbox group as the terminal's top bar draws it (CTF-P1d
    ## step 8, D32), read from the inbox viewmodel through
    ## `agent_harbor_sessions_bar_words.inboxGroupStateOf` by the host.
    shown*: bool
      ## An Agent Harbor source is followed; false draws no group.
    bell*: string
      ## The bell's glyph for this terminal's tier (`BellGlyph`, `!` on the
      ## basic and ASCII tiers).
    badge*: string
      ## The inbox's count, "" when nothing waits (the bell stays, muted).
    prevEnabled*, nextEnabled*: bool
    autoOn*: bool
    bellTitle*, prevTitle*, nextTitle*: string
      ## The tooltips (D32, D35): the bell's names how much waits, where the
      ## reader is (`2 of 5`) and the keys; Previous's and Next's name their
      ## key, or say the terminal cannot send it.

  TopBarSegment* = object
    part*: TopBarPart
    row*: int
      ## CTF-M3 4e: the screen row it is on: the bar's (`barRow`), or one of
      ## the rows of session tabs above it.
    col*, width*: int
    index*: int
      ## The `TransportControls` index for a control; the tab's index for a
      ## tab (`tpTabMore`: -1 = scroll left, +1 = scroll right).

  EditCommandView* = object
    ## One of Edit mode's toolbar buttons, as the shared Edit-mode toolbar
    ## model (`edit_mode_toolbar.editModeToolbar`) composed it: the desktop's
    ## `build-image` / `run-image`.
    id*: string
    label*: string
    enabled*: bool
    title*: string
      ## What it does or why it is off (`buttonTitle`'s rule): its tooltip,
      ## and what a press on a disabled one says.
    commandLine*: string
      ## What Build runs, in the project folder ("" when nothing is known).

  TopBarModel* = object
    ## Everything the row shows, as values and the shared ViewModels.
    editSurface*: bool
      ## EDIT MODE'S TOOLBAR. As on the desktop (Edit-Mode-Toolbar.md §7.3,
      ## `topbarSurface`), the bar carries the project's commands —
      ## `editCommands` — and none of the debugger controls or Stop: there
      ## is no replay session for them to control.
    editCommands*: seq[EditCommandView]
      ## The Edit-mode buttons shown (`visibleButtons`), in order. Empty on a
      ## project nothing recognises: then the bar has no buttons at all.
    menu*: MenuVM
    omnibar*: OmnibarVM
    icons*: IconsMode
    glyphs*: GlyphProfile
      ## PLAT-71: the terminal's glyph profile (set with the shell's), which
      ## decides whether the `unicode` icons can be drawn (`effectiveIconsOf`).
    graphicsDrawn*: bool
      ## The terminal was measured to draw pictures (kitty graphics). In
      ## `graphics` mode without it the controls fall back to `unicode`
      ## glyphs — a mode the terminal cannot show is never drawn as blanks.
    controlsEnabled*: seq[bool]
      ## Per `TransportControls`, from the ViewModel's `transportAvailable`.
      ## Empty means "no session": every control is drawn disabled.
    hideControls*: bool
      ## When true the transport controls and Stop are omitted from the layout
      ## entirely — used while the Welcome screen is shown so the bar does not
      ## carry controls that belong to a previously opened trace (issue #833).
    hoveredControl*: int
      ## The control under the pointer (or keyboard-focused), -1 for none.
    stopEnabled*: bool
      ## M76: a debugging session is open, so the Stop control can end it.
    hoveredStop*: bool
      ## M76: the pointer is on Stop; `hoverTooltip` is its tooltip.
    historyBackEnabled*: bool
      ## Desktop parity: jump-history back button availability.
    historyForwardEnabled*: bool
      ## Desktop parity: jump-history forward button availability.
    resetOperationEnabled*: bool
      ## Desktop parity: reset-operation button availability.
    runTestsEnabled*: bool
      ## Desktop parity: run-tests button availability.
    hoveredExtra*: TopBarHitKind
      ## Desktop parity: hovered extra toolbar button (`thHistoryBack`,
      ## `thHistoryForward`, `thResetOperation`, `thRunTests`), or `thNone`.
    hoverTooltip*: string
      ## PLAT-49: its tooltip (`debug_controls_vm.transportTooltip`), drawn
      ## as a one-row label under it (`paintControlTooltip`).
    hoveredTab*: int
      ## PLAT-49 part B: the session tab under the pointer, -1 for none; its
      ## `SessionTabView.tooltip` is drawn under it as a control's is.
    canAddTab*: bool
      ## PLAT-49 part B: the host can open a recording in a new session tab,
      ## so the strip carries the desktop's "+" (`NewSessionTabGlyph`) —
      ## with one session or several, as the desktop's does.
    hoveredTabAdd*: bool
      ## The pointer is on the "+": its tooltip (`NewSessionTabTitle`).
    tabs*: seq[SessionTabView]
    tabScroll*: int
    stripOverflow*: SessionsBarOverflow
      ## CTF-M3 4e: `sessionsBarOverflow` (ACI-AREQ6): the tabs that do not
      ## fit the bar's line wrap onto rows above it (`rows`, the default) or
      ## go behind the `+N` chip (`popup`).
    agentHarborItem*: string
      ## CTF-M3: the Agent Harbor item's text, drawn after the strip's "+";
      ## "" draws nothing.
    agentHarborItemShort*: string
      ## Its short form, drawn when the full text has no room; the item is
      ## the way to the session list, so it gives up words, not its place.
    inboxGroup*: TopBarInboxGroup
      ## CTF-M7 4b: the inbox group, right-aligned at the end of the strip's
      ## area; its width is taken before the tabs are fitted, so it is drawn
      ## whole or not at all.
    hoveredInbox*: int
      ## The group's part under the pointer: 0 none, 1 the bell, 2 Previous,
      ## 3 Next; its tooltip is drawn under it.
    caretDrawn*: bool
      ## PLAT-49: the terminal is not known to honour DECSCUSR
      ## (`isonim_tui.caretSupportFor`), so the open omnibar's caret is
      ## DRAWN into its cell (`isonim_tui.drawCaret`'s rule: reverse for the
      ## overwrite block, underline for the insert bar) instead of being the
      ## terminal's own cursor.
    mode*: DesignMode
      ## The design-system mode the screen's roles resolve in
      ## (`TerminalCapabilities.mode`, set by the shell). A session tab's
      ## progress pie resolves its ink against its tab's ground in this mode
      ## (`sessionTabPieInk`), so the ink and the ground are one theme's.

  TopBarLayout* = object
    width*: int
    segments*: seq[TopBarSegment]
    omnibarField*: bool
    effectiveIcons*: IconsMode
    shownControls*: seq[int]
    tabFirst*: int
    barRow*: int
      ## CTF-M3 4e (ACI-AREQ6, ACI-AREQ9): how many rows of session tabs are
      ## above the bar (at most two), so the bar's own row; 0 when every tab
      ## is on the bar's line.
    hiddenTabs*: seq[int]
      ## The tabs behind the `+N` chip (`tpTabMore`, the fit's `popup`), in
      ## order; the `+N` menu lists them (`session_tabs.overflowMenuOf`).
    menuFromActive*: bool
      ## The chip gave way to the active tab (the fit's `popupFromActive`,
      ## rule 6): a press on the active tab opens the `+N` menu.
    activeTab*: int
      ## The active tab's index among the strip's tabs; -1 for none drawn.
    agentHarborText*: string
      ## CTF-M3: the Agent Harbor item's text this layout draws (its full or
      ## short form), "" when it has none.

  DropdownRow* = object
    ## One row of a dropdown: an item (its index in the level's folder), or a
    ## separator gap (`item == -1`).
    row*: int
    item*: int

  MenuDropdown* = object
    area*: CellArea
    level*: MenuLevelView
    rows*: seq[DropdownRow]
    checks*: seq[int]
      ## Per item of `level`: -1 for an ordinary item, 0 / 1 for a toggle
      ## item (`menu_vm.toggleItem`, View > Word Wrap) unticked / ticked.
      ## A level with a toggle draws a check column before every label.

  TopBarHitKind* = enum
    thNone, thMenuButton, thHistoryBack, thHistoryForward, thControl,
    thResetOperation, thRunTests, thOmnibar, thTab, thTabMore, thTabClose,
    thTabAdd, thStop, thEditCommand, thAgentHarbor, thInboxBell, thInboxPrev,
    thInboxNext

  TopBarHit* = object
    kind*: TopBarHitKind
    index*: int

const
  MenuButtonGlyph* = canonical(grMenuButton)
  OmnibarGlyph = canonical(grOmnibar)
  FolderMarker = canonical(grOverflowRight)
  AutoSwitchMarkText* = "auto"
    ## The inbox group's auto-switch mark: the words module's
    ## `AutoSwitchIndicatorText`, which a test holds equal.
  OmnibarOpenMinCells* = 16
  OmnibarFieldMinCells* = 14
  OmnibarResultRows* = 10
  OmnibarGround* = srSurfaceEditor
    ## PLAT-51: the omnibox's ground in EVERY state is the editor's
    ## (`editor-theme/ground`), its text the editor's default foreground.
  OmnibarTextStyle* = CellStyle(role: srEditorText, surface: OmnibarGround)
  OmnibarPlaceholderStyle* = CellStyle(role: srLineNumber,
                                       surface: OmnibarGround, italic: true)
    ## The placeholder: the editor's muted foreground (the gutter's line
    ## numbers), italic so it is never read as a typed query.
  OmnibarMutedStyle* = CellStyle(role: srLineNumber, surface: OmnibarGround)
  OmnibarSelectedStyle* = CellStyle(role: srEditorText,
                                    surface: srSurfaceSelection, bold: true)
    ## The selected result: the editor's selection colour under the editor's
    ## foreground, as the editor draws a selection.
  GraphicsControlCells* = 2
    ## A picture control is two cells wide and one tall: about square at the
    ## usual 1:2 cell, which is what the desktop's 16x16 marks are drawn in.
  TopBarPlaceholder* = OmnibarPlaceholder
    ## The Omnibar ViewModel's placeholder (PLAT-49) — the words the desktop
    ## and GPUI show in the same empty field.
  OmnibarPad* = 1
    ## The field's inner padding, each side: it is an input box on its own
    ## surface, not text on the bar. Since PLAT-50 the padding cell on each
    ## side carries the field's border as an edge line (`FieldEdgeLeft` /
    ## `FieldEdgeRight`).
  FieldEdgeLeft* = canonical(grFieldEdgeLeft)
    ## PLAT-50: the field's (and the menu button's) left border — U+2595
    ## RIGHT ONE EIGHTH BLOCK, a line at the cell's right edge, against the
    ## field — in ui/border/secondary on the bar's ground, the desktop's
    ## `.command-input-row` 1px border in a cell.
  FieldEdgeRight* = canonical(grFieldEdgeRight)
    ## PLAT-50: the field's right border — U+258F LEFT ONE EIGHTH BLOCK.
  DesktopEmPx = 16.0
    ## PLAT-50: the desktop caption bar's em (its 16px root font), which its
    ## omnibox width is written in.
  DesktopCellPx = 9.63
    ## The desktop's editor monospace cell, measured (PLAT-49 part B,
    ## `binding.DesktopCellWidthPx`): one terminal cell stands for this many
    ## of the desktop's pixels.
  OmnibarDesktopFloorCells* = int(24.0 * DesktopEmPx / DesktopCellPx + 0.5)
    ## `clamp(24em, 24vw, 40em)`'s floor in cells (40).
  OmnibarDesktopCeilingCells* = int(40.0 * DesktopEmPx / DesktopCellPx + 0.5)
    ## Its ceiling in cells (66).
  OmnibarDesktopShare* = 0.24
    ## Its middle term: 24% of the row (`24vw`).

# ---------------------------------------------------------------------------
# Widths
# ---------------------------------------------------------------------------

const
  NewSessionTabCells* = 3
    ## The "+" with a cell each side.
  StripMarginCells* = 1
    ## CTF-M3 4e (ACI-AREQ10): the cell always kept clear between the
    ## omnibox and the right-aligned session strip.
  TabMoreChipCells* = 4
    ## The `+N` chip ending the last row when the tabs pass the rows' cap.
  MinCutTabCells* = 12
    ## CTF-M3: the narrowest a cut tab is drawn (a few cells of its label and
    ## its close control).
  SessionTabGapCells* = CaptionStripCells.gap
    ## PLAT-49 part B (finding 7): one cell of the bar between two session
    ## tabs, so each is a separate item on its own ground (the desktop's
    ## `.session-tab` `margin-right CONTROL_GAP`), the caption strip's gap in
    ## cells (`sessions_bar_fit.CaptionStripCells`).

func agentGlyph*(a: SessionTabAgent; glyphs = DefaultGlyphs): string =
  ## The agent indicator a tab draws before its label: its progress pie
  ## (`session_tabs.pieOf`, drawn by the terminal's pie rule
  ## `pie_glyph.pieText`), the agent's state by its ink and its milestones by
  ## the glyph's wedge: one cell in every glyph tier. In the screen-reader
  ## mode (`glyphs.quiet`) it is the pie's words instead, several cells.
  ## Nothing without an agent.
  let pie = pieOf(a)
  if pie.isNone: "" else: pieText(pie.get, glyphs)

func sessionTabRole*(active: bool): SemanticRole =
  ## The role a session tab's cells are drawn on: the active tab the
  ## strips' selected tab (`srTabActive`), every other one a subtle step
  ## off the bar (`srSessionTab`).
  if active: srTabActive else: srSessionTab

func sessionTabGround*(active: bool; mode: DesignMode): string =
  ## The colour of a session tab's ground (`#rrggbb`) in `mode`: its role's
  ## background token (`sessionTabRole`).
  tokenHex(spec(sessionTabRole(active)).bg, mode)

proc sessionTabPieInk*(t: SessionTabView; mode: DesignMode): string =
  ## The ink of a session tab's pie glyph: its role's ink for the tab's own
  ## ground in `mode` (`agent_harbor_palette.pieInks`: 3.3:1 on it, the
  ## roles 20 CIEDE2000 apart), the inks every Agent Harbor pie takes on its
  ## ground. "" for a tab with no agent, which draws no pie. It inks the
  ## glyph only: the pie's words in the screen-reader mode are text, and
  ## keep the tab's text ink (`paintTopBar`).
  let pie = pieOf(t.agent)
  if pie.isNone: ""
  else: ahPalette(mode).pieInks(pie.get.role,
                                sessionTabGround(t.active, mode)).wedge

func tabText*(t: SessionTabView; glyphs = DefaultGlyphs): string =
  ## A session tab's cells: ` [pie ]label [× ]`. The pie is one cell in every
  ## glyph tier, so its width is the same on every profile that draws
  ## glyphs; in the screen-reader mode it is the pie's words (`agentGlyph`),
  ## and the tab is that much wider. The label is the title
  ## (`SessionTabView.label`), its agent's milestones in the tooltip.
  let glyph = agentGlyph(t.agent, glyphs)
  result = " " & (if glyph.len > 0: glyph & " " else: "") &
           (if t.label.len > 0: t.label else: t.title) & " "
  if t.closable:
    result.add glyphs.glyph(grTabClose) & " "

proc tabCells*(t: SessionTabView; glyphs = DefaultGlyphs): int =
  ## A session tab's width in cells, in the glyph profile it is drawn in: in
  ## the screen-reader mode the agent's pie is its words, several cells.
  textCells(tabText(t, glyphs))

proc effectiveIconsOf*(m: TopBarModel): IconsMode =
  ## The icons the bar actually draws. PLAT-71 (Terminal-Adaptation §6.1):
  ## the `unicode` icons (`⏮ ⏵ ↷ …`) are outside the `basic` tier and some
  ## are East Asian Width `A`, so a `basic`, ambiguous-wide or ASCII profile
  ## draws the `text` icons instead — as the ASCII tier does for any glyph
  ## icon. Pictures (`graphics`) are not glyphs and are kept.
  result = if m.icons == imGraphics and not m.graphicsDrawn: imUnicode
           else: m.icons
  if result == imGraphics:
    return
  if m.glyphs.tier == tierAscii:
    return imText
  if result == imUnicode and (m.glyphs.tier == tierBasic or
                              m.glyphs.ambiguousWide):
    return imText

proc controlCells*(mode: IconsMode; i: int): int =
  ## One control's cells, its padding included.
  case mode
  of imGraphics: GraphicsControlCells + 1
  of imText: textButtonCells(TransportControls[i])
  else: textCells(TransportControls[i].glyphFor(mode)) + 2

const
  HistoryBackControl* = TransportControl(
    id: "history-back", label: "History back", clientAction: "historyBack",
    nerd: "\u{EA9B}", unicode: "‹", text: "Back")
  HistoryForwardControl* = TransportControl(
    id: "history-forward", label: "History forward",
    clientAction: "historyForward",
    nerd: "\u{EA9C}", unicode: "›", text: "Fwd")
  ResetOperationControl* = TransportControl(
    id: "reset-operation", label: "Reset operation",
    clientAction: "resetOperation",
    nerd: "\u{EB37}", unicode: "↺", text: "Reset")
  RunTestsControl* = TransportControl(
    id: "run-tests", label: "Record and replay tests in a new window",
    clientAction: "runTests",
    nerd: "\u{EBE5}", unicode: "⎇", text: "Tests")

proc extraControlOf*(part: TopBarPart): TransportControl =
  case part
  of tpHistoryBack: HistoryBackControl
  of tpHistoryForward: HistoryForwardControl
  of tpResetOperation: ResetOperationControl
  of tpRunTests: RunTestsControl
  of tpStop: StopControl
  else: StopControl

proc extraControlCells*(mode: IconsMode; part: TopBarPart): int =
  ## One Desktop-parity extra toolbar control's cells, padding included.
  let c = extraControlOf(part)
  case mode
  of imGraphics: GraphicsControlCells + 1
  of imText: textButtonCells(c)
  of imNerd: textCells(c.nerd) + 2
  else: textCells(c.unicode) + 2

proc stopCells*(mode: IconsMode): int =
  ## The Stop control's cells, its padding included. In `graphics` mode Stop
  ## is rasterised from `build_stop.svg` just like the other Desktop marks.
  extraControlCells(mode, tpStop)

proc controlsSubset*(mode: IconsMode; budget: int): seq[int] =
  ## The controls that fit `budget` cells: every one when they all do, else
  ## the longest prefix of `TextPriority` that fits — the text mode's rule,
  ## used by every mode — in toolbar order.
  if mode == imText:
    return textPrioritySubset(budget, gap = 1)
  var total = 0
  for i in 0 ..< TransportControls.len:
    total += controlCells(mode, i)
  if total <= budget:
    for i in 0 ..< TransportControls.len: result.add i
    return
  var chosen: seq[int] = @[]
  var used = 0
  for id in TextPriority:
    let i = controlIndex(id)
    let w = controlCells(mode, i)
    if used + w > budget:
      break
    used += w
    chosen.add i
  for i in 0 ..< TransportControls.len:
    if i in chosen:
      result.add i

const
  EditCommandGlyphs* = [
    # (id, nerd, unicode): the desktop's marks (`edit_toolbar_marks` — a
    # hammer, a play triangle) as one-cell glyphs; text mode writes the label.
    ("build-image", "\u{EB6D}", "⚒"),
    ("run-image", "\u{EB2C}", "⏵")]

func editCommandGlyph*(c: EditCommandView; mode: IconsMode): string =
  ## The button's face in `mode`: its glyph, or (text mode, or an id with no
  ## glyph) its label. Graphics mode draws the glyph: the desktop's marks are
  ## not among the pictures this terminal rasterises.
  if mode != imText:
    for (id, nerd, unicode) in EditCommandGlyphs:
      if id == c.id:
        return if mode == imNerd: nerd else: unicode
  c.label

proc editCommandCells*(mode: IconsMode; c: EditCommandView): int =
  ## One Edit-mode button's cells, its padding included.
  textCells(editCommandGlyph(c, mode)) + 2

proc editCommandsWidth(mode: IconsMode; cmds: seq[EditCommandView]): int =
  for k, c in cmds:
    result += editCommandCells(mode, c)
    if k > 0:
      inc result

proc controlsWidth(mode: IconsMode; shown: seq[int]): int =
  for k, i in shown:
    result += controlCells(mode, i)
    if mode == imText and k > 0:
      inc result

# ---------------------------------------------------------------------------
# Layout
# ---------------------------------------------------------------------------

func omnibarDesktopCells*(width: int): int =
  ## PLAT-50: the width the desktop gives its omnibox in a row `width` cells
  ## wide — `COMMAND_PROMPT_WIDTH = clamp(24em, 24vw, 40em)`
  ## (components/menu_bar.styl), in the desktop's own cells.
  clamp(int(float(width) * OmnibarDesktopShare + 0.5),
        OmnibarDesktopFloorCells, OmnibarDesktopCeilingCells)

proc inboxGroupCells*(ig: TopBarInboxGroup): int =
  ## The cells the inbox group takes on a row: the bell with its count, a
  ## gap, Previous, a gap, Next, and while auto-switch is on a gap and the
  ## `auto` mark; 0 when the group is not shown. The top bar holds this
  ## much before any tab is fitted, and a story frame's fit reserves it the
  ## same way (`sessions_bar_fit`'s `groupWidth`).
  if not ig.shown: return 0
  let bellW = textCells(ig.bell & ig.badge)
  let autoW = if ig.autoOn: textCells(AutoSwitchMarkText) else: 0
  bellW + 1 + 1 + 1 + 1 + (if autoW > 0: autoW + 1 else: 0)

proc inboxGroupSegments*(ig: TopBarInboxGroup; col: int): seq[TopBarSegment] =
  ## Where each part of the inbox group goes when the group starts at
  ## `col`: the bell, Previous, Next, and the `auto` mark while auto-switch
  ## is on, each one cell apart. Empty when the group is not shown.
  if not ig.shown: return
  var at = col
  let bellW = textCells(ig.bell & ig.badge)
  result.add TopBarSegment(part: tpInboxBell, col: at, width: bellW)
  at += bellW + 1
  result.add TopBarSegment(part: tpInboxPrev, col: at, width: 1)
  at += 2
  result.add TopBarSegment(part: tpInboxNext, col: at, width: 1)
  at += 2
  if ig.autoOn:
    result.add TopBarSegment(part: tpInboxAuto, col: at,
                             width: textCells(AutoSwitchMarkText))

type
  InboxGroupColours* = object
    ## The roles the inbox group is painted in: the ground its parts sit on
    ## and each part's ink. A frame that places the group on another row (the
    ## status line, a story frame) hands its own; the top bar's are
    ## `TopBarInboxColours`.
    surface*: SemanticRole   ## the parts' ground
    waiting*: SemanticRole   ## the bell with a count
    quiet*: SemanticRole     ## the bell with nothing waiting; a step with nowhere to go
    enabled*: SemanticRole   ## a step that can step
    mark*: SemanticRole      ## the `auto` mark

const TopBarInboxColours* = InboxGroupColours(surface: srSurfaceTopBar,
  waiting: srChromeInfo, quiet: srChromeMuted, enabled: srChromeText,
  mark: srChromeInfo)
  ## The top bar's colours for its group.

proc paintInboxPart(g: var StyledGrid; row: int; s: TopBarSegment;
                    ig: TopBarInboxGroup; colours = TopBarInboxColours) =
  ## One part of the inbox group, in `colours`.
  case s.part
  of tpInboxBell:
    # The bell muted, with no count, when nothing waits (D32, default 1).
    g.paint(row, s.col, fitCells(ig.bell & ig.badge, s.width),
            CellStyle(role: (if ig.badge.len > 0: colours.waiting else: colours.quiet),
                      surface: colours.surface))
  of tpInboxPrev, tpInboxNext:
    let enabled = if s.part == tpInboxPrev: ig.prevEnabled else: ig.nextEnabled
    g.paint(row, s.col, (if s.part == tpInboxPrev: g.glyphText(grOverflowLeft)
                         else: g.glyphText(grOverflowRight)),
            CellStyle(role: (if enabled: colours.enabled else: colours.quiet),
                      surface: colours.surface))
  of tpInboxAuto:
    g.paint(row, s.col, fitCells(AutoSwitchMarkText, s.width),
            CellStyle(role: colours.mark, surface: colours.surface))
  else: discard

proc drawInboxGroup*(g: var StyledGrid; row, col: int;
                     ig: TopBarInboxGroup;
                     colours = TopBarInboxColours): int =
  ## Paints the inbox group at (`row`, `col`), exactly as the top bar draws
  ## it, and answers the cells it took (`inboxGroupCells`). Only the parts
  ## are painted: the row's ground is the frame's, as the shell fills the
  ## top bar's. `colours` are the top bar's unless the frame hands its own
  ## row's. A story frame places the group with this; the top bar uses the
  ## same painter for its own segments.
  for s in inboxGroupSegments(ig, col):
    g.paintInboxPart(row, s, ig, colours)
  inboxGroupCells(ig)

proc topBarLayout*(m: TopBarModel; width: int;
                   screenRows = SessionsBarRowsMinScreenRows): TopBarLayout =
  ## Which cells each part of the row gets. See the module header for the
  ## priority order.
  result = TopBarLayout(width: width, effectiveIcons: m.effectiveIconsOf,
                        tabFirst: 0, activeTab: -1)
  if width <= 0:
    return
  let avail = width
  var used = 0
  proc take(n: int): bool =
    if used + n <= avail:
      used += n
      true
    else: false

  let omnibarOpen = not m.omnibar.isNil and m.omnibar.isOpen
  # 1. The menu's root button and the omnibar's button (or its open field).
  let menuW = if take(3): 3 else: 0
  var omniW = 0
  if omnibarOpen:
    # PLAT-50: open or closed, the field is the desktop's width
    # (`omnibarDesktopCells`) where the row has it.
    let want = max(OmnibarOpenMinCells, omnibarDesktopCells(width))
    let room = avail - used - 1
    omniW = min(want, room)
    if omniW >= 6: discard take(omniW + 1) else: omniW = 0
    result.omnibarField = omniW > 0
  elif take(4):
    omniW = 3
  # 1b. CTF-M7 4b: the inbox group, whole or not at all, before the controls
  # and the tabs take the row (D32: the tabs give way first).
  let ig = m.inboxGroup
  var groupW = 0
  if ig.shown:
    let want = inboxGroupCells(ig)
    if take(want + 1): groupW = want
  # 2. The controls — in Edit mode, its buttons instead, each whole or not
  # at all, in order. Outside Edit mode, omitted while the Welcome screen
  # is shown (issue #833).
  let controlBudget = avail - used - 1
  var editShown: seq[int] = @[]
  var editW = 0
  if m.editSurface:
    for i, c in m.editCommands:
      let w = editCommandCells(result.effectiveIcons, c) +
              (if editShown.len > 0: 1 else: 0)
      if editW + w > controlBudget:
        break
      editW += w
      editShown.add i
    if editW > 0:
      discard take(editW + 1)
  elif not m.hideControls:
    result.shownControls = controlsSubset(result.effectiveIcons,
                                          max(0, controlBudget))
  let controlsW = controlsWidth(result.effectiveIcons, result.shownControls)
  if controlsW > 0:
    discard take(controlsW + 1)
  # 2b. M76: Stop, at the toolbar's tail, with the room the transports
  # left — never in place of one of them, so the priority subset above is
  # exactly what it was; on a row too narrow for it, Stop stays the menu's
  # and the chord's.
  var stopW = 0
  if not m.hideControls and controlsW > 0 and
     take(stopCells(result.effectiveIcons) + 1):
    stopW = stopCells(result.effectiveIcons)
  # 2c. Desktop-parity extra debugger toolbar buttons (matching
  # `isonim_debug_controls_view.nim`):
  #   [history-back] [history-forward] ... [reset-operation] [run-tests] [stop]
  # Added only when all 9 transport controls already fit and room remains
  # (preserving narrow-row priority subset and keeping room for omnibar field).
  var histBackW, histFwdW, resetOpW, runTestsW = 0
  if not m.hideControls and not m.editSurface and
     result.shownControls.len == TransportControls.len:
    let extraReserve =
      if not omnibarOpen and omniW > 0: max(0, OmnibarFieldMinCells - omniW)
      else: 0
    proc takeDesktopExtra(n: int): bool =
      if used + n + extraReserve <= avail:
        used += n
        true
      else: false
    let hbW = extraControlCells(result.effectiveIcons, tpHistoryBack)
    let hfW = extraControlCells(result.effectiveIcons, tpHistoryForward)
    if takeDesktopExtra(hbW + hfW + 1):
      histBackW = hbW
      histFwdW = hfW
    let roW = extraControlCells(result.effectiveIcons, tpResetOperation)
    if takeDesktopExtra(roW):
      resetOpW = roW
    let rtW = extraControlCells(result.effectiveIcons, tpRunTests)
    if takeDesktopExtra(rtW):
      runTestsW = rtW
  # 3. The omnibar field. CTF-M3 4e (ACI-AREQ9): the omnibox keeps the line
  # whatever the tabs; they give way to it, to rows above the bar.
  if not omnibarOpen and omniW > 0:
    let room = avail - used
    if room >= OmnibarFieldMinCells - omniW:
      let grown = min(omnibarDesktopCells(width), omniW + room)
      if grown >= OmnibarFieldMinCells:
        used += grown - omniW
        omniW = grown
        result.omnibarField = true
  # 4. The strip's "+" (the desktop's add control is there with one session
  # or several), then CTF-M3's Agent Harbor item when there is room for all
  # of it (a clipped count would misstate it).
  var addW = 0
  if m.canAddTab and take(NewSessionTabCells + 1):
    addW = NewSessionTabCells
  var ahW = 0
  var ahText = ""
  for text in [m.agentHarborItem, m.agentHarborItemShort]:
    let cells = textCells(text)
    if cells > 0 and take(cells + 1):
      ahW = cells
      ahText = text
      break
  result.agentHarborText = ahText
  # The session tabs, only when there are several. CTF-M3: an opened Agent
  # Harbor session's tab is drawn even alone, so its title and its close
  # control are on screen.
  var holdsAgentTab = false
  for t in m.tabs:
    if t.agentSession: holdsAgentTab = true
  # The caption strip's tabs, alike in every host
  # (`sessions_bar_fit.captionStripFitInput`): an opened Agent Harbor
  # session's tab is drawn even alone (CTF-M3).
  let tabCount = if m.tabs.len >= 2 or holdsAgentTab: m.tabs.len else: 0
  var active = -1
  for i in 0 ..< tabCount:
    if m.tabs[i].active: active = i
  # Place, left to right: menu, controls; the omnibar CENTRED.
  #
  # PLAT-50 (the user, 2026-10-02: "the omnibox is centred in the top bar in
  # Electron"): measured, the desktop's caption bar is one flex row — the
  # toolbar and the session tab bar both `flex: 1 1 0` either side of the
  # omnibox — so the field sits in the MIDDLE of the bar and moves right only
  # when the toolbar (`min-width: max-content`) needs the room. Here the field
  # is centred on the row, never left of the controls, and never so far
  # right that the strip's fixed parts after it lose their cells.
  var col = 0
  if menuW > 0:
    result.segments.add TopBarSegment(part: tpMenuButton, col: col,
                                      width: menuW)
    col += menuW
    inc col
  if editW > 0:
    for k, i in editShown:
      if k > 0:
        inc col
      let w = editCommandCells(result.effectiveIcons, m.editCommands[i])
      result.segments.add TopBarSegment(part: tpEditCommand, col: col,
                                        width: w, index: i)
      col += w
    inc col
  if histBackW > 0 and histFwdW > 0:
    result.segments.add TopBarSegment(part: tpHistoryBack, col: col,
                                      width: histBackW)
    col += histBackW
    result.segments.add TopBarSegment(part: tpHistoryForward, col: col,
                                      width: histFwdW)
    col += histFwdW + 1
  if controlsW > 0:
    for k, i in result.shownControls:
      if result.effectiveIcons == imText and k > 0:
        inc col
      let w = controlCells(result.effectiveIcons, i)
      result.segments.add TopBarSegment(part: tpControl, col: col, width: w,
                                        index: i)
      col += w
    inc col
  if resetOpW > 0:
    result.segments.add TopBarSegment(part: tpResetOperation, col: col,
                                      width: resetOpW)
    col += resetOpW
  if runTestsW > 0:
    result.segments.add TopBarSegment(part: tpRunTests, col: col,
                                      width: runTestsW)
    col += runTestsW
  if stopW > 0:
    # At the toolbar's tail, matching Desktop GUI (`isonim_debug_controls_view`).
    result.segments.add TopBarSegment(part: tpStop, col: col, width: stopW)
    col += stopW + 1
  let addBlockW = addW + (if ahW > 0: (if addW > 0: 1 else: 0) + ahW else: 0)
  if omniW > 0:
    var after = StripMarginCells
    if addBlockW > 0: after += addBlockW + 1
    if groupW > 0: after += groupW + 1
    let rightLimit = width - 1
    let latest = rightLimit - after - omniW
    let centred = (width - omniW) div 2
    let at = max(col, min(centred, latest))
    result.segments.add TopBarSegment(part: tpOmnibar, col: at, width: omniW)
    col = at + omniW
  # CTF-M3 4e (ACI-AREQ10): the strip, through the shared fit, over the line
  # from the omnibox's end to one cell before the row's end; right-aligned,
  # the tabs on rows above the bar where the line has no room for them.
  # The screen-reader mode draws a tab's pie as its words (`agentGlyph`),
  # several cells: a tab is then as wide as its words need, so a reader
  # hears them whole, and the strip is otherwise the caption strip's.
  var metrics = CaptionStripCells
  if m.glyphs.quiet:
    for i in 0 ..< tabCount:
      metrics.tabMax = max(metrics.tabMax, tabCells(m.tabs[i], m.glyphs))
  let fit = captionStripFitOf(metrics, tabCount, active,
    area = max(0, width - 1 - col), rowWidth = max(0, width - 1),
    addWidth = addBlockW, groupWidth = groupW, chipWidth = TabMoreChipCells,
    margin = StripMarginCells, overflow = m.stripOverflow,
    rowCap = rowCapOf(terminal = true),
    rowsAllowed = rowsAllowedOf(terminal = true, screenRows))
  result.hiddenTabs = fit.popup
  result.menuFromActive = fit.popupFromActive and fit.popup.len > 0
  result.activeTab = active
  result.barRow = fit.rows.len
  if active >= 0 and fit.activeRegime != sarDrawn:
    result.tabFirst = active
  for k, slot in fit.inlineOrder:
    let at = col + fit.inlineX[k]
    case slot.kind
    of sskTab:
      result.segments.add TopBarSegment(part: tpTab, col: at,
                                        width: fit.inlineW[k], index: slot.index)
    of sskChip:
      result.segments.add TopBarSegment(part: tpTabMore, col: at,
                                        width: fit.inlineW[k], index: fit.popup.len)
    of sskAdd:
      var ax = at
      if addW > 0:
        result.segments.add TopBarSegment(part: tpTabAdd, col: ax, width: addW)
        ax += addW + 1
      if ahW > 0:
        result.segments.add TopBarSegment(part: tpAgentHarbor, col: ax, width: ahW)
    of sskGroup:
      result.segments.add inboxGroupSegments(ig, at)
  # The bar's own row is below the rows; the rows above it, each
  # right-aligned one cell before the row's end (ACI-AREQ6).
  for seg in result.segments.mitems: seg.row = result.barRow
  for r, row in fit.rows:
    var tc = fit.rowStarts[r]
    for i in row:
      let w = if i == active: fit.activeWidth else: metrics.tabMax
      result.segments.add TopBarSegment(part: tpTab, row: r, col: tc, width: w,
                                        index: i)
      tc += w + SessionTabGapCells
    if fit.chip and fit.chipRow == r:
      result.segments.add TopBarSegment(part: tpTabMore, row: r, col: tc,
                                        width: TabMoreChipCells,
                                        index: fit.popup.len)

proc segmentOf*(lay: TopBarLayout; part: TopBarPart; index = 0): TopBarSegment =
  for s in lay.segments:
    if s.part == part and (part notin {tpControl, tpTab, tpEditCommand} or
                           s.index == index):
      return s
  TopBarSegment(part: part, col: -1, width: 0, index: index)

# ---------------------------------------------------------------------------
# The omnibar's field and its caret (PLAT-49)
# ---------------------------------------------------------------------------

proc omnibarFieldText*(m: TopBarModel; width: int;
                       glyphs = DefaultGlyphs): tuple[text: string,
                                                      caretCell: int] =
  ## What the field shows inside its padding, and the caret's cell within
  ## that text: `⌕ ` and the query — scrolled so the caret stays in view — or
  ## the placeholder when there is no query.
  let room = max(0, width - 2 * OmnibarPad)
  let ob = m.omnibar
  if ob.isNil or not ob.isOpen or ob.query.len == 0:
    return (fitCells(glyphs.glyph(grOmnibar) & " " & TopBarPlaceholder, room),
            textCells(glyphs.glyph(grOmnibar) & " "))
  let lead = glyphs.glyph(grOmnibar) & " "
  let runes = ob.query.toRunes
  let caret = min(ob.cursorChars, runes.len)
  # The caret needs a cell of its own after the last character.
  let visible = max(1, room - textCells(lead) - 1)
  var first = 0
  if caret > visible:
    first = caret - visible
  var shown = ""
  for i in first ..< min(runes.len, first + visible + 1):
    shown.add $runes[i]
  (fitCells(lead & shown, room), textCells(lead) + (caret - first))

proc omnibarCaret*(m: TopBarModel; lay: TopBarLayout):
    tuple[shown: bool, row, col: int, overwrite: bool] =
  ## Where the open omnibar's caret is on screen, and whether it overwrites —
  ## the terminal's cursor goes there, a bar while inserting and a block
  ## while overwriting (`main.paint`).
  if m.omnibar.isNil or not m.omnibar.isOpen or not lay.omnibarField:
    return (false, 0, 0, false)
  let s = lay.segmentOf(tpOmnibar)
  if s.col < 0:
    return (false, 0, 0, false)
  let (_, cell) = omnibarFieldText(m, s.width)
  (true, 0, min(s.col + s.width - 1, s.col + OmnibarPad + cell),
   m.omnibar.overwrite)

proc omnibarSelectedCells*(m: TopBarModel; lay: TopBarLayout):
    tuple[col, width: int] =
  ## PLAT-70 Part D: the cells the open omnibar's SELECTED text occupies on
  ## row 0 (`OmnibarVM.selectedChars`: Find in Files' seed, which typing
  ## replaces), clipped to the field; width 0 when nothing is selected.
  if m.omnibar.isNil or not m.omnibar.isOpen or not lay.omnibarField:
    return (-1, 0)
  let (a, b) = m.omnibar.selectedChars
  if a < 0:
    return (-1, 0)
  let s = lay.segmentOf(tpOmnibar)
  if s.col < 0:
    return (-1, 0)
  let (_, caretCell) = omnibarFieldText(m, s.width)
  # The text is scrolled so the caret is in view: the caret's character is
  # at `caretCell`, and every character is one cell (as the caret's own
  # placement counts them).
  let caret = m.omnibar.cursorChars
  let lo = max(textCells(DefaultGlyphs.glyph(grOmnibar) & " "),
               caretCell + (a - caret))
  let hi = min(s.width - 2 * OmnibarPad, caretCell + (b - caret))
  if hi <= lo:
    return (-1, 0)
  (s.col + OmnibarPad + lo, hi - lo)

# ---------------------------------------------------------------------------
# Painting the row
# ---------------------------------------------------------------------------

proc paintTopBar*(g: var StyledGrid; m: TopBarModel; lay: TopBarLayout) =
  ## Row 0: every segment on its role's surface. The row's own surface (the
  ## top bar's card) is filled by the shell first.
  for s in lay.segments:
    case s.part
    of tpMenuButton:
      let open = not m.menu.isNil and m.menu.isOpen
      if lay.effectiveIcons == imGraphics:
        # Graphical mode draws the canonical CodeTracer logo (`ct_logo_dark.svg`)
        # via Kitty/Sixel over these reserved blank cells, matching Desktop's
        # `#menu-root #menu-logo-img` without the fallback hamburger glyph.
        let surf = if open: srTabActive else: srSurfaceTopBar
        g.fillSurface(s.row, s.col, s.width, 1, surf)
        g.paint(s.row, s.col, spaces(s.width),
                CellStyle(role: (if open: srTabActive else: srChromeText),
                          surface: surf))
      elif open:
        g.fillSurface(s.row, s.col, s.width, 1, srTabActive)
        g.paint(s.row, s.col, fitCells(" " & g.glyphText(grMenuButton) & " ", s.width),
                CellStyle(role: srTabActive, bold: true))
      else:
        g.paint(s.row, s.col, fitCells(" " & g.glyphText(grMenuButton) & " ", s.width),
                CellStyle(role: srChromeText, surface: srSurfaceTopBar))
        if s.width >= 3:
          g.paint(s.row, s.col, g.glyphText(grFieldEdgeLeft),
                  CellStyle(role: srBorderPane, surface: srSurfaceTopBar))
          g.paint(s.row, s.col + s.width - 1, g.glyphText(grFieldEdgeRight),
                  CellStyle(role: srBorderPane, surface: srSurfaceTopBar))
    of tpControl, tpStop, tpHistoryBack, tpHistoryForward, tpResetOperation,
       tpRunTests:
      # M76 + Desktop parity: every debugger toolbar button shares the bar's
      # ground, lifting only on hover; in `graphics` mode every mark (including
      # history, reset, run-tests and stop) is rasterised via Kitty/Sixel.
      let enabled =
        case s.part
        of tpControl: s.index < m.controlsEnabled.len and m.controlsEnabled[s.index]
        of tpStop: m.stopEnabled
        of tpHistoryBack: m.historyBackEnabled
        of tpHistoryForward: m.historyForwardEnabled
        of tpResetOperation: m.resetOperationEnabled
        of tpRunTests: m.runTestsEnabled
        else: false
      let hovered =
        case s.part
        of tpControl: m.hoveredControl == s.index
        of tpStop: m.hoveredStop
        of tpHistoryBack: m.hoveredExtra == thHistoryBack
        of tpHistoryForward: m.hoveredExtra == thHistoryForward
        of tpResetOperation: m.hoveredExtra == thResetOperation
        of tpRunTests: m.hoveredExtra == thRunTests
        else: false
      let role = if hovered: srTabActive
                 elif enabled: srChromeText
                 else: srChromeMuted
      # PLAT-50 (the user, 2026-10-02: "the toolbar buttons must not have a
      # separate (black) background"): a control is the BAR'S ground, as the
      # desktop's `.ct-button-image-md-secondary` buttons are (measured
      # #1b1b1b on the #1b1b1b `#menu`); only the hovered one is lifted.
      g.fillSurface(s.row, s.col, s.width, 1,
                    if hovered: srTabActive else: srSurfaceTopBar)
      let c = if s.part == tpControl: TransportControls[s.index]
              else: extraControlOf(s.part)
      let text =
        case lay.effectiveIcons
        of imGraphics: spaces(s.width)
        of imText: " " & c.text & " "
        else: " " & c.glyphFor(lay.effectiveIcons) & " "
      g.paint(s.row, s.col, fitCells(text, s.width),
              CellStyle(role: role, bold: hovered,
                        surface: (if hovered: srTabActive
                                  else: srSurfaceTopBar)))
    of tpEditCommand:
      # Drawn as a debugger control is — the bar's ground, muted when off —
      # with the desktop's mark as its glyph (`editCommandGlyph`).
      let c = m.editCommands[s.index]
      let role = if c.enabled: srChromeText else: srChromeMuted
      g.fillSurface(s.row, s.col, s.width, 1, srSurfaceTopBar)
      g.paint(s.row, s.col,
              fitCells(" " & editCommandGlyph(c, lay.effectiveIcons) & " ",
                       s.width),
              CellStyle(role: role, surface: srSurfaceTopBar))
    of tpOmnibar:
      if lay.omnibarField:
        # PLAT-49: AN INPUT BOX, open or closed. PLAT-50: on the design
        # system's input surface (`srSurfaceField`), one subtle step off the
        # bar, and BORDERED as the desktop's field is — the first and last
        # cells are the bar's ground carrying the border as an edge line
        # (`FieldEdgeLeft` / `FieldEdgeRight`, ui/border/secondary). Closed
        # (or open and empty) it shows the Omnibar ViewModel's placeholder,
        # in italic so it is never read as a typed query; open, the query
        # with the caret where the ViewModel's `cursor` is (`omnibarCaret`).
        #
        # PLAT-51 (Commands-And-Omnibox.md, "Omnibox colours on every
        # front-end"): THE EDITOR'S GROUND AND FOREGROUND, in every state —
        # idle, hovered, focused / typing — and the placeholder in the
        # editor's muted foreground (its line-number colour). The field's
        # bounds stay the `ui/border/secondary` edge lines below. This
        # supersedes PLAT-50's input surface (`srSurfaceField`), which the
        # user still read as "white".
        g.fillSurface(s.row, s.col, s.width, 1, OmnibarGround)
        g.paint(s.row, s.col, spaces(s.width), OmnibarTextStyle)
        let (text, _) = omnibarFieldText(m, s.width, g.glyphs)
        let showsPlaceholder = m.omnibar.isNil or m.omnibar.query.len == 0
        g.paint(s.row, s.col + OmnibarPad, text,
                if showsPlaceholder: OmnibarPlaceholderStyle
                else: OmnibarTextStyle)
        if s.width > 2 * OmnibarPad:
          g.fillSurface(s.row, s.col, 1, 1, srSurfaceTopBar)
          g.paint(s.row, s.col, g.glyphText(grFieldEdgeLeft),
                  CellStyle(role: srBorderPane, surface: srSurfaceTopBar))
          g.fillSurface(s.row, s.col + s.width - 1, 1, 1, srSurfaceTopBar)
          g.paint(s.row, s.col + s.width - 1, g.glyphText(grFieldEdgeRight),
                  CellStyle(role: srBorderPane, surface: srSurfaceTopBar))
        # PLAT-70 Part D: THE SELECTED SEED on the selection ground the
        # editor draws its selection on, so it reads as text the next key
        # replaces.
        let picked = omnibarSelectedCells(m, lay)
        if picked.width > 0:
          g.restyle(0, picked.col, picked.width,
                    proc(c: CellStyle): CellStyle =
                      c.withBackground(srSurfaceSelection))
        let caret = omnibarCaret(m, lay)
        if caret.shown and m.caretDrawn:
          g.restyle(0, caret.col, 1,
                    proc(c: CellStyle): CellStyle =
                      var r = c
                      if caret.overwrite: r.reverse = true
                      else: r.underline = true
                      r)
      else:
        g.paint(s.row, s.col, fitCells(" " & g.glyphText(grOmnibar) & " ", s.width),
                CellStyle(role: srChromeText, surface: srSurfaceTopBar))
    of tpTab:
      # PLAT-49 part B (finding 7): EACH SESSION TAB ON ITS OWN GROUND, a
      # cell of the bar between it and the next (`SessionTabGapCells`): the
      # active one the strips' selected tab (`srTabActive`), every other one
      # a subtle step off the bar (`srSessionTab`). The agent's progress pie
      # before the label, in its role's ink for the tab's own ground
      # (`sessionTabPieInk`), its milestones in the tooltip; the close
      # control at the end while there are several sessions.
      let t = m.tabs[s.index]
      let role = sessionTabRole(t.active)
      g.fillSurface(s.row, s.col, s.width, 1, role)
      # CTF-M3 4e: every tab is the strip's width (the caption strip's,
      # `CaptionStripCells`), so its label is cut to, or ends short of, the
      # cells before its close control, which is painted once, at the tab's
      # end (below).
      var bare = t
      bare.closable = false
      let room = if t.closable and s.width >= 3: s.width - 2 else: s.width
      g.paint(s.row, s.col, fitCells(tabText(bare, g.glyphs), room),
              CellStyle(role: role, bold: t.active))
      let glyph = agentGlyph(t.agent, g.glyphs)
      # The glyph takes the pie's ink; in the screen-reader mode the pie is
      # words, which keep the tab's text ink painted above (text holds 4.5:1,
      # the pie's ink only 3.3:1).
      if glyph.len > 0 and not g.glyphs.quiet:
        g.paint(s.row, s.col + 1, glyph,
                CellStyle(fg: sessionTabPieInk(t, m.mode), surface: role,
                          bold: t.agent.running))
      if t.closable and s.width >= 3:
        g.paint(s.row, s.col + s.width - 2, g.glyphText(grTabClose),
                CellStyle(role: srChromeMuted, surface: role))
    of tpTabMore:
      # CTF-M3 4e: the `+N` chip: how many tabs it holds.
      g.fillSurface(s.row, s.col, s.width, 1, srTabInactive)
      g.paint(s.row, s.col, fitCells("+" & $s.index, s.width),
              CellStyle(role: srChromeMuted, surface: srTabInactive))
    of tpTabAdd:
      # The desktop's `.session-tab-add`: a borderless button on the bar,
      # lit while the pointer is on it (its tooltip says "New tab").
      let role = if m.hoveredTabAdd: srTabActive else: srSurfaceTopBar
      g.fillSurface(s.row, s.col, s.width, 1, role)
      g.paint(s.row, s.col, fitCells(" " & NewSessionTabGlyph & " ", s.width),
              CellStyle(role: (if m.hoveredTabAdd: srTabActive
                               else: srChromeText),
                        bold: m.hoveredTabAdd))
    of tpAgentHarbor:
      g.paint(s.row, s.col, fitCells(lay.agentHarborText, s.width),
              CellStyle(role: srChromeInfo, surface: srSurfaceTopBar))
    of tpInboxBell, tpInboxPrev, tpInboxNext, tpInboxAuto:
      g.paintInboxPart(s.row, s, m.inboxGroup)

proc tooltipText*(m: TopBarModel): string =
  ## The tooltip under the pointer: a control's, else a session tab's
  ## (PLAT-49 part B — `SessionTabView.tooltip`, with the agent's task and
  ## progress while one works in that session).
  if (m.hoveredControl >= 0 or m.hoveredStop or
      m.hoveredExtra in {thHistoryBack, thHistoryForward, thResetOperation,
                         thRunTests}) and m.hoverTooltip.len > 0:
    m.hoverTooltip
  elif m.hoveredInbox in 1 .. 3 and m.inboxGroup.shown:
    case m.hoveredInbox
    of 1: m.inboxGroup.bellTitle
    of 2: m.inboxGroup.prevTitle
    else: m.inboxGroup.nextTitle
  elif m.hoveredTab >= 0 and m.hoveredTab < m.tabs.len:
    m.tabs[m.hoveredTab].tooltip
  elif m.hoveredTabAdd and m.canAddTab:
    NewSessionTabTitle
  else: ""

proc controlTooltipArea*(m: TopBarModel; lay: TopBarLayout;
                         width: int): CellArea =
  ## Where the hovered control's — or session tab's — tooltip goes: the row
  ## under the bar, from the item's first cell (moved left where it would run
  ## off the screen), as wide as its text plus a cell of padding each side.
  let text = m.tooltipText
  if text.len == 0:
    return CellArea()
  let s = if m.hoveredStop and m.hoverTooltip.len > 0:
            lay.segmentOf(tpStop)
          elif m.hoveredExtra == thHistoryBack and m.hoverTooltip.len > 0:
            lay.segmentOf(tpHistoryBack)
          elif m.hoveredExtra == thHistoryForward and m.hoverTooltip.len > 0:
            lay.segmentOf(tpHistoryForward)
          elif m.hoveredExtra == thResetOperation and m.hoverTooltip.len > 0:
            lay.segmentOf(tpResetOperation)
          elif m.hoveredExtra == thRunTests and m.hoverTooltip.len > 0:
            lay.segmentOf(tpRunTests)
          elif m.hoveredControl >= 0 and m.hoverTooltip.len > 0:
            lay.segmentOf(tpControl, m.hoveredControl)
          elif m.hoveredInbox in 1 .. 3:
            lay.segmentOf([tpInboxBell, tpInboxPrev, tpInboxNext][m.hoveredInbox - 1])
          elif m.hoveredTab >= 0: lay.segmentOf(tpTab, m.hoveredTab)
          else: lay.segmentOf(tpTabAdd)
  if s.col < 0:
    return CellArea()
  let w = min(width, textCells(text) + 2)
  CellArea(col: max(0, min(s.col, width - w)), row: lay.barRow + 1, width: w,
           height: 1)

proc paintControlTooltip*(g: var StyledGrid; m: TopBarModel;
                          lay: TopBarLayout; width: int) =
  ## The terminal's tooltip: the ViewModel's text on the card surface, under
  ## the control the pointer is on — over whatever pane is there, like the
  ## desktop's.
  let a = controlTooltipArea(m, lay, width)
  if a.width <= 0:
    return
  g.fillSurface(a.row, a.col, a.width, 1, srSurfaceCard)
  g.paint(a.row, a.col, fitCells(" " & m.tooltipText & " ", a.width),
          CellStyle(role: srChromeText, surface: srSurfaceCard))

# ---------------------------------------------------------------------------
# The menu's dropdowns
# ---------------------------------------------------------------------------

proc dropdownWidth(level: MenuLevelView; checkColumn = false): int =
  var label = 0
  var chord = 0
  for it in level.items:
    label = max(label, textCells(it.label))
    chord = max(chord, textCells(it.shortcut))
  # " label   chord › ", with "✓ " before the label in a level that has a
  # toggle item.
  1 + (if checkColumn: 2 else: 0) + label + (if chord > 0: 3 + chord else: 0) + 3

func hasCheckColumn*(d: MenuDropdown): bool =
  for c in d.checks:
    if c >= 0: return true

const
  DropdownFrameCells* = 1
    ## PLAT-50: the frame round a dropdown, each side — the desktop's
    ## `dropdown-surface-chrome()` hairline (ui/border/primary) in cells.

proc paintDropdownFrame*(g: var StyledGrid; a: CellArea) =
  ## PLAT-50: an open dropdown's ground and frame — the desktop's dropdown
  ## surface (`srSurfaceMenu`, ui/surface/primary/default) framed in its
  ## border (`srBorderMenu`, ui/border/primary), so the menu stands apart
  ## from the panes and strips it covers (the user, 2026-10-02: "its borders
  ## are invisible"). The frame's glyphs keep it legible in monochrome.
  if a.width < 2 or a.height < 2:
    g.fillSurface(a.row, a.col, a.width, a.height, srSurfaceMenu)
    return
  g.fillSurface(a.row, a.col, a.width, a.height, srSurfaceMenu)
  let st = CellStyle(role: srBorderMenu, surface: srSurfaceMenu)
  let inner = a.width - 2
  let h = g.glyphText(grBoxHorizontal)
  g.paint(a.row, a.col, g.glyphText(grBoxTopLeft) & repeat(h, inner) &
          g.glyphText(grBoxTopRight), st)
  g.paint(a.row + a.height - 1, a.col, g.glyphText(grBoxBottomLeft) &
          repeat(h, inner) & g.glyphText(grBoxBottomRight), st)
  for r in a.row + 1 ..< a.row + a.height - 1:
    g.paint(r, a.col, g.glyphText(grBoxVertical), st)
    g.paint(r, a.col + 1, spaces(inner),
            CellStyle(role: srChromeText, surface: srSurfaceMenu))
    g.paint(r, a.col + a.width - 1, g.glyphText(grBoxVertical), st)

proc menuDropdowns*(m: TopBarModel; lay: TopBarLayout;
                    width, height: int): seq[MenuDropdown] =
  ## The open menu's dropdowns, outermost first, as overlays over the body —
  ## the desktop's menu: the first level (File, Edit, …) drops below the
  ## root `≡` button, and every entered folder cascades to the RIGHT of the
  ## dropdown that holds it, its first item level with its parent item's
  ## row. Clamped to the screen (a dropdown that would run off the right
  ## edge is moved left; off the bottom, it is cut to the rows that fit).
  ##
  ## PLAT-50: each dropdown is FRAMED (`paintDropdownFrame`): `area` is the
  ## whole framed box, its items one cell in from every side.
  if m.menu.isNil or not m.menu.isOpen:
    return
  let levels = m.menu.openLevels()
  var col = max(0, lay.segmentOf(tpMenuButton).col)
  var row = lay.barRow + 1
  const f = DropdownFrameCells
  for depth in 0 ..< levels.len:
    let lv = levels[depth]
    if lv.items.len == 0:
      continue
    var checks: seq[int] = @[]
    for it in lv.items:
      let item = m.menu.itemAt(lv.folderPath & @[it.index])
      checks.add (if not item.checkable: -1 elif item.checked: 1 else: 0)
    var checkColumn = false
    for c in checks:
      if c >= 0: checkColumn = true
    let w = min(width, dropdownWidth(lv, checkColumn) + 2 * f)
    var rows: seq[DropdownRow] = @[]
    var r = 0
    for k, it in lv.items:
      rows.add DropdownRow(row: r, item: k)
      inc r
      if it.separatorAfter and k < lv.items.high:
        rows.add DropdownRow(row: r, item: -1)
        inc r
    let h = min(rows.len, max(0, height - 1 - row - 2 * f))
    let c = max(0, min(col, width - w))
    var kept: seq[DropdownRow] = @[]
    for dr in rows:
      if dr.row < h:
        kept.add DropdownRow(row: row + f + dr.row, item: dr.item)
    result.add MenuDropdown(area: CellArea(col: c, row: row, width: w,
                                           height: h + 2 * f),
                            level: lv, rows: kept, checks: checks)
    # The next level opens beside the entered item, its first item on the
    # entered item's row (its frame one row above).
    if depth < m.menu.path.len:
      let entered = m.menu.path[depth]
      for dr in kept:
        if dr.item >= 0 and lv.items[dr.item].index == entered:
          row = dr.row - f
      col = c + w

proc paintMenuDropdowns*(g: var StyledGrid; dropdowns: seq[MenuDropdown]) =
  ## Each dropdown framed on the desktop's dropdown surface
  ## (`paintDropdownFrame`); the item on the open path (and the highlight)
  ## lifted onto the selection surface; a disabled item in the muted role;
  ## the chord right-aligned, muted; `›` on a folder. A separator is an
  ## empty row — spacing, not a drawn rule.
  const f = DropdownFrameCells
  for d in dropdowns:
    let a = d.area
    paintDropdownFrame(g, a)
    let ic = a.col + f
    let iw = max(0, a.width - 2 * f)
    for dr in d.rows:
      g.paint(dr.row, ic, spaces(iw), CellStyle(role: srChromeText,
                                                surface: srSurfaceMenu))
      if dr.item < 0:
        continue
      let it = d.level.items[dr.item]
      let surface = if it.active: srSurfaceSelection else: srSurfaceMenu
      let role = if not it.enabled: srChromeMuted
                 elif it.active: srTabActive
                 else: srChromeText
      g.fillSurface(dr.row, ic, iw, 1, surface)
      # A toggle item's check (View > Word Wrap), in a column the whole
      # level keeps so the labels stay aligned.
      let checkCells = if d.hasCheckColumn: 2 else: 0
      if checkCells > 0:
        let ticked = dr.item < d.checks.len and d.checks[dr.item] == 1
        g.paint(dr.row, ic, fitCells(" " & (if ticked: g.glyphText(grStatusOk)
                                            else: " "), iw),
                CellStyle(role: role, bold: it.active))
      g.paint(dr.row, ic + checkCells, fitCells(" " & it.label, max(0, iw - checkCells)),
              CellStyle(role: role, bold: it.active))
      # The folder's access key underlined (CUA-Keymap.md §3.8:
      # `Alt+<letter>`). Labels are ASCII, so its index is its cell.
      if it.mnemonic >= 0 and 1 + checkCells + it.mnemonic < iw:
        g.paint(dr.row, ic + checkCells + 1 + it.mnemonic, $it.label[it.mnemonic],
                CellStyle(role: role, bold: it.active, underline: true))
      var tail = ""
      if it.shortcut.len > 0: tail.add it.shortcut
      tail.add (if it.folder: " " & g.glyphText(grOverflowRight) & " "
                else: "   ")
      let tw = textCells(tail)
      if tw < iw:
        g.paint(dr.row, ic + iw - tw, tail,
                CellStyle(role: (if it.folder: role else: srChromeMuted)))

proc menuHitAt*(dropdowns: seq[MenuDropdown];
                row, col: int): tuple[inside: bool, path: seq[int]] =
  ## The dropdown item under a cell: `inside` is true for any cell of any
  ## dropdown (a click on a separator does nothing but is still inside);
  ## `path` names the item.
  for d in dropdowns:
    if d.area.contains(row, col):
      for dr in d.rows:
        if dr.row == row and dr.item >= 0:
          return (true, d.level.folderPath & @[d.level.items[dr.item].index])
      return (true, @[])
  (false, @[])

# ---------------------------------------------------------------------------
# The omnibar's results
# ---------------------------------------------------------------------------

proc omnibarDropdown*(m: TopBarModel; lay: TopBarLayout;
                      width, height: int): tuple[area: CellArea, first: int] =
  ## Where the open omnibar's results are drawn: below its field, as wide as
  ## the field or the widest result (up to half the screen), at most
  ## `OmnibarResultRows` rows, scrolled so the selection shows. `first` is the
  ## first result drawn.
  if m.omnibar.isNil or not m.omnibar.isOpen:
    return (CellArea(), 0)
  let field = lay.segmentOf(tpOmnibar)
  if field.col < 0:
    return (CellArea(), 0)
  var w = field.width
  for r in m.omnibar.results:
    w = max(w, textCells(r.entry.label) + textCells(r.entry.detail) + 4)
  w = min(w, max(field.width, width div 2))
  let rows = max(1, min(OmnibarResultRows, m.omnibar.results.len))
  # PLAT-50: framed like the menu (`paintDropdownFrame`); `area` is the
  # framed box, its rows one cell in.
  const f = DropdownFrameCells
  w = min(width, w + 2 * f)
  let h = min(rows, max(0, height - 2 - 2 * f))
  let col = max(0, min(field.col, width - w))
  var first = 0
  if m.omnibar.selected >= h:
    first = m.omnibar.selected - h + 1
  (CellArea(col: col, row: lay.barRow + 1, width: w, height: h + 2 * f), first)

proc paintOmnibarDropdown*(g: var StyledGrid; m: TopBarModel;
                           lay: TopBarLayout; width, height: int) =
  let (box, first) = m.omnibarDropdown(lay, width, height)
  if box.width <= 0 or box.height <= 0:
    return
  paintDropdownFrame(g, box)
  const f = DropdownFrameCells
  let a = CellArea(col: box.col + f, row: box.row + f,
                   width: max(0, box.width - 2 * f),
                   height: max(0, box.height - 2 * f))
  # PLAT-51: the results list is on the EDITOR'S ground too (the frame
  # stays the menu's), its selected row on the editor's selection colour.
  g.fillSurface(a.row, a.col, a.width, a.height, OmnibarGround)
  if m.omnibar.results.len == 0:
    let what =
      case m.omnibar.mode
      of omProgram: "program search runs in the search pane"
      of omAgent: "Enter sends the prompt to the agent"
      else: "no match"
    g.paint(a.row, a.col, fitCells(" " & what, a.width), OmnibarMutedStyle)
    return
  for k in 0 ..< a.height:
    let i = first + k
    if i >= m.omnibar.results.len:
      break
    let r = m.omnibar.results[i]
    let selected = i == m.omnibar.selected
    let surface = if selected: srSurfaceSelection else: OmnibarGround
    g.fillSurface(a.row + k, a.col, a.width, 1, surface)
    g.paint(a.row + k, a.col, fitCells(" " & r.entry.label, a.width),
            if selected: OmnibarSelectedStyle else: OmnibarTextStyle)
    if r.entry.detail.len > 0:
      let dw = textCells(r.entry.detail) + 1
      if dw + textCells(r.entry.label) + 2 <= a.width:
        g.paint(a.row + k, a.col + a.width - dw, r.entry.detail & " ",
                CellStyle(role: srLineNumber, surface: surface))

proc omnibarHitAt*(m: TopBarModel; lay: TopBarLayout; width, height,
                   row, col: int): tuple[inside: bool, index: int] =
  let (a, first) = m.omnibarDropdown(lay, width, height)
  if a.width <= 0 or not a.contains(row, col):
    return (false, -1)
  # The frame is inside the dropdown but on no result.
  let k = row - a.row - DropdownFrameCells
  if k < 0 or k >= a.height - 2 * DropdownFrameCells:
    return (true, -1)
  let i = first + k
  (true, (if i < m.omnibar.results.len: i else: -1))

# ---------------------------------------------------------------------------
# Hit-testing the row
# ---------------------------------------------------------------------------

proc topBarHitAt*(lay: TopBarLayout; col: int;
                  tabs: seq[SessionTabView] = @[]; row = -1): TopBarHit =
  ## What a column of a top row is on: the bar's own row (`barRow`) unless
  ## `row` names one of the rows of tabs above it. `tabs` (the model's)
  ## tells a session tab's close control from the tab; without them every
  ## tab cell is the tab.
  proc closable(i: int): bool = i >= 0 and i < tabs.len and tabs[i].closable
  let onRow = if row < 0: lay.barRow else: row
  for s in lay.segments:
    if s.row == onRow and col >= s.col and col < s.col + s.width:
      case s.part
      of tpMenuButton: return TopBarHit(kind: thMenuButton)
      of tpHistoryBack: return TopBarHit(kind: thHistoryBack)
      of tpHistoryForward: return TopBarHit(kind: thHistoryForward)
      of tpControl: return TopBarHit(kind: thControl, index: s.index)
      of tpResetOperation: return TopBarHit(kind: thResetOperation)
      of tpRunTests: return TopBarHit(kind: thRunTests)
      of tpStop: return TopBarHit(kind: thStop)
      of tpEditCommand: return TopBarHit(kind: thEditCommand, index: s.index)
      of tpOmnibar: return TopBarHit(kind: thOmnibar)
      of tpTab:
        # The close control: the `×` two cells from the tab's end, drawn
        # only while there are several sessions (`tabText`).
        if s.width >= 3 and col == s.col + s.width - 2 and closable(s.index):
          return TopBarHit(kind: thTabClose, index: s.index)
        return TopBarHit(kind: thTab, index: s.index)
      of tpTabMore: return TopBarHit(kind: thTabMore, index: s.index)
      of tpTabAdd: return TopBarHit(kind: thTabAdd)
      of tpAgentHarbor: return TopBarHit(kind: thAgentHarbor)
      of tpInboxBell: return TopBarHit(kind: thInboxBell)
      of tpInboxPrev: return TopBarHit(kind: thInboxPrev)
      of tpInboxNext: return TopBarHit(kind: thInboxNext)
      of tpInboxAuto: return TopBarHit(kind: thNone)
  TopBarHit(kind: thNone)

proc rowText*(m: TopBarModel; width: int): string =
  ## The bar's own row as text, for a test that asserts what the terminal
  ## shows (below the rows of tabs above it, when there are any).
  let lay = topBarLayout(m, width)
  var g = newStyledGrid(width, lay.barRow + 1)
  paintTopBar(g, m, lay)
  g.rowText(lay.barRow)

proc overflowMenuAnchor*(lay: TopBarLayout): tuple[row, right: int] =
  ## CTF-M3 4e: where the `+N` menu hangs from, as in the window hosts: the
  ## row under the chip and the cell after its last, or under the active tab
  ## when the chip gave way to it (`menuFromActive`); (-1, -1) for neither.
  var s = TopBarSegment(col: -1)
  for seg in lay.segments:
    if lay.menuFromActive:
      if seg.part == tpTab and seg.index == lay.activeTab: s = seg
    elif seg.part == tpTabMore: s = seg
  if s.col < 0 or s.width <= 0: return (-1, -1)
  (s.row + 1, s.col + s.width)
