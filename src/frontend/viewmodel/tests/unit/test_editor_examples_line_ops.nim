## test_editor_examples_line_ops.nim — what the line operations MEAN, against
## VS Code's own tests on their own fixture (`F5` below).
##
## - `Alt+Up` / `Alt+Down` (`swap-line-up` / `swap-line-down`,
##   `moveLinesCommand.test.ts`): every line a range covers moves as a block
##   past its neighbour, the selection moving with it — same columns. A block
##   at the document's edge stays. A selection ending at the start of a line
##   does not take that line.
## - `Ctrl+Shift+Alt+Up` / `Down` (`copy-line-up` / `copy-line-down`,
##   `copyLinesCommand.test.ts`): the block is duplicated; the selection stays
##   on the upper copy going up and moves to the lower copy going down.
## - `Ctrl+Shift+Enter` / `Ctrl+Enter` (`open-line-above` / `open-line-below`,
##   `linesOperations.test.ts`): a new line above or below the caret's line,
##   the caret on it — and in Vim (`O` / `o`) insert mode with it.
##
## Until 2026-12-10 only the primary caret's line moved or was copied, a moved
## caret went to column 1, and the two copy commands left the caret on the
## wrong copy.

import std/[unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 46

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  F5 = ["first", "second line", "third line", "fourth line", "fifth"]
  Three = ["First line", "Second line", "Third line"]

proc lineOp(chord: string; start: Sel): EditingDocument =
  result = docOf(bkCua, F5)
  result.place([start])
  discard result.press(chord)

suite "line operations — Alt+Up / Alt+Down (moveLinesCommand.test.ts)":
  test "the operation names":
    var d = docOf(bkCua, F5)
    d.placeCaret(2, 1)
    ck d.press("Alt+Down").operations == @["swap-line-down"]
    ck d.press("Alt+Up").operations == @["swap-line-up"]

  test "a block at the document's edge stays (:60)":
    let up = lineOp("Alt+Up", (1, 1, 1, 1))
    ck up.textLines == @F5
    ck up.sels == @[(1, 1, 1, 1)]
    let down = lineOp("Alt+Down", (5, 1, 5, 1))
    ck down.textLines == @F5
    ck down.sels == @[(5, 1, 5, 1)]

  test "one line down, the selection with it (:100)":
    let d = lineOp("Alt+Down", (1, 4, 1, 1))
    ck d.textLines == @["second line", "first", "third line", "fourth line",
                        "fifth"]
    ck d.sels == @[(2, 4, 2, 1)]

  test "one line up keeps the caret's column (:163)":
    let d = lineOp("Alt+Up", (5, 6, 5, 6))
    ck d.textLines == @["first", "second line", "third line", "fifth",
                        "fourth line"]
    ck d.sels == @[(4, 6, 4, 6)]

  test "a selection over three lines moves them as a block (:247)":
    let d = lineOp("Alt+Down", (4, 4, 2, 2))
    ck d.textLines == @["first", "fifth", "second line", "third line",
                        "fourth line"]
    ck d.sels == @[(5, 4, 3, 2)]

  test "a selection ending at column 1 leaves that line behind (:268)":
    let d = lineOp("Alt+Down", (2, 1, 1, 1))
    ck d.textLines == @["second line", "first", "third line", "fourth line",
                        "fifth"]
    ck d.sels == @[(3, 1, 2, 1)]

  test "two cursors on adjacent lines move together":
    var d = docOf(bkCua, F5)
    d.place([(2, 2, 2, 2), (3, 3, 3, 3)])
    discard d.press("Alt+Up")
    ck d.textLines == @["second line", "third line", "first", "fourth line",
                        "fifth"]
    ck d.sels == @[(1, 2, 1, 2), (2, 3, 2, 3)]

suite "line operations — Ctrl+Shift+Alt+Up / Down (copyLinesCommand.test.ts)":
  test "down: the selection moves to the lower copy (:26)":
    let d = lineOp("Ctrl+Shift+Alt+Down", (1, 3, 1, 1))
    ck d.textLines == @["first", "first", "second line", "third line",
                        "fourth line", "fifth"]
    ck d.sels == @[(2, 3, 2, 1)]

  test "up: the selection stays on the upper copy (:48)":
    var d = docOf(bkCua, F5)
    d.place([(1, 3, 1, 1)])
    ck d.press("Ctrl+Shift+Alt+Up").operations == @["copy-line-up"]
    ck d.textLines == @["first", "first", "second line", "third line",
                        "fourth line", "fifth"]
    ck d.sels == @[(1, 3, 1, 1)]

  test "down on the last line (:70)":
    var d = docOf(bkCua, F5)
    d.place([(5, 3, 5, 1)])
    ck d.press("Ctrl+Shift+Alt+Down").operations == @["copy-line-down"]
    ck d.textLines == @["first", "second line", "third line", "fourth line",
                        "fifth", "fifth"]
    ck d.sels == @[(6, 3, 6, 1)]

  test "up with a selection over three lines copies all three (:158)":
    let d = lineOp("Ctrl+Shift+Alt+Up", (4, 3, 2, 1))
    ck d.textLines == @["first", "second line", "third line", "fourth line",
                        "second line", "third line", "fourth line", "fifth"]
    ck d.sels == @[(4, 3, 2, 1)]

  test "a selection ending at column 1 leaves that line out (:182)":
    let up = lineOp("Ctrl+Shift+Alt+Up", (2, 1, 1, 1))
    ck up.textLines == @["first", "first", "second line", "third line",
                         "fourth line", "fifth"]
    ck up.sels == @[(2, 1, 1, 1)]
    let down = lineOp("Ctrl+Shift+Alt+Down", (2, 1, 1, 1))
    ck down.textLines == up.textLines
    ck down.sels == @[(3, 1, 2, 1)]

suite "line operations — open a line (linesOperations.test.ts)":
  test "Ctrl+Shift+Enter opens a line above, the caret on it (:1586, :1594)":
    var d = docOf(bkCua, Three)
    d.placeCaret(1, 3)
    ck d.press("Ctrl+Shift+Enter").operations == @["open-line-above"]
    ck d.textLines == @["", "First line", "Second line", "Third line"]
    ck d.sels == @[(1, 1, 1, 1)]
    var e = docOf(bkCua, Three)
    e.placeCaret(2, 3)
    discard e.press("Ctrl+Shift+Enter")
    ck e.textLines == @["First line", "", "Second line", "Third line"]
    ck e.sels == @[(2, 1, 2, 1)]

  test "Ctrl+Enter opens a line below, the caret on it (:1627, :1643)":
    var d = docOf(bkCua, Three)
    d.placeCaret(1, 3)
    ck d.press("Ctrl+Enter").operations == @["open-line-below"]
    ck d.textLines == @["First line", "", "Second line", "Third line"]
    ck d.sels == @[(2, 1, 2, 1)]
    var e = docOf(bkCua, Three)
    e.placeCaret(3, 3)
    discard e.press("Ctrl+Enter")
    ck e.textLines == @["First line", "Second line", "Third line", ""]
    ck e.sels == @[(4, 1, 4, 1)]

  test "Vim's O and o open the line and enter insert mode":
    var d = docOf(bkVim, Three)
    d.placeCaret(2, 3)
    ck d.press("Shift+o").operations == @["open-line-above"]
    ck d.textLines == @["First line", "", "Second line", "Third line"]
    ck d.sels == @[(2, 1, 2, 1)]
    ck d.state.mode == emInsert

  test "a legacy terminal's Ctrl+K Shift+O / Ctrl+K O":
    var d = docOf(bkCua, Three, LegacyTerminalKeys)
    d.placeCaret(2, 3)
    ck d.press("Ctrl+K Shift+O").operations == @["open-line-above"]
    ck d.press("Ctrl+K O").operations == @["open-line-below"]

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
