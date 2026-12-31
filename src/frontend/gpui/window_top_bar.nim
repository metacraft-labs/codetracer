## window_top_bar.nim — PLAT-48 deliverables 1–5, GPUI's rendering: WHERE THE
## TOP BAR'S PARTS ARE, IN PIXELS, and which part a pointer is on.
##
## The window's title band holds what the desktop's caption bar holds: the
## program menu (ONE root `≡` button, as the desktop's: its first-level menus
## are a popover inside it and every folder opens a submenu beside its row —
## PLAT-49), the debugger controls (the desktop's own marks), the omnibar and
## the session tabs. The logical state is the shared ViewModels'
## (`MenuVM`, `OmnibarVM`, `session_tabs.tabsOf`, `TransportControls`); this
## module lays it out and hit-tests it, exactly as `window_geometry` does for
## the arrangement below it — one computation the drawing and the pointer
## both read, so a click lands on what is drawn.
##
## Laid out by priority when the window is narrow: the window buttons
## (PLAT-69: in a window the application decorates, they are how it is
## closed, so they are never squeezed out), the menu button, then the
## controls (dropping from the end of `TextPriority`, the terminal's rule),
## then the omnibar as an icon, then the omnibar's field, and the tabs.
##
## PLAT-69: in that window the band is also the window's TITLE BAR. Its
## window buttons sit at the side, and in the order, the desktop is
## configured for — left of the menu button, or right of the tabs and the
## "+" — each side's buttons in a width reserved for them (the desktop's
## `#menu:has(> .window-menu) { padding-right }`). Which buttons, and where,
## is the caller's to say (`windowButtons`): this module only places them.
##
## Pure: integers and the models' values, no renderer.

import std/[options, strutils, tables]

import codetracer_embed
import headless_app/session_tabs
import headless_app/sessions_bar_config
import ./window_geometry
from ../styles/generated/design_tokens import DesignMode
from ./chrome import chromeOf, crTabActiveBackground, crTabStripBackground
from ../styles/agent_harbor_palette import AhPalette, ahPalette,
  PieInks, pieInks
import ../../common/view_vocabulary/sessions_bar_fit

export session_tabs, tables, sessions_bar_fit

const
  TopBarPx* = 34
    ## The band's height: the desktop's caption bar (`#menu`, 34 px, measured
    ## 2026-10-17).
  GpuiTopBandPx* = TopBarPx
    ## What the top bar takes above the arrangement (`windowGeometryOf`'s
    ## `topBandPx`): the band alone — the desktop's layout starts directly
    ## under its caption bar (a `ChromeGapPx` between them until 2026-10-17).
  ControlPx* = 28
    ## One tool button of the bar: the desktop's `ct-button-image-md`, 28 px
    ## square (measured 2026-10-17; 30 until then), its mark centred.
  ControlIconPx* = 16
    ## The mark inside it (`.ct-control-mark`, 16 px).
  ControlGapPx* = 6
    ## Between two buttons of a group, and after a group's last button: the
    ## toolbar's flex gap (the web's caption bar `#menu`, measured part by part from StoryBook's sessions-bar frames at 1440 and 1920 px on 2026-12-14).
  SeparatorPx* = 1
    ## The desktop's `.separate-bar` before every group: 1 px wide, 16 high.
  SeparatorHeightPx* = 16
  SeparatorLeadPx* = 7
    ## From a separator to the first button after it: the separator's 1 px
    ## and the toolbar's 6 px flex gap (the web's caption bar `#menu`, measured part by part from StoryBook's sessions-bar frames at 1440 and 1920 px on 2026-12-14).
  BarContentTopPx* = 6
    ## The bar's content row (`#menu` `padding-top: 6px`): the menu button,
    ## the omnibox's box and the window buttons sit on it.
  BarContentPx* = 26
  BarPadPx* = 4
    ## The bar's own padding at an end with no window buttons
    ## (`#menu` `padding-left: 4px`).
  BarTrailPx* = 19
    ## What the bar reserves past its window buttons' inner edge: the
    ## desktop's `padding-right: 6em` (96 px) for its three 24 px buttons
    ## 5 px from the end.
  MenuButtonPx* = 28
    ## The navigation menu's button, `#navigation-menu` (the web's caption bar `#menu`, measured part by part from StoryBook's sessions-bar frames at 1440 and 1920 px on 2026-12-14).
  MenuPartGapPx* = 6
    ## Between the menu button and the controls, and the controls and the
    ## omnibox: the bar's flex gap (the web's caption bar `#menu`, measured part by part from StoryBook's sessions-bar frames at 1440 and 1920 px on 2026-12-14).
  OmnibarIconPx* = 34
  OmnibarFieldMinPx* = 160
  OmnibarDesktopFloorPx* = 384
    ## PLAT-50: `clamp(24em, 24vw, 40em)`'s floor at the desktop's 16 px em
    ## (components/menu_bar.styl, `COMMAND_PROMPT_WIDTH`).
  OmnibarDesktopCeilingPx* = 640
    ## Its ceiling.
  OmnibarDesktopShare* = 0.24
    ## Its middle term: 24% of the window (`24vw`).
  OmnibarFieldInsetPx* = 4
    ## The omnibox's input row inside its slot (`#debug` → `.command-input-row`).
  OmnibarTabGapPx* = 2
    ## Between the omnibox's slot and the session tabs' line (the web's caption bar `#menu`, measured part by part from StoryBook's sessions-bar frames at 1440 and 1920 px on 2026-12-14);
    ## 4 px when measured on 2026-11-29, before the caption bar's redesign.
  StripMarginPx* = 8
    ## CTF-M3 4e (ACI-AREQ10): the room always kept clear between the
    ## omnibox and the right-aligned session strip, the desktop's 0.5em gap
    ## before its `.session-tab-bar`. The strip grows leftwards up to it;
    ## past it the tabs leave the line for rows (`sessions_bar_fit` rule 8).
  ControlRowTrailPx* = 6
    ## After the control row's last button (Stop), to the toolbar host's end
    ## (the web's caption bar `#menu`, measured part by part from StoryBook's sessions-bar frames at 1440 and 1920 px on 2026-12-14). The omnibox follows it when the controls are wider than its share
    ## (at 1440 px the row is 539 px against a 451 px share).
  MenuItemPx* = 26
    ## One menu or omnibar row.
  MenuPopoverMinPx* = 240
  OmnibarRows* = 10
  WindowButtonPx* = 24
    ## PLAT-69: one window button, a circle — the desktop's `.window-menu`
    ## `.menu-button-svg` (`1.5em` at its 16 px em).
  WindowButtonGapPx* = 0
    ## Between two window buttons: none, the desktop's three circles touch.
  WindowButtonEdgePx* = 5
    ## Between the outermost window button and the band's end (`.window-menu`
    ## `right: 0.3125em`).
  InboxAutoText* = "auto"
    ## The group's auto-switch mark (`AutoSwitchIndicatorText`).
  WindowButtonTopPx* = 7
    ## A window button's top (`.window-menu` on the content row, its 24 px
    ## circles one pixel down).

