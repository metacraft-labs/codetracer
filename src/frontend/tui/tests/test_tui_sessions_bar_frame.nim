## The Agent Harbor sessions bar's terminal frame
## (`tui/agent_harbor/ah_tui_sessions_bar_frame.nim`): each frame story at a
## laptop's (180×56 cells) and a wide window's (240×67) size, in both themes,
## mounted by the terminal story host (`ah_tui_stories`) and read off the
## nodes the frame draws and the cells under them.
##
## * **The bands**: the top bar and the status line are one row each; the
##   top rows lie above the top bar, from the screen's first row, and the
##   bottom rows below the status line, to its last; the empty body is what
##   is between the two bars.
## * **The rows**: at most two (each costs the body a screen row), each tab
##   whole inside its row's inset.
## * **The fit is what is drawn**: the tabs on the bar's line and on each
##   row, in order, are the shared fit's (`frameFitOf`) for the room the
##   frame gives the line and a row; no tab is drawn twice, and none is both
##   on the line and on a row (the bar never splits); the tabs not drawn are
##   the ones the chip holds.
## * **The active tab is always drawn**, at its full width, a late one among
##   forty included.
## * **The chip** ends the tabs it follows, inside its strip, on the line or
##   on the last row, and says how many tabs it holds; pressed, its menu
##   opens upward at the bottom (into the window) and downward at the top.
## * **The line** is where its setting puts it: in the top bar after the
##   omnibox, or in the status line after its own words. Under `panel`
##   neither bar draws a tab and the docked list is on the body's left.
## * **A short screen keeps one line**: below 30 rows `rows` behaves as
##   `popup`, and from 30 it wraps.
## * **The stories show what they are named for**: a few sessions fit the
##   line; forty reach the cap of two rows (the chip on the last), or keep
##   one line with the chip.
##
## No mocks: the frame stories' own viewmodels (the synthetic fixture set)
## drawn by the real views onto the real canvas.

import std/[sequtils, sets, strutils, unittest]

import ../agent_harbor/ah_tui_stories
import ../agent_harbor/ah_tui_session_views

const
  Sizes = [("laptop", 180, 56), ("wide", 240, 67)]
  Modes = [dmDark, dmLight]
  BarFixtures = ["bottom", "top", "bottom-rows", "top-rows", "bottom-popup",
                 "top-popup", "empty-inbox", "inbox-after-next",
                 "inbox-popover-bottom", "inbox-popover-top",
                 "inbox-keys-unavailable"]
    ## Every frame fixture whose bar draws tabs (all but `panel`).

proc mount(fixture: string; cols, rows: int; mode = dmDark): AhTuiMount =
  mountAgentHarborStoryTui(SessionsBarSurface, fixture, cols, rows, mode)

proc band(m: AhTuiMount; name: string): AhNode =
  for n in m.view.all("sb-band"):
    if n.attr("sb-band") == name: return n

proc tabIndexes(strip: AhNode): seq[int] =
  for t in strip.all("tab"): result.add parseInt(t.attr("sb-index"))

proc chipOf(strip: AhNode): AhNode =
  let chips = strip.all("overflow")
  if chips.len > 0: chips[0] else: nil

proc expectedFit(m: AhTuiMount): SessionsBarFit =
  ## The shared fit for the room this frame gives its line and a row.
  let story = m.sessionsBar
  let span = lineSpan(story.setting, m.cols)
  frameFitOf(m.sessions, story.setting.overflow, span.width,
             m.cols - 2 * SessionsBarRowInsetCells, m.rows)

