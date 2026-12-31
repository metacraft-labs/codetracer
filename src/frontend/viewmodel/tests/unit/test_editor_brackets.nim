## test_editor_brackets.nim — `editor/brackets.nim`: the scan the
## `matching-bracket` motion and the matching-bracket highlight share.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_brackets.nim
##
## Pure functions and the real operation vocabulary over literal documents;
## no stand-in. The highlight cases pin the desktop's behaviour from before
## its matcher moved into the core (the desktop now asks
## `editor_display.bracketHighlight`, which calls `bracketPairAt`): the
## bracket AT the caret wins over the one before it, only `()[]{}` pair, and
## the scan is bounded.

import std/[options, strutils, unittest]

import ../../editor/brackets
import ../../editor/editor_state
import ../../editor/operations
import ../../editor/selection
import ../../editor/wrap

const Doc = "f(a[1], {b}) < c"
  #          0123456789012345

suite "the highlight's pair at the caret":

  test "the bracket at the caret, else the one just before it":
    check bracketPairAt(Doc, 1) == BracketPair(found: true, a: 1, b: 11)
    check bracketPairAt(Doc, 2) == BracketPair(found: true, a: 1, b: 11)
    check bracketPairAt(Doc, 11) == BracketPair(found: true, a: 1, b: 11)
    check bracketPairAt(Doc, 12) == BracketPair(found: true, a: 1, b: 11)
    # At 3 the caret is ON '[', which wins over the 'a' before it.
    check bracketPairAt(Doc, 3) == BracketPair(found: true, a: 3, b: 5)
    check bracketPairAt(Doc, 9) == BracketPair(found: true, a: 8, b: 10)

  test "no bracket at or before the caret, and angle brackets do not pair":
    check not bracketPairAt(Doc, 0).found
    check not bracketPairAt(Doc, 14).found       # after '<'
    check not bracketPairAt("((", 1).found       # unbalanced

  test "the scan is bounded":
    let far = "(" & "x".repeat(300) & ")"
    check bracketPairAt(far, 0).found
    check not bracketPairAt(far, 0, limit = 100).found

suite "the motion's pair, through the vocabulary":

  test "matching-bracket jumps from the first bracket at or after the caret":
    let st = initEditorState(Doc, caretSelection(0))
    let r = applyOperation(st, "move-matching-bracket", OpArgs(),
                           WrapSettings(policy: DefaultColumnPolicy))
    check r.state.selection.mainRange.head == 11
    let back = applyOperation(r.state, "move-matching-bracket", OpArgs(),
                              WrapSettings(policy: DefaultColumnPolicy))
    check back.state.selection.mainRange.head == 1

  test "the motion pairs angle brackets, the highlight does not":
    let st = initEditorState("<a>", caretSelection(0))
    let r = applyOperation(st, "move-matching-bracket", OpArgs(),
                           WrapSettings(policy: DefaultColumnPolicy))
    check r.state.selection.mainRange.head == 2
    check not bracketPairAt("<a>", 0).found