type
  GTopPart* = enum
    gtMenuButton = "menu"
    gtControl = "control"
    gtTool = "tool"
      ## A button of the bar that is not a transport control — history back
      ## and forward, reset, run tests, stop (`GToolButton`).
    gtOmnibar = "omnibar"
    gtTab = "tab"
    gtTabClose = "tab-close"
      ## PLAT-49 part B: a session tab's close control (several sessions).
    gtTabAdd = "tab-add"
      ## PLAT-49 part B: the strip's "+" (`NewSessionTabGlyph`).
    gtAgentHarbor = "agent-harbor"
      ## CTF-M3: the Agent Harbor item (`GAgentHarborItem`), after the strip's
      ## "+": how many sessions are listed; a press opens the session list.
    gtInboxBell = "inbox-bell"
      ## CTF-M7 4b: the inbox group's bell, the inbox's count a badge on it;
      ## a press opens the inbox popover.
    gtInboxPrev = "inbox-prev"
      ## Previous (`inbox.previous`, the window's `Alt+[`).
    gtInboxNext = "inbox-next"
      ## Next (`inbox.next`, the window's `Alt+]`).
    gtInboxAuto = "inbox-auto"
      ## The mark shown while auto-switch is on.
    gtTabMore = "tab-more"
      ## CTF-M3 4e: the `+N` chip ending the last row of tabs when they pass
      ## the rows' cap; `index` is how many tabs it holds. A press shows the
      ## first of them.
    gtWindowButton = "window-button"
      ## PLAT-69: a window button — minimize, maximize / restore, close —
      ## in a window whose title bar the application draws. `index` is the
      ## button's `GWindowButton` ordinal.

  GWindowButton* = enum
    ## The buttons of a title bar, named as GNOME's `button-layout` and the
    ## renderer's window regions name them (`data-window-region`).
    gwbMinimize = "minimize"
    gwbMaximize = "maximize"
    gwbClose = "close"

  GToolButton* = enum
    ## The desktop's bar buttons beside the transport controls, named by the
    ## marks / ids it draws them with.
    gtbBack = "history-back"
    gtbForward = "history-forward"
    gtbReset = "reset-operation"
    gtbRunTests = "run-tests"
    gtbStop = "stop"

  GWindowButtons* = tuple[left, right: seq[GWindowButton]]
    ## Which buttons a bar draws on each side, in order, left to right. Empty
    ## on both sides where the platform draws the window's frame.

  GAgentHarborItem* = object
    ## CTF-M3: the top bar's Agent Harbor item, as the host words it. Empty
    ## `full` draws nothing (no server). `short` is drawn when `full` has no
    ## room: the item is the way to the session list, so it gives up words
    ## before it gives up its place.
    full*, short*: string

  GInboxGroup* = object
    ## CTF-M7 4b: the inbox group as GPUI's caption bar draws it (CTF-P1d
    ## step 8, D32), from `agent_harbor_sessions_bar_words.inboxGroupStateOf`.
    ## Not `shown` draws no group (no Agent Harbor server).
    shown*: bool
    badge*: string
      ## The inbox's count, "" when nothing waits (the bell stays, muted).
    prevEnabled*, nextEnabled*, autoOn*: bool

  GTopSeg* = object
    part*: GTopPart
    rect*: PxRect
    index*: int
      ## The control's `TransportControls` index, the tab's index.

  GTopLayout* = object
    band*: PxRect
    segs*: seq[GTopSeg]
    separators*: seq[PxRect]
      ## The `.separate-bar` before each group of buttons: drawn, never hit.
    omnibarField*: bool
    agentHarborText*: string
      ## CTF-M3: the Agent Harbor item's text this layout draws (its full or
      ## short form), "" when it draws none.
    rowsBandPx*: int
      ## CTF-M3 4e (ACI-AREQ6 and ACI-AREQ9): the height of the band of
      ## extra tab rows above the bar, 0 when every tab is on the bar's
      ## line. The bar (`band`) starts below it, and so does the window's
      ## arrangement (`topBandPx`).
    hiddenTabs*: seq[int]
      ## The tabs behind the `+N` chip (the fit's `popup`), in order; the
      ## `+N` menu lists them (`session_tabs.overflowMenuOf`).
    menuFromActive*: bool
      ## The chip gave way to the active tab (the fit's `popupFromActive`,
      ## rule 6): a press on the active tab opens the `+N` menu.
    activeTab*: int
      ## The active tab's index among the strip's tabs; -1 for none drawn.
    stripRoom*: int
      ## The room the strip's fit had on the line, from the omnibox's end to
      ## the window buttons, the reserved margin in it.
    addRoom*: int
      ## What the "+" and the Agent Harbor item after it take on the line.

  GPopover* = object
    ## One open menu level (or the omnibar's results), in window pixels.
    rect*: PxRect
    folderPath*: seq[int]
    rows*: seq[tuple[rect: PxRect, item: int]]
      ## `item` indexes the level's `MenuLevelView.items` (or the omnibar's
      ## results); -1 is a separator gap.

