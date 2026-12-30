## Where the sessions bar draws each tab (`sessions_bar_fit`): on its line,
## on extra rows up to a cap, or behind its `+N` chip; the inbox group's
## place on the line; and the room the status line leaves the bar.
##
## The fit model is pure, so each case gives it the widths a host measures
## and reads its answer; no test doubles are used. The widths are round
## numbers in the web's pixels (tabs 160 px at their narrowest and 200 px on
## a row, a 4 px gap, a 40 px chip, a 120 px inbox group) and in terminal
## cells (tabs 20 cells, a 1-cell gap, a 4-cell chip), and every expected
## index is worked out by hand from them in the comments.

import std/[algorithm, sequtils, unittest]
import ../../../../common/view_vocabulary/sessions_bar_fit

const
  Gap = 4
  Chip = 40
  Group = 120
  TabMin = 160
  TabWrap = 200

proc windowInput(tabs, area: int; overflow = sboRows; active = 0;
                 group = Group; rowWidth = 1440): SessionsBarFitInput =
  SessionsBarFitInput(area: area, rowWidth: rowWidth, groupWidth: group,
                      chipWidth: Chip, gap: Gap,
                      tabMins: repeat(TabMin, tabs), tabWraps: repeat(TabWrap, tabs),
                      activeIndex: active, overflow: overflow,
                      rowCap: rowCapOf(terminal = false),
                      rowsAllowed: rowsAllowedOf(terminal = false, 0))

proc terminalInput(tabs, area, screenRows: int; overflow = sboRows;
                   active = 0): SessionsBarFitInput =
  SessionsBarFitInput(area: area, rowWidth: 180, groupWidth: 12,
                      chipWidth: 4, gap: 1,
                      tabMins: repeat(16, tabs), tabWraps: repeat(20, tabs),
                      activeIndex: active, overflow: overflow,
                      rowCap: rowCapOf(terminal = true),
                      rowsAllowed: rowsAllowedOf(terminal = true, screenRows))

proc everyTab(fit: SessionsBarFit): seq[int] =
  ## Every tab the fit places anywhere, sorted, each as often as placed.
  result = fit.inline & fit.popup
  for row in fit.rows: result.add row
  result.sort

proc tabSlot(i: int): SessionsBarSlot = SessionsBarSlot(kind: sskTab, index: i)
const ChipSlot = SessionsBarSlot(kind: sskChip, index: -1)
const GroupSlot = SessionsBarSlot(kind: sskGroup, index: -1)

