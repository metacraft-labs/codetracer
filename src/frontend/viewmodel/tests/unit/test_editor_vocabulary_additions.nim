## test_editor_vocabulary_additions.nim — motions the reference editors bind
## that the editing vocabulary did not have, by example.
##
## Vim's `ge`, `W` `B` `E` `gE`, `f` `t` `F` `T` and `(` `)` had no operation
## to resolve to, so the Vim base left those keys unbound. Each case below
## names a document with the caret written as `|`, the operation, and the
## document with the caret where the operation must leave it — the landing is
## spelled by hand, never recomputed by the algorithm under test.
##
## The laws sweep (`test_editor_vocabulary_laws.nim`) runs every declaration
## over the generated scenario documents; this file pins the exact landings
## and refusals, and the keys each base binds to them.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../keymap/vim_keymap
import ../../keymap/kakoune_keymap

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a static assertion count when a suite dies before printing.
const ExpectedAssertions = 164

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const WrapColumn = 80
  ## Wide enough that no example line wraps: every motion here is
  ## display-independent, and a wrap would only make a failure harder to read.

proc marked(spelled: string): (string, int) =
  ## `spelled` with its one `|` removed, and the offset the `|` stood at.
  let at = spelled.find('|')
  doAssert at >= 0 and spelled.find('|', at + 1) < 0,
    "an example spells exactly one caret: " & spelled
  (spelled[0 ..< at] & spelled[at + 1 .. ^1], at)

proc runAt(text: string; at: int; op: string; args = OpArgs()): OpResult =
  var st = initEditorState(text)
  st.selection = caretSelection(at)
  applyOperation(st, op, args, wrapSettings(WrapColumn))

proc lands(before, op, after: string; args = OpArgs()): bool =
  ## Whether `op` moves the caret of `before` to the caret of `after`. The two
  ## spellings must be the same document: a motion that edited would be a
  ## different defect, and it is reported as one.
  let (text, at) = marked(before)
  let (expectedText, expected) = marked(after)
  doAssert text == expectedText, "a motion example keeps its document"
  let res = runAt(text, at, op, args)
  result = res.outcome == ooActed and res.state.doc == text and
           res.state.selection.mainRange.head == expected
  if not result:
    echo "  ", op, " from ", before.escape, ": ", res.outcome, " ",
         res.refusal, ", caret ", res.state.selection.mainRange.head,
         " (expected ", expected, " — ", after.escape, ")"

proc staysPut(before, op: string; args = OpArgs()): bool =
  ## Whether `op` runs from the caret of `before` and leaves it where it was:
  ## a motion with nowhere to go that is not refused either.
  let (text, at) = marked(before)
  let res = runAt(text, at, op, args)
  result = res.outcome == ooNoOp and res.state.selection.mainRange.head == at
  if not result:
    echo "  ", op, " from ", before.escape, ": ", res.outcome, " ",
         res.refusal, ", caret ", res.state.selection.mainRange.head,
         " (expected it to stay at ", at, ")"

proc refuses(before, op: string; why: RefusalReason; args = OpArgs()): bool =
  let (text, at) = marked(before)
  let res = runAt(text, at, op, args)
  result = res.outcome == ooRefused and res.refusal == why and
           res.state.selection.mainRange.head == at
  if not result:
    echo "  ", op, " from ", before.escape, ": ", res.outcome, " ",
         res.refusal, " (expected a refusal: ", why, ")"

proc published(name: string; cat: OpCategory; arg: ArgKind): bool =
  let i = declarationNamed(name)
  result = i >= 0 and vocabulary()[i].category == cat and
           vocabulary()[i].arg == arg and not vocabulary()[i].displayDependent
  if not result:
    echo "  declaration '", name, "': ",
         (if i < 0: "absent" else: $vocabulary()[i].category & " " &
                                   $vocabulary()[i].arg)

