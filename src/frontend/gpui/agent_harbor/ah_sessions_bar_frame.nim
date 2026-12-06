## gpui/agent_harbor/ah_sessions_bar_frame.nim — the Agent Harbor sessions
## bar in a GPUI window frame: a whole window with an empty body, its top bar
## and its status line, with the session tabs where the `sessionsBar:`
## setting puts them (`stories/agent_harbor_sessions_bar_stories.nim`, the
## frame stories' data, shared with the web and the terminal).
##
## The frame, from the window's top:
##
## - **the top rows band**: under `top`, when the tabs wrap, the extra rows,
##   above the top bar's controls (the controls move down by the band);
## - **the top bar** (`window_top_bar.TopBarPx`, 34px), laid out by the
##   window's own top-bar layout (`gpuiTopBarLayout`): the menu button, the
##   debugger's controls, the omnibox and the window buttons. Under `top`
##   the bar's line is where the window has its session tabs, after the
##   omnibox, up to the window buttons;
## - **the body**, empty; under `panel`, the docked session list on its
##   left (`mountSessionList`, `tsmDocked`), and no tabs in either bar;
## - **the status line** (32px): its own words first, laid out as the web's
##   status line lays them out (`statusWordsLayout`): the language and the
##   encoding with the bar's separator between them, the cursor position
##   (empty in a window with no editor, so it takes no room) and the
##   operation status's box. Under `bottom` the bar's line starts where those
##   words end and takes what they leave (`sessions_bar_fit.statusBarBarArea`);
## - **the bottom rows band**: under `bottom`, when the tabs wrap, the extra
##   rows, below the status line (the status line moves up by the band).
##
## The bar's inbox group (the bell with the inbox's count, Previous, Next
## and the auto-switch mark) is the caption bar's own component
## (`ah_inbox_group.drawInboxGroup`, laid out by `window_top_bar.inboxGroupSegs`),
## placed by the frame: last on the bar's line, right-aligned, its width
## (`inboxGroupWidthPx`) taken off the line's room before any tab is fitted,
## so no tab or chip covers it. When the tabs wrap it stays on the line; the
## rows hold only tabs. Under `panel` it is in the docked list's head. Its
## Previous and Next step the story's inbox.
##
## Which tab goes where is the shared fit's (`sessions_bar_fit.fitSessionsBar`),
## so the web, GPUI and the terminal agree tab for tab: every tab on the
## bar's line, or all of them on at most three rows and never split between
## the two, the `+N` chip after the tabs it follows, and the active tab
## always drawn. The fit is given the widths the tabs are drawn at
## (`frameFitOf`): a tab's narrowest on the line and its widest on a row, as
## the web's stylesheet sizes them, and the active tab's own width, which is
## wider than the others' (it holds the close control). A tab is the session
## strip's own (`ah_session_views.drawTab`), sized as the web sizes it in a
## strip of that width (`fitWidths`), beside a chip that keeps the strip
## chip's margin after it (`ChipGapPx`), as the web's does.
##
## Every part is placed at a pixel position (`position: absolute`, `left`,
## `top`) computed here, so where each band, row, tab and the chip are is
## read off the element tree itself. Facts (`data-ah-*`): the story's
## fixture, setting and the fit's decision on the root (`sb-fixture`,
## `sb-placement`, `sb-overflow`, `sb-mode`, `sb-tabs`, `sb-rows`,
## `sb-popup`, `sb-active`, and the width the active tab is drawn at and
## why, `sb-active-width`, `sb-active-regime`); `sb-band` on each band (`top-rows`, `top-bar`,
## `body`, `status-line`, `bottom-rows`); `sb-line` on the bar's line, and
## `sb-line-drawn` on it when it draws tabs (not when they are all on rows),
## `sb-row` on each extra row, `sb-index` on each tab, `sb-chip` (the
## number of tabs it holds) on the chip, `sb-dock` on the docked list,
## `sb-word` on each part of the status line's words (`item`, `separator`,
## `cursor-position`, `operation-status`); `sb-group` on the inbox group's
## holder (`line` or `head`), and on the root the width the fit took off the
## line for it (`sb-group-width`, `sb-group-room`).

import std/[math, strutils]

import isonim/core/computation

import ../../../common/content_file_cache
import ../../stories/agent_harbor_sessions_bar_stories
from ../../stories/agent_harbor_gaze_stories import GazeStoryStatusItems
from ../../viewmodel/views/agent_harbor_words import hiddenSessions
from ../../viewmodel/viewmodels/omnibar_vm import OmnibarPlaceholder
import ../../viewmodel/views/debug_control_marks
from ../../viewmodel/viewmodels/transport_icons import TransportControls
import ../../viewmodel/viewmodels/sessions_bar_fit
import ../window_geometry
import ../window_top_bar
import ./ah_theme
import ./ah_session_views
import ./ah_inbox_group
import ../../viewmodel/viewmodels/agent_harbor_sessions_bar_words
from ./ah_gaze_mark import StatusBarPx, StatusTextPx, ItemSeparator, SeparatorPx,
  statusItemInk

