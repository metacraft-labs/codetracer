## test_viewport_scroll_margin.nim — `editing_core.followedViewportTop`'s
## scroll margin (Vim's `scrolloff`, VS Code's `cursorSurroundingLines`), and
## `editing_core.scrollViewport`, the view scroll that leaves the caret where
## it is (`Ctrl+Up` / `Ctrl+Down`, `Alt+PageUp` / `Alt+PageDown`), in lines
## and, for a pane that wraps, in the display rows a front-end measures
## (`LineRowCount`); and `editing_core.lineTextOf`, the line such a measure
## reads.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_viewport_scroll_margin.nim
##
## The function is pure; every case is an exact answer. Margin 0 is asserted
## against the minimal follow it has always been, so the parameter's default
## changes nothing for the front ends that do not pass one.

import std/unittest

import ../../editing_core

suite "the scroll margin":

  test "margin 0 is the minimal follow":
    check followedViewportTop(10, 15, 10) == 10      # inside: no move
    check followedViewportTop(10, 20, 10) == 11      # one below: one line
    check followedViewportTop(10, 9, 10) == 9        # one above: one line
    check followedViewportTop(10, 20, 10, margin = 0) == 11

  test "a margin keeps that many lines below the caret":
    # Window 10..19; a caret at 17 with margin 3 needs 3 lines below it.
    check followedViewportTop(10, 16, 10, margin = 3) == 10
    check followedViewportTop(10, 17, 10, margin = 3) == 11
    check followedViewportTop(10, 25, 10, margin = 3) == 19

  test "and that many above it":
    check followedViewportTop(10, 13, 10, margin = 3) == 10
    check followedViewportTop(10, 12, 10, margin = 3) == 9
    check followedViewportTop(10, 2, 10, margin = 3) == 1   # clamped at line 1

  test "a margin wider than half the window is capped, as Vim caps it":
    # rows 10: at most (10 - 1) div 2 = 4 lines each side.
    check followedViewportTop(10, 19, 10, margin = 99) ==
          followedViewportTop(10, 19, 10, margin = 4)
    check followedViewportTop(1, 1, 1, margin = 5) == 1

  test "no rows, or no caret, leaves the window where it is":
    check followedViewportTop(7, 30, 0, margin = 3) == 7
    check followedViewportTop(7, 0, 10, margin = 3) == 7

suite "the view scroll: the window moves, the caret does not":
  # 100 lines in a 10-row window: the last top that leaves no row empty
  # below the last line is 91.

  test "a line, half a window and a whole one are only the delta":
    check scrollViewport(1, 1, 10, 100) == 2
    check scrollViewport(5, -1, 10, 100) == 4
    check scrollViewport(1, 5, 10, 100) == 6
    check scrollViewport(1, 10, 10, 100) == 11
    check scrollViewport(21, -10, 10, 100) == 11

  test "bounded by both ends of the document":
    check scrollViewport(1, -1, 10, 100) == 1
    check scrollViewport(3, -10, 10, 100) == 1
    check scrollViewport(91, 1, 10, 100) == 91
    check scrollViewport(85, 10, 10, 100) == 91
    # A window left past the end (the pane grew) comes back on any scroll.
    check scrollViewport(200, 0, 10, 100) == 91

  test "a document no taller than the window does not scroll":
    check scrollViewport(1, 1, 10, 10) == 1
    check scrollViewport(1, 10, 10, 3) == 1
    check scrollViewport(1, -1, 10, 1) == 1

  test "no window leaves the top; a length not known yet bounds only the top":
    check scrollViewport(7, 3, 0, 100) == 7
    check scrollViewport(7, 3, -1, 100) == 7
    check scrollViewport(7, 3, 10, 0) == 10
    check scrollViewport(2, -5, 10, 0) == 1

  test "a page move's view is the same rule, the caret's move the delta":
    check pagedViewportTop(1, 5, 15, 10, 100) == 11
    check pagedViewportTop(11, 20, 10, 10, 100) == 1
    check pagedViewportTop(85, 90, 100, 10, 100) == 91
    check pagedViewportTop(3, 4, 1, 10, 100) == 1
    check pagedViewportTop(7, 1, 30, 0, 100) == 7

