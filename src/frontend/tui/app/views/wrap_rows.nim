## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/views/wrap_rows.nim — soft word wrap's ROW PLAN for the terminal's two
## editor panes (the Edit pane and the Debug-mode source pane).
##
## While the shown file wraps (`viewmodels/word_wrap_setting`), a pane does
## not draw one line per body row: each line takes the rows
## `wrapRowsOf(text, columns, policy)` breaks it into — the same rows the
## editing core's display motions move over. This module turns a pane's
## logical top line into the list of body rows to paint, and the painter, the
## click read-back and the hover read-back all walk that one list, so they
## cannot disagree about which text a screen row holds.
##
## THE CARET STAYS ON SCREEN. A wrapped line can be taller than the rows left
## below it, so the logical top a pane was given (the buffer's, or
## `SourceVM`'s window) may leave the caret's row below the last body row.
## The plan then starts further down — by the fewest whole lines that bring
## the caret's row onto the screen, or inside the caret's line when that
## line alone is taller than the pane — which is the minimal scroll the
## unwrapped panes make, counted in display rows. A caret whose line the
## unwrapped pane would not show either (the wheel moved the window) leaves
## the window where it is.
##
## Columns here are the terminal's VIEW columns (a tab is one cell, a wide
## glyph two: `styled_row.cellWidthOf`), the units every band and caret of
## both panes is given in. Rows are broken by BYTES, so a row is always a
## slice of its line.
##
## A FOLDED LINE HAS NO ROW. The lines a fold hides (`EditorFolds.hidden`,
## from `editor_surface.foldsOf`: the desktop's own calls) are skipped by
## both plans — `planPaneRows` under wrap, `drawnLineAt` without — so the
## painter and the read-backs, which walk one plan, agree that the row below
## a folded head holds the first line after the block.

from codetracer_embed import WordWrapMode, wrapColumnsFor, wrapRowsOf,
  rowOfByte, DisplayRow, ColumnPolicy, DefaultColumnPolicy, expandTabs
import ./styled_row
from ../../../../common/view_vocabulary/editor_rows import EditorFolds,
  isHiddenLine, isFoldHead, shownLineFrom, lastShownLine

export WordWrapMode, wrapColumnsFor, wrapRowsOf, rowOfByte, DisplayRow,
  ColumnPolicy, DefaultColumnPolicy, expandTabs
export EditorFolds, isHiddenLine, isFoldHead, shownLineFrom, lastShownLine

type
  PaneRow* = object
    ## One body row of a wrapping pane.
    line*: int
      ## 1-based line; 0 for a row past the end of the file.
    k*: int
      ## Which of the line's rows (0 is the one carrying the number).
    rows*: int
      ## How many rows the line has.
    startByte*, endByte*: int
      ## The row's slice of its line.
    viewStart*, viewEnd*: int
      ## The row's first view column (0-based) and the one after its last.

  RowText* = proc(line: int): tuple[held: bool; text: string]
    ## A line's text, and whether the pane holds it (a line still loading is
    ## drawn on one row).

func isLast*(r: PaneRow): bool = r.k == r.rows - 1

func bandWidth*(r: PaneRow; codeW: int): int =
  ## How far a band (a selection, a find match, a squiggle) may reach on this
  ## row: to the row's end on a row the line continues past, to the code's
  ## edge on its last row (where a selection covering the line break shows).
  if r.isLast: codeW else: min(codeW, r.viewEnd - r.viewStart)

proc rowsOfLine*(line: int; held: bool; text: string; columns: int;
                 policy: ColumnPolicy): seq[PaneRow] =
  if not held:
    return @[PaneRow(line: line, k: 0, rows: 1)]
  let display = wrapRowsOf(text, columns, policy)
  for k, d in display:
    # The row's columns as `wrapRowsOf` measured them, at `policy` — the
    # columns the row's text is drawn in (`rowCellsText`), tabs included.
    let vs = d.startColumn
    let ve = vs + d.width - d.indent
    result.add PaneRow(line: line, k: k, rows: display.len,
                       startByte: d.startByte, endByte: d.endByte,
                       viewStart: vs, viewEnd: ve)

