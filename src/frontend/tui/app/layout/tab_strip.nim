## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it. Nothing here touches a terminal: this module is integer
## arithmetic over a list of titles.
##
## app/layout/tab_strip.nim — PLAT-6. WHERE TAB `i` SITS on a stack's first
## row, as ONE answer that the painter and the hit-test both read.
##
## ## Why this is its own module rather than a helper in `views/shell.nim`
##
## PLAT-6's medium-specific obligation is a hit-test in BOTH directions: a
## cell has to resolve to a tab, and a tab has to resolve back to the cells a
## renderer highlights. Before this module, `tabRow` in `app/views/shell.nim`
## was the only thing that knew a stack's tab strip is `[Variables] Timeline
## Tracepoints ───`, and it knew it by BUILDING THE STRING — the column of tab
## `i` existed only as a side effect of concatenation.
##
## A hit-test written against that would have been a second copy of the same
## arithmetic in a second FILE, and the two would have agreed until the first
## time either changed. So the arithmetic moved here and became a value
## (`TabSpan`), which is what the hit-test reads.
##
## **STATED EXACTLY, BECAUSE THE DIFFERENCE MATTERS. `tabRow` NOW CALLS
## `tabSpans`.** PLAT-6 landed it as a second traversal that merely SHARED
## `tabLabel` and `TabGapCells`, so "which tab is at column 34" had one answer
## by ASSERTION rather than by construction; the follow-up that note named is
## taken here. The painter walks the span table and fills to each span's
## `startCol` — it computes no gap of its own and no cursor of its own — so a
## painted column and a hit-tested column cannot come apart, whatever either
## quantity is changed to.
##
## **AND THAT MOVES WHERE THE EVIDENCE HAS TO COME FROM, which is the whole
## cost of a one-table design.** An agreement asserted between two traversals
## catches a defect introduced on either side; an agreement CONSTRUCTED from
## one table is blind to a defect IN that table, exactly as the two directions
## of `binding.pointerAt` / `binding.cellsFor` are blind to a change in the
## GoldenLayout areas they share (`golden_layout_hit.glStackAreas`). So `app/tests/test_layout_binding.nim` carries
## both halves:
##
##   * the column-by-column walk of a REAL PAINTED strip against the hit-test,
##     which still fails if the painter stops following the table (the harness
##     arm that gives it its own gap back);
##   * an ABSOLUTE oracle — §3.1's label rule, written out a second time in the
##     test and calling nothing in this module — which is what fails when the
##     shared table itself is wrong (the harness arm that widens
##     `TabGapCells`). A differential check between two readers of one table
##     cannot see that, and saying so is cheaper than discovering it.
##
## `app/views/shell.nim` imports and RE-EXPORTS this module, so every CTUI-3
## call site — and every golden written against the strings `tabRow` produces —
## resolves unchanged and paints byte-identical rows.
##
## ## The label rule, stated once
##
## §3.1's Compact drawing showed `[Variables] Timeline Tracepoints`; since
## PLAT-47 every tab, active or not, is space-padded (the active one is styled,
## not bracketed — see `ActiveTabOpen`), so EVERY label is
## `title.len + 2` cells wide whichever one is active and the strip does not
## reflow when a tab is activated. One space separates neighbouring labels.
## That constancy is not cosmetic — it is what makes a drop caret computed on
## one frame land on the same column on the next.
##
## ## A strip its labels do not fit SCROLLS, and is hit-tested scrolled
##
## `tabSpans` is the UNSCROLLED table: tab `i` where it sits when every label
## fits. A strip narrower than its labels shows a window of them that keeps
## the active tab whole (`tabStripFirst`, `tabSpansFrom`, `‹` / `›` on its end
## cells), and the window is ONE value too — `TabStripView` — which the
## painter draws and the click-to-tab hit-test reads (`shownTabAt`). While
## only the painter applied the scroll, a click on a strip scrolled by N tabs
## landed N tabs early (`app/tests/test_tab_strip_scroll_clicks.nim`).

import ../views/header

