## common/view_vocabulary/sessions_bar_fit.nim
##
## Which session tabs the sessions bar draws where: on the bar's own line,
## on extra rows beside it, or behind its `+N` chip. One answer every
## front-end draws, so the web, GPUI and the terminal agree tab for tab.
##
## The bar's line is shared with the inbox group (the bell, its count,
## Previous and Next) and, at the bottom, with the status line's own words.
## The rules, in the order they are applied:
##
## 1. **The status line keeps its own words first.** At the bottom, the bar
##    gets only the room the note, the location and the certificate label
##    leave (`statusBarBarArea`, by the status line's own rule,
##    `footer_row_fit.fitFooterRow`): a note never gives way to a tab.
## 2. **The inbox group's width is taken before any tab is fitted.** The
##    group stays on the bar's line whatever happens to the tabs, so the
##    inbox control never moves when a session starts or ends.
## 3. **Everything fits:** every tab is drawn on the line, before the group.
## 4. **Rows:** the tabs leave the line together and wrap onto extra rows
##    (`tab_layout.packTabRows`), up to a cap; the bar never splits its tabs
##    between its line and the rows, so a reader never has to look in two
##    places for the next tab. Past the cap, the last row ends in the `+N`
##    chip and the rest go behind it. The active tab is always on a row.
## 5. **Popup** (or rows not allowed, as on a short terminal): one line,
##    the first tabs that fit, then the `+N` chip, then the group. The chip
##    is never to the right of the group: it belongs to the tabs. The active
##    tab is always drawn (`tab_layout.singleLineLayout`'s rule).
## 6. **The active tab gives way to its line.** Each tab is counted at the
##    width it is drawn. Where the line (or, under `rows`, the last row)
##    holds only the active tab and is narrower than that tab with the chip
##    and the gap, the active tab shrinks to the room less the chip and the
##    gap, its title cut, never below the narrowest a cut tab is allowed
##    (`activeFloor`). Below that floor the chip gives way: the active tab is
##    drawn alone, cut to the room, and the `+N` menu opens from the tab
##    itself (`popupFromActive`). So no tab and no chip ever ends past its
##    line. The width the active tab is drawn at is the fit's answer
##    (`activeWidth`), so every front-end draws it at the same width.
## 7. **The omnibox keeps the line at the narrowest widths** (ACI-AREQ9).
##    Where the line's room is below the narrowest a cut tab may be drawn
##    (`activeFloor`), no tab is drawn on it: the tabs go to extra rows, under `rows` as rule 4 says and
##    otherwise onto one row, ending in the chip, even where rows are not
##    otherwise allowed. A session's tab is never left undrawn.
## 8. **Right-aligned, docked to the window buttons** (ACI-AREQ10). The
##    line is the room from the omnibox's end to the window buttons. Its slots end at the line's right edge and grow
##    leftwards, never into the reserved `margin` at its start, before the
##    omnibox; the `+` (`addWidth`) and the group are taken before any tab,
##    like the group in rule 2, so neither moves when a tab comes or goes.
##    Each slot's place is the fit's answer (`inlineX`, `inlineW`, and
##    `rowStarts` for the rows, right-aligned the same way), so every
##    front-end draws the strip at the same place.
##
## Pure and signal-free, like `tab_layout`; widths are in the caller's unit
## (pixels on the web and in GPUI, cells in a terminal).

import nim_agents_isonim_viewmodels/agent_harbor/tab_layout
import ./sessions_bar_setting
import ./footer_row_fit

export sessions_bar_setting, footer_row_fit

const
  SessionsBarRowCap* = 3
    ## The most extra rows a window's bar wraps onto. Three rows of tabs
    ## still read as a strip; past that the rows push the work area away.
  SessionsBarRowCapTerminal* = 2
    ## The terminal's cap: each row costs a whole screen line.
  SessionsBarRowsMinScreenRows* = 30
    ## Below this many screen lines a terminal keeps the bar on one line
    ## (`rows` behaves as `popup`): the rows would take too much of a small
    ## screen.