func textPx*(s: string): int =
  ## The band's text width budget: the window's `TabCharPx` a character.
  TabCharPx * s.len

func titlePx(label: string): int = 2 * TabPadPx + textPx(label)

const
  SessionTabGapPx* = CaptionStripPx.gap
    ## The bar between two session tabs, so each is a separate item on its
    ## own ground: the desktop's `.session-tab` `margin-right CONTROL_GAP`
    ## (6px, D-32), the caption strip's gap in every host
    ## (`sessions_bar_fit.CaptionStripPx`).
  SessionTabClosePx* = 20
    ## The close control at a tab's right end (`.session-tab-close`).
  SessionTabAddPx* = 26
    ## The strip's "+", after its tabs (`.session-tab-add`, a small image
    ## button).

  SessionTabPieGapPx* = 5
    ## The room between a session tab's progress pie and its label.
  SessionTabPieMode* = dmDark
    ## The design-system mode a session tab's pie resolves its inks in: the
    ## window's chrome (`chrome.WindowChrome`, the tabs' grounds among it) is
    ## the Dark theme's, so the inks are resolved in the same theme as the
    ## ground drawn under them.

func sessionTabText*(t: SessionTabView): string =
  ## What a session tab says: its label, the title (`SessionTabView.label`).
  ## The agent working in the session is the tab's progress pie
  ## (`session_tabs.pieOf`), drawn before the words, and its
  ## `completed/total` is in the tooltip.
  if t.label.len > 0: t.label else: t.title

func sessionTabGround*(active: bool): string =
  ## The fill a session tab is drawn on (`#rrggbb`): the active tab its own
  ## (`crTabActiveBackground`, the tertiary surface), every other tab the
  ## strip's (`crTabStripBackground`, the window's ground). The tab's pie
  ## takes its inks for this fill.
  chromeOf(if active: crTabActiveBackground else: crTabStripBackground)

proc sessionTabPieInks*(t: SessionTabView): Option[PieInks] =
  ## The inks of a session tab's progress pie: its role's ink for the fill
  ## drawn under the tab (`sessionTabGround`), in the window's theme
  ## (`SessionTabPieMode`), the inks the Agent Harbor pies take on any
  ## ground (`agent_harbor_palette.pieInks`: 3.3:1 on it, and the roles 20
  ## CIEDE2000 apart). `none` for a tab with no agent, which draws no pie.
  let pie = pieOf(t.agent)
  if pie.isNone:
    return none(PieInks)
  some(ahPalette(SessionTabPieMode).pieInks(pie.get.role,
                                            sessionTabGround(t.active)))

func omnibarDesktopPx*(width: int): int =
  ## PLAT-50: the omnibox's width in a `width`-pixel window — the desktop's
  ## `clamp(24em, 24vw, 40em)`.
  clamp(int(float(width) * OmnibarDesktopShare + 0.5), OmnibarDesktopFloorPx,
        OmnibarDesktopCeilingPx)

