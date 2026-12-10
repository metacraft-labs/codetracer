## test_scratchpad_pane.nim — the terminal scratchpad's row button
## (Project-Definitions.md §7.1): `[Compare in full]` on a row whose
## comparison saw only a prefix of its two samples, `[Cancel]` while a full
## comparison runs. The button is drawn at the row's right edge, and a press
## is read back by the same arithmetic (`scratchpadHitAt`), so what is drawn
## and what is pressed cannot disagree.

import std/[strutils, unittest]

import ../layout/cells
import ../views/scratchpad_pane
import ../views/styled_row

const Area = CellArea(col: 0, row: 0, width: 60, height: 4)

proc model(action: ScratchpadRowAction): ScratchpadPaneModel =
  ScratchpadPaneModel(loaded: true, rows: @[
    ScratchpadPaneRow(expression: "xs",
      value: "[0.25, 1.25, 2.25]  = equal over the first 4088 bytes by " &
             "project code (.codetracer/diff.wasm)",
      action: action),
    ScratchpadPaneRow(expression: "n", value: "3")])

proc painted(area: CellArea; m: ScratchpadPaneModel; row: int): string =
  var g = newStyledGrid(area.width, area.height)
  discard paintScratchpad(g, area, m)
  g.rowText(row).strip(leading = false)

suite "the scratchpad row's button (Project-Definitions.md §7.1)":

  test "a prefix-only row ends in [Compare in full] at its right edge":
    check painted(Area, model(sraCompareInFull), 1).endsWith(
      "[Compare in full]")
    check painted(Area, model(sraCompareInFull), 1).startsWith(
      ScratchpadCloseGlyph & " xs: [0.25")
    # The row with nothing to compare in full has no button.
    check "[" notin painted(Area, model(sraCompareInFull), 2)
    check painted(Area, model(sraNone), 1).find("[Compare") < 0

  test "a press on the button is the button's, and beside it the row's":
    let m = model(sraCompareInFull)
    let first = Area.width - ScratchpadActionLabels[sraCompareInFull].len
    check m.scratchpadHitAt(Area, 1, first).action == sraCompareInFull
    check m.scratchpadHitAt(Area, 1, first).row == 0
    check m.scratchpadHitAt(Area, 1, Area.width - 1).action == sraCompareInFull
    check m.scratchpadHitAt(Area, 1, first - 1).action == sraNone
    check m.scratchpadHitAt(Area, 1, first - 1).row == 0
    check m.scratchpadHitAt(Area, 1, 0).close
    check m.scratchpadHitAt(Area, 1, 0).action == sraNone
    check m.scratchpadHitAt(Area, 2, first).action == sraNone
    check m.scratchpadHitAt(Area, 2, first).row == 1

  test "a running comparison offers [Cancel]":
    check painted(Area, model(sraCancel), 1).endsWith("[Cancel]")
    let first = Area.width - ScratchpadActionLabels[sraCancel].len
    check model(sraCancel).scratchpadHitAt(Area, 1, first).action == sraCancel
    check model(sraCancel).scratchpadHitAt(Area, 1, first - 1).action ==
      sraNone

  test "a pane too narrow for the button draws none and has none to press":
    let narrow = CellArea(col: 0, row: 0, width: 12, height: 4)
    check "[Compare" notin painted(narrow, model(sraCompareInFull), 1)
    for c in 0 ..< narrow.width:
      check model(sraCompareInFull).scratchpadHitAt(narrow, 1, c).action ==
        sraNone