type
  SessionsBarFitMode* = enum
    sfInline = "inline"
      ## The tabs that are drawn are on the bar's line.
    sfRows = "rows"
      ## The tabs are on extra rows; the bar's line holds the group only.

  SessionsBarActiveRegime* = enum
    ## How the active tab is drawn (rule 6).
    sarDrawn = "drawn"
      ## At its own width: the room holds it (and the chip, when there is one).
    sarShrunk = "shrunk"
      ## Narrower, the room less the chip and the gap: the room holds the
      ## chip and the active tab at no less than its floor.
    sarAlone = "alone"
      ## Alone and cut to the room: the chip gave way (or there is none and
      ## the room is below the tab's floor), the `+N` menu opens from it.

  SessionsBarSlotKind* = enum
    sskTab = "tab"
    sskChip = "chip"
    sskAdd = "add"
      ## The strip's `+` (a new tab).
    sskGroup = "group"

  SessionsBarSlot* = object
    ## One thing on the bar's line, in drawing order.
    kind*: SessionsBarSlotKind
    index*: int
      ## The tab's index for `sskTab`; -1 otherwise.

  SessionsBarFitInput* = object
    area*: int
      ## The bar's room on its line (after the status line's words at the
      ## bottom, `statusBarBarArea`; after the controls at the top).
    rowWidth*: int
      ## The width of an extra row.
    groupWidth*: int
      ## The inbox group's width; 0 when it is not on the bar (under
      ## `panel`, or when there is no inbox).
    chipWidth*: int
      ## The `+N` chip's width.
    gap*: int
      ## The space between two neighbours on a line or a row.
    tabMins*: seq[int]
      ## Each tab's narrowest width on the bar's line.
    tabWraps*: seq[int]
      ## Each tab's width on an extra row.
    activeIndex*: int
      ## The tab the reader works in; -1 for none.
    overflow*: SessionsBarOverflow
    rowCap*: int
      ## The most extra rows (`rowCapOf`).
    rowsAllowed*: bool
      ## Whether the extra rows may be used at all (`rowsAllowedOf`).
    activeFloor*: int
      ## The narrowest the active tab may be cut to while the chip stays
      ## beside it (rule 6); 0 for the narrowest of the other tabs' line
      ## widths, the minimum every other tab is cut to. Below it the line
      ## draws no tab at all (rule 7).
    addWidth*: int
      ## The `+`'s width on the line; 0 when the strip has none.
    margin*: int
      ## The room kept free at the line's start, before the omnibox
      ## (rule 8); 0 where nothing precedes the line.

  SessionsBarFit* = object
    mode*: SessionsBarFitMode
    inline*: seq[int]
      ## Tab indexes drawn on the bar's line, in order.
    rows*: seq[seq[int]]
      ## Tab indexes on each extra row, in order (empty unless `sfRows`).
    popup*: seq[int]
      ## Tab indexes behind the `+N` chip, in order.
    chip*: bool
      ## The `+N` chip is drawn.
    chipRow*: int
      ## Where the chip is: the index of the row it ends, or -1 for the
      ## bar's line.
    groupInline*: bool
      ## The inbox group is on the bar's line (always, when there is one).
    inlineOrder*: seq[SessionsBarSlot]
      ## What the bar's line holds, in drawing order: tabs, then the chip,
      ## then the `+`, then the group.
    inlineX*: seq[int]
      ## Where each slot of `inlineOrder` starts on the line (rule 8): the
      ## last ends at the line's right edge, each one `gap` after the one
      ## before. Negative only where the `+` and the group alone are wider
      ## than the line.
    inlineW*: seq[int]
      ## Each slot's width, as `inlineX` counted it (the active tab at
      ## `activeWidth`).
    lineStart*: int
      ## Where the line's first slot starts; the line's width when it holds
      ## nothing.
    rowStarts*: seq[int]
      ## Where each extra row's first tab starts on its row: each row is
      ## right-aligned, its tabs (and, on the chip's row, the chip) ending
      ## at the row's right edge.
    activeWidth*: int
      ## The width the active tab is drawn at: its own (`tabMins` on the
      ## line, `tabWraps` on a row), or less where it gives way to its line
      ## (rule 6). 0 when no tab is active.
    activeRegime*: SessionsBarActiveRegime
    popupFromActive*: bool
      ## The chip gave way: the tabs in `popup` open from the active tab.
    addInline*: bool
      ## The `+` is on the bar's line (always, when the strip has one).

