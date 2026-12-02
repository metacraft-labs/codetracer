## test_viewport_scroll_margin.nim — `editing_core.followedViewportTop`'s
## scroll margin (Vim's `scrolloff`, VS Code's `cursorSurroundingLines`).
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
