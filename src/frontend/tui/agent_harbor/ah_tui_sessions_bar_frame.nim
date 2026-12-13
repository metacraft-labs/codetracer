## tui/agent_harbor/ah_tui_sessions_bar_frame.nim — the Agent Harbor sessions
## bar in a terminal window frame: a whole screen with an empty body, its top
## bar and its status line, with the session tabs where the `sessionsBar:`
## setting puts them (`stories/agent_harbor_sessions_bar_stories.nim`, the
## frame stories' data, shared with the web and GPUI).
##
## The frame, from the screen's first row, each part a whole number of rows:
##
## - **the top rows band**: under `top`, when the tabs wrap, the extra rows,
##   one screen row each, above the top bar (the top bar moves down by the
##   band);
## - **the top bar**, one row on the window's ground: the menu button, the
##   debugger's controls (their `unicode` marks, as the terminal's own top
##   bar draws them, `app/views/top_bar`), and the omnibox's field at the
##   width that top bar gives it. Under `top` the bar's line is the rest of
##   the row after the omnibox. A terminal has no window buttons, so the line
##   runs to a cell before the screen's edge;
## - **the body**, empty, on the canvas's ground; under `panel`, the docked
##   session list on its left (`drawSessionList`, `tsmDocked`), and no tabs
##   in either bar;
## - **the status line**, one row on the window's ground: its own words
##   first (the language and the encoding, a cell in). Under `bottom` the
##   bar's line takes what the words leave (`sessions_bar_fit.statusBarBarArea`);
## - **the bottom rows band**: under `bottom`, when the tabs wrap, the extra
##   rows below the status line (the status line moves up by the band).
##
## Each extra row costs the body a screen row, so a terminal wraps onto at
## most two (`rowCapOf(terminal = true)`), and on a screen of fewer than 30
## rows not at all: there `rows` behaves as `popup` (`rowsAllowedOf`).
##
## Which tab goes where is the shared fit's (`sessions_bar_fit.fitSessionsBar`),
## so the web, GPUI and the terminal agree tab for tab: every tab on the
## bar's line, or all of them on the rows and never split between the two,
## the `+N` chip after the tabs it follows, and the active tab always drawn.
## The fit is given each tab at the cells it is drawn with (`frameFitOf`):
## on the line a tab's narrowest (`TabMinCells`), the strip's rule letting
## the others shrink to it; on a row the wrapped width (`WrapTabCells`); and
## the active tab, which never shrinks, at its own width on both
## (`ActiveTabCells`). The chip's room is the widest `+N` the frame's
## sessions can make, so the chip drawn always fits where the fit put it.
## A tab is the session strip's own (`ah_tui_session_views.drawTab`).
##
## Facts: the story's fixture, setting and the fit's decision on the root
## (`sb-fixture`, `sb-placement`, `sb-overflow`, `sb-mode`, `sb-tabs`,
## `sb-rows`, `sb-popup`, `sb-active`); `sb-band` on each band (`top-rows`,
## `top-bar`, `body`, `status-line`, `bottom-rows`); `sb-line` on the bar's
## line, `sb-row` on each extra row, `sb-index` on each tab, `overflow` (the
## number it holds) on the chip, `sb-menu` (`up` or `down`) on the open
## chip's menu, `sb-dock` on the docked list.

import isonim/core/signals

import ../../stories/agent_harbor_sessions_bar_stories
from ../../stories/agent_harbor_gaze_stories import GazeStoryStatusItemsTui
from ../../viewmodel/views/agent_harbor_words import hiddenSessions
from ../../viewmodel/viewmodels/transport_icons import TransportControls, imUnicode,
  glyphFor
import ../../viewmodel/viewmodels/sessions_bar_fit
from ../app/views/top_bar import omnibarDesktopCells, controlCells, MenuButtonGlyph,
  TopBarPlaceholder
from ../app/views/glyph_table import canonical, grOmnibar
import ./ah_tui_canvas
import ./ah_tui_session_views

