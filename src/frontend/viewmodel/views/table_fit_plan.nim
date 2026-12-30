## views/table_fit_plan.nim — the table panes' fit, from a front-end's
## measurements to what it writes on its elements (Horizontal-Overflow.md
## §5.5), for every renderer that lays the panes out as the browser does.
##
## The decision is the shared solver's (`viewmodels/table_fit`). What a
## front-end measures differs — the browser asks the DOM
## (`views/table_fit_dom`), a native renderer asks its own layout
## (`views/table_fit_native`) — but once measured, every front-end turns the
## measurements into the same decision and the same projection here:
##
##   * the Call Trace: each drawn row's text left, call box left, callee
##     name, whole text and character width (`CallRowGeometry`) give the
##     composite column's fit, and every call box's `max-width`
##     (`planCallTraceFit`);
##   * the State pane: each value row's fixed parts, value and character
##     width (`StateRowGeometry`) give its fit (`planStateFit`);
##   * either pane's scroller: the mode it carries (`data-ct-fit`) and how
##     wide its rows are laid out (`CallTraceFitPlan.layoutPx`);
##   * a table cell (Part B, §5.1): whether its drawn text is cut at its
##     width, so it is marked `data-ct-cut` and drawn with its `…`
##     (`cellIsCut`, the decision `views/table_overflow_dom.fitPass` makes).
##
## Pure; C and JavaScript backends.

import std/math

import ../viewmodels/table_fit
from ../viewmodels/table_overflow import fitCell

export table_fit

const
  TableFitAttribute* = "data-ct-fit"
    ## The solver's mode, on the element that scrolls.
  CalleeAttribute* = "data-ct-callee"
    ## On a call row's box: its callee's name (the floor keeps it whole).
  CallFullTextAttribute* = "data-ct-full"
    ## On a call row's box: the row's whole text.
  ScrubberPx* = 8
    ## The list scrubber over a scroller's right edge (`list_scrubber.styl`,
    ## PANEL_SCROLLBAR_SIZE): not room for text.
  CallRevealMaxCells* = 320
    ## D-123: how far the Call Trace's sideways scroll reaches into a row's
    ## text, in characters (about three panes of a wide window).
  CallRevealSlackCells* = 4
    ## D-123 (part 87): room past the widest row at the far right of the
    ## scroll, about the `…` marker's width (`table_overflow.styl`: 1.5em of
    ## padding and the glyph). Laid out to the row's exact estimated width,
    ## the widest rows kept their `…` there: a cut row draws its marker, the
    ## marker makes the row overflow, so the row stayed cut (seen on Linux,
    ## where a character is 9.79px and the estimate's 10px left no spare).
  FallbackCharPx* = 8.0
    ## A character's width when none was measured (the browser's fallback).
  TableCellAttribute* = "data-ct-cell"
    ## `<pane>|<key>|<column>` on a table cell (`views/table_overflow_dom`).
  TableTextAttribute* = "data-ct-text"
    ## The text a cell draws, when it is not its own text content.
  TableCutAttribute* = "data-ct-cut"
    ## On a cell drawn cut: its column (HO-8); the stylesheet draws its `…`.

type
  CallRowGeometry* = object
    ## One drawn Call Trace row, measured in CSS pixels from the row's left.
    textLeftPx*: float
      ## Where the call's text (`.call-text`) starts: the indent and toggle.
    boxLeftPx*: float
      ## Where the call box (`.call-child-box`) starts.
    charPx*: float
      ## One character of the call text's font.
    calleeRunes*: int
      ## The callee's name, in characters (`data-ct-callee`).
    wholeRunes*: int
      ## The row's whole text, in characters (`data-ct-full`).

  CallTraceFitPlan* = object
    ## What a front-end writes on the Call Trace after measuring it.
    fit*: TableFit
    layoutPx*: int
      ## The width the rows are laid out to: the pane in FIT and SHRINK,
      ## the widest floor in SCROLL.
    boxMaxWidthPx*: seq[int]
      ## Each measured row's call box `max-width`, in row order: it ends at
      ## the column's edge, past which its text is cut.
    # D-123 (Nikolay, 2026-12-26): CUT ROWS AND A SIDEWAYS SCROLL, together.
    # The rows stay cut with `…` at the pane's right edge, as above; the list
    # also scrolls sideways whenever a row is cut, as wide as its widest
    # whole row, and the cut follows the pane's right edge as the list
    # scrolls (the front-end adds its sideways scroll to `edgeMaxWidthPx`),
    # so scrolling right reveals the rest of every cut row. The desktop draws
    # these; a native renderer still draws the fields above.
    scrolls*: bool
      ## Some row shown is cut (its whole text is wider than the pane): the
      ## list scrolls sideways (SHRINK and SCROLL).
    revealPx*: int
      ## How wide the rows are laid out while the list `scrolls`: its widest
      ## row, each counted up to `CallRevealMaxCells` characters of its text,
      ## so the far right end of the scroll shows every row whole up to that
      ## many characters. A longer row still ends in `…` there; its whole
      ## text is on hover and under it (§5.3). Without the cap one huge
      ## argument (a 1735-character array in the showcase trace) made the
      ## scroll 17,000 px wide and its thumb a sliver for every other row.
    edgeMaxWidthPx*: seq[int]
      ## Each measured row's call box `max-width` with the list at its left
      ## edge, in row order: it ends at the pane's right edge.

  StateRowGeometry* = object
    ## One State value row, measured in CSS pixels.
    fixedPx*: float
      ## Everything in the row that is not its value (indent, name, type,
      ## controls).
    charPx*: float
      ## One character of the value's font.
    valueRunes*: int
      ## The value's text, in characters.
    valueFloorCells*: int
      ## The value's floor in characters, `…` included, where the row cuts
      ## its name too (the web Variables pane, D-120: the whole value up to
      ## 8 characters, else 3 and `…`).  0: the shared floor
      ## (`VariableValueFloorCells` and `…`), and `fixedPx` holds the whole
      ## name.

