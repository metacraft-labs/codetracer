## test_editor_display.nim — `viewmodels/editor_display`: line-number labels,
## whitespace marks, the bracket highlight and the occurrence highlight, as
## every front end draws them.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_display.nim
##
## Pure functions over literal text; no stand-in. The expected answers are
## VS Code's / Monaco's documented behaviour for each mode.

import std/unittest

import ../../viewmodels/[editor_display, editor_settings]
import ../../editor/selection

suite "line numbers":
  test "on, off, relative (the caret's line keeps its own number)":
    check lineNumberLabel(lnOn, 7, 3) == "7"
    check lineNumberLabel(lnOff, 7, 3) == ""
    check lineNumberLabel(lnRelative, 7, 3) == "4"
    check lineNumberLabel(lnRelative, 1, 3) == "2"
    check lineNumberLabel(lnRelative, 3, 3) == "3"
    check lineNumberLabel(lnRelative, 3, 0) == "3"
    check not showsLineNumbers(lnOff)

suite "whitespace marks":
  let p = DefaultColumnPolicy
  proc cols(ms: seq[WhitespaceMark]): seq[int] =
    for m in ms: result.add m.column

  test "none draws nothing; all draws every blank at its view column":
    check whitespaceMarks("\ta b  ", p, rwNone).len == 0
    let all = whitespaceMarks("\ta b  ", p, rwAll)
    check all.cols == @[0, 5, 7, 8]
    check all[0].tab and all[0].cells == 4
    check not all[1].tab

  test "boundary skips a single space between words":
    check whitespaceMarks("a b  c\t", p, rwBoundary).cols == @[3, 4, 6]
    check whitespaceMarks(" a", p, rwBoundary).cols == @[0]

  test "trailing draws the blanks after the last character":
    check whitespaceMarks("a b  ", p, rwTrailing).cols == @[3, 4]
    check whitespaceMarks("   ", p, rwTrailing).cols == @[0, 1, 2]

  test "selection draws the blanks inside the selected bytes":
    check whitespaceMarks("a b c", p, rwSelection, [(a: 0, b: 2)]).cols == @[1]
    check whitespaceMarks("\ta b", p, rwSelection, [(a: 4, b: 7)]).cols == @[5]
    check whitespaceMarks("a b c", p, rwSelection).len == 0

  test "glyphs are Monaco's, with an ASCII fallback":
    let m = whitespaceMarks("\t ", p, rwAll)
    check m[0].glyphOf == "\u2192"
    check m[1].glyphOf == "\u00B7"
    check m[0].glyphOf(ascii = true) == ">"

suite "the bracket highlight":
  const Doc = "f(a, [b], c)"
  test "next to a bracket: it and its partner, in every mode but never":
    check bracketHighlight(Doc, 1, mbNear) == BracketPair(found: true, a: 1, b: 11)
    check bracketHighlight(Doc, 1, mbAlways) == BracketPair(found: true, a: 1, b: 11)
    check not bracketHighlight(Doc, 1, mbNever).found
  test "off a bracket: always boxes the innermost pair around the caret":
    check not bracketHighlight(Doc, 3, mbNear).found
    check bracketHighlight(Doc, 3, mbAlways) == BracketPair(found: true, a: 1, b: 11)
    check bracketHighlight(Doc, 7, mbAlways) == BracketPair(found: true, a: 5, b: 7)
    check not bracketHighlight("x y", 1, mbAlways).found
  test "unclosed openers before the caret: the enclosing pair of another kind":
    # Thousands of unclosed `(` between the `[` and the caret: one failed
    # forward scan for the kind, not one per opener.
    var doc = "["
    for i in 0 ..< 5_000: doc.add "( "
    let caret = doc.len
    doc.add "x]"
    check bracketHighlight(doc, caret, mbAlways) ==
          BracketPair(found: true, a: 0, b: doc.len - 1)
    check not bracketHighlight("((( x", 4, mbAlways).found

suite "the occurrence highlight":
  const Doc = "foo = bar(foo)\nfoobar foo"
  test "every whole-word occurrence of the word at the caret":
    check occurrenceRanges(Doc, 1, true, ohSingleFile) ==
          @[(a: 0, b: 3), (a: 10, b: 13), (a: 22, b: 25)]
  test "nothing off a word, with a selection, or when off":
    check occurrenceRanges(Doc, 4, true, ohSingleFile).len == 0
    check occurrenceRanges(Doc, 1, false, ohSingleFile).len == 0
    check occurrenceRanges(Doc, 1, true, ohOff).len == 0
  test "a window bounds the search":
    check occurrenceRanges(Doc, 1, true, ohSingleFile, windowFrom = 5,
                           windowTo = 15) == @[(a: 10, b: 13)]