suite "the sessions bar's fit":
  test "everything fits: every tab on the line, then the group":
    # 4 tabs at 160 with 3 gaps take 652; the line has 1000 less the group
    # and its gap (124): 876.
    let fit = fitSessionsBar(windowInput(4, 1000))
    check fit.mode == sfInline
    check fit.inline == @[0, 1, 2, 3]
    check fit.rows.len == 0
    check fit.popup.len == 0
    check not fit.chip
    check fit.groupInline
    check fit.inlineOrder == @[tabSlot(0), tabSlot(1), tabSlot(2), tabSlot(3), GroupSlot]

  test "the group's width is taken before the tabs are fitted":
    # 5 tabs take 816: they fit 900 alone, but not 900 less the group's 124.
    let alone = fitSessionsBar(windowInput(5, 900, group = 0))
    check alone.mode == sfInline
    check alone.inline.len == 5
    let withGroup = fitSessionsBar(windowInput(5, 900))
    check withGroup.mode == sfRows
    check withGroup.groupInline
    # Exactly at the edge: 816 + 124 = 940 fits.
    check fitSessionsBar(windowInput(5, 940)).mode == sfInline
    check fitSessionsBar(windowInput(5, 939)).mode == sfRows

  test "rows: every tab leaves the line together; the group stays on it":
    # 10 tabs (1636) do not fit 876; on 1440-wide rows 7 tabs at 200 take
    # 1424, so the rows are 0..6 and 7..9.
    let fit = fitSessionsBar(windowInput(10, 1000))
    check fit.mode == sfRows
    check fit.rows == @[@[0, 1, 2, 3, 4, 5, 6], @[7, 8, 9]]
    check fit.inline.len == 0
    check fit.popup.len == 0
    check not fit.chip
    check fit.chipRow == -1
    check fit.groupInline
    check fit.inlineOrder == @[GroupSlot]
    check fit.everyTab == toSeq(0 ..< 10)

  test "the bar never splits its tabs between its line and the rows":
    for tabs in [6, 9, 12, 25, 40]:
      for area in [300, 700, 1000]:
        let fit = fitSessionsBar(windowInput(tabs, area))
        if fit.mode == sfRows:
          check fit.inline.len == 0
          check fit.inlineOrder == @[GroupSlot]
        else:
          for row in fit.rows: check row.len == 0
        check fit.everyTab == toSeq(0 ..< tabs)

  test "the cap: three rows in a window, the rest behind the chip on the last":
    # 40 tabs pack into 6 rows of 7 (the last 5). Rows 0 and 1 are kept as
    # packed (0..13); the last row keeps the chip's 40 and its gap at its end
    # (1396), which holds 6 tabs (1220): 14..19. The other 20 are behind it.
    let fit = fitSessionsBar(windowInput(40, 1000))
    check fit.mode == sfRows
    check fit.rows.len == 3
    check fit.rows[0] == toSeq(0 .. 6)
    check fit.rows[1] == toSeq(7 .. 13)
    check fit.rows[2] == toSeq(14 .. 19)
    check fit.popup == toSeq(20 .. 39)
    check fit.chip
    check fit.chipRow == 2
    check fit.groupInline
    check fit.inlineOrder == @[GroupSlot]
    check fit.everyTab == toSeq(0 ..< 40)
    # Exactly the cap's worth of tabs: three rows and no chip.
    let full = fitSessionsBar(windowInput(21, 1000))
    check full.rows.len == 3
    check not full.chip
    check full.popup.len == 0
    # One tab more than three rows hold: still three rows, and a chip.
    let over = fitSessionsBar(windowInput(22, 1000))
    check over.rows.len == 3
    check over.chip
    check over.everyTab == toSeq(0 ..< 22)

  test "the cap: two rows in a terminal":
    # Rows of 180 cells hold 8 tabs of 20 (167); the last row keeps 5 for
    # the chip (175), which still holds 8. 40 tabs: 0..7, 8..15, the rest
    # behind the chip.
    let fit = fitSessionsBar(terminalInput(40, 120, screenRows = 40))
    check fit.mode == sfRows
    check fit.rows.len == 2
    check fit.rows[0] == toSeq(0 .. 7)
    check fit.rows[1] == toSeq(8 .. 15)
    check fit.popup == toSeq(16 .. 39)
    check fit.chip
    check fit.chipRow == 1
    check fit.everyTab == toSeq(0 ..< 40)
    check rowCapOf(terminal = true) == 2
    check rowCapOf(terminal = false) == 3

  test "the active tab is always on a row, even past the cap":
    # Active 30 takes the last row's last place; 7 tabs would not fit 1396,
    # so the tab before it (19) goes behind the chip instead.
    let fit = fitSessionsBar(windowInput(40, 1000, active = 30))
    check fit.rows.len == 3
    check fit.rows[2] == @[14, 15, 16, 17, 18, 30]
    check 30 notin fit.popup
    check 19 in fit.popup
    check fit.popup == toSeq(19 .. 29) & toSeq(31 .. 39)
    check fit.everyTab == toSeq(0 ..< 40)

  test "popup: one line, the first tabs that fit, the chip, then the group":
    # The line has 876 for tabs; the chip and its gap leave 832, which holds
    # 5 tabs (816).
    let fit = fitSessionsBar(windowInput(10, 1000, overflow = sboPopup))
    check fit.mode == sfInline
    check fit.inline == @[0, 1, 2, 3, 4]
    check fit.popup == @[5, 6, 7, 8, 9]
    check fit.rows.len == 0
    check fit.chip
    check fit.chipRow == -1
    check fit.inlineOrder == @[tabSlot(0), tabSlot(1), tabSlot(2), tabSlot(3),
                               tabSlot(4), ChipSlot, GroupSlot]

  test "popup: the active tab beyond the line is still drawn, in the last place":
    let fit = fitSessionsBar(windowInput(10, 1000, overflow = sboPopup, active = 8))
    check fit.inline == @[0, 1, 2, 3, 8]
    check fit.popup == @[4, 5, 6, 7, 9]
    check 8 in fit.inline
    check fit.everyTab == toSeq(0 ..< 10)
    # A wider active tab makes the tabs before it give way: at 400 it needs
    # the room of 2 and a half narrow tabs, so 2 and 3 go behind the chip
    # (0, 1 and 8 take 728 of 832).
    var input = windowInput(10, 1000, overflow = sboPopup, active = 8)
    input.tabMins[8] = 400
    let wide = fitSessionsBar(input)
    check 8 in wide.inline
    check wide.inline[^1] == 8
    check wide.inline == @[0, 1, 8]
    check wide.popup == @[2, 3, 4, 5, 6, 7, 9]
    check wide.everyTab == toSeq(0 ..< 10)

  test "the chip is never to the right of the group":
    for overflow in [sboRows, sboPopup]:
      for tabs in [8, 20, 40]:
        let fit = fitSessionsBar(windowInput(tabs, 700, overflow = overflow))
        let chipAt = fit.inlineOrder.find(ChipSlot)
        let groupAt = fit.inlineOrder.find(GroupSlot)
        check groupAt == fit.inlineOrder.len - 1
        if chipAt >= 0: check chipAt < groupAt

  test "a short terminal keeps the bar on one line":
    check not rowsAllowedOf(terminal = true, 29)
    check rowsAllowedOf(terminal = true, 30)
    check rowsAllowedOf(terminal = false, 10)
    let short = fitSessionsBar(terminalInput(40, 120, screenRows = 29))
    check short.mode == sfInline
    check short.rows.len == 0
    check short.chip
    check short.chipRow == -1
    check short.inline.len > 0
    check short.everyTab == toSeq(0 ..< 40)
    let tall = fitSessionsBar(terminalInput(40, 120, screenRows = 30))
    check tall.mode == sfRows

  test "a long status note shrinks the bar's room, and the tabs leave the line sooner":
    # A 1920 row with 200 before the note leaves 1720 for the note, the
    # location (400) and the certificate label (100). A short note (200)
    # leaves the bar 1020; a long one (900) keeps its measured width and
    # leaves 320.
    let roomy = statusBarBarArea(1920, 200, 200, 400, 100, 100)
    let squeezed = statusBarBarArea(1920, 200, 900, 400, 100, 100)
    check roomy == 1020
    check squeezed == 320
    check squeezed == 1920 - 200 - 900 - 400 - 100
    # 4 tabs (652) beside the group fit 1020, not 320.
    check fitSessionsBar(windowInput(4, roomy)).mode == sfInline
    check fitSessionsBar(windowInput(4, squeezed)).mode == sfRows
    # On one line the squeezed bar keeps the first tab (the active one) and
    # puts the rest behind `+N`: its 196 (320 less the group's 124) is
    # narrower than the tab (160) with the chip and its gap (44), and the
    # tab cannot shrink below the other tabs' 160 with the chip beside it,
    # so the chip gives way and the menu opens from the tab.
    let squeezedLine = fitSessionsBar(windowInput(4, squeezed, overflow = sboPopup))
    check squeezedLine.inline == @[0]
    check squeezedLine.popup == @[1, 2, 3]
    check not squeezedLine.chip and squeezedLine.popupFromActive
    check squeezedLine.activeRegime == sarAlone and squeezedLine.activeWidth == 160
    # Once the location has to be cut, the status line's words fill the
    # row and the bar gets nothing; a note longer than the row, or a row
    # narrower than what comes before the note, never makes it negative.
    check statusBarBarArea(1920, 200, 1500, 400, 100, 100) == 0
    check statusBarBarArea(1920, 200, 3000, 400, 100, 100) == 0
    check statusBarBarArea(100, 200, 300, 400, 100, 100) == 0

  test "under panel the bar has no group; the pane's header carries it":
    let fit = fitSessionsBar(windowInput(4, 1000, group = 0))
    check not fit.groupInline
    check fit.inlineOrder == @[tabSlot(0), tabSlot(1), tabSlot(2), tabSlot(3)]
    let rows = fitSessionsBar(windowInput(40, 1000, group = 0))
    check not rows.groupInline
    check rows.inlineOrder.len == 0

  test "no tabs: the line holds the group alone":
    let fit = fitSessionsBar(windowInput(0, 400))
    check fit.mode == sfInline
    check fit.inline.len == 0
    check not fit.chip
    check fit.inlineOrder == @[GroupSlot]

