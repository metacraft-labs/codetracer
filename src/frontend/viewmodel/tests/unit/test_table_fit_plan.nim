## test_table_fit_plan.nim — the table panes' fit from a front-end's
## measurements to what it writes (`views/table_fit_plan`), which the browser
## (`views/table_fit_dom`) and a native renderer (`views/table_fit_native`)
## share:
##
##   * the Call Trace: the mode is the shared solver's over the rows' floors
##     (indent + callee name + `…`) and whole widths; in FIT and SHRINK the
##     rows are laid out to the pane less the scrubber, in SCROLL to the
##     widest floor; every call box ends at that one edge, so a row indented
##     deeper gets a narrower box by exactly its extra indent (without it a
##     deep row ran past the pane by its indent);
##   * the State pane: the same three modes over `name: value` rows;
##   * the units: a character rounds to whole pixels and never below 1, the
##     viewport is the client width less the scrubber and never negative;
##   * the rows' advance, averaged over the drawn rows;
##   * a cut cell (§5.1): the characters a width holds (fractional, so a text
##     that exactly fits is not cut), the shared fit's verdict on its drawn
##     text, and the column its key names.
##
## No mocks: pure values. Runs on the C and the JS backends.

import std/unittest
import ../../../../common/assertion_tally

import ../../views/table_fit_plan

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 65

proc callRows(): seq[CallRowGeometry] =
  ## Two rows of the same call text, the second three levels deeper (8 px
  ## each): a 10-character callee in a 40-character text, 10 px a character.
  @[CallRowGeometry(textLeftPx: 30.0, boxLeftPx: 10.0, charPx: 10.0,
                    calleeRunes: 10, wholeRunes: 40),
    CallRowGeometry(textLeftPx: 54.0, boxLeftPx: 34.0, charPx: 10.0,
                    calleeRunes: 10, wholeRunes: 40)]
  # Floors: 30 + 100 + 10 = 140 and 54 + 100 + 10 = 164.
  # Whole:  30 + 400 = 430 and 54 + 400 = 454.

suite "the Call Trace's fit, from measured rows":

  test "no rows: nothing to decide or project":
    let plan = planCallTraceFit([], 500.0)
    ck plan.boxMaxWidthPx.len == 0
    ck plan.layoutPx == 0

  test "FIT: the rows are laid out to the pane less the scrubber":
    let plan = planCallTraceFit(callRows(), 508.0)
    ck plan.fit.mode == fmFit
    ck plan.layoutPx == 500
    ck plan.boxMaxWidthPx == @[490, 466]

  test "SHRINK: the pane, cut past every row's floor":
    let plan = planCallTraceFit(callRows(), 308.0)
    ck plan.fit.mode == fmShrink
    ck plan.layoutPx == 300
    ck plan.boxMaxWidthPx == @[290, 266]

  test "SCROLL: the widest floor, wider than the pane":
    let plan = planCallTraceFit(callRows(), 108.0)
    ck plan.fit.mode == fmScroll
    ck plan.fit.overflows
    ck plan.layoutPx == 164
    ck plan.boxMaxWidthPx == @[154, 130]

  test "D-123: FIT, nothing cut: no sideways scroll":
    let plan = planCallTraceFit(callRows(), 508.0)
    ck not plan.scrolls
    ck plan.revealPx == 500
    ck plan.edgeMaxWidthPx == @[490, 466]

  test "D-123: SHRINK, rows cut at the pane AND the list scrolls to the widest whole row":
    let plan = planCallTraceFit(callRows(), 308.0)
    ck plan.scrolls
    ck plan.revealPx == 454 + CallRevealSlackCells * 10
    ck plan.edgeMaxWidthPx == @[290, 266]

  test "D-123: SCROLL, cut at the pane's edge too, not past it":
    let plan = planCallTraceFit(callRows(), 108.0)
    ck plan.scrolls
    ck plan.revealPx == 454 + CallRevealSlackCells * 10
    ck plan.edgeMaxWidthPx == @[90, 66]

  test "part 87: the far right leaves room for the `…` past the widest row":
    for width in [50.0, 108.0, 308.0]:
      let rows = callRows()
      let plan = planCallTraceFit(rows, width)
      let farRight = plan.revealPx - tableViewportPx(width)
      var room = true
      for i, row in rows:
        let wholePx = int(row.textLeftPx) - int(row.boxLeftPx) +
                      row.wholeRunes * cellUnit(row.charPx)
        if plan.edgeMaxWidthPx[i] + farRight < wholePx + CallRevealSlackCells * 10:
          room = false
      ck room

  test "D-123: scrolled to the far right, every row is whole":
    for width in [50.0, 108.0, 308.0, 460.0]:
      let rows = callRows()
      let plan = planCallTraceFit(rows, width)
      let farRight = plan.revealPx - tableViewportPx(width)
      var whole = true
      for i, row in rows:
        let wholePx = int(row.textLeftPx) - int(row.boxLeftPx) +
                      row.wholeRunes * cellUnit(row.charPx)
        if plan.edgeMaxWidthPx[i] + farRight < wholePx:
          whole = false
      ck whole

  test "D-123: one huge row does not stretch the scroll past the cap":
    let rows = @[
      CallRowGeometry(textLeftPx: 30.0, boxLeftPx: 10.0, charPx: 10.0,
                      calleeRunes: 10, wholeRunes: 40),
      CallRowGeometry(textLeftPx: 30.0, boxLeftPx: 10.0, charPx: 10.0,
                      calleeRunes: 10, wholeRunes: 1735)]
    let plan = planCallTraceFit(rows, 308.0)
    ck plan.scrolls
    ck plan.revealPx == 30 + (CallRevealMaxCells + CallRevealSlackCells) * 10

  test "every call box ends at one edge, whatever its indent":
    for width in [0.0, 50.0, 108.0, 200.0, 308.0, 508.0, 1200.0]:
      let rows = callRows()
      let plan = planCallTraceFit(rows, width)
      var sameEdge = true
      for i, row in rows:
        if int(row.boxLeftPx) + plan.boxMaxWidthPx[i] != plan.layoutPx:
          sameEdge = false
      ck sameEdge

  test "a box past the edge is given no width rather than a negative one":
    let plan = planCallTraceFit(
      [CallRowGeometry(textLeftPx: 2.0, boxLeftPx: 0.0, charPx: 10.0,
                       calleeRunes: 1, wholeRunes: 1),
       CallRowGeometry(textLeftPx: 2.0, boxLeftPx: 900.0, charPx: 10.0,
                       calleeRunes: 1, wholeRunes: 1)], 108.0)
    ck plan.boxMaxWidthPx[1] == 0