export agent_harbor_sessions_bar_stories, sessions_bar_fit, window_geometry, StatusBarPx
export window_top_bar.TopBarPx

const
  SessionsBarFrameSurface* = SessionsBarSurface
  SessionsBarTabWrapPx* = TabMaxPx
    ## A tab's width on an extra row, as the fit is given it: its widest
    ## (12rem, `.ah-tab-strip .session-tab.ah-tab`).
  SessionsBarChipPx* = 48
    ## The `+N` chip's width in the bar (`.ah-sb-chip`, 3rem): fixed, so the
    ## room the fit keeps for it is the room it takes whatever its count.
  SessionsBarRowInsetPx* = 4
    ## Each extra row's inset at either end (`.ah-sb-row`, 0.25rem).
  SessionsBarRowPx* = 28
    ## One extra row (`.ah-sb-row`, 1.75rem): a 26px tab, a pixel either side.
  SessionsBarRowsPadPx* = 4
    ## The rows band's padding above its first row and below its last
    ## (`.ah-sb-rows`, 0.25rem), when it holds rows.
  SessionsBarDockPx* = 288
    ## The docked session list's width under `panel` (`.ah-sb-dock`, 18rem).
  SessionsBarChipHeightPx = 24
  StatusWordsStartPx = 9.6
    ## Where the status line's words start: `#file-info-status`'s
    ## `margin-left: 0.6em`, at the status bar's 16px.
  StatusWordGapPx = 8.8
    ## Between two parts of the words: `#file-info-status`'s `gap: 0.55em`.
  StatusRightPadPx = 10
    ## The status line's right padding after the bar's line: the right-hand
    ## readouts' box (`.status-right`, `padding-right: 0.625rem`), which
    ## keeps its padding when it holds nothing.
  StatusSeparatorPx = 1.0
    ## The bar between two readouts (`.separate-bar`), a hairline.
  StatusOperationPx = 200.0
    ## The operation status, the words' last part (`#operation-status`,
    ## `width: 12.5rem`): its box keeps its width when it says nothing.
  MenuMaxPx = 360
    ## The `+N` menu's widest (`.session-tab-overflow-menu`, 22.5em).
  MenuMaxSharePercent = 70
    ## Its tallest, as a share of the window (`max-height: 70vh`).
    ## `drawOverflowChip`'s height.
  FrameWindowButtons: GWindowButtons = (left: @[],
                                        right: @[gwbMinimize, gwbMaximize, gwbClose])
    ## The window buttons the frame's top bar draws, at its right end, as a
    ## window the application decorates has them.
  IconArea = "gpui-agent-harbor-icons"
  LogoSvg = staticRead("../../../public/resources/menu/ct_logo_dark.svg")
  SearchSvg = staticRead("../../../public/resources/shared/input_empty_search_icon_dark.svg")
  RunTestsSvg = staticRead("../../../public/resources/shared/run_test_img.svg")
  StopSvg = staticRead("../../../public/resources/debug/stop_16_dark.svg")
  WindowButtonSvgs: array[GWindowButton, tuple[svg: string; w, h: int]] = [
    (staticRead("../../../public/resources/window/minimize_window_dark.svg"), 10, 2),
    (staticRead("../../../public/resources/window/maximize_window_dark.svg"), 14, 11),
    (staticRead("../../../public/resources/window/close_window_dark.svg"), 10, 10)]

type
  StatusWordPart* = object
    ## One part of the status line's words, at its place along the line.
    kind*: string
      ## `item` (a readout: the language, the encoding), `separator` (the
      ## bar between two readouts), `cursor-position`, `operation-status`.
    text*: string
      ## An item's words; empty for the other parts.
    x*, w*: int
      ## Where it starts along the status line, and how wide it is.

  SessionsBarFrameGeometry* = object
    ## Where the frame's bands are, in window pixels.
    width*, height*: int
    topRows*: PxRect
      ## The extra rows above the top bar (no height unless the bar is at
      ## the top and its tabs are on rows).
    topBar*: PxRect
    body*: PxRect
    statusLine*: PxRect
    bottomRows*: PxRect
      ## The extra rows below the status line (no height unless the bar is
      ## at the bottom and its tabs are on rows).
    line*: PxRect
      ## The bar's line, in the top bar or the status line (empty under
      ## `panel`). Its width is the room the fit is given.
    rowWidth*: int
      ## The room of one extra row: the window less the row's inset at
      ## either end.

  SessionsBarFrame* = object
    ## A mounted frame. `dispose` releases its viewmodels.
    story*: SessionsBarStory
    root*: GpuiElement
    sessions*: SessionTabStripVM
    inbox*: InboxVM
      ## The inbox the bar's group reads.
    dispose*: proc()

proc frameInboxGroupOf*(inbox: InboxVM): GInboxGroup =
  ## Tracked: the group the frame draws, read from its inbox with every
  ## front-end's state of it (`inboxGroupStateOf`); not shown while the inbox
  ## is not read yet.
  if inbox.isNil or inbox.state.val != asReady: return
  let s = inboxGroupStateOf(inbox)
  GInboxGroup(shown: s.bellShown, badge: s.badge, prevEnabled: s.prevEnabled,
              nextEnabled: s.nextEnabled, autoOn: s.autoSwitchOn)