proc rowCapOf*(terminal: bool): int =
  ## The most extra rows the bar wraps onto in a window or a terminal.
  if terminal: SessionsBarRowCapTerminal else: SessionsBarRowCap

proc rowsAllowedOf*(terminal: bool; screenRows: int): bool =
  ## Whether `rows` may wrap at all: always in a window; in a terminal, only
  ## on a screen of at least `SessionsBarRowsMinScreenRows` lines.
  not terminal or screenRows >= SessionsBarRowsMinScreenRows

proc statusBarBarArea*(rowW, leftW, noteW, locationW, locationFloorW,
                       certificateW: int): int =
  ## The room the status line leaves the sessions bar: the row's width less
  ## what comes before the note (`leftW`) and what the note, the location
  ## and the certificate label are drawn at by the status line's own rule
  ## (`fitFooterRow`). The status line keeps its words first, so a long note
  ## keeps its measured width and the bar gets less room. Never negative.
  let fit = fitFooterRow(rowW - leftW, noteW, locationW, locationFloorW,
                         certificateW)
  max(0, rowW - leftW - (fit.note + fit.location + fit.certificate))

proc lineWidth(widths: openArray[int]; tabs: openArray[int]; gap: int): int =
  ## The width `tabs` take side by side, gaps included.
  for k, i in tabs:
    if k > 0: result += gap
    result += widths[i]

proc widthAt(widths: seq[int]; i: int): int =
  if i in 0 ..< widths.len: max(0, widths[i]) else: 0

proc activeFloorOf(input: SessionsBarFitInput; n, active: int): int =
  ## Rule 6's floor: the input's, or the narrowest other tab's line width
  ## (the minimum a cut tab is allowed), or the active tab's own when it is
  ## the only one.
  if input.activeFloor > 0: return input.activeFloor
  result = -1
  for i in 0 ..< n:
    if i != active and (result < 0 or widthAt(input.tabMins, i) < result):
      result = widthAt(input.tabMins, i)
  if result < 0: result = widthAt(input.tabMins, active)

proc giveWay(input: SessionsBarFitInput; n, active, room, drawn: int;
             fit: var SessionsBarFit) =
  ## Rule 6, for a strip (`room` wide) that holds only the active tab
  ## (`drawn` wide at its own width), with the chip after it when
  ## `fit.chip`: the tab shrinks to what the chip leaves, never below its
  ## floor; below the floor the chip gives way and the tab is cut to the
  ## room.
  let chipRoom = if fit.chip: input.chipWidth + input.gap else: 0
  let available = room - chipRoom
  if drawn <= available: return
  let floor = activeFloorOf(input, n, active)
  if fit.chip and available >= floor:
    fit.activeWidth = available
    fit.activeRegime = sarShrunk
  else:
    fit.activeWidth = max(0, min(drawn, room))
    fit.activeRegime = sarAlone
    if fit.chip:
      fit.chip = false
      fit.chipRow = -1
      fit.popupFromActive = true

proc slotsOf(fit: SessionsBarFit): seq[SessionsBarSlot] =
  ## The bar's line in drawing order: the tabs drawn there, then the chip
  ## when it is on the line, then the group.
  for i in fit.inline:
    result.add SessionsBarSlot(kind: sskTab, index: i)
  if fit.chip and fit.chipRow < 0:
    result.add SessionsBarSlot(kind: sskChip, index: -1)
  if fit.addInline:
    result.add SessionsBarSlot(kind: sskAdd, index: -1)
  if fit.groupInline:
    result.add SessionsBarSlot(kind: sskGroup, index: -1)