func windowButtonsReservePx*(count: int): int =
  ## The width one side's window buttons reserve in the band — the desktop's
  ## fixed `padding-right: 6em` (96 px), room for its three buttons whichever
  ## of them the platform supports, so the omnibox does not move with the
  ## count. The bar's plain padding for none.
  if count <= 0: BarPadPx
  else: WindowButtonEdgePx + 3 * WindowButtonPx + 2 * WindowButtonGapPx +
        BarTrailPx

type
  BarItem = tuple[tool: bool, index: int]
    ## One button of the bar: a `GToolButton` ordinal, or a transport
    ## control's `TransportControls` index.

func barGroups(): seq[seq[BarItem]] =
  ## The desktop's bar, group by group, a separator before each: history,
  ## then the transport controls in pairs (reverse, forward), run to entry,
  ## reset, run tests, stop.
  result.add @[(true, ord(gtbBack)), (true, ord(gtbForward))]
  for pair in [("reverse-next", "next"), ("reverse-step-in", "step-in"),
               ("reverse-step-out", "step-out"),
               ("reverse-continue", "continue")]:
    result.add @[(false, controlIndex(pair[0])), (false, controlIndex(pair[1]))]
  result.add @[(false, controlIndex("run-to-entry"))]
  result.add @[(true, ord(gtbReset))]
  result.add @[(true, ord(gtbRunTests))]
  result.add @[(true, ord(gtbStop))]

func groupsWidthPx(groups: seq[seq[BarItem]]): int =
  ## The control row's width: its groups, each after a separator, and the
  ## desktop's trailing gap after the last button (`ControlRowTrailPx`).
  for g in groups:
    if g.len > 0:
      result += SeparatorLeadPx + g.len * ControlPx +
                (g.len - 1) * ControlGapPx + ControlGapPx
  if result > 0:
    result += ControlRowTrailPx - ControlGapPx

const
  # The inbox group's own metrics, the web's (`session_tabs.styl`,
  # `.session-tab-inbox-group`): its buttons are `height: 1.625em`,
  # `min-width: 1.625em`, `padding: 0 0.375em`, and the group's flex `gap` is
  # `0.125em`, at the bar's 16 px font. Measured in StoryBook's sessions-bar
  # frames at 1440 px (2026-12-16), each control is 28 px wide and 26 px
  # high, 2 px apart: the group is 88 px. They are the group's, not the
  # caption bar's tool buttons' (`ControlPx`, `ControlGapPx`), which are a
  # different web control (`ct-button-image-md`) and stay as they are.
  InboxControlWPx* = 28
    ## One control of the group (the bell, Previous, Next): its width.
  InboxControlHPx* = 26
    ## Its height, `1.625em`: the bar's content line (`BarContentPx`).
  InboxGapPx* = 2
    ## Between two parts of the group, `0.125em`.

proc inboxGroupWidthPx*(g: GInboxGroup): int =
  ## The pixels the inbox group takes on a row: the bell, Previous and Next
  ## as three controls a gap apart, and while auto-switch is on a gap and
  ## the `auto` mark; 0 when the group is not shown. The caption bar holds
  ## this much before anything else gives way, and a story frame's fit
  ## reserves it the same way (`sessions_bar_fit`'s `groupWidth`).
  if not g.shown: return 0
  InboxControlWPx * 3 + InboxGapPx * 2 +
    (if g.autoOn: InboxGapPx + titlePx(InboxAutoText) else: 0)

proc inboxGroupSegs*(g: GInboxGroup; x, rowY: int): seq[GTopSeg] =
  ## Where each part of the inbox group goes when the group starts at `x`
  ## on a row whose content line is at `rowY`: the bell, Previous and Next
  ## as controls, then the `auto` mark while auto-switch is on. Empty when
  ## the group is not shown. The caption bar lays its group out with this,
  ## and so does a story frame. A control is as high as the row's content
  ## line (`InboxControlHPx` = `BarContentPx`), so it fills that line.
  if not g.shown: return
  var gx = x
  for part in [gtInboxBell, gtInboxPrev, gtInboxNext]:
    result.add GTopSeg(part: part,
                       rect: PxRect(x: gx, y: rowY, w: InboxControlWPx,
                                    h: InboxControlHPx))
    gx += InboxControlWPx + InboxGapPx
  if g.autoOn:
    result.add GTopSeg(part: gtInboxAuto,
                       rect: PxRect(x: gx, y: rowY, w: titlePx(InboxAutoText),
                                    h: BarContentPx))