type
  TabSpan* = object
    ## One label's extent on the strip, in cells RELATIVE to the strip's own
    ## first column. A renderer adds its rectangle's origin; a hit-test
    ## subtracts it. No absolute coordinate lives here, so the same span serves
    ## a pane wherever the projection put it.
    index*: int
      ## Which child of the stack. An INDEX INTO THE MODEL, the way
      ## `layout_model` counts `stack.children`.
    startCol*: int
    width*: int
      ## `textCells` of the label, including its two framing cells.

const
  TabGapCells* = 1
    ## One cell between neighbouring labels. Named rather than spelled `" "` at
    ## three sites, because the hit-test has to know which side of the gap a
    ## column falls on and a literal cannot be asked.

  ActiveTabOpen* = " "
  ActiveTabClose* = " "
    ## The active tab's framing cells: PADDING, like every other tab's.
    ##
    ## §3.1 drew `[brackets]` around the active tab, and PLAT-47 retired them
    ## (the user, 2026-09-27: "the strip's shape should come from colour and
    ## weight alone, as the desktop's tab bar does"). What sets the active tab
    ## apart is its ROLE — `srTabActive`: the active-tab foreground and bold
    ## on every colour rung, reverse video + bold where colour is unavailable
    ## (monochrome, and any rung where the two tab roles collapse) — painted
    ## by the shell over the span `tabSpans` reports. The framing stays two
    ## cells, so every column a hit-test or a drop caret reads is where it was.

proc tabLabel*(title: string; active: bool): string =
  ## What tab `i` reads as: its title padded by one cell on each side, in
  ## both states — see the module header on why an active tab must not be
  ## wider than an inactive one.
  if active: ActiveTabOpen & title & ActiveTabClose else: " " & title & " "

proc tabSpans*(tabs: seq[string]; active: int): seq[TabSpan] =
  ## Where each label sits, left to right.
  ##
  ## Computed for EVERY tab regardless of the strip's width, and clipped by the
  ## caller: a span that starts past the right edge is still the truthful
  ## answer to "where would tab 4 be", and `tabSpanAt` below is what decides
  ## whether a given column reaches it.
  result = @[]
  var cursor = 0
  for i, t in tabs:
    if i > 0:
      cursor += TabGapCells
    let w = textCells(tabLabel(t, i == active))
    result.add TabSpan(index: i, startCol: cursor, width: w)
    cursor += w

proc tabStripCells*(tabs: seq[string]; active: int): int =
  ## How many cells the labels occupy in total, gaps included. The boundary
  ## between "over a tab" and "over the filler rule" — and therefore between
  ## §4.2's `dzTabStrip` and `dzCentre`.
  let spans = tabSpans(tabs, active)
  if spans.len == 0: 0 else: spans[^1].startCol + spans[^1].width

proc tabSpanAt*(tabs: seq[string]; active, col: int): int =
  ## Which tab the RELATIVE column `col` is over, or -1 for a gap, for the
  ## filler past the last label, or for a column outside the strip.
  ##
  ## -1 rather than a nearest-tab guess: a gap cell is genuinely not over a
  ## tab, and a hit-test that rounded would make the strip's two halves behave
  ## differently for no reason a user could see.
  ##
  ## The UNSCROLLED table's answer. A click on a strip as drawn — scrolled
  ## when its labels do not fit — is read through `shownTabAt` instead.
  if col < 0:
    return -1
  for span in tabSpans(tabs, active):
    if col >= span.startCol and col < span.startCol + span.width:
      return span.index
  -1

proc tabSlotCaret*(tabs: seq[string]; active, slot: int): int =
  ## The RELATIVE column a drop caret is drawn at for insertion `slot`.
  ##
  ## `slot` is counted the way `lcMoveTab`'s index is: `0` is before the first
  ## tab, `tabs.len` is after the last. So the caret sits on the first cell of
  ## tab `slot`, and one cell past the end of the last label for the final
  ## slot. Clamped, so an out-of-range slot draws at an end rather than
  ## nowhere.
  let spans = tabSpans(tabs, active)
  if spans.len == 0:
    return 0
  if slot <= 0:
    return spans[0].startCol
  if slot >= spans.len:
    return spans[^1].startCol + spans[^1].width
  spans[slot].startCol