proc groupRoomOf*(groupWidth, gap: int): int =
  ## What the inbox group takes off the line's room: its width and the gap
  ## before it; nothing without a group.
  if groupWidth > 0: groupWidth + gap else: 0

proc lineGroupWidthOf*(groupWidth, lineWidth, gap, tabFloor: int): int =
  ## The width of the inbox group a line of `lineWidth` draws: the group's
  ## own, whole, when the line holds it, the gap before it and `tabFloor`
  ## (what the tabs must keep on the line: a tab at its narrowest where they
  ## cannot wrap, nothing where they can, `tabFloorOf`); 0 (the group gives
  ## way, and the tabs have the line) when the line is narrower than that.
  ## The group is never cut, and never leaves tabs that must stay on the
  ## line too narrow a line to draw one.
  if groupWidth > 0 and lineWidth >= groupWidth + gap + tabFloor: groupWidth else: 0

proc tabFloorOf*(overflow: SessionsBarOverflow; tabMin: int): int =
  ## What the tabs must keep of the line beside the inbox group: under
  ## `popup` they stay on the line, so a tab at its narrowest (`tabMin`);
  ## under `rows` they wrap onto the rows when the line is short, so nothing.
  if overflow == sboPopup: tabMin else: 0

proc frameFitOf*(vm: SessionTabStripVM; overflow: SessionsBarOverflow;
                 area, rowWidth: int; groupWidth = 0): SessionsBarFit =
  ## Tracked: where the frame's tabs go, for `area` on the bar's line and
  ## `rowWidth` on a row. Each tab is given the width it is drawn at: its
  ## narrowest on the line (`tabMinWidth`) and its widest on a row
  ## (`SessionsBarTabWrapPx`); the active tab, which never shrinks, its own
  ## width on both (`tabMinWidth` and `activeTabExtra`), so a line or a row
  ## that holds it is never fitted narrower than it is drawn.
  ## `groupWidth` is the inbox group's (`inboxGroupWidthPx`), taken off the
  ## line's room first.
  let tabs = vm.tabs
  let active = vm.activeIndex
  let activePx = vm.tabMinWidth + vm.activeTabExtra
  var mins, wraps: seq[int]
  for i in 0 ..< tabs.len:
    mins.add(if i == active: activePx else: vm.tabMinWidth)
    wraps.add(if i == active: max(activePx, SessionsBarTabWrapPx) else: SessionsBarTabWrapPx)
  fitSessionsBar(SessionsBarFitInput(
    area: area, rowWidth: rowWidth, groupWidth: groupWidth,
    chipWidth: SessionsBarChipPx, gap: vm.tabGap, tabMins: mins, tabWraps: wraps,
    activeIndex: active, overflow: overflow,
    rowCap: rowCapOf(terminal = false),
    rowsAllowed: rowsAllowedOf(terminal = false, screenRows = 0),
    activeFloor: vm.tabMinWidth))

proc rowsBandPx*(rows: int): int =
  ## How tall the rows band is with `rows` rows: nothing for none.
  if rows <= 0: 0 else: rows * SessionsBarRowPx + 2 * SessionsBarRowsPadPx

proc topBarLayoutOf*(widthPx: int): GTopLayout =
  ## The frame's top bar: the window's own layout with no session tabs of
  ## its own (the bar's line takes their place) and the window buttons at
  ## the right.
  gpuiTopBarLayout(nil, nil, @[], widthPx, windowButtons = FrameWindowButtons)

proc statusWordsLayout*(items: string): seq[StatusWordPart] =
  ## The status line's words as the web's status line lays them out
  ## (`#file-info-status`, status_bar.styl: a flex row, `margin-left` and
  ## `gap` 0.6em): each readout of `items` (`Noir │ UTF-8`) at its width in
  ## the bar's face, the separator's hairline between two, then the cursor
  ## position -- empty, as a window with no editor has it, so it takes no
  ## room but keeps its gaps -- and the operation status's fixed box. Laid
  ## out in fractions of a pixel, as the browser lays them out, and each
  ## part placed at the nearest pixel.
  var parts: seq[StatusWordPart]
  var x = StatusWordsStartPx
  proc place(kind, text: string; w: float) =
    if parts.len > 0: x += StatusWordGapPx
    let x0 = int(round(x))
    x += w
    parts.add StatusWordPart(kind: kind, text: text, x: x0, w: int(round(x)) - x0)
  let readouts = items.split(ItemSeparator)
  for i in 0 ..< readouts.len:
    if i > 0: place("separator", "", StatusSeparatorPx)
    place("item", readouts[i], textWidth(readouts[i], StatusTextPx))
  place("cursor-position", "", 0.0)
  place("operation-status", "", StatusOperationPx)
  parts