suite "the active tab gives way to its line":
  # The active tab drawn at its own 224 (14rem) and the others at 160, on a
  # line with no group: forty tabs, the active one late (38), behind `+N`
  # except the active one once the line holds one tab. The chip and its gap
  # take 44 (40 + 4). The line holds the active tab whole with the chip
  # from 224 + 44 = 268 up; it holds it shrunk with the chip down to the
  # floor, 160 + 44 = 204; below 204 the chip gives way and the active tab
  # is drawn alone, cut to the room.
  const Active = 224
  proc activeInput(area: int; overflow = sboPopup; rowWidth = 1440;
                   floor = 0): SessionsBarFitInput =
    result = windowInput(40, area, overflow, active = 38, group = 0, rowWidth = rowWidth)
    result.tabMins[38] = Active
    result.tabWraps[38] = Active
    result.activeFloor = floor

  proc fitsItsLine(fit: SessionsBarFit; room: int): bool =
    ## What the line holds, at the widths the fit counted, ends inside it.
    var used = 0
    for k, i in fit.inline:
      if k > 0: used += Gap
      used += (if i == 38: fit.activeWidth else: TabMin)
    if fit.chip: used += Gap + Chip
    used <= room

  test "the line that holds the active tab and the chip draws it whole":
    for area in [268, 300, 600]:
      let fit = fitSessionsBar(activeInput(area))
      checkpoint $area
      check fit.activeRegime == sarDrawn
      check fit.activeWidth == Active
      check fit.chip and not fit.popupFromActive
      check fit.fitsItsLine(area)
    # 268: the active tab alone with the chip; 432 (268 + 164): one more tab.
    check fitSessionsBar(activeInput(268)).inline == @[38]
    check fitSessionsBar(activeInput(432)).inline == @[0, 38]

  test "one pixel narrower: the active tab shrinks, the chip stays":
    let fit = fitSessionsBar(activeInput(267))
    check fit.inline == @[38]
    check fit.activeRegime == sarShrunk
    check fit.activeWidth == 223
    check fit.chip and fit.chipRow == -1 and not fit.popupFromActive
    check fit.popup.len == 39
    check fit.fitsItsLine(267)

  test "at the floor with the chip: shrunk to the other tabs' narrowest":
    let fit = fitSessionsBar(activeInput(204))
    check fit.activeRegime == sarShrunk
    check fit.activeWidth == TabMin
    check fit.chip
    check fit.fitsItsLine(204)

  test "below the floor the chip gives way: the active tab alone, cut to the room":
    # Down to the floor itself (160): below it the line has no room even for
    # a cut tab, and the tabs go to a row (ACI-AREQ9, the next case).
    for area in [203, 180, 160]:
      let fit = fitSessionsBar(activeInput(area))
      checkpoint $area
      check fit.inline == @[38]
      check fit.activeRegime == sarAlone
      check fit.activeWidth == area
      check not fit.chip and fit.chipRow == -1
      check fit.popupFromActive
      check fit.popup.len == 39
      check fit.inlineOrder == @[tabSlot(38)]
      check fit.fitsItsLine(area)

  test "a floor of the host's own: the terminal's lone tab cut":
    # With a floor of 12 (cells, the terminal's cut of a lone tab), a room of
    # 12 + 44 keeps the chip, one less gives it way.
    check fitSessionsBar(activeInput(56, floor = 12)).activeRegime == sarShrunk
    check fitSessionsBar(activeInput(56, floor = 12)).activeWidth == 12
    check fitSessionsBar(activeInput(55, floor = 12)).activeRegime == sarAlone
    check fitSessionsBar(activeInput(55, floor = 12)).activeWidth == 55

  test "below the floor the tabs go to a row, the active tab on it (ACI-AREQ9)":
    # The omnibox keeps the line; a session's tab is never left undrawn. One
    # row, even under popup, ending in the chip for the tabs it cannot hold.
    for area in [159, 56, 0]:
      let fit = fitSessionsBar(activeInput(area))
      checkpoint $area
      check fit.mode == sfRows
      check fit.rows.len == 1
      check 38 in fit.rows[0]
      check fit.inline.len == 0
      check fit.chip and fit.chipRow == 0
      check fit.activeRegime == sarDrawn
      check fit.activeWidth == Active
      check fit.everyTab == toSeq(0 ..< 40)

  test "on rows, the last row gives way the same way":
    # A row 120 wide holds no 200 tab: the packing puts one tab a row, so
    # past the cap the last row holds the active tab alone, with the chip
    # from 268 up, shrunk down to 204, alone below.
    for (rowWidth, regime, width, chip) in [(268, sarDrawn, Active, true),
                                            (267, sarShrunk, 223, true),
                                            (204, sarShrunk, TabMin, true),
                                            (203, sarAlone, 203, false)]:
      let fit = fitSessionsBar(activeInput(100, sboRows, rowWidth = rowWidth))
      checkpoint $rowWidth
      check fit.mode == sfRows
      check fit.rows.len == 3
      check fit.rows[^1] == @[38]
      check fit.activeRegime == regime
      check fit.activeWidth == width
      check fit.chip == chip
      check fit.popupFromActive == not chip
      check fit.chipRow == (if chip: 2 else: -1)

  test "a tab that is drawn whole reports its own width":
    let line = fitSessionsBar(activeInput(2000))
    check line.activeRegime == sarDrawn and line.activeWidth == Active
    let rows = fitSessionsBar(windowInput(40, 1000, active = 3))
    check rows.mode == sfRows
    check rows.activeRegime == sarDrawn and rows.activeWidth == TabWrap