export agent_harbor_sessions_bar_stories, sessions_bar_fit

const
  SessionsBarFrameSurface* = SessionsBarSurface
  SessionsBarGapCells* = 1
    ## Between two neighbours on the bar's line or a row, as in the strip.
  SessionsBarRowInsetCells* = 1
    ## Each extra row's inset at either end.
  SessionsBarDockCells* = 288 div CellPx
    ## The docked session list's width under `panel` (`.ah-sb-dock`, 18rem).
  MenuButtonCells = 3
    ## The menu button: its glyph with a cell either side.
  LineEndInsetCells = 1
    ## The cell the bar's line keeps clear before the screen's edge.
  ActiveTabFloorCells* = 12
    ## The narrowest the active tab is cut to while the `+N` chip stays
    ## beside it, where the line is too narrow for both (the shared fit's
    ## `activeFloor`): a lone Agent Harbor tab in a terminal is cut to its
    ## room, never below 12 cells.

type
  FrameBox* = object
    ## A part of the frame, in cells.
    row*, col*, width*, height*: int

  SessionsBarFrameGeometry* = object
    ## Where the frame's bands are, in screen rows and columns.
    width*, height*: int
    topRows*: FrameBox
      ## The extra rows above the top bar (no rows unless the bar is at the
      ## top and its tabs are on rows).
    topBar*: FrameBox
    body*: FrameBox
    statusLine*: FrameBox
    bottomRows*: FrameBox
      ## The extra rows below the status line (no rows unless the bar is at
      ## the bottom and its tabs are on rows).
    line*: FrameBox
      ## The bar's line, in the top bar or the status line (empty under
      ## `panel`). Its width is the room the fit is given.
    rowWidth*: int
      ## The room of one extra row: the screen less the row's inset at
      ## either end.

proc controlsEnd(): int =
  ## The column after the menu button and the debugger's controls.
  result = MenuButtonCells
  for i in 0 ..< TransportControls.len: result += controlCells(imUnicode, i)

proc omniboxSpan*(width: int): tuple[col, width: int] =
  ## The omnibox's field in a top bar `width` cells wide: a cell after the
  ## controls, at the width the terminal's top bar gives it, never past the
  ## screen's edge.
  let col = controlsEnd() + 1
  (col, max(0, min(omnibarDesktopCells(width), width - col - LineEndInsetCells)))

proc statusWordsEnd*(): int =
  ## The column after the status line's own words, a cell in from its start.
  1 + widthOf(GazeStoryStatusItemsTui)

proc lineSpan*(setting: SessionsBarSetting; width: int): tuple[col, width: int] =
  ## Where the bar's line runs along its bar: at the top from a cell after
  ## the omnibox, at the bottom from `StatusWordGap` cells after the status
  ## line's words (the room `statusBarBarArea` leaves); a cell before the
  ## screen's edge either way.
  case setting.placement
  of sbpTop:
    let omni = omniboxSpan(width)
    let col = omni.col + omni.width + SessionsBarGapCells
    (col, max(0, width - LineEndInsetCells - col))
  of sbpBottom:
    let col = statusWordsEnd() + StatusWordGap
    (col, statusBarBarArea(width - LineEndInsetCells, col, 0, 0, 0, 0))
  of sbpPanel: (0, 0)

proc chipReserveCells*(sessions: int): int =
  ## The room the fit keeps for the `+N` chip: the widest chip `sessions`
  ## tabs can make (every one hidden, behind a mark), so the chip drawn is
  ## never wider than its room whatever it holds.
  chipWidth(sessions, marked = true)

