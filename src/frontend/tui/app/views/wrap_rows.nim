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
## the window where it is, and so does a caret a scroll key left where it was:
## the pane then plans without it (`EditPaneModel.rowsHeld`,
## `SourcePaneModel.rowsHeld`), because only a caret move moves the view.
##
## Columns here are the terminal's VIEW columns (a tab is one cell, a wide
## glyph two: `styled_row.cellWidthOf`), the units every band and caret of
## both panes is given in. Rows are broken by BYTES, so a row is always a
## slice of its line.

from codetracer_embed import WordWrapMode, wrapColumnsFor, wrapRowsOf,
  rowOfByte, DisplayRow, ColumnPolicy, DefaultColumnPolicy, expandTabs,
  LineRowCount
import ./styled_row

export WordWrapMode, wrapColumnsFor, wrapRowsOf, rowOfByte, DisplayRow,
  ColumnPolicy, DefaultColumnPolicy, expandTabs, LineRowCount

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

proc rowCounter*(textOf: RowText; columns: int;
                 policy: ColumnPolicy): LineRowCount =
  ## How many body rows `planPaneRows` gives each line at `columns` view
  ## columns: the measure a pane hands `editing_core.scrollViewport`, so a
  ## page or a half page of a wrapping pane moves over exactly the rows the
  ## pane draws (`rowsOfLine`, the plan's own rows).
  result = proc(line: int): int =
    let (held, text) = textOf(line)
    rowsOfLine(line, held, text, columns, policy).len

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

proc planPaneRows*(top, lineCount, bodyRows, columns: int;
                   policy: ColumnPolicy; textOf: RowText;
                   caretLine = 0; caretView = -1): seq[PaneRow] =
  ## The `bodyRows` rows a pane draws from logical line `top`, moved down by
  ## whole lines when the caret's row (`caretLine`, 0-based `caretView`)
  ## would fall below them. Rows past the file's last line are `line: 0`.
  if bodyRows <= 0:
    return
  var first = max(1, top)
  var skip = 0
  # Only a caret the unwrapped pane would show (its line among the `bodyRows`
  # lines from the top) moves the plan: after the wheel scrolled the caret
  # away, the user's window is theirs, as it is without wrap.
  if caretLine >= first and caretLine < first + bodyRows and
     caretLine <= lineCount and caretView >= 0:
    # Rows from `first` to the caret's row inclusive.
    var heights: seq[int] = @[]
    var total = 0
    for line in first .. caretLine:
      let (held, text) = textOf(line)
      let rows = rowsOfLine(line, held, text, columns, policy)
      if line == caretLine:
        var k = 0
        for r in rows:
          if r.holds(caretView): k = r.k
        heights.add k + 1
        total += k + 1
      else:
        heights.add rows.len
        total += rows.len
    var dropped = 0
    while total > bodyRows and first < caretLine:
      total -= heights[dropped]
      inc dropped
      inc first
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
    inc line

func rowIndexOf*(plan: openArray[PaneRow]; line, viewCol: int): int =
  ## The plan's index of the row drawing `viewCol` of `line`, -1 if none.
  result = -1
  for i, r in plan:
    if r.line == line and r.holds(viewCol):
      return i