suite "the strip is right-aligned and keeps its margin before the omnibox":
  # The fit's rules 7 and 8 (ACI-AREQ9 and ACI-AREQ10). The bar's line is
  # the room from the omnibox's end to the window buttons; the strip ends at the window buttons and grows
  # leftwards, never into the reserved margin before the omnibox. The `+`
  # (24) stays on the line like the group, after the tabs and the chip; the
  # margin is 16. So the line keeps 120 + 4 for the group, 24 + 4 for the
  # `+` and 16 for the margin, 168 in all, before any tab is fitted.
  const
    Add = 24
    Margin = 16
  const AddSlot = SessionsBarSlot(kind: sskAdd, index: -1)

  proc placedInput(tabs, area: int; overflow = sboRows;
                   active = 0): SessionsBarFitInput =
    result = windowInput(tabs, area, overflow, active)
    result.addWidth = Add
    result.margin = Margin

  proc ends(fit: SessionsBarFit; k: int): int =
    ## Where the `k`th slot on the line ends.
    fit.inlineX[k] + fit.inlineW[k]

  test "right-aligned with room: the strip ends at the window buttons":
    # 4 tabs take 652 of 832. From the right: the group 880..1000, the `+`
    # 852..876, then the tabs 160 apart by 4: 688, 524, 360, 196.
    let fit = fitSessionsBar(placedInput(4, 1000))
    check fit.mode == sfInline
    check fit.inlineOrder == @[tabSlot(0), tabSlot(1), tabSlot(2), tabSlot(3),
                               AddSlot, GroupSlot]
    check fit.inlineX == @[196, 360, 524, 688, 852, 880]
    check fit.inlineW == @[160, 160, 160, 160, 24, 120]
    check fit.ends(fit.inlineOrder.len - 1) == 1000
    check fit.lineStart == 196
    check fit.lineStart > Margin
    for k in 1 ..< fit.inlineOrder.len:
      check fit.inlineX[k] == fit.ends(k - 1) + Gap

  test "grown to the margin: the strip reaches it and goes no further":
    # 5 tabs take 816: they fit 984 (816 + 168) exactly, starting at the
    # margin; one pixel less and they leave the line.
    let edge = fitSessionsBar(placedInput(5, 984))
    check edge.mode == sfInline
    check edge.inline == @[0, 1, 2, 3, 4]
    check edge.lineStart == Margin
    let over = fitSessionsBar(placedInput(5, 983))
    check over.mode == sfRows
    check over.inlineOrder == @[AddSlot, GroupSlot]
    # The `+` and the group stay docked at the right: 983 - 120 = 863 and
    # 863 - 4 - 24 = 835.
    check over.inlineX == @[835, 863]
    check over.lineStart == 835

  test "spilled onto a row: the row is right-aligned too":
    # The 5 tabs at 200 take 1016 of the 1440 row, so it starts at 424.
    let fit = fitSessionsBar(placedInput(5, 983))
    check fit.rows == @[@[0, 1, 2, 3, 4]]
    check fit.rowStarts == @[424]
    # Past the cap the last row ends in the chip: 40 tabs, rows of 7, 7 and
    # 6 with the chip (1220 + 44 = 1264), so 176.
    let capped = fitSessionsBar(placedInput(40, 1000))
    check capped.rows.len == 3
    check capped.rowStarts == @[1440 - 1424, 1440 - 1424, 1440 - 1264]

  test "popup: the chip and the `+` before the group, all right-aligned":
    # 832 for tabs less the chip's 44 leaves 788: 4 tabs (652). From the
    # right: group 880, `+` 852, chip 808, tabs 644, 480, 316, 152.
    let fit = fitSessionsBar(placedInput(10, 1000, overflow = sboPopup))
    check fit.inline == @[0, 1, 2, 3]
    check fit.inlineOrder == @[tabSlot(0), tabSlot(1), tabSlot(2), tabSlot(3),
                               ChipSlot, AddSlot, GroupSlot]
    check fit.inlineX == @[152, 316, 480, 644, 808, 852, 880]
    check fit.lineStart >= Margin

  test "the omnibox keeps the line at the narrowest width; the tabs go to a row":
    # At 327 the tabs have 159, one less than the narrowest a cut tab is
    # drawn (160): under popup the tabs go to one extra row (ACI-AREQ9)
    # instead of a tab cut to nothing on the line. At 328 the active tab
    # is still drawn on the line, alone.
    let line = fitSessionsBar(placedInput(4, 328, overflow = sboPopup))
    check line.mode == sfInline
    check line.inline == @[0]
    check line.activeWidth == TabMin
    let spilled = fitSessionsBar(placedInput(4, 327, overflow = sboPopup))
    check spilled.mode == sfRows
    check spilled.rows == @[@[0, 1, 2, 3]]
    check spilled.inline.len == 0
    check spilled.inlineOrder == @[AddSlot, GroupSlot]
    check not spilled.chip
    check spilled.everyTab == toSeq(0 ..< 4)
    # Under rows, the tabs were on rows already.
    check fitSessionsBar(placedInput(4, 327)).rows == @[@[0, 1, 2, 3]]

  test "a short terminal at the narrowest width: one row, the active tab on it":
    # A 20-line terminal allows no rows, but a line with no room for a cut
    # tab still spills to one row (ACI-AREQ9: the session's tab is always
    # drawn somewhere). The row of 180 cells less the chip (175) holds 8
    # tabs of 20; the active tab (30) takes the last place and 7 gives way.
    var input = terminalInput(40, 30, screenRows = 20, overflow = sboPopup,
                              active = 30)
    input.addWidth = 3
    input.margin = 1
    let fit = fitSessionsBar(input)
    check fit.mode == sfRows
    check fit.rows.len == 1
    check fit.rows[0] == @[0, 1, 2, 3, 4, 5, 6, 30]
    check fit.chip and fit.chipRow == 0
    check 30 notin fit.popup
    check fit.everyTab == toSeq(0 ..< 40)

  test "no margin, no `+`: the line is laid out as before, only right-aligned":
    let fit = fitSessionsBar(windowInput(4, 1000))
    check fit.inlineOrder == @[tabSlot(0), tabSlot(1), tabSlot(2), tabSlot(3), GroupSlot]
    check fit.inlineX[^1] == 880
    check fit.lineStart == 1000 - 652 - 124

