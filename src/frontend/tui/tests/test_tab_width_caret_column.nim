## test_tab_width_caret_column.nim — on a tab-indented file the terminal's
## Edit pane draws the caret where the editing core says it is.
##
## codetracer-pm issue 2026-12-01, "native editors draw a tab as one column
## while motions measure it as four", and `GUI/Editor-Configuration-Options.md`
## G1. The editing core measures goal columns with a tab stop of 4
## (`selection.DefaultColumnPolicy`); the pane drew a tab as ONE cell. On
## `"\tx"` the caret after `x` is at column 5 to the core and was drawn at
## cell 2; a Down onto a plain line then landed at column 5 there, and the
## caret jumped three cells sideways on screen though the user pressed Down.
##
## The cases drive the shipped buffer (`edit_binding`) through a real key and
## paint the shipped pane (`paintEditPane`) into a real grid; nothing is
## stood in for. Each asserts what the user sees: the caret's screen column
## and the cells the text is drawn in.

import std/[strutils, unittest]

import codetracer_embed

import ../app/edit_binding
import ../app/views/[edit_pane, styled_row]

const
  Doc = "\tx = 1\nabcdefghij\n"
  Area = CellArea(col: 0, row: 0, width: 60, height: 8)

proc paint(s: EditSession; buf: EditBuffer): tuple[screen: EditPaneScreen;
                                                     text: seq[string]] =
  var g = newStyledGrid(Area.width, Area.height)
  result.screen = paintEditPane(g, Area, s.editPaneModelFor(buf))
  for r in Area.row ..< Area.row + Area.height:
    result.text.add rowText(g.rowSpansIn(r, Area.col, Area.width))

suite "a tab is drawn as wide as the editing core measures it":

  test "Down from after a tab keeps the caret's screen column":
    let s = newEditSession()
    let buf = newEditBuffer("t.c", Doc)
    buf.moveCaretTo(0, 2)                     # after "\tx": core column 5
    let before = paint(s, buf)
    discard buf.applyEditKey("Down", 1)
    check buf.caretLine == 2
    let after = paint(s, buf)
    checkpoint(before.text.join("\n"))
    checkpoint(after.text.join("\n"))
    check before.screen.caretCol >= 0
    check after.screen.caretCol == before.screen.caretCol

  test "the text after a tab starts at the next tab stop":
    let s = newEditSession()
    let buf = newEditBuffer("t.c", Doc)
    let p = paint(s, buf)
    let gw = p.screen.gutterWidth
    # Row 1 is line 1 (row 0 is the title): four cells of tab, then `x`.
    check p.text[1][gw ..< gw + 5] == "    x"
    check p.text[2][gw ..< gw + 4] == "abcd"

  test "a selection after a tab is drawn over the characters it selects":
    let s = newEditSession()
    let buf = newEditBuffer("t.c", Doc)
    buf.moveCaretTo(0, 1)                     # before `x`
    discard buf.applyEditKey("Shift+Right", 1)
    let m = s.editPaneModelFor(buf)
    var cells: seq[tuple[line, fromColumn, toColumn: int]] = buf.selectedCells
    check cells.len == 1
    let p = paint(s, buf)
    let gw = p.screen.gutterWidth
    # The selected cell (1-based display column) holds the `x`.
    check p.text[1][gw + cells[0].fromColumn - 1] == 'x'
    discard m