proc fitRows(input: SessionsBarFitInput; n, active, rowCap: int;
             fit: var SessionsBarFit) =
  ## Rule 4: every tab on extra rows, at most `rowCap` of them, the last
  ## ending in the chip when the rest go behind it.
  var wraps = newSeq[int](n)
  for i in 0 ..< n: wraps[i] = widthAt(input.tabWraps, i)
  let packed = packTabRows(wraps, input.rowWidth, input.gap)
  let cap = max(1, rowCap)
  fit.mode = sfRows
  if packed.len <= cap:
    fit.rows = packed
    for row in fit.rows:
      if active >= 0 and row == @[active]:
        giveWay(input, n, active, input.rowWidth, wraps[active], fit)
    return
  # Past the cap: the rows before the last are kept as packed; the last row
  # is packed again with the chip's room kept at its end, and the tabs that
  # do not fit go behind the chip.
  for r in 0 ..< cap - 1:
    fit.rows.add packed[r]
  var next = 0
  for row in fit.rows: next += row.len
  let budget = input.rowWidth - input.chipWidth - input.gap
  var last: seq[int]
  var used = 0
  while next < n:
    let need = (if last.len > 0: input.gap else: 0) + wraps[next]
    if last.len > 0 and used + need > budget: break
    used += need
    last.add next
    inc next
  for i in next ..< n: fit.popup.add i
  # The active tab is always on a row: when it went behind the chip, it
  # takes the last row's last place, and the tabs it displaces (as many as
  # its width needs) go behind the chip instead.
  if active in fit.popup:
    fit.popup.delete(fit.popup.find(active))
    last.add active
    while last.len > 1 and lineWidth(wraps, last, input.gap) > budget:
      fit.popup.add last[^2]
      last.delete(last.len - 2)
    var sorted: seq[int]
    for i in 0 ..< n:
      if i in fit.popup: sorted.add i
    fit.popup = sorted
  fit.rows.add last
  fit.chip = fit.popup.len > 0
  fit.chipRow = if fit.chip: fit.rows.len - 1 else: -1
  if active >= 0 and last == @[active]:
    giveWay(input, n, active, input.rowWidth, wraps[active], fit)

proc fitPopup(input: SessionsBarFitInput; n, active, room: int;
              fit: var SessionsBarFit) =
  ## Rule 5: one line; the first tabs that fit beside the chip, the active
  ## tab always among them, the rest behind the chip.
  var mins = newSeq[int](n)
  for i in 0 ..< n: mins[i] = widthAt(input.tabMins, i)
  let budget = room - input.chipWidth - input.gap
  var capacity = 0
  var used = 0
  while capacity < n:
    let need = (if capacity > 0: input.gap else: 0) + mins[capacity]
    if used + need > budget: break
    used += need
    inc capacity
  let layout = singleLineLayout(n, active, max(1, capacity))
  var visible = layout.visible
  var hidden = layout.overflow
  # The active tab took the last place; when it is wider than the tab it
  # displaced, the tabs before it give way until the line fits again.
  while visible.len > 1 and lineWidth(mins, visible, input.gap) > budget:
    let drop = if visible[^1] == active: visible.len - 2 else: visible.len - 1
    hidden.add visible[drop]
    visible.delete(drop)
  var sorted: seq[int]
  for i in 0 ..< n:
    if i in hidden: sorted.add i
  fit.mode = sfInline
  fit.inline = visible
  fit.popup = sorted
  fit.chip = sorted.len > 0
  fit.chipRow = -1
  if input.activeIndex == active and visible == @[active]:
    giveWay(input, n, active, room, mins[active], fit)

proc slotWidth(input: SessionsBarFitInput; active: int; fit: SessionsBarFit;
               slot: SessionsBarSlot; onRow: bool): int =
  ## The width a slot is drawn at: a tab at its line (or row) width, the
  ## active one at `activeWidth`; the chip, the `+` and the group at theirs.
  case slot.kind
  of sskTab:
    if slot.index == active: fit.activeWidth
    elif onRow: widthAt(input.tabWraps, slot.index)
    else: widthAt(input.tabMins, slot.index)
  of sskChip: max(0, input.chipWidth)
  of sskAdd: max(0, input.addWidth)
  of sskGroup: max(0, input.groupWidth)