proc tabRow*(tabs: seq[string]; active, width: int): string =
  ## ` Variables   Timeline   Tracepoints ` — a stack's first row.
  ##
  ## CTUI-3 wrote this in `app/views/shell.nim` and PLAT-6 moved it here beside
  ## `tabSpans` — the table the hit-test reads. **IT IS ASSEMBLED FROM THAT
  ## TABLE.** The loop below owns no gap and no cursor of its own: it advances
  ## to the column `tabSpans` put each label at, so the painted strip is a
  ## rendering of the same values `tabSpanAt` and `tabSlotCaret` answer from.
  ## The two cannot disagree, which is a stronger statement than "they are
  ## asserted to agree" and is why the module header now says what the test has
  ## to do instead.
  ##
  ## Byte-identical to the traversal it replaces, and not by inspection:
  ## `tabSpans` places span 0 at column 0 and every later span exactly
  ## `TabGapCells` past the previous one's end, so filling to `startCol`
  ## produces the same single space the old `repeat(' ', TabGapCells)` did.
  ## CTUI-3's goldens and `tests/real_terminal/test_real_shell_geometry.nim`
  ## are what hold that to be true rather than this sentence.
  ##
  ## The active tab is NOT marked in this text (PLAT-47: the desktop's strip
  ## has no brackets and no rule; a tab is told apart by colour and weight).
  ## The painter styles `span.index == active` with `srTabActive`
  ## (`views/shell.paintTabRow`), which is the on-screen consequence of
  ## `LayoutNode.activate` that `test_layout_profiles.nim` and
  ## `test_layout_binding.nim` assert moves when `activate` is called.
  if width <= 0:
    return ""
  var line = ""
  var cursor = 0
  for span in tabSpans(tabs, active):
    while cursor < span.startCol:
      line.add ' '
      inc cursor
    line.add tabLabel(tabs[span.index], span.index == active)
    cursor = span.startCol + span.width
  # NO RULE THROUGH THE STRIP (PLAT-47): the rest of the row is the strip's
  # own surface, blank — the strip is a run of cells on the tab-bar surface,
  # not a line with labels on it. `fitCells` pads with spaces.
  fitCells(line, width)

proc tabStripFirst*(tabs: seq[string]; active, budget: int): int =
  ## The first tab index to render so that tab `active` is fully visible within
  ## `budget` cells.  Returns 0 when all labels fit or `active` is out of range.
  ## Call with `budget = width - 2` so both overflow indicators fit.
  if tabs.len == 0 or active < 0 or active >= tabs.len:
    return 0
  let spans = tabSpans(tabs, active)
  let rightEdge = spans[active].startCol + spans[active].width
  if rightEdge <= budget:
    return 0
  let minFirstCol = rightEdge - budget
  for i, s in spans:
    if s.startCol >= minFirstCol:
      return i
  max(0, spans.len - 1)

proc tabSpansFrom*(tabs: seq[string]; active, first, width: int): seq[TabSpan] =
  ## The visible tab spans when the strip starts from tab `first`.
  ## `startCol` values are relative to the strip's left edge — including a
  ## 1-cell left-indicator column when `first > 0`.
  ## Only spans fully or partially within `width` are included; a span that
  ## starts at or beyond `width` is omitted.
  let allSpans = tabSpans(tabs, active)
  if first >= allSpans.len:
    return @[]
  let leftW = if first > 0: 1 else: 0
  let offsetCol = allSpans[first].startCol
  for span in allSpans[first .. ^1]:
    let sc = span.startCol - offsetCol + leftW
    if sc >= width:
      break
    result.add TabSpan(index: span.index, startCol: sc,
                       width: min(span.width, width - sc))