proc rowCellsText*(text: string; r: PaneRow; policy: ColumnPolicy;
                   cols: int): string =
  ## What a wrapping pane draws for row `r` of the line `text`: its bytes with
  ## the tabs expanded at the line's own tab stops, at most `cols` cells.
  let a = min(r.startByte, text.len)
  let b = min(r.endByte, text.len)
  cellSlice(expandTabs(text[a ..< b], policy, r.viewStart), 0, cols)

func holds*(r: PaneRow; viewCol: int): bool =
  ## Whether the caret at 0-based view column `viewCol` of the line is drawn
  ## on this row: a row's end is the next row's start.
  viewCol >= r.viewStart and (r.isLast or viewCol < r.viewEnd)

func drawnLineAt*(top, index: int;
                  hidden: openArray[tuple[first, last: int]]): int =
  ## The line an UNWRAPPED pane draws on its body row `index` (0-based) when
  ## its window starts at `top`: one line per row, the lines a fold hides
  ## skipped. With no fold this is `top + index`, the arithmetic the panes
  ## always did; a line number past the file's end is returned as such, and
  ## the caller draws it blank.
  result = top
  if result >= 1:
    result = shownLineFrom(hidden, result)
  for _ in 0 ..< index:
    inc result
    if result >= 1:
      result = shownLineFrom(hidden, result)

proc planPaneRows*(top, lineCount, bodyRows, columns: int;
                   policy: ColumnPolicy; textOf: RowText;
                   caretLine = 0; caretView = -1;
                   hidden: openArray[tuple[first, last: int]] = []):
                   seq[PaneRow] =
  ## The `bodyRows` rows a pane draws from logical line `top`, moved down by
  ## whole lines when the caret's row (`caretLine`, 0-based `caretView`)
  ## would fall below them. Rows past the file's last line are `line: 0`.
  ## The lines in `hidden` (1-based ranges, a fold's) have no rows.
  if bodyRows <= 0:
    return
  var first = shownLineFrom(hidden, max(1, top))
  var skip = 0
  # Only a caret the unwrapped pane would show (its line among the `bodyRows`
  # lines drawn from the top) moves the plan: after the wheel scrolled the
  # caret away, the user's window is theirs, as it is without wrap.
  if caretLine >= first and
     caretLine <= drawnLineAt(first, bodyRows - 1, hidden) and
     not hidden.isHiddenLine(caretLine) and
     caretLine <= lineCount and caretView >= 0:
    # The drawn lines from `first` to the caret's, with the rows each takes
    # (the caret's line up to the caret's row inclusive).
    var shown: seq[int] = @[]
    var heights: seq[int] = @[]
    var total = 0
    var line = first
    while line <= caretLine:
      let (held, text) = textOf(line)
      let rows = rowsOfLine(line, held, text, columns, policy)
      var h = rows.len
      if line == caretLine:
        var k = 0
        for r in rows:
          if r.holds(caretView): k = r.k
        h = k + 1
      shown.add line
      heights.add h
      total += h
      line = shownLineFrom(hidden, line + 1)
    var dropped = 0
    while total > bodyRows and first < caretLine:
      total -= heights[dropped]
      inc dropped
      first = shown[dropped]
    # The caret's line alone is taller than the pane: start inside it.
    skip = max(0, total - bodyRows)
  var line = first
  while result.len < bodyRows:
    if line < 1 or line > lineCount:
      result.add PaneRow(line: 0)
      inc line
      continue
    let (held, text) = textOf(line)
    for r in rowsOfLine(line, held, text, columns, policy):
      if result.len >= bodyRows: break
      if line == first and r.k < skip: continue
      result.add r
    line = shownLineFrom(hidden, line + 1)

func foldMarkerCell*(folds: EditorFolds; line, endView, rowLeft,
                     codeW: int): int =
  ## The 0-based code cell an editor pane draws the fold marker of `line` in
  ## — one blank cell after its text, which ends at view column `endView`,
  ## on a row drawn from view column `rowLeft` — or -1 when `line` is not a
  ## drawn folded head or the cell is outside the pane's `codeW` code cells.
  ## Both editor panes place it by this one rule.
  if not folds.isFoldHead(line):
    return -1
  let cell = endView - rowLeft + 1
  if cell < 0 or cell >= codeW: -1 else: cell

func rowIndexOf*(plan: openArray[PaneRow]; line, viewCol: int): int =
  ## The plan's index of the row drawing `viewCol` of `line`, -1 if none.
  result = -1
  for i, r in plan:
    if r.line == line and r.holds(viewCol):
      return i
