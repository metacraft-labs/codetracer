## test_fuzzy_marks.nim — the palette's bold match characters
## (`viewmodels/fuzzy_marks.markMatches`) for the index lists `fuzzysort`
## really returns, including a multi-word query's, whose indexes come word by
## word and so out of order: the case that raised a RangeDefect on every
## keystroke after a space in the desktop palette (`:Toggle Word Wrap`).
##
## No mocks: a pure function over literal index lists.

import std/unittest

import viewmodels/fuzzy_marks

const ExpectedAssertions* = 13

suite "markMatches":
  test "ascending indexes, one tag pair each":
    check markMatches("Toggle", [0, 2]) == "<b>T</b>o<b>g</b>gle"

  test "a multi-word query's indexes, word by word and out of order":
    # "Word" matched at 12..15 and "Toggle" at 6..11 of
    # "View: Toggle Word Wrap", reported in the query's word order.
    let target = "View: Toggle Word Wrap"
    check markMatches(target, [13, 14, 15, 16, 6, 7, 8, 9, 10, 11]) ==
      "View: <b>T</b><b>o</b><b>g</b><b>g</b><b>l</b><b>e</b> " &
      "<b>W</b><b>o</b><b>r</b><b>d</b> Wrap"

  test "a repeated index is marked once":
    check markMatches("abc", [1, 1, 0]) == "<b>a</b><b>b</b>c"

  test "an index outside the target is ignored":
    check markMatches("abc", [-1, 3, 7, 2]) == "ab<b>c</b>"
    check markMatches("", [0]) == ""

  test "no index: the target unchanged, and other tags":
    check markMatches("abc", []) == "abc"
    check markMatches("abc", [1], "[", "]") == "a[b]c"

suite "matchPositions":
  # The positions the desktop palette draws in the brand colour (D-112).
  test "a word the target holds whole: one run, any capitals":
    check matchPositions("main.rb", "main") == @[0, 1, 2, 3]
    check matchPositions("Step Over", "step") == @[0, 1, 2, 3]

  test "letters in order when the word is not whole":
    check matchPositions("Calltrace", "clt") == @[0, 2, 4]

  test "each word on its own":
    check matchPositions("Reverse Step In", "step in") == @[8, 9, 10, 11, 13, 14]

  test "a letter the target lacks marks nothing":
    check matchPositions("abc", "axc") == @[0, 2]

  test "an empty query marks nothing":
    check matchPositions("abc", "").len == 0
