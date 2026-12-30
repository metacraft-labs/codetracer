## test_diff_hunk_header_text.nim — the diff view's section divider reads in
## words ("Lines 42–45"), not git's `@@ -42,3 +42,4 @@` (UI design
## improvements, part 13), while a copied patch keeps git's header, which
## `git apply` needs. Every expectation is written out by hand.

import std/[strutils, unittest]

import store/types
import viewmodels/[vcs_vm, diff_document]

proc hunk(oldStart, oldCount, newStart, newCount: int): VCSHunkRow =
  VCSHunkRow(oldStart: oldStart, oldCount: oldCount,
             newStart: newStart, newCount: newCount)

suite "diff section divider text":
  test "several new lines read as an inclusive range":
    check hunkHeaderText(hunk(42, 3, 42, 4)) == "Lines 42–45"

  test "one new line reads as a single line":
    check hunkHeaderText(hunk(7, 1, 7, 1)) == "Line 7"

  test "a section that only removes lines names the old file's lines":
    check hunkHeaderText(hunk(10, 3, 9, 0)) == "Lines 10–12 removed"
    check hunkHeaderText(hunk(10, 1, 9, 0)) == "Line 10 removed"

  test "the divider never shows git's @@ marks":
    check "@@" notin hunkHeaderText(hunk(1, 5, 1, 6))
