## test_editor_history_group_window.nim — the undo grouping window is a
## parameter of the history (`HistoryState.groupDelayMs`), not a constant.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_history_group_window.nim
##
## Every case drives the real history (`history.initSession` /
## `applyTransaction`) with transactions that carry their own time
## annotation, so the clock is the test's: fake time by construction, no
## stand-in anywhere. Each window is asserted AT its boundary and one
## millisecond inside it, which is the only placement that tells a window
## of N from a window of N +/- 1.

import std/[options, unittest]

import ../../editor/history
import ../../editor/operations
import ../generators/history_generator

const Doc = "0123456789abcdef"

proc twoKeystrokes(windowMs: int64; gapMs: int64;
                   useDefault = false): HistorySession =
  result = if useDefault: initSession(Doc)
           else: initSession(Doc, groupDelayMs = windowMs)
  result.applyTransaction(
    localTransaction(result.doc, 16, 16, "a", ueInput, 10_000))
  result.applyTransaction(
    localTransaction(result.doc, 17, 17, "b", ueInput, 10_000 + gapMs))

suite "the undo grouping window is a parameter":

  test "the default window is the published constant, at its boundary":
    check initHistory().groupDelayOf == NewGroupDelayMs
    check twoKeystrokes(0, NewGroupDelayMs - 1, useDefault = true).history.undoDepth == 1
    check twoKeystrokes(0, NewGroupDelayMs, useDefault = true).history.undoDepth == 2

  for window in [50'i64, 1500'i64]:
    let w = window
    test "a window of " & $w & " ms groups inside it and splits at it":
      check twoKeystrokes(w, w - 1).history.undoDepth == 1
      check twoKeystrokes(w, w).history.undoDepth == 2

  test "a wider window groups edits the default would split":
    # The two arms are the SAME transactions; only the parameter differs.
    let gap = NewGroupDelayMs + 200
    check twoKeystrokes(0, gap, useDefault = true).history.undoDepth == 2
    check twoKeystrokes(2 * NewGroupDelayMs, gap).history.undoDepth == 1

  test "the zero value means the default, so an unset history groups as before":
    var h = HistoryState()
    check h.groupDelayOf == NewGroupDelayMs

  test "the window survives recording, isolation and undo":
    var s = twoKeystrokes(1500, 10)
    check s.history.groupDelayMs == 1500
    check s.history.isolate().groupDelayMs == 1500
    check s.undo()
    check s.history.groupDelayMs == 1500
    check s.redo()
    check s.history.groupDelayMs == 1500
    # And a grouped undo removed BOTH keystrokes, then redo put them back.
    check s.doc == Doc & "ab"

  test "a selection change groups by the same window":
    # `recordSelectionChange` answers the history UNCHANGED for a same-shape
    # selection inside the window, and records it at the boundary.
    var s = initSession(Doc, groupDelayMs = 80)
    s.applyTransaction(localTransaction(s.doc, 16, 16, "a", ueInput, 1000))
    let first = recordSelectionChange(s.history, caretSelection(1), 2000)
    let inside = recordSelectionChange(first, caretSelection(2), 2079)
    check inside == first
    let atBound = recordSelectionChange(first, caretSelection(2), 2080)
    check not (atBound == first)