proc statusWordsEnd*(): int =
  ## Where the status line's own words end: past the last of the parts the
  ## frame lays out (`statusWordsLayout`), where the bar's line starts under
  ## `bottom`, as the web's line starts after its status line's words.
  let parts = statusWordsLayout(GazeStoryStatusItems)
  parts[^1].x + parts[^1].w

proc lineSpan(setting: SessionsBarSetting; widthPx: int): tuple[x, w: int] =
  ## Where the bar's line runs along its bar: at the top, from the omnibox's
  ## end (and the bar's gap after it) to the window buttons' reserve; at the
  ## bottom, from the status line's words to the status line's right padding
  ## (`StatusRightPadPx`), the room `statusBarBarArea` leaves.
  case setting.placement
  of sbpTop:
    let lay = topBarLayoutOf(widthPx)
    let omni = lay.segOf(gtOmnibar).rect
    let x = (if omni.w > 0: omni.x + omni.w else: MenuButtonPx + BarPadPx) + OmnibarTabGapPx
    let x1 = widthPx - windowButtonsReservePx(FrameWindowButtons.right.len)
    (x, max(0, x1 - x))
  of sbpBottom:
    let x = statusWordsEnd()
    (x, statusBarBarArea(widthPx - StatusRightPadPx, x, 0, 0, 0, 0))
  of sbpPanel: (0, 0)

proc sessionsBarFrameGeometry*(setting: SessionsBarSetting; rows, widthPx,
                               heightPx: int): SessionsBarFrameGeometry =
  ## The bands of a `widthPx` × `heightPx` frame whose bar has `rows` extra
  ## rows. The rows band lies beyond its bar, so the top bar moves down by
  ## the top rows and the status line up by the bottom rows; the body keeps
  ## what is between the two bars.
  result.width = widthPx
  result.height = heightPx
  let band = rowsBandPx(rows)
  let topH = if setting.placement == sbpTop: band else: 0
  let bottomH = if setting.placement == sbpBottom: band else: 0
  result.topRows = PxRect(x: 0, y: 0, w: widthPx, h: topH)
  result.topBar = PxRect(x: 0, y: topH, w: widthPx, h: TopBarPx)
  result.bottomRows = PxRect(x: 0, y: heightPx - bottomH, w: widthPx, h: bottomH)
  result.statusLine = PxRect(x: 0, y: heightPx - bottomH - StatusBarPx, w: widthPx,
                             h: StatusBarPx)
  let bodyY = result.topBar.y + result.topBar.h
  result.body = PxRect(x: 0, y: bodyY, w: widthPx,
                       h: max(0, result.statusLine.y - bodyY))
  result.rowWidth = max(0, widthPx - 2 * SessionsBarRowInsetPx)
  let (x, w) = lineSpan(setting, widthPx)
  # The line is a strip line (30px) in its bar: at the top on the bar's
  # content row (the tabs 6px down, as the window's own); at the bottom
  # centred in the 32px status line.
  case setting.placement
  of sbpTop:
    result.line = PxRect(x: x, y: result.topBar.y + BarContentTopPx - (StripLinePx - StripTabPx) div 2,
                         w: w, h: StripLinePx)
  of sbpBottom:
    result.line = PxRect(x: x, y: result.statusLine.y + (StatusBarPx - StripLinePx) div 2,
                         w: w, h: StripLinePx)
  of sbpPanel: discard

# ---------------------------------------------------------------------------
# Drawing
# ---------------------------------------------------------------------------

proc place(r: GpuiRenderer; el: GpuiElement; x, y: int; w = -1; h = -1) =
  ## `el` at (`x`, `y`) in its parent, `w` × `h` when given.
  r.styles(el, [("position", "absolute"), ("left", $x & "px"), ("top", $y & "px")])
  if w >= 0: r.setStyle(el, "width", $w & "px")
  if h >= 0: r.setStyle(el, "height", $h & "px")

proc bandAt(r: GpuiRenderer; rect: PxRect; colour: string): GpuiElement =
  result = r.box()
  r.place(result, rect.x, rect.y, rect.w, rect.h)
  if colour.len > 0: r.setStyle(result, "background", colour)

proc maskIcon(r: GpuiRenderer; name, svg, colour: string; w, h: int): GpuiElement =
  ## A one-colour icon: `colour` painted through the SVG's alpha
  ## (`mask-image`), as `ah_theme` draws the strip's icons, so it takes the
  ## theme's ink in either mode.
  result = r.createElement("div")
  r.styles(result, [("width", $w & "px"), ("height", $h & "px"), ("flex-shrink", "0"),
                    ("background", colour),
                    ("mask-image", "url(\"" & contentFile(IconArea, name, svg) & "\")")])

proc markIcon(r: GpuiRenderer; action, colour: string): GpuiElement =
  ## A debugger control's mark (`debug_control_marks`), 16px.
  var svg = svgMarkup(markFor(action))
  svg = svg.replace("<svg ", "<svg width=\"32\" height=\"32\" ")
  r.maskIcon("sb-mark-" & action & ".svg", svg, colour, ControlIconPx, ControlIconPx)