const
  BindingDoc = "alpha x beta. Gamma x delta\n\nepsilon x\n"
    ## A document on which every motion bound below ACTS from `BindingCaret`:
    ## an `x` on each side of it, words and WORDs around it, a sentence
    ## start before it and a blank line after it.
  BindingCaret = 14
    ## Before `Gamma`. A visual selection runs from `VisualAnchor` to here.
  VisualAnchor = 10

proc bindingState(mode: EditingMode): EditorState =
  result = initEditorState(BindingDoc)
  result.mode = mode
  result.selection =
    if mode in {emVisual, emVisualLine}: singleSelection(VisualAnchor, BindingCaret)
    else: caretSelection(BindingCaret)

proc resolvesTo(km: EditingKeymap; model: BaseKeymap; mode: EditingMode;
                keys: seq[string]; operation: string;
                args = OpArgs()): bool =
  ## Whether the key sequence, typed into an editor in `mode`, runs
  ## `operation` with `args` — the resolver and the executor this product
  ## runs, not a lookup in the table. The operation must ACT from
  ## `BindingCaret`, and the keys must leave the selection the operation
  ## itself leaves when it is called with `args`: a binding that dropped its
  ## argument names the right operation and is refused, and fails here.
  let st = bindingState(mode)
  let scope = EditingScope(model: model, mode: mode)
  let (after, performed) = driveKeys(st, km, scope, keys, wrapSettings(WrapColumn))
  let direct = applyOperation(st, operation, args, wrapSettings(WrapColumn))
  let got = after.selection.mainRange
  let want = direct.state.selection.mainRange
  result = operation in performed and direct.outcome == ooActed and
           got.anchor == want.anchor and got.head == want.head
  if not result:
    echo "  ", keys.join(" "), " in ", mode, ": ", performed, ", selection ",
         got.anchor, "..", got.head, " (expected ", operation, " to act and ",
         "leave ", want.anchor, "..", want.head, "; it ", direct.outcome, ")"

proc operatorGives(km: EditingKeymap; keys: seq[string]; operation: string;
                   after: string): bool =
  ## Whether the operator keys, typed in normal mode at `BindingCaret`, run
  ## `operation` as their range and leave the document `after`.
  let st = bindingState(emNormal)
  let scope = EditingScope(model: bkVim, mode: emNormal)
  let (res, performed) = driveKeys(st, km, scope, keys, wrapSettings(WrapColumn))
  result = operation in performed and res.doc == after
  if not result:
    echo "  ", keys.join(" "), ": ", performed, ", ", res.doc.escape,
         " (expected ", operation, " and ", after.escape, ")"

proc keysGive(before: string; keys: seq[string]; after: string): bool =
  ## Whether the Vim keys, typed in normal mode with the caret where `before`
  ## spells it, leave the document `after`.
  let (text, at) = marked(before)
  var st = initEditorState(text)
  st.mode = emNormal
  st.selection = caretSelection(at)
  let scope = EditingScope(model: bkVim, mode: emNormal)
  let (res, performed) = driveKeys(st, vimKeymap().keymap, scope, keys,
                                   wrapSettings(WrapColumn))
  result = res.doc == after
  if not result:
    echo "  ", keys.join(" "), " from ", before.escape, ": ", performed, ", ",
         res.doc.escape, " (expected ", after.escape, ")"

suite "the declarations":
  test "each is published in its category, with its argument":
    ck published("word-end-left", ocMotion, akNone)
    ck published("long-word-start-right", ocMotion, akNone)
    ck published("long-word-start-left", ocMotion, akNone)
    ck published("long-word-end-right", ocMotion, akNone)
    ck published("long-word-end-left", ocMotion, akNone)
    ck published("find-char-forward", ocMotion, akChar)
    ck published("find-char-backward", ocMotion, akChar)
    ck published("till-char-forward", ocMotion, akChar)
    ck published("till-char-backward", ocMotion, akChar)
    ck published("sentence-forward", ocMotion, akNone)
    ck published("sentence-backward", ocMotion, akNone)

  test "each motion has its three forms":
    for decl in ["word-end-left", "long-word-start-right",
                 "long-word-start-left", "long-word-end-right",
                 "long-word-end-left", "find-char-forward",
                 "find-char-backward", "till-char-forward",
                 "till-char-backward", "sentence-forward",
                 "sentence-backward"]:
      for form in ["move-", "extend-", "select-"]:
        ck operationNamed(form & decl) >= 0