proc placeLine(input: SessionsBarFitInput; active: int;
               fit: var SessionsBarFit) =
  ## Rule 8 on the line: its slots right-aligned, the last ending at the
  ## line's right edge, `gap` apart.
  var widths: seq[int]
  var total = 0
  for k, slot in fit.inlineOrder:
    let w = slotWidth(input, active, fit, slot, onRow = false)
    widths.add w
    total += w + (if k > 0: input.gap else: 0)
  var x = input.area - total
  fit.lineStart = if widths.len > 0: x else: input.area
  for k, w in widths:
    if k > 0: x += input.gap
    fit.inlineX.add x
    fit.inlineW.add w
    x += w

proc placeRows(input: SessionsBarFitInput; active: int;
               fit: var SessionsBarFit) =
  ## Rule 8 on the rows: each row right-aligned, its tabs (and on the
  ## chip's row the chip after them) ending at the row's right edge.
  for r, row in fit.rows:
    var used = 0
    for k, i in row:
      if k > 0: used += input.gap
      used += slotWidth(input, active, fit,
                        SessionsBarSlot(kind: sskTab, index: i), onRow = true)
    if fit.chip and fit.chipRow == r:
      used += input.gap + max(0, input.chipWidth)
    fit.rowStarts.add input.rowWidth - used

proc fitSessionsBar*(input: SessionsBarFitInput): SessionsBarFit =
  ## Where each tab is drawn (the module's rules 2 to 8; rule 1 is the
  ## caller's `area`, from `statusBarBarArea` at the bottom).
  let n = max(input.tabMins.len, input.tabWraps.len)
  let active = if input.activeIndex in 0 ..< n: input.activeIndex else: -1
  result.chipRow = -1
  result.groupInline = input.groupWidth > 0
  result.addInline = input.addWidth > 0
  # Rules 2 and 8: the group, the `+` and the margin are taken first.
  let room = input.area - max(0, input.margin) -
             (if input.groupWidth > 0: input.groupWidth + input.gap else: 0) -
             (if input.addWidth > 0: input.addWidth + input.gap else: 0)
  var all: seq[int]
  for i in 0 ..< n: all.add i
  var mins = newSeq[int](n)
  for i in 0 ..< n: mins[i] = widthAt(input.tabMins, i)
  if n == 0 or lineWidth(mins, all, input.gap) <= room:
    result.mode = sfInline
    result.inline = all
  elif input.overflow == sboRows and input.rowsAllowed:
    fitRows(input, n, active, input.rowCap, result)
  elif room < activeFloorOf(input, n, max(0, active)):
    # Rule 7: no room on the line even for a cut tab; one row holds them.
    fitRows(input, n, active, 1, result)
  else:
    fitPopup(input, n, max(0, active), room, result)
  # The active tab's width: its own on the line or a row, unless rule 6
  # gave it another.
  if active >= 0 and result.activeRegime == sarDrawn:
    result.activeWidth = if result.mode == sfRows: widthAt(input.tabWraps, active)
                         else: widthAt(input.tabMins, active)
  result.inlineOrder = slotsOf(result)
  placeLine(input, active, result)
  placeRows(input, active, result)

# ---------------------------------------------------------------------------
# The window hosts' bar geometry, in pixels: one definition for the web's
# stylesheet (`agent_harbor_sessions_bar.styl`), its IsoNim views and GPUI's
# frames and caption bar, so a row, the rows band and the chip are the same
# size in each.

const
  SessionsBarChipPx* = 48
    ## The `+N` chip's width in the bar (`.ah-sb-chip`, 3rem): fixed, so the
    ## room the fit keeps for it is the room it takes whatever its count.
  SessionsBarChipGapPx* = 12
    ## The room after the chip (the session strip's `.ah-tab-overflow-count`
    ## `margin-right: 0.75rem`).
  SessionsBarRowInsetPx* = 4
    ## Each extra row's inset at either end (`.ah-sb-row`, 0.25rem).
  SessionsBarRowPx* = 28
    ## One extra row (`.ah-sb-row`, 1.75rem): a 26px tab, a pixel either side.
  SessionsBarRowsPadPx* = 4
    ## The rows band's padding above its first row and below its last
    ## (`.ah-sb-rows`, 0.25rem), when it holds rows.

proc rowsBandPx*(rows: int): int =
  ## How tall the rows band is with `rows` rows: nothing for none.
  if rows <= 0: 0 else: rows * SessionsBarRowPx + 2 * SessionsBarRowsPadPx