proc drawTopBar(r: GpuiRenderer; frame: GpuiElement; p: AhPalette;
                g: SessionsBarFrameGeometry): GpuiElement =
  ## The top bar at `g.topBar`, from the window's own layout: the menu
  ## button, a separator before each group of controls, the controls, the
  ## omnibox and the window buttons. Answers the bar.
  let bar = r.bandAt(g.topBar, p.ground)
  result = bar
  r.tag(bar, "sb-band", "top-bar")
  let lay = topBarLayoutOf(g.width)
  let ink = DesignTokenHex[dtColorsUiTextPrimaryBodySubtle][p.mode]
  for sep in lay.separators:
    let s = r.box(pairs = [("background", DesignTokenHex[dtColorsUiDividerPrimary][p.mode])])
    r.place(s, sep.x, sep.y, sep.w, sep.h)
    r.appendChild(bar, s)
  for sg in lay.segs:
    let b = r.box(pairs = [("items", "center"), ("justify", "center")])
    r.place(b, sg.rect.x, sg.rect.y, sg.rect.w, sg.rect.h)
    case sg.part
    of gtMenuButton:
      r.styles(b, [("rounded", $ControlRadiusPx & "px"), ("border-width", "1px"),
                   ("border-color", p.borderPrimary)])
      let logo = r.createElement("img")
      r.setAttribute(logo, "src", contentFile(IconArea, "sb-logo.svg", LogoSvg))
      r.styles(logo, [("width", "20px"), ("height", "20px")])
      r.appendChild(b, logo)
      r.tag(b, "sb-top", "menu")
    of gtControl:
      r.appendChild(b, r.markIcon(TransportControls[sg.index].id, ink))
      r.tag(b, "sb-top", "control")
    of gtTool:
      let tool = GToolButton(sg.index)
      # History back and forward have nowhere to go in an empty window.
      let toolInk = if tool in {gtbBack, gtbForward}: p.textDisabled else: ink
      case tool
      of gtbRunTests: r.appendChild(b, r.maskIcon("sb-run-tests.svg", RunTestsSvg, toolInk, 21, 16))
      of gtbStop: r.appendChild(b, r.maskIcon("sb-stop.svg", StopSvg, toolInk, 16, 16))
      else: r.appendChild(b, r.markIcon($tool, toolInk))
      r.tag(b, "sb-top", "control")
    of gtOmnibar:
      # The omnibox's field: the bar's ground in a hairline border, its
      # magnifier, and the placeholder.
      r.styles(b, [("justify", "start"), ("gap", "5px"), ("padding-left", "6px"),
                   ("rounded", $ControlRadiusPx & "px"), ("border-width", "1px"),
                   ("border-color", p.borderPrimary), ("overflow", "hidden")])
      r.appendChild(b, r.maskIcon("sb-search.svg", SearchSvg, p.textCaption, 14, 14))
      if lay.omnibarField:
        r.appendChild(b, r.text(OmnibarPlaceholder, BodyPx, p.textLabel))
      r.tag(b, "sb-top", "omnibox")
    of gtWindowButton:
      let icon = WindowButtonSvgs[GWindowButton(sg.index)]
      r.setStyle(b, "rounded", $(WindowButtonPx div 2) & "px")
      r.appendChild(b, r.maskIcon("sb-window-" & $GWindowButton(sg.index) & ".svg",
                                  icon.svg, ink, icon.w, icon.h))
      r.tag(b, "sb-top", "window-button")
    of gtTab, gtTabClose, gtTabAdd, gtAgentHarbor, gtInboxBell, gtInboxPrev,
       gtInboxNext, gtInboxAuto, gtTabMore:
      # The frame's layout has no session tabs of its own, nor the Agent
      # Harbor item and the inbox group that follow them: the bar's line
      # stands where they are.
      continue
    r.appendChild(bar, b)
  r.appendChild(frame, bar)

proc drawStatusLine(r: GpuiRenderer; frame: GpuiElement; p: AhPalette;
                    g: SessionsBarFrameGeometry): GpuiElement =
  ## The status line at `g.statusLine`: its words at its start, each part
  ## where `statusWordsLayout` puts it, in the bar's text size and its own
  ## text colour, the separator a hairline in the divider role. The empty
  ## parts are drawn as empty boxes of their width, so where the words end
  ## is read off what is drawn.
  result = r.bandAt(g.statusLine, p.ground)
  r.tag(result, "sb-band", "status-line")
  r.tag(result, "status-items", GazeStoryStatusItems)
  for part in statusWordsLayout(GazeStoryStatusItems):
    let b = r.box(pairs = [("items", "center"), ("justify", "start"), ("overflow", "hidden")])
    r.place(b, part.x, 0, part.w, StatusBarPx)
    r.tag(b, "sb-word", part.kind)
    case part.kind
    of "item":
      let t = r.text(part.text, StatusTextPx, p.statusItemInk, shrink = false)
      r.tag(t, "status-item", part.text)
      r.appendChild(b, t)
    of "separator":
      r.setStyle(b, "justify", "center")
      let bar = r.box(pairs = [("width", "1px"), ("height", $ah_gaze_mark.SeparatorPx & "px"),
                               ("flex-shrink", "0"),
                               ("background", DesignTokenHex[dtColorsUiDividerPrimary][p.mode])])
      r.tag(bar, "status-separator", "true")
      r.appendChild(b, bar)
    else: discard
    r.appendChild(result, b)
  r.appendChild(frame, result)