suite "word-end-left — VS Code's cursorWordEndLeft, Vim's ge":
  test "the end of the previous word, never the caret's own":
    ck lands("foo bar baz|", "move-word-end-left", "foo bar| baz")
    ck lands("foo bar ba|z", "move-word-end-left", "foo bar| baz")
    ck lands("foo bar |baz", "move-word-end-left", "foo bar| baz")
    ck lands("foo bar| baz", "move-word-end-left", "foo| bar baz")

  test "a separator run is a word of its own, as Monaco classifies it":
    ck lands("foo.bar|", "move-word-end-left", "foo.|bar")
    ck lands("foo.|bar", "move-word-end-left", "foo|.bar")

  test "at a line's start it continues from the previous line's end":
    # Monaco steps to the previous line's end first, and from there the word
    # ending AT that end is the caret's own, so the one before it is next.
    # Vim's `ge` lands on that end instead — after `bar` in the first case,
    # after `foo` in the second — and these two cases pin where they differ.
    ck lands("foo bar\n|baz", "move-word-end-left", "foo| bar\nbaz")
    ck lands("foo\n|\nbar", "move-word-end-left", "|foo\n\nbar")
    ck lands("foo |bar", "move-word-end-left", "foo| bar")
    ck lands("  |foo", "move-word-end-left", "|  foo")

  test "extend keeps the anchor, select spans the move":
    let (text, at) = marked("foo bar|")
    var st = initEditorState(text)
    st.selection = caretSelection(at)
    let res = applyOperation(st, "select-word-end-left", OpArgs(),
                             wrapSettings(WrapColumn))
    ck res.outcome == ooActed
    ck res.state.selection.mainRange.rangeFrom == 3
    ck res.state.selection.mainRange.rangeTo == 7

suite "the WORD motions — Vim's W B E gE":
  test "a WORD is a run of non-blanks, punctuation included":
    ck lands("|foo.bar baz", "move-long-word-start-right", "foo.bar |baz")
    ck lands("foo.bar |baz", "move-long-word-start-right", "foo.bar baz|")
    ck lands("foo.bar baz|", "move-long-word-start-left", "foo.bar |baz")
    ck lands("foo.bar |baz", "move-long-word-start-left", "|foo.bar baz")
    ck lands("fo|o.bar baz", "move-long-word-start-left", "|foo.bar baz")
    ck lands("|foo.bar baz", "move-long-word-end-right", "foo.bar| baz")
    ck lands("foo.bar| baz", "move-long-word-end-right", "foo.bar baz|")
    ck lands("foo.bar baz|", "move-long-word-end-left", "foo.bar| baz")
    ck lands("foo.bar ba|z", "move-long-word-end-left", "foo.bar| baz")
    ck lands("foo.bar |baz", "move-long-word-end-left", "foo.bar| baz")

  test "they cross lines, and blanks of any kind separate":
    ck lands("foo.bar|\n\t baz", "move-long-word-start-right",
             "foo.bar\n\t |baz")
    ck lands("foo\n\t |baz", "move-long-word-start-left", "|foo\n\t baz")
    ck lands("fo|o\n  bar", "move-long-word-end-right", "foo|\n  bar")
    ck lands("foo|\n  bar", "move-long-word-end-right", "foo\n  bar|")
    ck lands("foo\n  b|ar", "move-long-word-end-left", "foo|\n  bar")

  test "an empty line is a WORD to W, B and gE, and not to E":
    ck lands("foo|\n\nbar", "move-long-word-start-right", "foo\n|\nbar")
    ck lands("foo\n|\nbar", "move-long-word-start-right", "foo\n\n|bar")
    ck lands("foo\n\n|bar", "move-long-word-start-left", "foo\n|\nbar")
    ck lands("foo\n\n|bar", "move-long-word-end-left", "foo\n|\nbar")
    ck lands("foo|\n\nbar", "move-long-word-end-right", "foo\n\nbar|")

  test "group-right is not a WORD motion":
    # The difference the four declarations exist for: Vim's `w` stops at the
    # `.`, `W` does not.
    ck lands("|foo.bar baz", "move-group-right", "foo|.bar baz")