proc gpuiTopBarLayout*(menu: MenuVM; omnibar: OmnibarVM;
                       tabs: seq[SessionTabView]; width: int;
                       canAddTab = false;
                       windowButtons: GWindowButtons = (@[], @[]);
                       agentHarbor = GAgentHarborItem();
                       inboxGroup = GInboxGroup();
                       overflow = sboRows;
                       replayControls = true): GTopLayout =
  ## Where each part goes in a `width`-pixel window — THE DESKTOP'S CAPTION
  ## BAR, measured on the Electron front-end (2026-10-17): the menu button,
  ## the button groups each after a separator, the omnibox centred between
  ## two equal-share neighbours (the controls' and the session tabs'), the
  ## session tabs and their "+", and the window buttons at the ends. Narrower
  ## than that row, the tool buttons go first and then the controls from the
  ## end of `TextPriority`, then the omnibox's field (the header).
  # The desktop's caption bar spans the window from its top-left corner.
  let band = PxRect(x: 0, y: 0, w: max(1, width), h: TopBarPx)
  result.band = band
  result.activeTab = -1
  # PLAT-69: the window buttons first, at the band's two ends; everything
  # else is laid out in what they leave.
  let buttonY = band.y + WindowButtonTopPx
  for i, b in windowButtons.left:
    result.segs.add GTopSeg(part: gtWindowButton, index: ord(b),
      rect: PxRect(x: band.x + WindowButtonEdgePx +
                      i * (WindowButtonPx + WindowButtonGapPx),
                   y: buttonY, w: WindowButtonPx, h: WindowButtonPx))
  let rightButtons = windowButtons.right.len
  var rightSegs: seq[GTopSeg] = @[]
  for i, b in windowButtons.right:
    let fromEnd = WindowButtonEdgePx + (rightButtons - i) * WindowButtonPx +
                  (rightButtons - 1 - i) * WindowButtonGapPx
    rightSegs.add GTopSeg(part: gtWindowButton, index: ord(b),
      rect: PxRect(x: band.x + band.w - fromEnd, y: buttonY,
                   w: WindowButtonPx, h: WindowButtonPx))
  let x0 = band.x + windowButtonsReservePx(windowButtons.left.len)
  let x1 = band.x + band.w - windowButtonsReservePx(rightButtons)
  let rowY = band.y + BarContentTopPx
  let omnibarOpen = not omnibar.isNil and omnibar.isOpen
  var holdsAgentTab = false
  for t in tabs:
    if t.agentSession: holdsAgentTab = true
  # CTF-M3: an opened Agent Harbor session's tab is drawn even alone, so its
  # title and its close control are on screen (as in the terminal).
  let tabCount = if tabs.len >= 2 or holdsAgentTab: tabs.len else: 0
  # CTF-M3 4e (ACI-AREQ9, ACI-AREQ10): the tabs no longer take room from
  # the controls or the omnibox. What the bar holds for the strip before the
  # omnibox is sized is its fixed parts only: the reserved margin, the "+",
  # the Agent Harbor item and the inbox group. The tabs then take what the
  # omnibox leaves, right-aligned, and the shared fit sends the rest to rows.
  var after = StripMarginPx
  if canAddTab: after += SessionTabAddPx
  # CTF-M7 4b: the inbox group, right-aligned at the strip's end (D32). Its
  # width is held before anything else gives way, so the tools, the
  # controls and the Agent Harbor item go first and the group is drawn
  # whole; where even the menu button, the omnibox's icon and the group
  # cannot share the row, it is not drawn at all.
  var groupW = 0
  if inboxGroup.shown:
    let want = inboxGroupWidthPx(inboxGroup)
    if x0 + MenuButtonPx + MenuPartGapPx + OmnibarIconPx + StripMarginPx +
        SessionTabGapPx + want <= x1:
      groupW = want
      after += SessionTabGapPx + groupW
  # The groups that fit, dropping tools then controls by priority. None at
  # all without `replayControls`: a session in Edit mode draws no replay
  # toolbar, as the desktop's Edit layout carries none
  # (Mode-Transitions.md §3: the toolbar is re-derived from the mode).
  var groups = if replayControls: barGroups() else: newSeq[seq[BarItem]]()
  let controlsStart = x0 + MenuButtonPx + MenuPartGapPx
  proc fits(groups: seq[seq[BarItem]]): bool =
    controlsStart + groupsWidthPx(groups) + MenuPartGapPx + OmnibarIconPx +
      after <= x1
  for t in [gtbStop, gtbRunTests, gtbReset, gtbForward, gtbBack]:
    if fits(groups): break
    for g in groups.mitems:
      let at = g.find((true, ord(t)))
      if at >= 0: g.delete(at)
  for i in countdown(TextPriority.high, 0):
    if fits(groups): break
    let ci = controlIndex(TextPriority[i])
    for g in groups.mitems:
      let at = g.find((false, ci))
      if at >= 0: g.delete(at)
  var kept: seq[seq[BarItem]] = @[]
  for g in groups:
    if g.len > 0: kept.add g
  # Place: the menu button, then the groups.
  result.segs.add GTopSeg(part: gtMenuButton,
                          rect: PxRect(x: x0, y: rowY, w: MenuButtonPx,
                                       h: BarContentPx))
  var x = controlsStart
  for g in kept:
    result.separators.add PxRect(x: x, y: rowY + (BarContentPx -
                                 SeparatorHeightPx) div 2, w: SeparatorPx,
                                 h: SeparatorHeightPx)
    x += SeparatorLeadPx
    for item in g:
      result.segs.add GTopSeg(part: (if item.tool: gtTool else: gtControl),
                              index: item.index,
                              rect: PxRect(x: x, y: rowY - 1, w: ControlPx,
                                           h: ControlPx))
      x += ControlPx + ControlGapPx
  let controlsW = groupsWidthPx(kept)
  # CTF-M3: the Agent Harbor item, after the controls kept their places and
  # before the omnibox's field: its full text, else its short one, else none.
  var itemW = 0
  for text in [agentHarbor.full, agentHarbor.short]:
    if text.len == 0: continue
    let w = titlePx(text)
    if controlsStart + controlsW + MenuPartGapPx + OmnibarIconPx + after +
        SessionTabGapPx + w <= x1:
      itemW = w
      result.agentHarborText = text
      break
  if itemW > 0: after += SessionTabGapPx + itemW
  # The omnibox: its slot centred between two equal-share neighbours, never
  # over the controls, shrunk (to its icon at last) only for the strip's
  # fixed parts: the tabs give way to it (ACI-AREQ9).
  let want = omnibarDesktopPx(width)
  let share = (x1 - controlsStart - want - MenuPartGapPx - OmnibarTabGapPx) div 2
  let slotX = controlsStart + max(share, controlsW) + MenuPartGapPx
  let room = x1 - slotX - after
  var slotW = min(want, room)
  if slotW >= OmnibarFieldMinPx or omnibarOpen and slotW > OmnibarIconPx:
    result.omnibarField = true
  else:
    slotW = OmnibarIconPx
  if slotW > 0 and slotX + slotW <= x1:
    let inset = if result.omnibarField: OmnibarFieldInsetPx else: 0
    result.segs.add GTopSeg(part: gtOmnibar,
                            rect: PxRect(x: slotX + inset, y: rowY - 1,
                                         w: slotW - inset, h: ControlPx))
  # The strip: the shared fit over the line from the omnibox's end to the
  # window buttons (`x1`). The "+" and the item after it are one block on
  # the line (the fit's `addWidth`), as the desktop's are.
  let lineX = slotX + slotW
  let addBlockW = (if canAddTab: SessionTabAddPx else: 0) +
                  (if itemW > 0: (if canAddTab: SessionTabGapPx else: 0) + itemW
                   else: 0)
  var active = -1
  for i, t in tabs:
    if t.active and i < tabCount: active = i
  # The caption strip's inputs, the same in every host
  # (`sessions_bar_fit.captionStripFitInput`): every tab alike, 6em to 10em
  # on the line, 10em on a row. The chip keeps its margin after it
  # (`SessionsBarChipGapPx`), as the session strip's does. A row is the
  # window's width less its insets, as the sessions bar's rows are.
  let rowX = band.x + SessionsBarRowInsetPx
  let fit = captionStripFitOf(CaptionStripPx, tabCount, active,
    area = max(0, x1 - lineX), rowWidth = max(0, band.w - 2 * SessionsBarRowInsetPx),
    addWidth = addBlockW, groupWidth = groupW,
    chipWidth = SessionsBarChipPx + SessionsBarChipGapPx,
    margin = StripMarginPx, overflow = overflow,
    rowCap = rowCapOf(terminal = false),
    rowsAllowed = rowsAllowedOf(terminal = false, 0))
  proc addTab(segs: var seq[GTopSeg]; i: int; r: PxRect) =
    # The close control FIRST, so a press on it is not the tab's
    # (`topBarHitAt` answers the first segment that contains the pixel).
    if tabs[i].closable:
      segs.add GTopSeg(part: gtTabClose, index: i,
                       rect: PxRect(x: r.x + r.w - SessionTabClosePx,
                                    y: r.y, w: SessionTabClosePx, h: r.h))
    segs.add GTopSeg(part: gtTab, index: i, rect: r)
  result.hiddenTabs = fit.popup
  result.menuFromActive = fit.popupFromActive and fit.popup.len > 0
  result.activeTab = active
  result.stripRoom = max(0, x1 - lineX)
  result.addRoom = addBlockW
  for k, slot in fit.inlineOrder:
    let sx = lineX + fit.inlineX[k]
    let sw = fit.inlineW[k]
    case slot.kind
    of sskTab:
      result.segs.addTab(slot.index, PxRect(x: sx, y: rowY, w: sw, h: BarContentPx))
    of sskChip:
      # The chip at its fixed width; its margin is the room after it.
      result.segs.add GTopSeg(part: gtTabMore, index: fit.popup.len,
                              rect: PxRect(x: sx, y: rowY, w: SessionsBarChipPx,
                                           h: BarContentPx))
    of sskAdd:
      # PLAT-49 part B: the "+", then the Agent Harbor item after it.
      var ax = sx
      if canAddTab:
        result.segs.add GTopSeg(part: gtTabAdd,
                                rect: PxRect(x: ax, y: rowY,
                                             w: SessionTabAddPx, h: BarContentPx))
        ax += SessionTabAddPx + SessionTabGapPx
      if itemW > 0:
        result.segs.add GTopSeg(part: gtAgentHarbor,
                                rect: PxRect(x: ax, y: rowY, w: itemW,
                                             h: BarContentPx))
    of sskGroup:
      result.segs.add inboxGroupSegs(inboxGroup, sx, rowY)
  result.segs.add rightSegs
  # The rows: above the bar (ACI-AREQ6), each right-aligned within the
  # window's insets, the sessions bar's rows band (`rowsBandPx`); the bar and
  # everything on it move down by the band.
  if fit.rows.len > 0:
    let bandH = rowsBandPx(fit.rows.len)
    result.rowsBandPx = bandH
    result.band.y += bandH
    for seg in result.segs.mitems: seg.rect.y += bandH
    for sep in result.separators.mitems: sep.y += bandH
    for r, row in fit.rows:
      var tx = rowX + fit.rowStarts[r]
      let ty = SessionsBarRowsPadPx + r * SessionsBarRowPx +
               (SessionsBarRowPx - BarContentPx) div 2
      for i in row:
        let w = if i == active: fit.activeWidth else: CaptionStripPx.tabMax
        result.segs.addTab(i, PxRect(x: tx, y: ty, w: w, h: BarContentPx))
        tx += w + SessionTabGapPx
      if fit.chip and fit.chipRow == r:
        result.segs.add GTopSeg(part: gtTabMore, index: fit.popup.len,
                                rect: PxRect(x: tx, y: ty, w: SessionsBarChipPx,
                                             h: BarContentPx))

