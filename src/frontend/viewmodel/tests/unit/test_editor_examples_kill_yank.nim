## test_editor_examples_kill_yank.nim — what deletion by unit and the Emacs
## kill ring MEAN.
##
## - Emacs's `C-k` (`kill-line`), `C-w` (`kill-region`), `M-w`
##   (`copy-region`), `C-y` (`yank`) and `M-y` (`yank-pop`), against GNU
##   Emacs: consecutive `C-k`s build ONE kill, `C-k` with only blanks after
##   point takes the newline too ("if no nonblanks there, kill thru
##   newline"), `M-y` right after a yank replaces it with the next older kill
##   and refuses anywhere else.
## - CUA's `Ctrl+K Ctrl+X` (`delete-trailing-whitespace`), against VS Code's
##   `trimTrailingWhitespaceCommand.test.ts`: the whole document, whatever
##   is selected.
##
## Until 2026-12-10 `C-k` before trailing blanks killed only the blanks.

import std/[unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 30

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "kill and yank — Emacs, against GNU Emacs":
  test "C-k kills to the end of the line, then the newline; repeated C-k is one kill":
    var d = docOf(bkEmacs, ["abc def", "ghi", "jkl"])
    d.placeCaret(1, 5)
    ck d.press("Ctrl+K").operations == @["kill-line"]
    ck d.textLines == @["abc ", "ghi", "jkl"]
    discard d.press("Ctrl+K")                 # at the end: the newline
    ck d.textLines == @["abc ghi", "jkl"]
    discard d.press("Ctrl+K")
    ck d.textLines == @["abc ", "jkl"]
    ck d.press("Ctrl+Y").operations == @["yank"]
    ck d.textLines == @["abc def", "ghi", "jkl"]   # the three kills were one
    ck d.sels == @[(2, 4, 2, 4)]              # point after the yanked text

  test "C-k with only blanks after point kills through the newline":
    var d = docOf(bkEmacs, ["abc   ", "def"])
    d.placeCaret(1, 4)
    discard d.press("Ctrl+K")
    ck d.textLines == @["abcdef"]
    ck d.sels == @[(1, 4, 1, 4)]
    var last = docOf(bkEmacs, ["abc   "])
    last.placeCaret(1, 4)
    discard last.press("Ctrl+K")              # no newline to take
    ck last.textLines == @["abc"]

  test "C-w kills the region, M-y after C-y walks back through the ring":
    var d = docOf(bkEmacs, ["one two three"])
    d.placeCaret(1, 1)
    discard d.press("Ctrl+Space Ctrl+F Ctrl+F Ctrl+F")
    ck d.press("Ctrl+W").operations == @["kill-region"]
    ck d.textLines == @[" two three"]
    ck d.state.mode == emInsert               # the region is gone
    discard d.press("Ctrl+F Ctrl+Space Ctrl+F Ctrl+F Ctrl+F Ctrl+W")
    ck d.textLines == @["  three"]
    discard d.press("Ctrl+Y")
    ck d.textLines == @[" two three"]
    ck d.press("Alt+Y").operations == @["yank-pop"]
    ck d.textLines == @[" one three"]
    discard d.press("Alt+Y")                  # two kills: back to the newest
    ck d.textLines == @[" two three"]
    ck d.sels == @[(1, 5, 1, 5)]

  test "M-w copies the region without killing it":
    var d = docOf(bkEmacs, ["one two"])
    d.placeCaret(1, 1)
    discard d.press("Ctrl+Space Ctrl+F Ctrl+F Ctrl+F")
    ck d.press("Alt+W").operations == @["copy-region"]
    ck d.textLines == @["one two"]
    ck d.sels == @[(1, 4, 1, 4)]              # the region is deactivated
    discard d.press("Ctrl+E Ctrl+Y")
    ck d.textLines == @["one twoone"]

  test "M-y anywhere but right after a yank changes nothing":
    var d = docOf(bkEmacs, ["one two"])
    d.placeCaret(1, 1)
    discard d.press("Ctrl+Space Ctrl+F Ctrl+F Ctrl+F Alt+W")
    discard d.press("Ctrl+E")
    discard d.press("Alt+Y")
    ck d.textLines == @["one two"]
    ck d.sels == @[(1, 8, 1, 8)]

suite "deletion — Ctrl+K Ctrl+X (delete-trailing-whitespace), VS Code":
  test "the whole document, whitespace-only lines emptied (trimTrailingWhitespaceCommand.test.ts:78)":
    var d = docOf(bkCua, ["some text\t", "some more text", "\t  ",
                          "even more text  ", "and some mixed\t   \t"])
    d.placeCaret(1, 3)
    ck d.press("Ctrl+K Ctrl+X").operations == @["delete-trailing-whitespace"]
    ck d.textLines == @["some text", "some more text", "", "even more text",
                        "and some mixed"]
    ck d.sels == @[(1, 3, 1, 3)]

  test "a caret in the trimmed blanks goes to where the trim starts":
    var d = docOf(bkCua, ["text   ", "x"])
    d.placeCaret(1, 7)
    discard d.press("Ctrl+K Ctrl+X")
    ck d.textLines == @["text", "x"]
    ck d.sels == @[(1, 5, 1, 5)]

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