proc checkFrame(m: AhTuiMount; label: string) =
  ## Every fact the module header lists, for one mounted frame.
  checkpoint label
  let story = m.sessionsBar
  let setting = story.setting
  let fit = m.expectedFit
  let g = sessionsBarFrameGeometry(setting, fit.rows.len, m.cols, m.rows)
  check m.view.attr("surface") == SessionsBarSurface
  check m.view.attr("sb-fixture") == story.fixture
  check m.view.attr("sb-placement") == $setting.placement
  check m.view.attr("sb-rows") == $fit.rows.len
  check m.view.attr("sb-popup") == $fit.popup.len
  # The bands.
  let top = m.band("top-bar")
  let status = m.band("status-line")
  let body = m.band("body")
  check top != nil and status != nil and body != nil
  check top.height == 1 and status.height == 1
  check top.row == g.topBar.row and status.row == g.statusLine.row
  check body.row == top.row + 1
  check body.row + body.height == status.row
  # Each extra row costs a screen row, and there are at most two.
  check fit.rows.len <= SessionsBarRowCapTerminal
  let topRows = m.band("top-rows")
  let bottomRows = m.band("bottom-rows")
  if fit.rows.len == 0:
    check topRows == nil and bottomRows == nil
    check top.row == 0 and status.row == m.rows - 1
  elif setting.placement == sbpTop:
    check bottomRows == nil and topRows != nil
    # The top rows from the screen's first row, ending above the top bar.
    check topRows.row == 0
    check topRows.height == fit.rows.len
    check topRows.row + topRows.height == top.row
    check status.row == m.rows - 1
  else:
    check topRows == nil and bottomRows != nil
    # The bottom rows from below the status line to the screen's last row.
    check bottomRows.row == status.row + 1
    check bottomRows.height == fit.rows.len
    check bottomRows.row + bottomRows.height == m.rows
    check top.row == 0
  # The line, where the setting puts it.
  let lines = m.view.all("sb-line")
  check lines.len == 1
  if lines.len != 1: return
  let line = lines[0]
  check line.row == (if setting.placement == sbpTop: top.row else: status.row)
  check line.col == g.line.col and line.width == g.line.width
  if setting.placement == sbpTop:
    let omni = top.all("sb-top")
    var omniEnd = 0
    for n in omni:
      if n.attr("sb-top") == "omnibox": omniEnd = n.col + n.width
    check omniEnd > 0 and line.col > omniEnd
  else:
    let words = status.all("status-words")
    check words.len == 1 and line.col >= words[0].col + words[0].width + StatusWordGap
  check line.col + line.width <= m.cols - 1
  # The fit is what is drawn: the line's tabs, each row's, in order.
  check line.tabIndexes == fit.inline
  let rowsBand = if setting.placement == sbpTop: topRows else: bottomRows
  var drawnRows: seq[seq[int]]
  if rowsBand != nil:
    let rowEls = rowsBand.all("sb-row")
    check rowEls.len == fit.rows.len
    for k, r in rowEls:
      check r.row == rowsBand.row + k
      drawnRows.add r.tabIndexes
      for t in r.all("tab"):
        check t.row == r.row
        check t.col >= SessionsBarRowInsetCells
        check t.col + t.width <= m.cols - SessionsBarRowInsetCells
  check drawnRows == fit.rows
  # No split: the tabs are on the line or on the rows, never on both.
  check fit.inline.len == 0 or fit.rows.len == 0
  var drawn: HashSet[int]
  var count = 0
  for i in fit.inline:
    drawn.incl i
    inc count
  for r in fit.rows:
    for i in r:
      drawn.incl i
      inc count
  check count == drawn.len
  for i in fit.popup: check i notin drawn
  check drawn.len + fit.popup.len == m.sessions.tabs.len
  # The active tab is always drawn, at its full width.
  let active = m.sessions.activeIndex
  check active in drawn
  for t in m.view.all("tab"):
    if parseInt(t.attr("sb-index")) == active:
      check t.attr("active") == "true"
      check t.width == ActiveTabCells
  # Every tab on the line is inside it, each after the one before it.
  var prevEnd = line.col
  for t in line.all("tab"):
    check t.row == line.row
    check t.col >= prevEnd
    prevEnd = t.col + t.width + SessionsBarGapCells
  check prevEnd - SessionsBarGapCells <= line.col + line.width
  # The chip ends the tabs it follows, inside its strip, and says how many
  # it holds.
  let lineChip = line.chipOf
  if not fit.chip:
    check lineChip == nil
    check m.view.all("overflow").len == 0
  elif fit.chipRow < 0:
    check lineChip != nil
    if lineChip != nil:
      check lineChip.attr("overflow") == $fit.popup.len
      check lineChip.col >= prevEnd
      check lineChip.col + lineChip.width <= line.col + line.width
  else:
    check lineChip == nil
    check fit.chipRow == fit.rows.len - 1
    let rowEls = rowsBand.all("sb-row")
    let last = rowEls[^1]
    let c = last.chipOf
    check c != nil
    if c != nil:
      check c.attr("overflow") == $fit.popup.len
      var rowEnd = 0
      for t in last.all("tab"): rowEnd = max(rowEnd, t.col + t.width)
      check c.col > rowEnd
      check c.col + c.width <= m.cols - SessionsBarRowInsetCells