type
  TabStripView* = object
    ## HOW A STRIP `width` CELLS WIDE SHOWS ITS TABS — scrolled or not — as
    ## ONE value that the painter (`views/shell.paintTabRow`) draws and the
    ## click-to-tab hit-test reads (`binding.tabAtCell`, `binding.stackTabAt`,
    ## the zoomed strip's press in `runtime`).
    ##
    ## A strip whose labels fit shows them all from its first cell, where
    ## `tabSpans` puts them. One whose labels do NOT fit SCROLLS: it shows the
    ## labels from tab `first` on — the first tab that keeps the ACTIVE one
    ## whole (`tabStripFirst`) — with `‹` on its first cell when tabs before
    ## `first` are hidden, and `›` on its last when a label after the window
    ## is cut or hidden.
    ##
    ## **WHY THE HIT-TEST READS THIS AND NOT `tabSpanAt`.** `tabSpanAt` answers
    ## from the UNSCROLLED table. Until this value existed only the painter
    ## applied the scroll, so after a strip scrolled by N tabs a click on the
    ## k-th tab DRAWN there activated the tab the unscrolled table puts under
    ## that column — tab k, or one hidden behind `‹` — instead of tab N + k.
    ## Read from one value, the offset, the marks and the clipping cannot come
    ## apart again; `app/tests/test_tab_strip_scroll_clicks.nim` holds the
    ## clicks to the strip the shell actually painted.
    width*: int
      ## The strip's width in cells: the pane's box (`cells.paneFrame`), the
      ## width the shell paints the strip at.
    scrolled*: bool
      ## The labels are wider than the strip, so it shows a window of them.
      ## Never below `MinScrolledStripCells`: a strip that narrow is clipped,
      ## not scrolled.
    first*: int
      ## The first tab drawn; 0 unless `scrolled`.
    leftMark*: bool
      ## `‹` is drawn on the strip's first cell: tabs before `first` are
      ## hidden.
    rightMark*: bool
      ## `›` is drawn on the strip's last cell: a label after the window is
      ## cut or hidden.
    spans*: seq[TabSpan]
      ## The labels drawn, left to right, RELATIVE to the strip's first column
      ## (one cell in when `leftMark`), clipped to `width`. A span can reach
      ## the cell `›` is drawn on; the painter styles it as the span says and
      ## then draws the mark there, and `tabAt` answers the mark, not the tab.

const
  MinScrolledStripCells* = 4
    ## The narrowest strip that scrolls: room for `‹`, `›` and two cells of a
    ## label between them. A narrower one is clipped at its edge instead.

proc tabStripView*(tabs: seq[string]; active, width: int): TabStripView =
  ## The strip as shown at `width` cells — see `TabStripView`.
  ##
  ## The painter adds one case of its own: while a drag's tab-drop placeholder
  ## is open in this strip it draws the UNSCROLLED labels with the gap among
  ## them (`paintTabRow`'s `gapAt`). That is a drag's feedback, and no click
  ## reads a strip in that state.
  result = TabStripView(width: max(0, width))
  result.scrolled = width >= MinScrolledStripCells and
                    tabStripCells(tabs, active) > width
  if not result.scrolled:
    result.spans = tabSpansFrom(tabs, active, 0, width)
    return
  # `width - 2`: the active label must end before the cell `›` may take, and
  # start after the one `‹` takes (`tabStripFirst`).
  result.first = tabStripFirst(tabs, active, width - 2)
  result.leftMark = result.first > 0
  result.spans = tabSpansFrom(tabs, active, result.first, width)
  # `›` when the LAST label would end past the strip, measured from where the
  # window puts tab `first` (one cell in when `‹` is drawn).
  let all = tabSpans(tabs, active)
  if result.first < all.len:
    let leftW = if result.leftMark: 1 else: 0
    let lastEnd = all[^1].startCol - all[result.first].startCol + leftW +
                  all[^1].width
    result.rightMark = lastEnd > width

proc tabAt*(view: TabStripView; col: int): int =
  ## Which tab is DRAWN at the RELATIVE column `col` of the strip, or -1: a
  ## gap, the filler past the last label, a column outside the strip, or a
  ## cell `‹` or `›` is drawn on. A mark is not a tab — the tab the unscrolled
  ## table puts under it is hidden — so a click there activates nothing.
  if col < 0 or col >= view.width:
    return -1
  if (view.leftMark and col == 0) or
     (view.rightMark and col == view.width - 1):
    return -1
  for span in view.spans:
    if col >= span.startCol and col < span.startCol + span.width:
      return span.index
  -1

proc shownTabAt*(tabs: seq[string]; active, width, col: int): int =
  ## `tabAt` over the strip `width` cells wide: the click-to-tab mapping of a
  ## strip as it is drawn, scrolled or not.
  tabStripView(tabs, active, width).tabAt(col)