proc segOf*(lay: GTopLayout; part: GTopPart; index = 0): GTopSeg =
  for s in lay.segs:
    if s.part == part and (part notin {gtControl, gtTool, gtTab, gtTabClose,
                                       gtWindowButton} or
                           s.index == index):
      return s
  GTopSeg(part: part, rect: PxRect(), index: -1)

proc agentHarborMenuAnchor*(lay: GTopLayout): tuple[x, y: int] =
  ## CTF-M3: where the session list opens, its top-left corner under the
  ## item's left edge (the program menu's popovers drop the same way).
  let s = lay.segOf(gtAgentHarbor)
  (s.rect.x, s.rect.y + s.rect.h)

proc captionOverflowOf*(file: string): SessionsBarOverflow =
  ## CTF-M3 4e: what the caption strip does with the tabs its line has no
  ## room for, as the configuration `file` says (`sessionsBarOverflow`,
  ## ACI-AREQ6): onto rows above the bar, or behind the `+N` chip. The
  ## default where it says nothing it knows.
  sessionsBarSettingOfFile(file).setting.overflow

proc captionOverflow*(): SessionsBarOverflow =
  ## CTF-M3 4e: the caption strip's overflow as the user's configuration
  ## says (`captionOverflowOf` of `sessionsBarConfigFile`).
  captionOverflowOf(sessionsBarConfigFile())