proc frameFitOf*(vm: SessionTabStripVM; overflow: SessionsBarOverflow;
                 area, rowWidth, screenRows: int): SessionsBarFit =
  ## Where the frame's tabs go, for `area` cells on the bar's line and
  ## `rowWidth` on a row, on a screen `screenRows` rows tall. Each tab is
  ## given the cells it is drawn with: `TabMinCells` on the line (the strip
  ## shrinks a tab to it) and `WrapTabCells` on a row; the active tab, which
  ## never shrinks, `ActiveTabCells` on both.
  let tabs = vm.tabs
  let active = vm.activeIndex
  var mins, wraps: seq[int]
  for i in 0 ..< tabs.len:
    mins.add(if i == active: ActiveTabCells else: TabMinCells)
    wraps.add(if i == active: ActiveTabCells else: WrapTabCells)
  fitSessionsBar(SessionsBarFitInput(
    area: area, rowWidth: rowWidth, groupWidth: 0,
    chipWidth: chipReserveCells(tabs.len), gap: SessionsBarGapCells,
    tabMins: mins, tabWraps: wraps, activeIndex: active, overflow: overflow,
    rowCap: rowCapOf(terminal = true),
    rowsAllowed: rowsAllowedOf(terminal = true, screenRows = screenRows),
    activeFloor: ActiveTabFloorCells))

proc sessionsBarFrameGeometry*(setting: SessionsBarSetting; rows, width,
                               height: int): SessionsBarFrameGeometry =
  ## The bands of a `width` × `height` frame whose bar has `rows` extra rows.
  ## The rows band lies beyond its bar, so the top bar moves down by the top
  ## rows and the status line up by the bottom rows; the body keeps what is
  ## between the two bars.
  result.width = width
  result.height = height
  let n = max(0, rows)
  let topH = if setting.placement == sbpTop: n else: 0
  let bottomH = if setting.placement == sbpBottom: n else: 0
  result.topRows = FrameBox(row: 0, col: 0, width: width, height: topH)
  result.topBar = FrameBox(row: topH, col: 0, width: width, height: 1)
  result.bottomRows = FrameBox(row: height - bottomH, col: 0, width: width,
                               height: bottomH)
  result.statusLine = FrameBox(row: height - bottomH - 1, col: 0, width: width,
                               height: 1)
  let bodyRow = result.topBar.row + 1
  result.body = FrameBox(row: bodyRow, col: 0, width: width,
                         height: max(0, result.statusLine.row - bodyRow))
  result.rowWidth = max(0, width - 2 * SessionsBarRowInsetCells)
  let (col, w) = lineSpan(setting, width)
  case setting.placement
  of sbpTop: result.line = FrameBox(row: result.topBar.row, col: col, width: w, height: 1)
  of sbpBottom:
    result.line = FrameBox(row: result.statusLine.row, col: col, width: w, height: 1)
  of sbpPanel: discard

# ---------------------------------------------------------------------------
# Drawing
# ---------------------------------------------------------------------------

proc barGroundOf(c: AhCanvas): string =
  ## The ground of both bars and the rows beyond them: the window's (the
  ## caption bar's), unless that is the empty body's canvas ground, as in
  ## Dark; then the status line's ground of a story's window
  ## (`statusLineInks`), so the bars are told apart from the body by their
  ## ground, as the terminal tells every two areas apart.
  let canvas = tokenHexOf(dtColorsUiSurfaceBaseCanvas, c.p.mode)
  if c.tone.frame != canvas: c.tone.frame else: statusLineInks(c).ground

proc fieldGroundOf(c: AhCanvas; bar: string; below: seq[string]): string =
  ## The omnibox field's ground: the section head's, as the composer's
  ## caption bar gives its field, or the next surface step that is neither
  ## the bar's ground nor a ground under the field (`below`: the body's, and
  ## the docked list's head under `panel`).
  result = c.tone.head
  for cand in [c.tone.head, c.p.hover, c.p.tertiary, c.p.panel, c.p.menu]:
    if cand != bar and cand notin below:
      return cand