suite "the view scroll over a wrapping pane counts the rows it draws":
  # Ten lines on 1, 3, 1, 1, 4, 2, 1, 1, 2 and 1 rows, in a 5-row window.
  # The last top that keeps the rest of the document in the window is 7:
  # lines 7 to 10 take 5 rows, and line 6's 2 more would not fit.
  const Heights = [1, 3, 1, 1, 4, 2, 1, 1, 2, 1]
  let rowsOf: LineRowCount = proc(line: int): int = Heights[line - 1]
  let one: LineRowCount = proc(line: int): int = 1

  test "a page goes on from the row after the last one shown":
    # Lines 1 to 3 fill the window from 1; line 4 is the next row.
    check scrollViewport(1, 5, 5, 10, rowsOf) == 4
    check scrollViewport(4, 5, 5, 10, rowsOf) == 6

  test "a line the window cut is shown again from its first row":
    # Lines on 2, 2 and 3 rows: the window from 1 shows line 3's first row
    # only, so the next one starts at line 3 rather than jumping its rest.
    let cut: LineRowCount = proc(line: int): int = [2, 2, 3, 1, 1, 1][line - 1]
    check scrollViewport(1, 5, 5, 6, cut) == 3

  test "going up, the new window's last row meets the old top":
    check scrollViewport(4, -5, 5, 10, rowsOf) == 1
    # Line 5's four rows and line 6's two do not fit in five: the top is
    # line 6, not line 5, whose window would leave out line 6's last row.
    check scrollViewport(7, -5, 5, 10, rowsOf) == 6

  test "half a window, and a line":
    check scrollViewport(1, 2, 5, 10, rowsOf) == 2
    check scrollViewport(1, 1, 5, 10, rowsOf) == 2
    check scrollViewport(3, -1, 5, 10, rowsOf) == 2
    check scrollViewport(2, -1, 5, 10, rowsOf) == 1

  test "a line taller than the step still moves the top by a line":
    check scrollViewport(2, 1, 5, 10, rowsOf) == 3
    check scrollViewport(5, 1, 5, 10, rowsOf) == 6
    check scrollViewport(5, 2, 5, 10, rowsOf) == 6
    check scrollViewport(6, -1, 5, 10, rowsOf) == 5

  test "bounded by both ends: the rest of the document fills the window":
    check scrollViewport(6, 5, 5, 10, rowsOf) == 7
    check scrollViewport(7, 5, 5, 10, rowsOf) == 7
    check scrollViewport(7, 1, 5, 10, rowsOf) == 7
    check scrollViewport(1, -5, 5, 10, rowsOf) == 1
    check scrollViewport(9, 0, 5, 10, rowsOf) == 7
    # A last line taller than the window is a top of its own.
    let tall: LineRowCount = proc(line: int): int = [1, 1, 9][line - 1]
    check scrollViewport(1, 5, 5, 3, tall) == 3
    check scrollViewport(1, 1, 5, 3, tall) == 2

  test "one row a line, a count below one, or no measure is the scroll in lines":
    let none: LineRowCount = proc(line: int): int = 0
    var mismatches = 0
    var first = ""
    for lineCount in 1 .. 30:
      for rows in 1 .. 12:
        for top in 1 .. lineCount:
          for delta in -15 .. 15:
            let want = scrollViewport(top, delta, rows, lineCount)
            for (name, measure) in [("one", one), ("none", none),
                                    ("nil", LineRowCount(nil))]:
              let got = scrollViewport(top, delta, rows, lineCount, measure)
              if got != want:
                inc mismatches
                if first.len == 0:
                  first = name & " top " & $top & " delta " & $delta &
                          " rows " & $rows & " lines " & $lineCount &
                          ": " & $got & ", not " & $want
    checkpoint(first)
    check mismatches == 0

  test "no window, or a length not known yet, is the scroll in lines":
    check scrollViewport(7, 3, 0, 100, one) == 7
    check scrollViewport(7, 3, -1, 100, one) == 7
    check scrollViewport(7, 3, 10, 0, one) == 10
    check scrollViewport(2, -5, 10, 0, one) == 1

suite "a document's line, as a wrapping pane's measure reads it":

  test "each line without its newline, and nothing outside the document":
    let d = initEditingDocument("a.txt", "first\nsecond line\n\nlast")
    check d.lineCount == 4
    check d.lineTextOf(0) == "first"
    check d.lineTextOf(1) == "second line"
    check d.lineTextOf(2) == ""
    check d.lineTextOf(3) == "last"
    check d.lineTextOf(4) == ""
    check d.lineTextOf(-1) == ""

  test "a document ending in a newline has an empty last line":
    let d = initEditingDocument("b.txt", "only\n")
    check d.lineCount == 2
    check d.lineTextOf(0) == "only"
    check d.lineTextOf(1) == ""

  test "every line of a long document, as the document splits them":
    var text = ""
    for i in 1 .. 500:
      text.add "line " & $i & (if i mod 7 == 0: "" else: " with words")
      if i < 500: text.add "\n"
    let d = initEditingDocument("c.txt", text)
    var mismatches = 0
    for i in 1 .. 500:
      let want = "line " & $i & (if i mod 7 == 0: "" else: " with words")
      if d.lineTextOf(i - 1) != want: inc mismatches
    check mismatches == 0
