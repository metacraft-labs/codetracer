## test_viewport_scroll_margin.nim — `editing_core.followedViewportTop`'s
## scroll margin (Vim's `scrolloff`, VS Code's `cursorSurroundingLines`), and
## the view around one key that runs it (`beginKeyViewport` /
## `viewportTopAfterKey`, the sequence the terminal's editor pane and GPUI's
## edit arm share).
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_viewport_scroll_margin.nim
##
## The functions are pure; every case is an exact answer. Margin 0 is
## asserted against the minimal follow it has always been, so the parameter's
## default changes nothing for the front ends that do not pass one.

import std/unittest

import ../../editing_core

proc numberedText(lines: int): string =
  ## `lines` numbered lines; the last terminator leaves one more, empty, line.
  for i in 1 .. lines: result.add "line " & $i & "\n"

proc keyedDocument(caretLine: int): EditingDocument =
  ## One hundred numbered lines (101 with the empty last one) under CUA, the
  ## caret at the start of the 1-based `caretLine`.
  result = initEditingDocument("view.txt", numberedText(100))
  result.moveCaretTo(caretLine - 1, 0)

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

suite "the view around one key":

  test "before a key, a page becomes the pane's height; the caret is noted":
    var d = keyedDocument(5)
    check d.viewportRows == DefaultViewportRows
    let v = d.beginKeyViewport(12)
    check d.viewportRows == 12
    check v.rows == 12
    check v.caretBefore == 5
    # A pane with no rows still pages, and keeps the caret in view, by one.
    check d.beginKeyViewport(0).rows == 1
    check d.viewportRows == 1

  test "a page scrolls the view by the caret's move: the caret keeps its row":
    var d = keyedDocument(4)                    # the window's fourth row
    let v = d.beginKeyViewport(10)
    discard d.applyNamed("move-page-down", OpArgs(), 1)
    check d.caretLine == 14                     # a page is the pane's ten rows
    check d.viewportTopAfterKey(v, 1, ["move-page-down"]) == 11
    # The operation is found among the others a key ran (a count's repeats,
    # the operator's discharge), and the selecting forms page too.
    check d.viewportTopAfterKey(v, 1,
                                ["cancel-operator", "extend-page-down"]) == 11
    let up = d.beginKeyViewport(10)
    discard d.applyNamed("select-page-up", OpArgs(), 2)
    check d.caretLine == 4
    check d.viewportTopAfterKey(up, 11, ["select-page-up"]) == 1

  test "any other key gets the minimal follow alone":
    var d = keyedDocument(10)                   # the window's last row
    let v = d.beginKeyViewport(10)
    discard d.applyNamed("move-line-down", OpArgs(), 1)
    check d.caretLine == 11
    check d.viewportTopAfterKey(v, 1, ["move-line-down"]) == 2
    # Inside the window the view stays where it is. The same caret move,
    # named a page, would have scrolled the view with it: the operations
    # decide, not where the caret went.
    var e = keyedDocument(5)
    let w = e.beginKeyViewport(10)
    discard e.applyNamed("move-line-down", OpArgs(), 2)
    check e.caretLine == 6
    check e.viewportTopAfterKey(w, 1, ["move-line-down"]) == 1
    check e.viewportTopAfterKey(w, 1, ["move-page-down"]) == 2

  test "near the end the view stops at the last full window; the caret goes on":
    var d = keyedDocument(95)
    let v = d.beginKeyViewport(10)
    discard d.applyNamed("move-page-down", OpArgs(), 1)
    check d.caretLine == 101                    # CUA: the last line's end
    # 86 + 6 = 92, the last full window of 101 lines: the caret keeps row 10.
    check d.viewportTopAfterKey(v, 86, ["move-page-down"]) == 92
    # A window already at the end does not move past it.
    check d.viewportTopAfterKey(v, 92, ["move-page-down"]) == 92

  test "a caret that was off-screen before the page is brought back into view":
    # The window was scrolled away from the caret (the wheel) to line 50.
    var d = keyedDocument(4)
    let v = d.beginKeyViewport(10)
    discard d.applyNamed("move-page-down", OpArgs(), 1)
    check d.caretLine == 14
    check d.viewportTopAfterKey(v, 50, ["move-page-down"]) == 14

  test "the scroll margin applies after a page, as after any other key":
    # At the first line the window cannot scroll up, so the caret sat on row
    # 2, inside a margin of 3. After the page the window can move: the margin
    # brings the caret to row 4 (top 12 - 3 = 9) instead of keeping row 2.
    var d = keyedDocument(2)
    let v = d.beginKeyViewport(10)
    discard d.applyNamed("move-page-down", OpArgs(), 1)
    check d.caretLine == 12
    check d.viewportTopAfterKey(v, 1, ["move-page-down"]) == 11
    check d.viewportTopAfterKey(v, 1, ["move-page-down"], margin = 3) == 9