proc drawTopBar(c: var AhCanvas; parent: AhNode; g: SessionsBarFrameGeometry;
                bar: string; below: seq[string]): AhNode =
  ## The top bar on its row: the menu button, the debugger's controls and the
  ## omnibox's field with its placeholder, on the bars' ground (`bar`; the
  ## caller declares the bar's area with the rows beyond it). `below` holds
  ## the grounds under the field.
  let row = g.topBar.row
  c.fill(row, 0, g.width, 1, bar)
  result = c.node(parent, row, 0, g.width, 1, [("sb-band", "top-bar")])
  discard c.put(row, 1, MenuButtonGlyph, c.p.textLabel)
  discard c.node(result, row, 0, MenuButtonCells, 1, [("sb-top", "menu")])
  var at = MenuButtonCells
  for i in 0 ..< TransportControls.len:
    let w = controlCells(imUnicode, i)
    discard c.put(row, at + 1, TransportControls[i].glyphFor(imUnicode), c.p.textLabel)
    discard c.node(result, row, at, w, 1, [("sb-top", "control"),
                                          ("control", TransportControls[i].id)])
    at += w
  let omni = omniboxSpan(g.width)
  if omni.width <= 0: return
  # The field is an area of its own, a step off the bar's ground and the
  # ground under it, as the omnibox's field in the composer's caption bar.
  c.area("field", row, omni.col, omni.width, 1, c.fieldGroundOf(bar, below))
  let field = canonical(grOmnibar) & " " & TopBarPlaceholder
  discard c.text(result, row, omni.col + 1, max(1, omni.width - 2), field,
                 c.p.textCaption)
  discard c.node(result, row, omni.col, omni.width, 1, [("sb-top", "omnibox")])

proc drawStatusLine(c: var AhCanvas; parent: AhNode; g: SessionsBarFrameGeometry;
                    bar: string): AhNode =
  ## The status line on its row, on the bars' ground (`bar`): its words a
  ## cell in.
  let row = g.statusLine.row
  c.fill(row, 0, g.width, 1, bar)
  result = c.node(parent, row, 0, g.width, 1, [("sb-band", "status-line")])
  discard c.text(result, row, 1, max(1, statusWordsEnd() - 1), GazeStoryStatusItemsTui,
                 c.p.textCaption, fact = "status-words")

proc drawStrip(c: var AhCanvas; strip: AhNode; vm: SessionTabStripVM;
               tabs: seq[SessionItem]; indexes: seq[int]; wrapped, chip: bool;
               popup: seq[int]; row, col, width: int; activeCells: int;
               menuFromActive: bool): tuple[chipCol, chipEnd: int] =
  ## The tabs `indexes` along `row` from `col`, then the chip when `chip`;
  ## answers where what the `+N` menu hangs from starts and ends: the chip,
  ## or the active tab when `menuFromActive` (the chip gave way to it); -1
  ## for neither. On the line the tabs take the strip's widths (`fitCells`:
  ## each between its narrowest and its content, the active one fixed at
  ## `activeCells`, the cells the fit drew it at) in what the chip leaves; on
  ## a row their wrapped width, which the fit packed the row with.
  let closable = tabs.len > 1
  var attentions: seq[SessionAttention]
  for i in popup: attentions.add tabs[i].attention
  let hidden = hiddenSessions(attentions)
  let chipRoom = if chip: chipWidth(hidden) + SessionsBarGapCells else: 0
  var widths: seq[int]
  if indexes.len == 1 and tabs[indexes[0]].active:
    # The active tab alone: at the fit's width, which may be below the
    # narrowest another tab is drawn at (it gave way to its line).
    widths = @[activeCells]
  elif wrapped:
    for i in indexes: widths.add tabCells(tabs[i], closable, wrapped = true)
  else:
    var bases: seq[int]
    var fixed: seq[bool]
    for i in indexes:
      bases.add tabCells(tabs[i], closable)
      fixed.add tabs[i].active
    widths = fitCells(bases, width - chipRoom, TabMinCells, SessionsBarGapCells, fixed)
  var at = col
  result = (-1, -1)
  for k, i in indexes:
    let opens = menuFromActive and tabs[i].active
    let t = c.drawTab(strip, vm, tabs[i], closable, row, at, widths[k], opensMenu = opens)
    t.tag("sb-index", $i)
    if opens:
      t.tag("sb-opens-menu", "true")
      result = (at, at + widths[k])
    at += widths[k] + SessionsBarGapCells
  if chip:
    let target = vm
    let w = c.drawOverflowChip(strip, row, at, hidden, vm.overflowOpen.val,
                               proc() = target.toggleOverflow())
    result = (at, at + w)