suite "find-char and till-char — Vim's f t F T":
  test "f lands past the character, t before it":
    ck lands("|abxcx", "move-find-char-forward", "abx|cx", OpArgs(ch: "x"))
    ck lands("abx|cx", "move-find-char-forward", "abxcx|", OpArgs(ch: "x"))
    ck lands("|abxcx", "move-till-char-forward", "ab|xcx", OpArgs(ch: "x"))
    # From just before an `x`, `t` looks past it — the repeat goes somewhere.
    ck lands("ab|xcx", "move-till-char-forward", "abxc|x", OpArgs(ch: "x"))

  test "F lands before the character, T past it":
    ck lands("xaxb|", "move-find-char-backward", "xa|xb", OpArgs(ch: "x"))
    ck lands("xa|xb", "move-find-char-backward", "|xaxb", OpArgs(ch: "x"))
    ck lands("xaxb|", "move-till-char-backward", "xax|b", OpArgs(ch: "x"))
    ck lands("xa|xb", "move-till-char-backward", "x|axb", OpArgs(ch: "x"))

  test "T looks from the caret, as Vim's T does":
    # Vim's cursor is the cluster after the caret, and Vim's `Tx` with the
    # `x` just before it stands still; so `dTx` there deletes nothing.
    ck staysPut("xax|b", "move-till-char-backward", OpArgs(ch: "x"))
    ck staysPut("xx|b", "move-till-char-backward", OpArgs(ch: "x"))
    ck keysGive("xax|b", @["d", "T", "x"], "xaxb")
    ck keysGive("xx|b", @["d", "T", "x"], "xxb")
    ck keysGive("xax|b", @["d", "F", "x"], "xab")
    ck keysGive("|axb", @["d", "t", "x"], "xb")

  test "f looks from the caret, the cluster at it included":
    # Vim's `f` never matches the character under its cursor, the cluster
    # after the caret; this core's does, because the caret an `f` leaves
    # stands past its match and the next `f` must reach an adjacent one. So
    # from the first `x` of `xxb`, Vim's `dfx` deletes both and this one
    # deletes the first. These pin the core's rule.
    ck keysGive("|xxb", @["d", "f", "x"], "xb")
    ck keysGive("x = |\"foo\" + y", @["d", "f", "\""], "x = foo\" + y")
    ck lands("|xbcxd", "move-find-char-forward", "x|bcxd", OpArgs(ch: "x"))
    ck lands("|axxb", "move-find-char-forward", "ax|xb", OpArgs(ch: "x"))
    ck lands("ax|xb", "move-find-char-forward", "axx|b", OpArgs(ch: "x"))

  test "the search stays on the caret's line":
    ck refuses("|ab\nx", "move-find-char-forward", rrNoMatch, OpArgs(ch: "x"))
    ck refuses("x\nab|", "move-find-char-backward", rrNoMatch, OpArgs(ch: "x"))
    ck refuses("|abx", "move-find-char-forward", rrNoMatch, OpArgs(ch: "q"))
    ck refuses("x\nab|", "move-till-char-backward", rrNoMatch, OpArgs(ch: "x"))

  test "the character is a whole grapheme cluster":
    # `e` + U+0301 is one cluster, `é`, and it is not an `e`.
    ck lands("|é e", "move-find-char-forward", "é e|",
             OpArgs(ch: "e"))
    ck lands("|ab é", "move-find-char-forward", "ab é|",
             OpArgs(ch: "é"))

  test "an empty or multi-cluster argument is refused":
    ck refuses("|abx", "move-find-char-forward", rrMissingArgument)
    ck refuses("|abx", "move-till-char-forward", rrMissingArgument,
               OpArgs(ch: "bx"))

  test "the select form is what an operator after f or t consumes":
    let (text, at) = marked("a|bcxd")
    var st = initEditorState(text)
    st.selection = caretSelection(at)
    let f = applyOperation(st, "select-find-char-forward", OpArgs(ch: "x"),
                           wrapSettings(WrapColumn))
    ck f.state.selection.mainRange.rangeFrom == 1
    ck f.state.selection.mainRange.rangeTo == 4
    let t = applyOperation(st, "select-till-char-forward", OpArgs(ch: "x"),
                           wrapSettings(WrapColumn))
    ck t.state.selection.mainRange.rangeFrom == 1
    ck t.state.selection.mainRange.rangeTo == 3