suite "the State pane's fit, from measured rows":

  proc stateRows(): seq[StateRowGeometry] =
    # Floor 100 + 8 × 10 + 10 = 190; whole 100 + 20 × 10 = 300.
    @[StateRowGeometry(fixedPx: 100.0, charPx: 10.0, valueRunes: 20)]

  test "FIT, SHRINK and SCROLL at the floor and the whole width":
    ck planStateFit(stateRows(), 308.0).mode == fmFit
    ck planStateFit(stateRows(), 250.0).mode == fmShrink
    let scroll = planStateFit(stateRows(), 150.0)
    ck scroll.mode == fmScroll
    ck scroll.compositeWidth == 190

  test "D-120: the web pane's own value floor, its name already counted cut":
    # Floor 100 + 3 × 10 + 10 (`…`) = 140: what scrolled at 150 now fits.
    let cut = @[StateRowGeometry(fixedPx: 100.0, charPx: 10.0, valueRunes: 20,
                                 valueFloorCells: 4)]
    ck planStateFit(cut, 150.0).mode == fmShrink
    let scroll = planStateFit(cut, 140.0)
    ck scroll.compositeWidth == 140
    # A short value is whole in its floor, with no `…`: 100 + 5 × 10.
    let short = @[StateRowGeometry(fixedPx: 100.0, charPx: 10.0, valueRunes: 5,
                                   valueFloorCells: 5)]
    ck planStateFit(short, 140.0).compositeWidth == 150

suite "the units a front-end measures in":

  test "a character is whole pixels, at least one":
    ck cellUnit(9.6) == 10
    ck cellUnit(9.4) == 9
    ck cellUnit(0.3) == 1

  test "the viewport is the client width less the scrubber, never negative":
    ck tableViewportPx(100.9) == 92
    ck tableViewportPx(3.0) == 0

  test "the rows' advance is averaged over the drawn rows":
    ck rowAdvancePx([], 0.0) == 0.0
    ck rowAdvancePx([40.0], 25.0) == 25.0
    ck rowAdvancePx([0.0, 25.0, 50.0], 25.0) == 25.0
    ck rowAdvancePx([0.0, 25.5, 51.0, 76.5], 25.0) == 25.5

suite "a cut cell (§5.1), from its measured width":

  test "the characters a width holds":
    ck cellsIn(100.0, 10.0) == 10
    ck cellsIn(99.6, 10.0) == 10
    ck cellsIn(99.4, 10.0) == 9
    ck cellsIn(-5.0, 10.0) == 0

  test "cut when the drawn text does not fit, whole when it does":
    ck not cellIsCut("0123456789", 100.0, 10.0)
    ck cellIsCut("0123456789A", 100.0, 10.0)
    ck cellIsCut("x", 0.0, 10.0)
    ck not cellIsCut("", 0.0, 10.0)

  test "the column of a cell key":
    ck cellColumn("call-trace|12|call") == "call"
    ck cellColumn("variables|a.b|value") == "value"
    ck cellColumn("malformed") == ""

whenEveryTestRan "the suite ran every assertion":
  check CHECKS == ExpectedAssertions