proc drawMenuFor(c: var AhCanvas; parent: AhNode; vm: SessionTabStripVM;
                 tabs: seq[SessionItem]; popup: seq[int]; chipRow, chipEnd: int;
                 up: bool; g: SessionsBarFrameGeometry) =
  ## The `+N` menu, open: hung from the chip's last cell, below its row, or,
  ## at the bottom, above it (into the window). It keeps a row of its own
  ## ground above and below its items, as the strip's menu does; the items
  ## past the room it has are cut, as the web's menu scrolls them.
  var column = 0
  for i in popup: column = max(column, widthOf(tabs[i].originShort))
  var widest = MenuMinCells
  for i in popup:
    widest = max(widest, 3 + widthOf(tabs[i].title) + MenuOriginGap + column + MenuInset)
  let menuW = min(widest, g.width - 1)
  let room = if up: chipRow else: g.height - chipRow - 1
  let menuH = min(popup.len + 2, room)
  if menuH < 3: return
  let top = if up: chipRow - menuH else: chipRow + 1
  let menuCol = hangMenuCol(chipEnd, menuW, g.width)
  let menu = c.drawMenu(parent, top, menuCol, menuW, menuH, "overflow")
  menu.tag("sb-menu", if up: "up" else: "down")
  for k, i in popup:
    if k >= menuH - 2: break
    let id = tabs[i].id
    let target = vm
    var trailing: seq[(string, string)]
    if tabs[i].originShort.len > 0: trailing.add (tabs[i].originShort, c.p.textCaption)
    discard c.drawMenuItem(menu, top + 1 + k, menuCol, menuW,
                           tabs[i].pie, tabs[i].title, id,
                           tabs[i].active, trailing, proc() = discard target.activate(id),
                           trailColumn = column)