# ---------------------------------------------------------------------------
# The caption strip: CodeTracer's own session tabs in the top bar (the web's
# `.session-tab-bar`, GPUI's caption bar, the terminal's top bar). One
# builder of its fit's inputs, so the three hosts place its tabs the same way
# (ACI-AREQ9: the same spill rule and settings in every front-end).

type
  CaptionStripMetrics* = object
    ## A caption strip's tab sizes, in its host's unit.
    tabMin*: int
      ## The narrowest a tab is drawn on the line (the web's `.session-tab`
      ## `min-width 6em`); below it the strip overflows instead.
    tabMax*: int
      ## The widest a tab is drawn: on the line while the strip has room
      ## (`flex 0 1 10em`, `max-width 10em`), and always on an extra row.
    gap*: int
      ## The room after each tab (`.session-tab` `margin-right CONTROL_GAP`).

const
  CaptionStripPx* = CaptionStripMetrics(tabMin: 96, tabMax: 160, gap: 6)
    ## The web's and GPUI's, in pixels: 6em, 10em and `CONTROL_GAP` (6px,
    ## D-32) at the 16px root.
  CaptionStripCells* = CaptionStripMetrics(tabMin: 12, tabMax: 20, gap: 1)
    ## The terminal's, in cells: a cell is half an em wide, and one cell of
    ## the bar between two tabs.

proc captionStripLineTabWidth*(m: CaptionStripMetrics; tabCount,
                               room: int): int =
  ## The width each tab is drawn at on the line when `tabCount` of them share
  ## `room`, as the browser lays out `flex 0 1 tabMax` with `min-width
  ## tabMin`: `tabMax` while they fit at it, shrinking evenly, never below
  ## `tabMin`.
  if tabCount <= 0: return m.tabMax
  clamp((room - (tabCount - 1) * m.gap) div tabCount, m.tabMin, m.tabMax)

proc captionStripFitInput*(m: CaptionStripMetrics; tabCount, activeIndex,
                           area, rowWidth, rowCap: int; addWidth = 0;
                           groupWidth = 0; chipWidth = 0; margin = 0;
                           overflow = sboRows;
                           rowsAllowed = true): SessionsBarFitInput =
  ## The shared fit's input for a caption strip of `tabCount` tabs: every tab
  ## alike (the active one has no extra width), at the line width
  ## `captionStripLineTabWidth` gives for the room the fit leaves the tabs,
  ## and at `tabMax` on a row; a cut active tab is never narrower than
  ## `tabMin` (rule 6's floor), and below it the line draws no tab (rule 7).
  ## `rowCap` has no default: a window and a terminal allow different numbers
  ## of rows (`rowCapOf`), and each host names its own.
  let room = area - max(0, margin) -
             (if groupWidth > 0: groupWidth + m.gap else: 0) -
             (if addWidth > 0: addWidth + m.gap else: 0)
  let lineW = captionStripLineTabWidth(m, tabCount, room)
  result = SessionsBarFitInput(
    area: area, rowWidth: rowWidth, groupWidth: groupWidth,
    chipWidth: chipWidth, gap: m.gap, activeIndex: activeIndex,
    overflow: overflow, rowCap: rowCap, rowsAllowed: rowsAllowed,
    activeFloor: m.tabMin, addWidth: addWidth, margin: margin)
  for _ in 0 ..< max(0, tabCount):
    result.tabMins.add lineW
    result.tabWraps.add m.tabMax

proc captionStripFitOf*(m: CaptionStripMetrics; tabCount, activeIndex,
                        area, rowWidth, rowCap: int; addWidth = 0;
                        groupWidth = 0; chipWidth = 0; margin = 0;
                        overflow = sboRows;
                        rowsAllowed = true): SessionsBarFit =
  ## Where a caption strip's tabs go: the shared fit over
  ## `captionStripFitInput`.
  fitSessionsBar(captionStripFitInput(m, tabCount, activeIndex, area,
    rowWidth, rowCap, addWidth, groupWidth, chipWidth, margin, overflow,
    rowsAllowed))
