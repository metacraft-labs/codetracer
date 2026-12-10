## test_editor_examples_multi_cursor.nim — what the match-driven multi-cursor
## commands MEAN, against VS Code's
## `multicursor.test.ts`.
##
## - `Ctrl+D` (`add-cursor-at-next-match`): on a lone caret the first press
##   selects the word under it and searches nothing; after that each press
##   adds the next match of the primary range's text, wrapping past the end,
##   and once every occurrence is selected nothing changes. A run that
##   started on a caret matches whole words case-sensitively; one that
##   started on a selection matches with the find toggles.
## - `Ctrl+K Ctrl+D` (`move-last-cursor-to-next-match`): the newest range
##   moves to the next match instead of a range being added.
## - `Ctrl+Shift+L` / `Ctrl+F2` (`select-all-matches`): every match at once.
##
## VS Code keeps its FIRST selection primary and reveals the newest; here the
## newest range IS the primary one (the one the view follows and `Ctrl+K
## Ctrl+D` moves), so the examples compare the ranges in document order and
## name the primary separately.
##
## Until 2026-12-10 `Ctrl+D`'s second press searched for every range's text
## joined by a newline, a lone caret was refused instead of selecting its
## word, and `Ctrl+K Ctrl+D` after `Ctrl+D` moved the original range onto the
## one just added.

import std/[unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 34

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Abc = ["abc pizza", "abc house", "abc bar"]
  Foo = ["foo", "FOObar", "foobar", "FOO", "foo"]

suite "multi-cursor — Ctrl+D (add-cursor-at-next-match)":
  test "from a caret: the word first, then each next match, then nothing (multicursor.test.ts:299)":
    var d = docOf(bkCua, Abc)
    d.placeCaret(1, 2)
    ck d.press("Ctrl+D").operations == @["add-cursor-at-next-match"]
    ck d.sels == @[(1, 1, 1, 4)]
    discard d.press("Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (2, 1, 2, 4)]
    ck d.primarySel == (2, 1, 2, 4)
    discard d.press("Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (2, 1, 2, 4), (3, 1, 3, 4)]
    discard d.press("Ctrl+D")                 # every `abc` is selected
    ck d.sels == @[(1, 1, 1, 4), (2, 1, 2, 4), (3, 1, 3, 4)]
    ck d.textLines == @Abc

  test "from a selection, with the default find toggles: substrings, any case (multicursor.test.ts:463)":
    var d = docOf(bkCua, ["test", "testte", "Test", "testte", "test"])
    d.place([(1, 1, 1, 5)])
    var want = @[(1, 1, 1, 5)]
    for line in 2 .. 5:
      discard d.press("Ctrl+D")
      want.add (line, 1, line, 5)
      ck d.sels == want
    discard d.press("Ctrl+D")
    ck d.sels == want

  test "from a selection, the find toggles decide what matches (multicursor.test.ts:601)":
    for (matchCase, wholeWord, line) in [(false, false, 2), (false, true, 4),
                                         (true, false, 3), (true, true, 5)]:
      var d = docOf(bkCua, Foo)
      d.state.search.options.caseSensitive = matchCase
      d.state.search.options.wholeWord = wholeWord
      d.place([(1, 1, 1, 4)])
      discard d.press("Ctrl+D")
      ck d.sels == @[(1, 1, 1, 4), (line, 1, line, 4)]

  test "touching matches stay two ranges (multicursor.test.ts:188)":
    var d = docOf(bkCua, ["abcabc", "abc", "abcabc"])
    d.place([(1, 1, 1, 4)])
    discard d.press("Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (1, 4, 1, 7)]
    for _ in 1 .. 3: discard d.press("Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (1, 4, 1, 7), (2, 1, 2, 4), (3, 1, 3, 4),
                   (3, 4, 3, 7)]

  test "the search wraps past the end of the document":
    var d = docOf(bkCua, Abc)
    d.place([(3, 1, 3, 4)])
    discard d.press("Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (3, 1, 3, 4)]
    ck d.primarySel == (1, 1, 1, 4)

  test "a caret on no word selects nothing":
    var d = docOf(bkCua, ["abc  def"])
    d.placeCaret(1, 5)
    discard d.press("Ctrl+D")
    ck d.sels == @[(1, 5, 1, 5)]

suite "multi-cursor — Ctrl+K Ctrl+D (move-last-cursor-to-next-match)":
  test "from a caret: the word, then the run's whole-word, case-sensitive next match (multicursor.test.ts:676)":
    var d = docOf(bkCua, Foo)
    d.placeCaret(1, 2)
    ck d.press("Ctrl+K Ctrl+D").operations == @["move-last-cursor-to-next-match"]
    ck d.sels == @[(1, 1, 1, 4)]
    discard d.press("Ctrl+K Ctrl+D")
    ck d.sels == @[(5, 1, 5, 4)]

  test "from a selection, with the default find toggles (multicursor.test.ts:668)":
    var d = docOf(bkCua, Foo)
    d.place([(1, 1, 1, 4)])
    discard d.press("Ctrl+K Ctrl+D")
    ck d.sels == @[(2, 1, 2, 4)]

  test "after Ctrl+D it moves the range Ctrl+D added, not the first":
    # VS Code: `slice(0, len - 1).concat(next)` — the last selection moves.
    var d = docOf(bkCua, Abc)
    d.place([(1, 1, 1, 4)])
    discard d.press("Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (2, 1, 2, 4)]
    discard d.press("Ctrl+K Ctrl+D")
    ck d.sels == @[(1, 1, 1, 4), (3, 1, 3, 4)]
    ck d.primarySel == (3, 1, 3, 4)

suite "multi-cursor — Ctrl+Shift+L / Ctrl+F2 (select-all-matches)":
  test "from a caret: every whole-word, same-case match of the word under it":
    var d = docOf(bkCua, Foo)
    d.placeCaret(5, 2)
    ck d.press("Ctrl+Shift+L").operations == @["select-all-matches"]
    ck d.sels == @[(1, 1, 1, 4), (5, 1, 5, 4)]
    ck d.primarySel == (5, 1, 5, 4)           # the match the caret was in

  test "from a selection, with the default find toggles":
    var d = docOf(bkCua, Foo)
    d.place([(1, 1, 1, 4)])
    ck d.press("Ctrl+F2").operations == @["select-all-matches"]
    ck d.sels == @[(1, 1, 1, 4), (2, 1, 2, 4), (3, 1, 3, 4), (4, 1, 4, 4),
                   (5, 1, 5, 4)]
    ck d.primarySel == (1, 1, 1, 4)

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
