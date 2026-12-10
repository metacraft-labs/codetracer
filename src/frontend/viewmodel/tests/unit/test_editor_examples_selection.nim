## test_editor_examples_selection.nim — what selection extension and the
## text objects MEAN.
##
## - CUA's shifted word and document chords and `Ctrl+L`, against VS Code's
##   own tests (`cursor.test.ts`, `lineSelection.test.ts`), on the fixture
##   those tests use.
## - Emacs's mark: `C-SPC`, the motions that grow the region while it is
##   active, `C-x C-x` and `C-g`, against GNU Emacs.
## - Every inner/around text object the coverage audit found unnamed, from a
##   caret inside it, against Vim's `iw` / `aw`, `i(` / `a(`, `i"` / `a"`,
##   `it` / `at`, `ip` / `ap` (and vim-indent-object's `ii` / `aI`). The
##   fixtures put no blank around a quoted string: Vim's `a"` takes the white
##   space after the closing quote and Kakoune's does not, and these examples
##   pin what the two agree on.

import std/[strutils, unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 72

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const VsCodeLines = ["    \tMy First Line\t ", "\tMy Second Line",
                     "    Third Line\u{1F436}", "", "1"]
  ## The five lines of VS Code's `cursor.test.ts` and `lineSelection.test.ts`.

suite "selection — CUA chords, against VS Code's own tests":
  test "Ctrl+Shift+Left / Ctrl+Shift+Right extend by VS Code's word motions":
    var d = docOf(bkCua, ["one two"])
    d.placeCaret(1, 5)
    ck d.press("Ctrl+Shift+Left").operations == @["extend-word-start-left"]
    ck d.sels == @[(1, 5, 1, 1)]
    ck d.press("Ctrl+Shift+Right").operations == @["extend-word-end-right"]
    ck d.sels == @[(1, 5, 1, 4)]

  test "Ctrl+Shift+Home / Ctrl+Shift+End keep the anchor (cursor.test.ts)":
    var d = docOf(bkCua, VsCodeLines)
    d.placeCaret(1, 3)
    ck d.press("Ctrl+Shift+Home").operations == @["extend-doc-start"]
    ck d.sels == @[(1, 3, 1, 1)]
    d.placeCaret(3, 3)
    discard d.press("Ctrl+Shift+Home")
    ck d.sels == @[(3, 3, 1, 1)]
    d.placeCaret(5, 1)
    ck d.press("Ctrl+Shift+End").operations == @["extend-doc-end"]
    ck d.sels == @[(5, 1, 5, 2)]
    d.placeCaret(3, 3)
    discard d.press("Ctrl+Shift+End")
    ck d.sels == @[(3, 3, 5, 2)]

  test "Ctrl+L selects the line with its terminator, then one more each press (lineSelection.test.ts)":
    for column in [1, 2, 5, 19, 20, 21]:
      var d = docOf(bkCua, VsCodeLines)
      d.placeCaret(1, column)
      ck d.press("Ctrl+L").operations == @["expand-line-selection"]
      ck d.sels == @[(1, 1, 2, 1)]
    var d = docOf(bkCua, VsCodeLines)
    d.placeCaret(1, 1)
    discard d.press("Ctrl+L")
    for want in [(1, 1, 3, 1), (1, 1, 4, 1), (1, 1, 5, 1), (1, 1, 5, 2),
                 (1, 1, 5, 2)]:
      discard d.press("Ctrl+L")
      ck d.sels == @[want]

suite "selection — Emacs's mark, against GNU Emacs":
  test "C-SPC sets the mark; M-}, M-{, M-<, M-> grow the region from it":
    var d = docOf(bkEmacs, ["one two", "", "three", "four"])
    d.placeCaret(3, 3)
    ck d.press("Ctrl+Space").operations == @["set-mark"]
    ck d.state.mode == emVisual                 # the mark is active
    ck d.sels == @[(3, 3, 3, 3)]
    ck d.press("Alt+{").operations == @["extend-paragraph-backward"]
    ck d.sels == @[(3, 3, 2, 1)]
    ck d.press("Alt+}").operations == @["extend-paragraph-forward"]
    ck d.sels == @[(3, 3, 4, 5)]                # end of buffer
    ck d.press("Alt+<").operations == @["extend-doc-start"]
    ck d.sels == @[(3, 3, 1, 1)]
    ck d.press("Alt+>").operations == @["extend-doc-end"]
    ck d.sels == @[(3, 3, 4, 5)]

  test "C-x C-x exchanges point and mark; C-g deactivates the mark where point is":
    var d = docOf(bkEmacs, ["one two", "", "three"])
    d.placeCaret(1, 1)
    discard d.press("Ctrl+Space")
    discard d.press("Alt+}")
    ck d.sels == @[(1, 1, 2, 1)]
    ck d.press("Ctrl+X Ctrl+X").operations == @["exchange-point-and-mark"]
    ck d.sels == @[(2, 1, 1, 1)]
    ck d.state.mode == emVisual
    discard d.press("Ctrl+X Ctrl+X")
    ck d.sels == @[(1, 1, 2, 1)]
    ck d.press("Ctrl+G").operations == @["deactivate-mark"]
    ck d.sels == @[(2, 1, 2, 1)]
    ck d.state.mode == emInsert

# ---------------------------------------------------------------------------
# The text objects
# ---------------------------------------------------------------------------

type ObjectRow = object
  innerOp, aroundOp: string
    ## `select-inner-X` and `select-around-X`, written out in full so that a
    ## search for either name finds the row that pins it.
  text: string
  caret: int                  ## byte offset of the caret inside the object
  inner, around: (int, int)   ## byte spans `[a, b)`
  why: string

let objectRows = @[
  ObjectRow(innerOp: "select-inner-word", aroundOp: "select-around-word",
            text: "foo bar baz", caret: 5,
            inner: (4, 7), around: (4, 8),
            why: "`iw` is `bar`, `aw` takes the blank after it"),
  ObjectRow(innerOp: "select-inner-subword", aroundOp: "select-around-subword",
            text: "foo_bar_baz", caret: 5,
            inner: (4, 7), around: (4, 8),
            why: "`bar`, and with the `_` after it"),
  ObjectRow(innerOp: "select-inner-line", aroundOp: "select-around-line",
            text: "  abc\nxyz", caret: 3,
            inner: (0, 5), around: (0, 6),
            why: "the line's text; with its terminator"),
  ObjectRow(innerOp: "select-inner-paragraph", aroundOp: "select-around-paragraph",
            text: "a\nb\n\n\nc", caret: 0,
            inner: (0, 4), around: (0, 6),
            why: "`ip` is the lines, `ap` adds the blank lines after"),
  ObjectRow(innerOp: "select-inner-parens", aroundOp: "select-around-parens",
            text: "f(a, (b))", caret: 6,
            inner: (6, 7), around: (5, 8),
            why: "the innermost pair around the caret"),
  ObjectRow(innerOp: "select-inner-brackets", aroundOp: "select-around-brackets",
            text: "x[1, [2]]", caret: 6,
            inner: (6, 7), around: (5, 8),
            why: "`i[` / `a[`, innermost"),
  ObjectRow(innerOp: "select-inner-braces", aroundOp: "select-around-braces",
            text: "{a {b} c}", caret: 1,
            inner: (1, 8), around: (0, 9),
            why: "`i{` / `a{` from outside the nested pair"),
  ObjectRow(innerOp: "select-inner-angle", aroundOp: "select-around-angle",
            text: "Vec<Box<T>>", caret: 8,
            inner: (8, 9), around: (7, 10),
            why: "`i<` / `a<`, innermost"),
  ObjectRow(innerOp: "select-inner-quote-single", aroundOp: "select-around-quote-single",
            text: "f('ab')", caret: 3,
            inner: (3, 5), around: (2, 6), why: "`i'` / `a'`"),
  ObjectRow(innerOp: "select-inner-quote-double", aroundOp: "select-around-quote-double",
            text: "f(\"ab\")", caret: 3,
            inner: (3, 5), around: (2, 6), why: "`i\"` / `a\"`"),
  ObjectRow(innerOp: "select-inner-quote-back", aroundOp: "select-around-quote-back",
            text: "f(`ab`)", caret: 3,
            inner: (3, 5), around: (2, 6), why: "`` i` `` / `` a` ``"),
  ObjectRow(innerOp: "select-inner-tag", aroundOp: "select-around-tag",
            text: "<p><b>hi</b></p>", caret: 7,
            inner: (6, 8), around: (3, 12),
            why: "`it` / `at`, the innermost element"),
  ObjectRow(innerOp: "select-inner-indent-block", aroundOp: "select-around-indent-block",
            text: "fn() {\n    x\n    y\n}", caret: 11,
            inner: (7, 18), around: (0, 20),
            why: "vim-indent-object's `ii`, and `aI` with the lines around"),
]

for r in objectRows:
  # Spelled out, the two names must still be one object's two forms.
  doAssert r.innerOp.startsWith("select-inner-") and
           r.aroundOp == "select-around-" & r.innerOp["select-inner-".len .. ^1],
           r.innerOp & " / " & r.aroundOp

suite "selection — the text objects, from a caret inside them":
  for r in objectRows:
    test r.innerOp & " / " & r.aroundOp & " (" & r.why & ")":
      var i = docOf(bkKakoune, [r.text])
      i.selectSpan(r.caret, r.caret)
      discard i.runOp(r.innerOp)
      let mi = i.state.selection.mainRange
      ck (mi.rangeFrom, mi.rangeTo) == r.inner
      var a = docOf(bkKakoune, [r.text])
      a.selectSpan(r.caret, r.caret)
      discard a.runOp(r.aroundOp)
      let ma = a.state.selection.mainRange
      ck (ma.rangeFrom, ma.rangeTo) == r.around

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