proc overflowMenuAnchor*(lay: GTopLayout): tuple[right, bottom: int] =
  ## CTF-M3 4e: where the `+N` menu hangs from, as the sessions bar's does
  ## (`hangMenuLeft`): the right edge and the bottom of the chip, or of the
  ## active tab when the chip gave way to it (`menuFromActive`); (-1, -1)
  ## when there is neither.
  let s = if lay.menuFromActive: lay.segOf(gtTab, lay.activeTab)
          else: lay.segOf(gtTabMore)
  if s.rect.w <= 0: return (-1, -1)
  (s.rect.x + s.rect.w, s.rect.y + s.rect.h)

const
  InboxPopoverPx* = 352
    ## CTF-M7 4b: the inbox popover's width, CTF-P3's `sidebar` size of the
    ## Inbox panel (CTF-P1d step 8 D34).
  InboxPopoverMaxHeightPx* = 480
    ## Its height where the window has it; the panel scrolls the rest.

proc inboxPopoverRect*(lay: GTopLayout; viewportW, viewportH: int): PxRect =
  ## Where the bell's popover opens: under the band, its right edge at the
  ## bell's, moved left where it would leave the window, as tall as
  ## `InboxPopoverMaxHeightPx` where the window has it. Zero with no bell.
  let bell = lay.segOf(gtInboxBell).rect
  if bell.w <= 0: return
  let w = min(InboxPopoverPx, max(0, viewportW))
  let x = clamp(bell.x + bell.w - w, 0, max(0, viewportW - w))
  let y = lay.band.y + lay.band.h
  PxRect(x: x, y: y, w: w, h: max(0, min(InboxPopoverMaxHeightPx, viewportH - y - 8)))

func topArea*(lay: GTopLayout): PxRect =
  ## CTF-M3 4e: everything the top bar takes, the rows band above it
  ## included: from the window's top edge to the bar's bottom.
  PxRect(x: lay.band.x, y: 0, w: lay.band.w, h: lay.band.y + lay.band.h)

func topBandPxOf*(lay: GTopLayout): int =
  ## What the top bar takes above the arrangement: the bar, and the rows
  ## band above it while the tabs are on rows.
  GpuiTopBandPx + lay.rowsBandPx

proc topBarHitAt*(lay: GTopLayout; x, y: int): GTopSeg =
  ## The part under a pixel; `index = -1` and an empty rect for none.
  for s in lay.segs:
    if s.rect.contains(x, y):
      return s
  GTopSeg(part: gtMenuButton, rect: PxRect(), index: -1)

