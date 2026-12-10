## test_viewport_scroll_margin.nim — `editing_core.followedViewportTop`'s
## scroll margin (Vim's `scrolloff`, VS Code's `cursorSurroundingLines`), and
## `editing_core.scrollViewport`, the view scroll that leaves the caret where
## it is (`Ctrl+Up` / `Ctrl+Down`, `Alt+PageUp` / `Alt+PageDown`).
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