proc stripWidths(tabs: seq[SessionItem]; indexes: seq[int]; closable: bool;
                 budget, gap, activePx: int): seq[int] =
  ## The widths the tabs `indexes` take side by side in `budget` pixels, as
  ## a strip of the web's tabs takes them (`fitWidths`: each between its
  ## narrowest and its widest, the active one fixed at `activePx`, the width
  ## the fit drew it at).
  if indexes.len == 1 and tabs[indexes[0]].active:
    # The active tab alone: at the fit's width, which may be below the
    # narrowest another tab is drawn at (it gave way to its line).
    return @[activePx]
  var bases, maxes: seq[int]
  var fixed: seq[bool]
  for i in indexes:
    let active = tabs[i].active
    bases.add(if active: activePx else: tabContentWidth(tabs[i], closable))
    maxes.add(if active: activePx else: TabMaxPx)
    fixed.add active
  fitWidths(bases, budget, TabMinWidthPx, gap, fixed, maxes = maxes)

proc drawStrip(r: GpuiRenderer; strip: GpuiElement; p: AhPalette;
               vm: SessionTabStripVM; tabs: seq[SessionItem]; indexes: seq[int];
               chip: bool; popup: seq[int]; x0, stripW, stripH: int;
               activePx: int; menuFromActive: bool): int =
  ## The tabs `indexes` along `strip` from `x0` (the active one at
  ## `activePx`, the width the fit drew it at), then the chip when `chip`;
  ## answers where what the `+N` menu hangs from ends: the chip, or the
  ## active tab when `menuFromActive` (the chip gave way to it); -1 for
  ## neither.
  let gap = vm.tabGap
  let closable = tabs.len > 1
  # The chip keeps the strip chip's margin after it (`ChipGapPx`, the
  # session strip's `.ah-tab-overflow-count` `margin-right: 0.75rem`, which
  # the web's line and rows keep, as tab strips): the tabs beside it share
  # what is left, so where they shrink they shrink as the web's do. The
  # fit counts the chip without it; the margin is room after the chip, so a
  # line the fit fills to its end still holds the chip.
  let chipRoom = if chip: SessionsBarChipPx + gap + ChipGapPx else: 0
  let widths = stripWidths(tabs, indexes, closable, stripW - chipRoom, gap, activePx)
  var x = x0
  result = -1
  for k, i in indexes:
    let opens = menuFromActive and tabs[i].active
    let t = r.drawTab(p, vm, tabs[i], closable, widths[k], opensMenu = opens)
    r.place(t, x, (stripH - StripTabPx) div 2)
    r.tag(t, "sb-index", $i)
    if opens:
      r.tag(t, "sb-opens-menu", "true")
      result = x + widths[k]
    r.appendChild(strip, t)
    x += widths[k] + gap
  if chip:
    var attentions: seq[SessionAttention]
    for i in popup: attentions.add tabs[i].attention
    let target = vm
    let c = r.drawOverflowChip(p, hiddenSessions(attentions), proc() = target.toggleOverflow(),
                               open = vm.overflowOpen.val)
    # A fixed width (`.ah-sb-chip`, 3rem), so the room the fit keeps for
    # the chip is the room it takes whatever its count.
    r.styles(c, [("min-width", $SessionsBarChipPx & "px"), ("padding-left", "0px"),
                 ("padding-right", "0px")])
    r.place(c, x, (stripH - SessionsBarChipHeightPx) div 2, SessionsBarChipPx)
    r.tag(c, "sb-chip", $popup.len)
    # The line and each row are session strips, as on the web, so the chip
    # is the strip's chip too.
    r.tag(c, "strip-overflow", $popup.len)
    r.appendChild(strip, c)
    result = x + SessionsBarChipPx