suite "the sessions bar's terminal frame":
  test "the story host draws it at a laptop's and a wide window's size":
    check SessionsBarSurface in TuiAgentHarborSurfaces
    check sizesOf(SessionsBarSurface) == @[("laptop", 180, 56), ("wide", 240, 67)]

  test "every frame story at a laptop's and a wide window's size":
    for (name, cols, rows) in Sizes:
      for mode in Modes:
        for fixture in BarFixtures:
          let m = mount(fixture, cols, rows, mode)
          m.checkFrame(fixture & " @ " & name & "/" & $mode)
          let fit = m.expectedFit
          # What each story is named for.
          case fixture
          of "bottom", "top", "empty-inbox", "inbox-after-next",
             "inbox-popover-bottom", "inbox-popover-top", "inbox-keys-unavailable":
            check fit.mode == sfInline and not fit.chip
            check fit.inline.len == m.sessions.tabs.len
          of "bottom-rows", "top-rows":
            # Forty sessions reach the cap; the last row ends in the chip.
            check fit.mode == sfRows
            check fit.rows.len == SessionsBarRowCapTerminal
            check fit.chip and fit.chipRow == fit.rows.len - 1
          of "bottom-popup", "top-popup":
            check fit.mode == sfInline and fit.chip and fit.rows.len == 0
          else: discard
          m.dispose()

  test "panel: neither bar draws a tab, the docked list is on the body's left":
    for (name, cols, rows) in Sizes:
      for mode in Modes:
        let m = mount("panel", cols, rows, mode)
        checkpoint name
        check m.view.attr("sb-placement") == "panel"
        check m.view.all("sb-line").len == 0
        check m.canvas.root.all("tab").len == 0
        let docks = m.view.all("sb-dock")
        check docks.len == 1
        let body = m.band("body")
        if docks.len == 1:
          check docks[0].col == 0 and docks[0].row == body.row
          check docks[0].width == SessionsBarDockCells
          check docks[0].height == body.height
        # The frame is the view's root; the list is drawn inside its body.
        check m.canvas.root.first("surface") == m.view
        var rowsDrawn = 0
        for n in m.canvas.root.all("row"):
          check n.col < SessionsBarDockCells
          inc rowsDrawn
        check rowsDrawn > 0
        m.dispose()

  test "each band and the omnibox field is on a ground of its own, in both themes":
    # The terminal tells areas apart by their ground, never by a box: the
    # top bar and the status line (with the rows beyond each) are on one
    # ground, the empty body on another, and the omnibox field on a third
    # that is neither the bar's nor that of what lies under it (the body,
    # or the docked list's head under `panel`).
    for (name, cols, rows) in Sizes:
      for mode in Modes:
        for fixture in @BarFixtures & @["panel"]:
          let m = mount(fixture, cols, rows, mode)
          checkpoint fixture & " @ " & name & "/" & $mode
          let c = m.canvas
          let top = m.band("top-bar")
          let status = m.band("status-line")
          let body = m.band("body")
          let last = m.cols - 1
          let barGround = c.bgAt(top.row, 0)
          check c.bgAt(status.row, last) == barGround
          check c.bgAt(body.row, last) != barGround
          check c.bgAt(body.row + body.height - 1, last) != barGround
          for k in ["top-rows", "bottom-rows"]:
            let b = m.band(k)
            if b != nil:
              for r in b.row ..< b.row + b.height:
                check c.bgAt(r, 0) == barGround and c.bgAt(r, last) == barGround
          let fields = m.view.all("sb-top").filterIt(it.attr("sb-top") == "omnibox")
          check fields.len == 1
          if fields.len == 1:
            let f = fields[0]
            let fieldGround = c.bgAt(f.row, f.col)
            check fieldGround != barGround
            for col in f.col ..< f.col + f.width:
              check c.bgAt(f.row, col) == fieldGround
              check c.bgAt(f.row + 1, col) != fieldGround
          m.dispose()

  test "below 30 screen rows the bar keeps one line; from 30 it wraps":
    for fixture in ["bottom-rows", "top-rows"]:
      let short = mount(fixture, 180, SessionsBarRowsMinScreenRows - 1)
      short.checkFrame(fixture & " @ 29 rows")
      let shortFit = short.expectedFit
      check shortFit.mode == sfInline
      check shortFit.rows.len == 0
      check shortFit.chip and shortFit.chipRow == -1
      check short.view.attr("sb-rows") == "0"
      check short.view.all("sb-row").len == 0
      short.dispose()
      let tall = mount(fixture, 180, SessionsBarRowsMinScreenRows)
      tall.checkFrame(fixture & " @ 30 rows")
      check tall.expectedFit.mode == sfRows
      check tall.view.all("sb-row").len == SessionsBarRowCapTerminal
      tall.dispose()

  test "the +N menu opens into the window: upward at the bottom, downward at the top":
    for (fixture, dir) in [("bottom-popup", "up"), ("top-popup", "down"),
                           ("bottom-rows", "up"), ("top-rows", "down")]:
      let m = mount(fixture, 180, 56)
      checkpoint fixture
      let chips = m.view.all("overflow")
      check chips.len == 1
      if chips.len != 1:
        m.dispose()
        continue
      let chip = chips[0]
      check m.canvas.press(chip.row, chip.col)
      m.draw()
      let menus = m.view.all("sb-menu")
      check menus.len == 1
      if menus.len == 1:
        let menu = menus[0]
        check menu.attr("sb-menu") == dir
        if dir == "up": check menu.row + menu.height == chip.row
        else: check menu.row == chip.row + 1
        check menu.col + menu.width <= m.cols
        check menu.all("menu-item").len > 0
      m.dispose()

  test "a tab activated is drawn, and the frame is laid out again":
    let m = mount("bottom-popup", 180, 56)
    let before = m.sessions.activeIndex
    let line = m.view.all("sb-line")[0]
    var other: AhNode
    for t in line.all("tab"):
      if t.attr("active") == "false": other = t
    check other != nil
    check m.canvas.press(other.row, other.col + 1)
    m.draw()
    check m.sessions.activeIndex != before
    check m.sessions.activeIndex == parseInt(other.attr("sb-index"))
    m.checkFrame("after the press")
    m.dispose()

  test "a fixture the frame stories do not name is refused":
    expect ValueError:
      discard mount("sideways", 180, 56)

  test "the active tab gives way to a line too narrow for it and the chip":
    # The top line of `top-popup` narrows with the screen; at every width the
    # active tab is drawn at the cells the fit counted, nothing ends past the
    # line, the chip is drawn exactly when the fit keeps it, and when the
    # chip gave way the active tab opens the `+N` menu. All three regimes
    # (whole, shrunk with the chip, alone) are drawn somewhere.
    var seen: set[SessionsBarActiveRegime]
    for cols in countup(40, 240, 2):
      checkpoint "top-popup @ " & $cols & "x56"
      let m = mount("top-popup", cols, 56)
      let fit = m.expectedFit
      seen.incl fit.activeRegime
      check m.view.attr("sb-active-regime") == $fit.activeRegime
      check m.view.attr("sb-active-width") == $fit.activeWidth
      let line = m.view.first("sb-line")
      check line != nil
      if line != nil:
        for t in line.all("tab"):
          check t.col + t.width <= line.col + line.width
          if t.attr("active") == "true":
            check t.width == fit.activeWidth
            check (t.attr("sb-opens-menu") == "true") == fit.popupFromActive
        # The line draws the chip when the fit keeps it there; below the
        # floor the tabs, and their chip, are on a row (rule 7).
        let chip = line.chipOf
        check (chip != nil) == (fit.chip and fit.chipRow < 0)
        if chip != nil: check chip.col + chip.width <= line.col + line.width
      m.dispose()
    checkpoint "regimes drawn: " & $seen
    check seen == {sarDrawn, sarShrunk, sarAlone}