suite "sentence-forward and sentence-backward — Vim's ) and (":
  test "a sentence ends at . ! or ? and the blanks after it":
    ck lands("|One. Two! Three?", "move-sentence-forward",
             "One. |Two! Three?")
    ck lands("One. |Two! Three?", "move-sentence-forward",
             "One. Two! |Three?")
    ck lands("One. Two! |Three?", "move-sentence-forward",
             "One. Two! Three?|")
    ck lands("One. Two! Thr|ee?", "move-sentence-backward",
             "One. Two! |Three?")
    ck lands("One. Two! |Three?", "move-sentence-backward",
             "One. |Two! Three?")
    ck lands("One. |Two! Three?", "move-sentence-backward",
             "|One. Two! Three?")

  test "closing quotes and brackets may follow the mark":
    ck lands("|He said \"Hi.\" Then (so?)  went", "move-sentence-forward",
             "He said \"Hi.\" |Then (so?)  went")
    ck lands("He said \"Hi.\" |Then (so?)  went", "move-sentence-forward",
             "He said \"Hi.\" Then (so?)  |went")

  test "a single quote and a bracket close a sentence too":
    ck lands("|She wrote 'done.' Next", "move-sentence-forward",
             "She wrote 'done.' |Next")
    ck lands("|See [a.] Then", "move-sentence-forward", "See [a.] |Then")
    ck lands("|It's here. Now", "move-sentence-forward", "It's here. |Now")

  test "one line break is not a boundary without an end mark":
    ck lands("|One\nTwo three. Four", "move-sentence-forward",
             "One\nTwo three. |Four")
    ck lands("One\nTwo three. |Four", "move-sentence-backward",
             "|One\nTwo three. Four")

  test "a mark not followed by a blank ends nothing":
    ck lands("|e.g.x and 3.14 end", "move-sentence-forward",
             "e.g.x and 3.14 end|")
    ck lands("One.\n|Two", "move-sentence-backward", "|One.\nTwo")
    ck lands("|One.\nTwo", "move-sentence-forward", "One.\n|Two")

  test "an empty line is a boundary, and so is the paragraph after it":
    ck lands("|One\n\nTwo", "move-sentence-forward", "One\n|\nTwo")
    ck lands("One\n|\nTwo", "move-sentence-forward", "One\n\n|Two")
    ck lands("One\n\n|Two", "move-sentence-backward", "One\n|\nTwo")
    ck lands("One\n|\nTwo", "move-sentence-backward", "|One\n\nTwo")
    ck lands("One\n\n  |Two", "move-sentence-backward", "One\n|\n  Two")

  test "going back, a run of blank lines bounds the paragraph at its last":
    # As `paragraph-backward` lands, and Vim's `(`; going forward the first
    # blank line is the boundary, as `paragraph-forward` lands.
    ck lands("One\n\n\n|Two", "move-sentence-backward", "One\n\n|\nTwo")
    ck lands("One\n\n|\nTwo", "move-sentence-backward", "|One\n\n\nTwo")
    ck lands("|One\n\n\nTwo", "move-sentence-forward", "One\n|\n\nTwo")
    ck lands("One\n|\n\nTwo", "move-sentence-forward", "One\n\n\n|Two")
    ck lands("One\n\n\n|Two", "move-paragraph-backward", "One\n\n|\nTwo")

  test "the document's leading blanks do not start a sentence":
    # Vim's `)` from them goes to the end of the first sentence; `(` from
    # there goes to the document's start.
    ck lands("|  Lead. Two", "move-sentence-forward", "  Lead. |Two")
    ck lands("  Lead. |Two", "move-sentence-backward", "|  Lead. Two")

  test "a start that would split a cluster is not one":
    # A space followed by U+0301 is one cluster, so no sentence starts inside it.
    ck lands("|One. \u0301x. Two", "move-sentence-forward",
             "One. \u0301x. |Two")

  test "paragraph-forward is not a sentence motion":
    ck lands("|One. Two\n\nThree", "move-paragraph-forward",
             "One. Two\n|\nThree")
    ck lands("|One. Two\n\nThree", "move-sentence-forward",
             "One. |Two\n\nThree")