func cellUnit*(charPx: float): int =
  ## The pixels a cell counts for: one character, rounded, at least 1.
  max(1, int(round(max(1.0, charPx))))

func tableViewportPx*(clientWidthPx: float): int =
  ## What a scroller gives its rows: its client width less the scrubber
  ## drawn over its right edge.
  max(0, int(clientWidthPx) - ScrubberPx)

proc planCallTraceFit*(rows: openArray[CallRowGeometry];
                       clientWidthPx: float): CallTraceFitPlan =
  ## §5.5.3 / §5.5.5 over the drawn rows: decided by the shared solver, and
  ## each call box cut at the column's edge. No rows: nothing to decide
  ## (an empty plan, which a front-end does not project).
  if rows.len == 0:
    return
  var composite = newSeqOfCap[CompositeRow](rows.len)
  for row in rows:
    composite.add callFitRow(int(round(row.textLeftPx)), row.calleeRunes,
                             row.wholeRunes, cellUnit(row.charPx))
  let viewport = tableViewportPx(clientWidthPx)
  result.fit = compositeFit(composite, viewport, "call")
  result.layoutPx =
    if result.fit.overflows: result.fit.compositeWidth else: viewport
  result.boxMaxWidthPx = newSeqOfCap[int](rows.len)
  for row in rows:
    result.boxMaxWidthPx.add max(0, result.layoutPx - int(round(row.boxLeftPx)))
  # D-123: the reveal. `needPref` is the widest whole row (the composite
  # column's preferred width), in the same pixels as the floors; the scroll
  # reaches each row's text up to `CallRevealMaxCells`.
  var reveal = viewport
  for row in rows:
    reveal = max(reveal, int(round(row.textLeftPx)) +
                         (min(row.wholeRunes, CallRevealMaxCells) +
                          CallRevealSlackCells) * cellUnit(row.charPx))
  result.scrolls = result.fit.needPref > viewport and reveal > viewport
  result.revealPx = if result.scrolls: reveal else: viewport
  result.edgeMaxWidthPx = newSeqOfCap[int](rows.len)
  for row in rows:
    result.edgeMaxWidthPx.add max(0, viewport - int(round(row.boxLeftPx)))

proc planStateFit*(rows: openArray[StateRowGeometry];
                   clientWidthPx: float): TableFit =
  ## §5.5.3: each value row's floor is what is not its value and the
  ## value's first cells.
  var composite = newSeqOfCap[CompositeRow](rows.len)
  for row in rows:
    let unit = cellUnit(row.charPx)
    if row.valueFloorCells > 0:
      # D-120: the floor the row's own CSS keeps (`state.styl`); a cut value
      # keeps `valueFloorCells - 1` characters and its `…`.
      let head =
        if row.valueFloorCells < row.valueRunes: row.valueFloorCells - 1
        else: row.valueRunes
      composite.add compositeRow(int(round(row.fixedPx)), head * unit,
                                 row.valueRunes * unit, unit)
    else:
      composite.add variableFitRow(int(round(row.fixedPx)), row.valueRunes,
                                   unit)
  compositeFit(composite, tableViewportPx(clientWidthPx), "row")

func rowAdvancePx*(tops: openArray[float]; firstHeight: float): float =
  ## The rows' ADVANCE — one row's top to the next — averaged over the drawn
  ## rows, so a sub-pixel advance is recovered exactly rather than rounded
  ## per row. With one row its height is all there is; with none, 0.
  case tops.len
  of 0: 0.0
  of 1: firstHeight
  else: (tops[^1] - tops[0]) / float(tops.len - 1)

func cellsIn*(widthPx, charPx: float): int =
  ## How many characters of its font a cell `widthPx` wide holds: its
  ## FRACTIONAL width over one character's (a text that exactly fits is not
  ## cut by a rounded pixel), as `table_overflow_dom.cellsOf` counts them.
  max(0, int(floor((widthPx + 0.5) / max(1.0, charPx))))

func cellColumn*(cellKey: string): string =
  ## The column of a `<pane>|<key>|<column>` cell key — its third
  ## `|`-separated part, as the browser splits it — or "" when malformed.
  var bars = 0
  for c in cellKey:
    if c == '|':
      inc bars
      if bars == 3: break
    elif bars == 2:
      result.add c

proc cellIsCut*(drawn: string; widthPx, charPx: float): bool =
  ## §5.1: whether a cell drawing `drawn` in `widthPx` is cut — the shared
  ## fit's verdict (`table_overflow.fitCell`), cut at its end.
  fitCell(drawn, cellsIn(widthPx, charPx)).truncated