suite "the caption strip's inputs, the same in every host":
  # CodeTracer's own session tabs (the web's `.session-tab-bar`, GPUI's
  # caption bar, the terminal's top bar): every tab alike, `flex 0 1 10em`
  # with `min-width 6em` on the line, 10em on a row, the gap `CONTROL_GAP`.
  const M = CaptionStripPx

  test "the row cap is the caller's to give: a window's three, a terminal's two":
    # No default: a default of one row silently capped a window's strip
    # below the three rows `rowCapOf(terminal = false)` allows.
    check not compiles(M.captionStripFitInput(4, 2, area = 600, rowWidth = 900))
    check not compiles(M.captionStripFitOf(4, 2, area = 600, rowWidth = 900))
    let window = M.captionStripFitOf(30, 0, area = 200, rowWidth = 900,
                                     chipWidth = 60,
                                     rowCap = rowCapOf(terminal = false))
    check window.rows.len == 3
    let terminal = M.captionStripFitOf(30, 0, area = 200, rowWidth = 900,
                                       chipWidth = 60,
                                       rowCap = rowCapOf(terminal = true))
    check terminal.rows.len == 2

  test "the line's tab width: 10em while they fit, shrinking evenly, never below 6em":
    check M.captionStripLineTabWidth(3, 1000) == 160
    check M.captionStripLineTabWidth(3, 3 * 160 + 2 * 6) == 160
    check M.captionStripLineTabWidth(3, 3 * 120 + 2 * 6) == 120
    check M.captionStripLineTabWidth(3, 3 * 96 + 2 * 6) == 96
    check M.captionStripLineTabWidth(3, 100) == 96
    check M.captionStripLineTabWidth(0, 100) == 160

  test "the inputs: every tab alike, no extra for the active one, the floor the minimum":
    let input = M.captionStripFitInput(4, 2, area = 600, rowWidth = 900,
                                       addWidth = 26, margin = 8,
                                       rowCap = rowCapOf(terminal = false))
    # The tabs' room: 600 - 8 - (26 + 6) = 560; 4 tabs and 3 gaps at 135.
    check input.tabMins == @[135, 135, 135, 135]
    check input.tabWraps == @[160, 160, 160, 160]
    check input.gap == 6
    check input.activeFloor == 96

  test "the tabs stay on the line until 6em each no longer fits":
    let fits = M.captionStripFitOf(5, 0, area = 5 * 96 + 4 * 6 + 32 + 8,
                                   rowWidth = 900, addWidth = 26, margin = 8,
                                   rowCap = rowCapOf(terminal = false))
    check fits.mode == sfInline and fits.inline.len == 5
    let over = M.captionStripFitOf(5, 0, area = 5 * 96 + 4 * 6 + 32 + 7,
                                   rowWidth = 900, addWidth = 26, margin = 8,
                                   rowCap = rowCapOf(terminal = false))
    check over.mode == sfRows
    check over.rows == @[@[0, 1, 2, 3, 4]]

  test "under popup the line keeps what fits at 6em, the rest behind the chip":
    let fit = M.captionStripFitOf(8, 7, area = 500, rowWidth = 900,
                                  addWidth = 26, chipWidth = 48, margin = 8,
                                  overflow = sboPopup,
                                  rowCap = rowCapOf(terminal = false))
    check fit.mode != sfRows
    check fit.chip
    check 7 notin fit.popup
    check fit.inline.len + fit.popup.len == 8
    for k, slot in fit.inlineOrder:
      if slot.kind == sskTab: check fit.inlineW[k] == 96
