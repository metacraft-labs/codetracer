## test_editor_examples_folding.nim — what the recursive fold commands MEAN,
## against VS Code's
## `foldingModel.test.ts` (its `foldRecursively` / `unfoldRecursively` /
## `foldAll` / `unfoldAll` sequence).
##
## CodeTracer folds by indentation (`folding.nim`), so the fixture is VS
## Code's nested-region shape written as indented blocks: a class (r2) holding
## a method (r3) holding two `if`s (r4, r5), and one line in the class after
## the method. `EditorState.folded` holds the 0-based lines whose block is
## folded.
##
## The recursive pair acts on the innermost block the caret is in — the one
## its own line opens, or else the nearest enclosing one — and every block
## nested in it; parents and siblings are left alone. Until 2026-12-10 a caret
## on a body line folded nothing.
##
## Not pinned here: VS Code also moves a cursor that a fold hides to the end
## of the block's first line; CodeTracer leaves the selection where it is.

import std/[unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 16

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Nested = [
  "class A:",          # 0  opens r2 (lines 1-7)
  "  def foo():",      # 1  opens r3 (lines 2-6)
  "    if a:",         # 2  opens r4 (line 3)
  "      return",      # 3
  "",                  # 4  inside r3 only
  "    if b:",         # 5  opens r5 (line 6)
  "      return",      # 6
  "  y = 1",           # 7  inside r2 only
  "x = 2"]             # 8

suite "folding — VS Code's recursive sequence (foldingModel.test.ts:406)":
  test "Ctrl+K Ctrl+[ on a header folds its block and every block in it":
    var d = docOf(bkCua, Nested)
    d.placeCaret(2, 3)                        # `def foo():`
    ck d.press("Ctrl+K Ctrl+[").operations == @["fold-recursively"]
    ck d.state.folded == @[1, 2, 5]           # {r3, r4, r5}

  test "Ctrl+K Ctrl+] on a body line unfolds the block it is in, and its children":
    var d = docOf(bkCua, Nested)
    d.placeCaret(2, 3)
    discard d.press("Ctrl+K Ctrl+[")
    d.placeCaret(5, 1)                        # the blank line, inside r3
    ck d.press("Ctrl+K Ctrl+]").operations == @["unfold-recursively"]
    ck d.state.folded.len == 0

  test "a caret on a body line folds the innermost block around it":
    var d = docOf(bkCua, Nested)
    d.placeCaret(8, 3)                        # `y = 1`: in r2, not in r3
    discard d.press("Ctrl+K Ctrl+[")
    ck d.state.folded == @[0, 1, 2, 5]        # {r2, r3, r4, r5}
    d.placeCaret(5, 1)                        # inside r3
    discard d.press("Ctrl+K Ctrl+]")
    ck d.state.folded == @[0]                 # {r2}

  test "inside the innermost block only that block folds":
    var d = docOf(bkCua, Nested)
    d.placeCaret(4, 7)                        # `return`, inside r4
    discard d.press("Ctrl+K Ctrl+[")
    ck d.state.folded == @[2]                 # {r4}

  test "outside every block nothing folds":
    var d = docOf(bkCua, Nested)
    d.placeCaret(9, 1)                        # `x = 2`
    discard d.press("Ctrl+K Ctrl+[")
    ck d.state.folded.len == 0

  test "Ctrl+K Ctrl+0 folds every block, Ctrl+K Ctrl+J unfolds every block":
    var d = docOf(bkCua, Nested)
    d.placeCaret(9, 1)
    ck d.press("Ctrl+K Ctrl+0").operations == @["fold-all"]
    ck d.state.folded == @[0, 1, 2, 5]
    ck d.press("Ctrl+K Ctrl+J").operations == @["unfold-all"]
    ck d.state.folded.len == 0

  test "a legacy terminal's Ctrl+K 0 and Ctrl+K J":
    var d = docOf(bkCua, Nested, LegacyTerminalKeys)
    ck d.press("Ctrl+K 0").operations == @["fold-all"]
    ck d.state.folded == @[0, 1, 2, 5]
    ck d.press("Ctrl+K J").operations == @["unfold-all"]
    ck d.state.folded.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