proc drawMenuFor(r: GpuiRenderer; frame: GpuiElement; p: AhPalette;
                 vm: SessionTabStripVM; tabs: seq[SessionItem]; popup: seq[int];
                 chipRight, stripTop, stripBottom: int; up: bool;
                 g: SessionsBarFrameGeometry) =
  ## The `+N` menu, open: hung from the chip's right edge, below its strip,
  ## or, at the bottom, above it (into the window).
  var widest = 0
  for i in popup:
    widest = max(widest, menuItemWidth(tabs[i].title,
                                       if tabs[i].originShort.len > 0: @[tabs[i].originShort]
                                       else: @[]))
  # Between 13.75em and 22.5em wide, at most 70% of the window tall, its
  # rows past that clipped (`.session-tab-overflow-menu`, which scrolls).
  let menuW = clamp(widest, MenuMinPx, max(MenuMinPx, min(MenuMaxPx, g.width - 12)))
  let menuH = min(popup.len * ah_session_views.MenuItemPx + 2 * 4 + 2,
                  g.height * MenuMaxSharePercent div 100)
  let top = if up: stripTop - MenuGapPx - menuH else: stripBottom + MenuGapPx
  let menu = r.drawMenu(p, top, hangMenuLeft(chipRight, menuW, g.width), menuW, "overflow")
  r.styles(menu, [("height", $menuH & "px"), ("overflow", "hidden")])
  r.tag(menu, "sb-menu", if up: "up" else: "down")
  for i in popup:
    let id = tabs[i].id
    var trailing: seq[(string, string)]
    if tabs[i].originShort.len > 0: trailing.add (tabs[i].originShort, p.textCaption)
    let target = vm
    r.appendChild(menu, r.drawMenuItem(p, tabs[i].pie, tabs[i].title,
                                       id, tabs[i].active, trailing,
                                       proc() = discard target.activate(id)))
  r.appendChild(frame, menu)

proc drawGroupHolder(r: GpuiRenderer; p: AhPalette; g: GInboxGroup;
                     where: string; x = -1; y = 0): GpuiElement =
  ## The inbox group (`drawInboxGroup`, each part where `inboxGroupSegs`
  ## puts it) in a holder of the group's width (`inboxGroupWidthPx`) and a
  ## control's height: at (`x`, `y`) in its parent when `x` is given, else
  ## in its parent's flow. `where` names the holder's place (`line`, `head`).
  ## The frame draws the group; a press on it is not handled here (a view
  ## holds no press handler of its own: the window's pointer routing
  ## performs presses).
  let w = inboxGroupWidthPx(g)
  # A control of the group is `window_top_bar.InboxControlHPx` high, the
  # web's `1.625em`.
  const h = window_top_bar.InboxControlHPx
  result = r.box()
  r.styles(result, [("position", "relative"), ("width", $w & "px"),
                    ("height", $h & "px"), ("flex-shrink", "0")])
  if x >= 0: r.place(result, x, y, w, h)
  r.tag(result, "sb-group", where)
  r.tag(result, "sb-group-width", $w)
  let inks = InboxGroupInks(control: DesignTokenHex[dtColorsUiTextPrimaryBodySubtle][p.mode],
                            muted: p.textDisabled, badgeGround: p.tertiary)
  let icon = proc(name, svg: string): string = contentFile(IconArea, "sb-" & name & ".svg", svg)
  for el in drawInboxGroup(r, inboxGroupSegs(g, 0, 0), g, inks, icon):
    r.appendChild(result, el)