func popoverWidth(level: MenuLevelView): int =
  var label = 0
  var chord = 0
  for it in level.items:
    label = max(label, textPx(it.label))
    chord = max(chord, textPx(it.shortcut))
  max(MenuPopoverMinPx, 2 * TabPadPx + label + (if chord > 0: 24 + chord
                                                 else: 0) + 24)

proc gpuiMenuPopovers*(menu: MenuVM; lay: GTopLayout;
                       windowW, windowH: int): seq[GPopover] =
  ## The open menu's popovers, outermost first — the desktop's menu: the
  ## first level (File, Edit, …) drops below the root `≡` button and every
  ## entered folder cascades to the RIGHT of the popover that holds it,
  ## level with its parent row.
  if menu.isNil or not menu.isOpen:
    return
  let levels = menu.openLevels()
  var x = max(lay.band.x, lay.segOf(gtMenuButton).rect.x)
  var y = lay.band.y + lay.band.h
  for depth in 0 ..< levels.len:
    let lv = levels[depth]
    if lv.items.len == 0:
      continue
    let w = popoverWidth(lv)
    let px = max(0, min(x, windowW - w))
    var rows: seq[tuple[rect: PxRect, item: int]] = @[]
    var ry = y + 4
    for k, it in lv.items:
      if ry + MenuItemPx > windowH:
        break
      rows.add (rect: PxRect(x: px, y: ry, w: w, h: MenuItemPx), item: k)
      ry += MenuItemPx
      if it.separatorAfter and k < lv.items.high:
        rows.add (rect: PxRect(x: px, y: ry, w: w, h: 8), item: -1)
        ry += 8
    result.add GPopover(rect: PxRect(x: px, y: y, w: w, h: ry - y + 4),
                        folderPath: lv.folderPath, rows: rows)
    if depth < menu.path.len:
      let entered = menu.path[depth]
      for r in rows:
        if r.item >= 0 and lv.items[r.item].index == entered:
          y = r.rect.y - 4
      x = px + w

proc gpuiMenuHitAt*(pops: seq[GPopover]; menu: MenuVM;
                    x, y: int): tuple[inside: bool, path: seq[int]] =
  let levels = menu.openLevels()
  for p in pops:
    if p.rect.contains(x, y):
      for r in p.rows:
        if r.item >= 0 and r.rect.contains(x, y):
          for lv in levels:
            if lv.folderPath == p.folderPath:
              return (true, p.folderPath & @[lv.items[r.item].index])
      return (true, @[])
  (false, @[])

proc gpuiOmnibarPopover*(omnibar: OmnibarVM; lay: GTopLayout;
                         windowH: int): GPopover =
  if omnibar.isNil or not omnibar.isOpen:
    return
  let field = lay.segOf(gtOmnibar).rect
  if field.w <= 0:
    return
  var w = max(field.w, 360)
  let first = max(0, omnibar.selected - OmnibarRows + 1)
  var y = field.y + field.h + 4
  var rows: seq[tuple[rect: PxRect, item: int]] = @[]
  for i in first ..< min(omnibar.results.len, first + OmnibarRows):
    if y + MenuItemPx > windowH:
      break
    rows.add (rect: PxRect(x: field.x, y: y, w: w, h: MenuItemPx), item: i)
    y += MenuItemPx
  if rows.len == 0:
    rows.add (rect: PxRect(x: field.x, y: y, w: w, h: MenuItemPx), item: -1)
    y += MenuItemPx
  GPopover(rect: PxRect(x: field.x, y: field.y + field.h, w: w,
                        h: y - (field.y + field.h) + 4), rows: rows)

func controlTooltip*(i: int; chord: string): string =
  ## The hover popover's text: the ViewModel's tooltip for the control
  ## (`debug_controls_vm.transportTooltip`, PLAT-49).
  transportTooltip(TransportControls[i].id, chord)

# ---------------------------------------------------------------------------
# The desktop's default bindings — the YAML block the desktop's own menu reads
# (the window resolves its keys through `keymap_router` since PLAT-68)
# ---------------------------------------------------------------------------

const DesktopDefaultConfig* = staticRead("../../config/default_config.yaml")
  ## The desktop's default configuration. Its `bindings:` block is the
  ## chord table the desktop's menu, toolbar tooltips and shortcuts read
  ## (`ui/shortcut_labels.renderChord`); the window hands it to
  ## `keymap_importers` for the one-time import of an EDITED copy into
  ## `keybindings.json`.

func overlaps*(a, b: PxRect): bool =
  ## Whether two rectangles share a pixel.
  a.w > 0 and a.h > 0 and b.w > 0 and b.h > 0 and
    a.x < b.x + b.w and b.x < a.x + a.w and
    a.y < b.y + b.h and b.y < a.y + a.h

func pinButtonShown*(pin: PxRect; covers: openArray[PxRect]): bool =
  ## Whether a pane box's pin button is drawn (and can be pressed): not
  ## while something drawn OVER the tree covers it — a revealed pane, a drag's
  ## drop tint or caret, the drag's ghost label. Those are overlays, and a
  ## button of the tree beneath one painted over it (or pressed through it)
  ## would be the tree showing through what sits on top.
  for c in covers:
    if pin.overlaps(c):
      return false
  true