suite "the Vim base binds them":
  let km = vimKeymap().keymap
  test "ge and gE":
    ck resolvesTo(km, bkVim, emNormal, @["g", "e"], "move-word-end-left")
    ck resolvesTo(km, bkVim, emVisual, @["g", "e"], "extend-word-end-left")
    ck resolvesTo(km, bkVim, emNormal, @["g", "E"], "move-long-word-end-left")

  test "W B E":
    ck resolvesTo(km, bkVim, emNormal, @["W"], "move-long-word-start-right")
    ck resolvesTo(km, bkVim, emNormal, @["B"], "move-long-word-start-left")
    ck resolvesTo(km, bkVim, emNormal, @["E"], "move-long-word-end-right")
    ck resolvesTo(km, bkVim, emVisual, @["W"], "extend-long-word-start-right")

  test "f t F T take the next key as their character":
    for (key, decl) in [("f", "find-char-forward"), ("t", "till-char-forward"),
                        ("F", "find-char-backward"),
                        ("T", "till-char-backward")]:
      ck resolvesTo(km, bkVim, emNormal, @[key, "x"], "move-" & decl,
                    OpArgs(ch: "x"))
      ck resolvesTo(km, bkVim, emVisual, @[key, "x"], "extend-" & decl,
                    OpArgs(ch: "x"))

  test "after an operator they are the select form":
    ck operatorGives(km, @["d", "t", "x"], "select-till-char-forward",
                     "alpha x beta. x delta\n\nepsilon x\n")
    ck operatorGives(km, @["d", "f", "x"], "select-find-char-forward",
                     "alpha x beta.  delta\n\nepsilon x\n")
    ck operatorGives(km, @["c", "W"], "select-long-word-start-right",
                     "alpha x beta. x delta\n\nepsilon x\n")

  test "( and )":
    ck resolvesTo(km, bkVim, emNormal, @[")"], "move-sentence-forward")
    ck resolvesTo(km, bkVim, emNormal, @["("], "move-sentence-backward")

  test "d f x deletes through the x, d t x up to it":
    let base = initEditorState("abcxdx")
    let scope = EditingScope(model: bkVim, mode: emNormal)
    let (afterF, _) = driveKeys(base, km, scope, @["d", "f", "x"],
                                wrapSettings(WrapColumn))
    ck afterF.doc == "dx"
    let (afterT, _) = driveKeys(base, km, scope, @["d", "t", "x"],
                                wrapSettings(WrapColumn))
    ck afterT.doc == "xdx"

suite "no base leaves them unaccounted for":
  test "every new operation is bound or filed in the modal bases":
    for def in [vimKeymap(), kakouneKeymap()]:
      ck coverageGaps(def).len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