proc drawFrame(r: GpuiRenderer; frame: GpuiElement; story: SessionsBarStory;
               vm: SessionTabStripVM; inbox: InboxVM; p: AhPalette;
               widthPx, heightPx: int) =
  ## The whole frame into `frame` (its children replaced), over the fit for
  ## the room its bars leave the line and the rows, the inbox group's width
  ## taken off the line's first.
  r.clearChildren(frame)
  let setting = story.setting
  let tabs = vm.tabs
  let span = lineSpan(setting, widthPx)
  let ready = vm.state.val == asReady and setting.placement != sbpPanel
  let rowWidth = max(0, widthPx - 2 * SessionsBarRowInsetPx)
  let group = frameInboxGroupOf(inbox)
  let gw = if setting.placement == sbpPanel: inboxGroupWidthPx(group)
           else: lineGroupWidthOf(inboxGroupWidthPx(group), span.w, vm.tabGap,
                                  tabFloorOf(setting.overflow, vm.tabMinWidth))
  let fit = if ready: frameFitOf(vm, setting.overflow, span.w, rowWidth, gw)
            else: SessionsBarFit(chipRow: -1)
  let g = sessionsBarFrameGeometry(setting, fit.rows.len, widthPx, heightPx)
  for (k, v) in [("sb-fixture", story.fixture), ("sb-placement", $setting.placement),
                 ("sb-overflow", $setting.overflow),
                 ("sb-mode", if ready: $fit.mode else: "none"),
                 ("sb-tabs", $tabs.len), ("sb-rows", $fit.rows.len),
                 ("sb-popup", $fit.popup.len), ("sb-active", $vm.activeIndex),
                 ("sb-active-width", $fit.activeWidth),
                 ("sb-active-regime", $fit.activeRegime),
                 ("sb-group-width", $gw),
                 ("sb-group-room", $(if setting.placement == sbpPanel: 0
                                     else: groupRoomOf(gw, vm.tabGap)))]:
    r.tag(frame, k, v)
  let canvas = DesignTokenHex[dtColorsUiSurfaceBaseCanvas][p.mode]
  let body = r.bandAt(g.body, canvas)
  r.tag(body, "sb-band", "body")
  r.appendChild(frame, body)
  let topBar = r.drawTopBar(frame, p, g)
  let status = r.drawStatusLine(frame, p, g)
  if setting.placement == sbpPanel:
    # The sessions as the docked list on the body's left; neither bar
    # draws tabs.
    let dock = r.box(column = true)
    r.place(dock, 0, 0, SessionsBarDockPx, g.body.h)
    r.tag(dock, "sb-dock", "true")
    let list = r.createElement("div")
    r.setStyle(list, "flex-grow", "1")
    r.setStyle(list, "min-height", "0px")
    r.appendChild(dock, list)
    r.appendChild(body, dock)
    let target = inbox
    r.mountSessionList(list, vm, p, SessionsBarDockPx, headerSlot = proc(): GpuiElement =
      r.drawGroupHolder(p, frameInboxGroupOf(target), "head"))
    return
  let up = setting.placement == sbpBottom
  # The line, in its bar.
  let barTop = if setting.placement == sbpTop: g.topBar.y else: g.statusLine.y
  let line = r.box()
  r.place(line, g.line.x, g.line.y - barTop, g.line.w, g.line.h)
  r.tag(line, "sb-line", $setting.placement)
  if fit.inline.len > 0:
    # The line draws tabs. When they are all on the rows it holds nothing
    # and draws nothing (it keeps its place in its bar), so it is not a
    # region of the window, as the web's empty line is not.
    r.tag(line, "sb-line-drawn", "true")
  let chipOnLine = fit.chip and fit.chipRow < 0
  let menuFromActive = fit.popupFromActive and fit.popup.len > 0
  # The tabs and the chip in what the group leaves; the group last on the
  # line, right-aligned, whatever the tabs do.
  let lineChip = r.drawStrip(line, p, vm, tabs, fit.inline, chipOnLine, fit.popup, 0,
                             g.line.w - groupRoomOf(gw, vm.tabGap), g.line.h,
                             fit.activeWidth, menuFromActive)
  if gw > 0:
    r.appendChild(line, r.drawGroupHolder(p, group, "line", x = g.line.w - gw,
                                          y = (g.line.h - window_top_bar.InboxControlHPx) div 2))
  r.appendChild(if setting.placement == sbpTop: topBar else: status, line)
  # The rows band, beyond its bar.
  let rowsRect = if setting.placement == sbpTop: g.topRows else: g.bottomRows
  var chipRight, chipTop, chipBottom = -1
  if lineChip >= 0:
    chipRight = g.line.x + lineChip
    chipTop = g.line.y
    chipBottom = g.line.y + g.line.h
  if fit.rows.len > 0:
    let band = r.bandAt(rowsRect, p.ground)
    r.tag(band, "sb-band", if setting.placement == sbpTop: "top-rows" else: "bottom-rows")
    for k, row in fit.rows:
      let rowEl = r.box()
      let y = SessionsBarRowsPadPx + k * SessionsBarRowPx
      r.place(rowEl, 0, y, g.width, SessionsBarRowPx)
      r.tag(rowEl, "sb-row", $k)
      let chipHere = fit.chip and fit.chipRow == k
      let at = r.drawStrip(rowEl, p, vm, tabs, row, chipHere, fit.popup,
                           SessionsBarRowInsetPx, g.rowWidth, SessionsBarRowPx,
                           fit.activeWidth, menuFromActive)
      if at >= 0:
        chipRight = at
        chipTop = rowsRect.y + y
        chipBottom = chipTop + SessionsBarRowPx
      r.appendChild(band, rowEl)
    r.appendChild(frame, band)
  if (fit.chip or menuFromActive) and vm.overflowOpen.val and chipRight >= 0:
    r.drawMenuFor(frame, p, vm, tabs, fit.popup, chipRight, chipTop, chipBottom, up, g)

proc mountSessionsBarFrame*(r: GpuiRenderer; host: GpuiElement; fixture: string;
                            p: AhPalette; widthPx, heightPx: int): SessionsBarFrame =
  ## The frame `fixture` names (`sessionsBarStoryOf`) into `host`, `widthPx`
  ## × `heightPx`, drawn again whenever its sessions move (a tab activated,
  ## closed, or the `+N` menu opened). Call inside a reactive root. Raises
  ## `ValueError` for a fixture the frame stories do not name, and for one
  ## only a terminal draws.
  let story = sessionsBarStoryOf(fixture)
  if story.terminalOnly:
    raise newException(ValueError, "the sessions bar story " & fixture &
                       " is drawn only in a terminal")
  let vms = createSessionsBarStoryVMs(fixture)
  let vm = vms.sessions
  let inbox = vms.inbox
  r.styles(host, [("position", "relative"), ("display", "flex"),
                  ("width", $widthPx & "px"), ("height", $heightPx & "px"),
                  ("background", p.ground), ("overflow", "hidden")])
  r.tag(host, "surface", SessionsBarFrameSurface)
  if story.setting.placement == sbpPanel:
    # The docked list draws itself again when it moves (`mountSessionList`).
    r.drawFrame(host, story, vm, inbox, p, widthPx, heightPx)
  else:
    createRenderEffect proc() =
      r.drawFrame(host, story, vm, inbox, p, widthPx, heightPx)
  SessionsBarFrame(story: story, root: host, sessions: vm, inbox: inbox,
                   dispose: proc() = vm.dispose())