proc drawSessionsBarFrame*(c: var AhCanvas; story: SessionsBarStory;
                           vm: SessionTabStripVM; row, col, width, height: int) =
  ## The whole frame of `story` into the `width` × `height` cells at
  ## (`row`, `col`), over the fit for the room its bars leave the line and
  ## the rows. A story's frame is the whole screen (`row` and `col` 0).
  let setting = story.setting
  let tabs = vm.tabs
  let span = lineSpan(setting, width)
  let ready = vm.state.val == asReady and setting.placement != sbpPanel
  let rowWidth = max(0, width - 2 * SessionsBarRowInsetCells)
  let fit = if ready: frameFitOf(vm, setting.overflow, span.width, rowWidth, height)
            else: SessionsBarFit(chipRow: -1)
  let g = sessionsBarFrameGeometry(setting, fit.rows.len, width, height)
  let host = c.node(nil, row, col, width, height,
                    [("surface", SessionsBarFrameSurface), ("sb-fixture", story.fixture),
                     ("sb-placement", $setting.placement),
                     ("sb-overflow", $setting.overflow),
                     ("sb-mode", if ready: $fit.mode else: "none"),
                     ("sb-tabs", $tabs.len), ("sb-rows", $fit.rows.len),
                     ("sb-popup", $fit.popup.len), ("sb-active", $vm.activeIndex),
                     ("sb-active-width", $fit.activeWidth),
                     ("sb-active-regime", $fit.activeRegime)])
  # The body, empty, on the canvas's ground (the gaze story's empty window).
  c.area("window", g.body.row, 0, width, g.body.height,
         tokenHexOf(dtColorsUiSurfaceBaseCanvas, c.p.mode))
  let body = c.node(host, g.body.row, 0, width, g.body.height, [("sb-band", "body")])
  # Each bar with the rows beyond it is one area on the bars' ground.
  let bar = c.barGroundOf
  c.area("top-bar", g.topRows.row, 0, width, g.topRows.height + 1, bar)
  c.area("status-line", g.statusLine.row, 0, width, g.bottomRows.height + 1, bar)
  let canvasGround = tokenHexOf(dtColorsUiSurfaceBaseCanvas, c.p.mode)
  let below = if setting.placement == sbpPanel: @[canvasGround, c.tone.head]
              else: @[canvasGround]
  let topBar = c.drawTopBar(host, g, bar, below)
  let status = c.drawStatusLine(host, g, bar)
  if setting.placement == sbpPanel:
    # The sessions as the docked list on the body's left; neither bar draws
    # tabs.
    let dockW = min(width, SessionsBarDockCells)
    discard c.node(body, g.body.row, 0, dockW, g.body.height, [("sb-dock", "true")])
    c.drawSessionList(vm, g.body.row, 0, dockW, g.body.height)
    if c.p.mode == dmLight and dockW < width:
      # Where the web draws the dock's right border, Light fills the column
      # with the border's own colour (border/primary, #a8a49c), as the
      # changes inbox's gap does: since D-44 Light's surface greys are all
      # on the list's edge (its panel, head band, group headers and
      # selected row) or the empty window's canvas beside it.
      c.area("dock-gap", g.body.row, dockW, 1, g.body.height,
             tokenHexOf(dtColorsUiBorderPrimary, c.p.mode))
    return
  if not ready: return
  let up = setting.placement == sbpBottom
  # The line, in its bar.
  let line = c.node(if setting.placement == sbpTop: topBar else: status,
                    g.line.row, g.line.col, g.line.width, 1,
                    [("sb-line", $setting.placement)])
  let chipOnLine = fit.chip and fit.chipRow < 0
  let menuFromActive = fit.popupFromActive and fit.popup.len > 0
  var chip = c.drawStrip(line, vm, tabs, fit.inline, false, chipOnLine,
                         fit.popup, g.line.row, g.line.col, g.line.width,
                         fit.activeWidth, menuFromActive)
  var chipRow = if chip.chipCol >= 0: g.line.row else: -1
  # The rows band, beyond its bar, on the bar's ground.
  if fit.rows.len > 0:
    let band = if setting.placement == sbpTop: g.topRows else: g.bottomRows
    c.fill(band.row, 0, width, band.height, bar)
    let bandNode = c.node(host, band.row, 0, width, band.height,
                          [("sb-band", if setting.placement == sbpTop: "top-rows"
                                       else: "bottom-rows")])
    for k, r in fit.rows:
      let rowNode = c.node(bandNode, band.row + k, 0, width, 1, [("sb-row", $k)])
      let chipHere = fit.chip and fit.chipRow == k
      let at = c.drawStrip(rowNode, vm, tabs, r, true, chipHere, fit.popup,
                           band.row + k, SessionsBarRowInsetCells, g.rowWidth,
                           fit.activeWidth, menuFromActive)
      if at.chipCol >= 0:
        chip = at
        chipRow = band.row + k
  if (fit.chip or menuFromActive) and vm.overflowOpen.val and chipRow >= 0:
    c.drawMenuFor(host, vm, tabs, fit.popup, chipRow, chip.chipEnd, up, g)

proc createSessionsBarFrame*(fixture: string): tuple[story: SessionsBarStory;
                                                     sessions: SessionTabStripVM] =
  ## The story `fixture` names and its sessions' viewmodel, for a terminal
  ## to draw with `drawSessionsBarFrame`. Raises `ValueError` for a fixture
  ## the frame stories do not name. The caller disposes the viewmodel.
  let story = sessionsBarStoryOf(fixture)
  (story, createSessionsBarStoryVMs(fixture).sessions)
