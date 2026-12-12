## test_editor_syntax_selection.nim — Expand Selection and Shrink Selection
## (`select-parent-syntax` / `select-child-syntax`, the CUA base's
## Shift+Alt+Right / Shift+Alt+Left), and the parse they and the other
## syntax operations read.
##
## REGRESSION. No code path ever marked the editor's parse fresh, so both
## operations refused with `rrStaleParse` on every document, in every front
## end: the keys did nothing. They now answer without a parse, stepping out
## through word, quotes and brackets, indent block, line and document the
## way VS Code's smart select does (`operations.cSelectParentSyntax`), and
## walk back through those steps. A parse delivered for the document's
## current version (`editing_core.installSyntaxTree`) makes the steps follow
## the syntax tree and lets the syntax motions and objects answer; a parse
## that arrives after an edit is dropped and counted.
##
## Everything goes through the real keymap and the real document, with no
## mocks. The trees are built by hand (`syntax_tree.addNode`) in the shape a
## tree-sitter parse has — named nodes for grammar categories, anonymous ones
## for tokens — so the suite needs no grammar; the terminal's highlight
## producer suite drives the real parser.

import std/unittest
import ../../../../common/assertion_tally
import ../../editing_core

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 209
  ## Asserted against the runtime tally after the last test
  ## (`whenEveryTestRan`). Written last, from a run.

const Desktop = KeyDelivery(frontEnd: feDesktop, platform: pkLinux,
                            keyProtocol: kpKitty)

proc docOf(text: string): EditingDocument =
  initEditingDocument("demo.nim", text, bkCua, terminalWrapSettings(), 20,
                      Desktop)

func selected(d: EditingDocument): string =
  let r = d.state.selection.mainRange
  d.text[r.rangeFrom ..< r.rangeTo]

var clock = 1_000'i64

proc press(d: var EditingDocument; key: string): KeyApplication =
  ## One key, 10 ms after the last: well inside the selection history's
  ## grouping delay, so a step that was grouped away would show.
  clock += 10
  d.applyKey(editScopeOf(d), key, clock)

proc expandSteps(d: var EditingDocument; presses: int): seq[string] =
  ## The text selected after each of `presses` presses of Shift+Alt+Right.
  for _ in 1 .. presses:
    let r = d.press("Shift+Alt+Right")
    counted r.operations == @["select-parent-syntax"]
    result.add d.selected

proc shrinkSteps(d: var EditingDocument; presses: int): seq[string] =
  ## The same for Shift+Alt+Left.
  for _ in 1 .. presses:
    let r = d.press("Shift+Alt+Left")
    counted r.operations == @["select-child-syntax"]
    result.add d.selected

proc treeOf(textLen: int;
            nodes: openArray[(int, int, int, string, bool)]): SyntaxTree =
  ## A hand-built parse: `(first, last, parent, kind, named)` in pre-order.
  result = newSyntaxTree(textLen)
  for (first, last, parent, kind, named) in nodes:
    discard result.addNode(first, last, parent, kind, named)

proc install(d: var EditingDocument; tree: SyntaxTree): ReconcileOutcome =
  var rep: StalenessReport
  d.installSyntaxTree(d.version, tree, rep)

# ===========================================================================
# WITHOUT A PARSE — the fallback chain
# ===========================================================================

suite "expand selection with no parse (Shift+Alt+Right)":
  test "on a word inside parentheses, the first press selects the word":
    # The reproducer: this refused with `rrStaleParse` and selected nothing.
    var d = docOf("echo(alpha, beta)\n")
    d.moveCaretTo(0, 7)                     # inside `alpha`
    counted d.state.parse == pfStale        # no parse has been delivered
    let named = applyOperation(d.state, "select-parent-syntax", OpArgs(),
                               d.settings)
    counted named.refusal == rrNone
    counted named.outcome == ooActed
    let r = d.press("Shift+Alt+Right")
    counted r.operations == @["select-parent-syntax"]
    counted r.outcome == eoMoved
    counted d.selected == "alpha"

  test "it steps out through the brackets and the line to the document":
    var d = docOf("echo(alpha, beta)\n")
    d.moveCaretTo(0, 7)
    counted d.expandSteps(6) == @[
      "alpha", "alpha, beta", "(alpha, beta)", "echo(alpha, beta)",
      "echo(alpha, beta)\n",
      "echo(alpha, beta)\n"]                # the whole document: no further

  test "a press on the whole document is a no-op, not a refusal":
    var d = docOf("abc\n")
    discard d.press("Ctrl+a")
    counted d.selected == "abc\n"
    let r = applyOperation(d.state, "select-parent-syntax", OpArgs(),
                           d.settings)
    counted r.outcome == ooNoOp
    counted r.refusal == rrNone

  test "quotes come before the brackets that hold them":
    var d = docOf("say(\"hi there\")\n")
    d.moveCaretTo(0, 10)                    # inside `there`
    counted d.expandSteps(5) == @[
      "there", "hi there", "\"hi there\"", "(\"hi there\")",
      "say(\"hi there\")"]

  test "the indent block comes after its lines and before the document":
    var d = docOf("if ready:\n    go(a)\n    stop()\n")
    d.moveCaretTo(1, 7)                     # on `a`
    counted d.expandSteps(8) == @[
      "a", "(a)", "go(a)", "    go(a)", "    go(a)\n",
      "    go(a)\n    stop()",               # the indent block
      "    go(a)\n    stop()\n",
      "if ready:\n    go(a)\n    stop()\n"]  # with its header: the document

  test "a caret just past a word selects that word":
    # VS Code's `getWordAtPosition` answers at a word's end as well.
    var d = docOf("f(alpha, beta)\n")
    d.moveCaretTo(0, 7)                     # between `alpha` and `,`
    counted d.expandSteps(1) == @["alpha"]

  test "a bracket pair that closes inside the selection is stepped over":
    var d = docOf("f((x) + (y))\n")
    d.selectSpan(3, 10)                     # `x) + (y`
    counted d.expandSteps(1) == @["(x) + (y)"]

  test "two carets in one word grow into one range":
    var d = docOf("alphabet soup\n")
    d.state.selection = editorSelection(@[caret(1), caret(5)], 0)
    discard d.press("Shift+Alt+Right")
    counted d.state.selection.rangeCount == 1
    counted d.selected == "alphabet"

suite "shrink selection with no parse (Shift+Alt+Left)":
  test "it walks back through every expansion, to the caret":
    var d = docOf("echo(alpha, beta)\n")
    d.moveCaretTo(0, 7)
    discard d.expandSteps(5)
    counted d.selected == "echo(alpha, beta)\n"
    counted d.shrinkSteps(5) == @[
      "echo(alpha, beta)", "(alpha, beta)", "alpha, beta", "alpha", ""]
    counted d.state.selection.mainRange.head == 7
    # Nothing left to walk back, and no parse to walk into: a no-op.
    let r = applyOperation(d.state, "select-child-syntax", OpArgs(),
                           d.settings)
    counted r.outcome == ooNoOp
    counted r.refusal == rrNone

  test "a shrink can be expanded again, to the same ranges":
    var d = docOf("echo(alpha, beta)\n")
    d.moveCaretTo(0, 7)
    discard d.expandSteps(3)
    discard d.shrinkSteps(2)
    counted d.selected == "alpha"
    counted d.expandSteps(2) == @["alpha, beta", "(alpha, beta)"]

  test "it does not undo a selection change that was not an expansion":
    # `select-all` records the caret it left, as every selection command
    # does. Shrinking from the whole document is not going back to it: the
    # caret's expansion is the word, not the document.
    var d = docOf("echo(alpha, beta)\n")
    d.moveCaretTo(0, 7)
    discard d.press("Ctrl+a")
    let r = applyOperation(d.state, "select-child-syntax", OpArgs(),
                           d.settings)
    counted r.outcome == ooNoOp
    counted d.selected == "echo(alpha, beta)\n"

  test "right after an edit it never undoes the edit":
    # REGRESSION. Right after an edit the history's top event is the edit,
    # and `popUndoSelection` hands back the edit's own inverse (the step
    # `undo-selection` takes). Shrink took it whenever the selection from
    # before the edit expanded to the one after it: commenting `foo` leaves
    # `# foo` selected, which is what Expand makes of the old `foo` range
    # over the new text, so Shift+Alt+Left uncommented the line.
    var d = docOf("foo\nbar\n")
    d.selectSpan(0, 3)
    discard d.press("Ctrl+/")
    counted d.text == "# foo\nbar\n"
    let commented = d.state.selection
    let r = d.press("Shift+Alt+Left")
    counted r.operations == @["select-child-syntax"]
    counted r.outcome == eoMoved            # the key was ours; no text moved
    counted d.text == "# foo\nbar\n"
    counted d.state.selection == commented
    discard d.press("Ctrl+z")               # the edit is still Undo's to take
    counted d.text == "foo\nbar\n"

  test "nor an indent":
    var d = docOf("foo\nbar\n")
    d.selectSpan(0, 3)
    discard d.press("Ctrl+]")
    let indented = d.text
    counted indented != "foo\nbar\n"
    let r = d.press("Shift+Alt+Left")
    counted r.operations == @["select-child-syntax"]
    counted r.outcome == eoMoved
    counted d.text == indented

# ===========================================================================
# WITH A PARSE — installed for the current version, retired by an edit
# ===========================================================================

const Assignment = "x = a + b * c\n"
  ## `x` at 0, `a` at 4, `b` at 8, `*` at 10, `c` at 12, the terminator at 13.

proc assignmentTree(): SyntaxTree =
  ## What a Python grammar makes of `Assignment`: the product binds tighter,
  ## so `b * c` is a node no text object can see.
  treeOf(Assignment.len, [
    (0, 14, -1, "module", true),
    (0, 13, 0, "assignment", true),
    (0, 1, 1, "identifier", true),
    (2, 3, 1, "=", false),
    (4, 13, 1, "binary_operator", true),
    (4, 5, 4, "identifier", true),
    (6, 7, 4, "+", false),
    (8, 13, 4, "binary_operator", true),
    (8, 9, 7, "identifier", true),
    (10, 11, 7, "*", false),
    (12, 13, 7, "identifier", true)])

const Call = "echo(alpha, beta)\n"
  ## `(` at 4, `alpha` 5..9, `,` at 10, `beta` 12..15, `)` at 16.

proc callTree(): SyntaxTree =
  treeOf(Call.len, [
    (0, 18, -1, "source_file", true),
    (0, 17, 0, "call", true),
    (0, 4, 1, "identifier", true),
    (4, 17, 1, "argument_list", true),
    (4, 5, 3, "(", false),
    (5, 10, 3, "identifier", true),
    (10, 11, 3, ",", false),
    (12, 16, 3, "identifier", true),
    (16, 17, 3, ")", false)])

const Procedure = "proc f(x: int) =\n  echo x\n"
  ## The first line is bytes 0..15 and its terminator 16; the body `echo x`
  ## is 19..24 and its terminator 25.

proc procedureTree(): SyntaxTree =
  treeOf(Procedure.len, [
    (0, 26, -1, "source_file", true),
    (0, 25, 0, "proc_declaration", true),
    (0, 4, 1, "proc", false),
    (5, 6, 1, "identifier", true),
    (6, 14, 1, "parameter_declaration_list", true),
    (6, 7, 4, "(", false),
    (7, 13, 4, "parameter_declaration", true),
    (7, 8, 6, "identifier", true),
    (10, 13, 6, "type_expression", true),
    (13, 14, 4, ")", false),
    (15, 16, 1, "=", false),
    (19, 25, 1, "statement_list", true),
    (19, 25, 11, "call", true),
    (19, 23, 12, "identifier", true),
    (24, 25, 12, "argument_list", true),
    (24, 25, 14, "identifier", true)])

suite "a parse delivered for the current version":
  test "installing it marks the parse fresh":
    var d = docOf(Assignment)
    var rep: StalenessReport
    counted d.installSyntaxTree(d.version, assignmentTree(), rep) == roApplied
    counted d.state.parse == pfFresh
    counted d.state.hasFreshParse
    counted rep.total(pkTreeSitter) == 1

  test "with it, expansion follows the tree":
    var d = docOf(Assignment)
    discard d.install(assignmentTree())
    d.moveCaretTo(0, 8)                     # before `b`
    counted d.expandSteps(5) == @[
      "b", "b * c", "a + b * c", "x = a + b * c", Assignment]

  test "without it, the same presses skip the product":
    var d = docOf(Assignment)
    d.moveCaretTo(0, 8)
    counted d.expandSteps(2) == @["b", "x = a + b * c"]

  test "shrinking walks back through the tree's steps, keeping the parse":
    var d = docOf(Assignment)
    discard d.install(assignmentTree())
    d.moveCaretTo(0, 8)
    discard d.expandSteps(3)
    counted d.shrinkSteps(3) == @["b * c", "b", ""]
    counted d.state.hasFreshParse            # a selection step edits nothing

  test "a selection made otherwise shrinks into its first child node":
    var d = docOf(Assignment)
    discard d.install(assignmentTree())
    d.selectSpan(4, 13)                     # `a + b * c`, by hand
    counted d.shrinkSteps(1) == @["a"]

  test "with a parse of the edited text, Shrink still leaves the edit alone":
    # The tree makes the comment a node, so the selection from before the
    # edit expands to it exactly: the same trap, reached through the parse.
    var d = docOf("foo\nbar\n")
    d.selectSpan(0, 3)
    discard d.press("Ctrl+/")
    counted d.text == "# foo\nbar\n"
    counted d.install(treeOf(10, [(0, 10, -1, "module", true),
                                  (0, 5, 0, "comment", true),
                                  (6, 9, 0, "identifier", true)])) ==
            roApplied
    let r = d.press("Shift+Alt+Left")
    counted r.outcome == eoMoved
    counted d.text == "# foo\nbar\n"

  test "syntax-left and syntax-right climb out to the enclosing nodes":
    var d = docOf(Assignment)
    discard d.install(assignmentTree())
    d.moveCaretTo(0, 10)                    # on `*`
    var lands: seq[int] = @[]
    for _ in 1 .. 3:
      counted d.applyNamed("move-syntax-left", OpArgs(), clock) == eoMoved
      lands.add d.state.selection.mainRange.head
    counted lands == @[8, 4, 0]
    let past = applyOperation(d.state, "move-syntax-left", OpArgs(),
                              d.settings)
    counted past.outcome == ooRefused
    counted past.refusal == rrNoEnclosingObject
    d.moveCaretTo(0, 8)
    lands = @[]
    for _ in 1 .. 3:
      counted d.applyNamed("move-syntax-right", OpArgs(), clock) == eoMoved
      lands.add d.state.selection.mainRange.head
    counted lands == @[9, 13, 14]

  test "the syntax-node object is the innermost node with children":
    var d = docOf(Call)
    discard d.install(callTree())
    d.moveCaretTo(0, 7)
    counted d.applyNamed("select-around-syntax-node", OpArgs(),
                         clock) == eoMoved
    counted d.selected == "(alpha, beta)"
    d.moveCaretTo(0, 7)
    counted d.applyNamed("select-inner-syntax-node", OpArgs(), clock) == eoMoved
    counted d.selected == "alpha, beta"   # between its delimiters

  test "the argument object takes its separator with it":
    var d = docOf(Call)
    discard d.install(callTree())
    d.moveCaretTo(0, 7)
    counted d.applyNamed("select-inner-argument", OpArgs(), clock) == eoMoved
    counted d.selected == "alpha"
    d.moveCaretTo(0, 7)
    counted d.applyNamed("select-around-argument", OpArgs(), clock) == eoMoved
    counted d.selected == "alpha, "
    d.moveCaretTo(0, 13)                    # the last argument
    counted d.applyNamed("select-around-argument", OpArgs(), clock) == eoMoved
    counted d.selected == ", beta"

  test "the function object is the declaration, its inner the body":
    var d = docOf(Procedure)
    discard d.install(procedureTree())
    d.moveCaretTo(1, 7)                     # on the `x` in the body
    counted d.applyNamed("select-around-function", OpArgs(), clock) == eoMoved
    counted d.selected == "proc f(x: int) =\n  echo x"
    d.moveCaretTo(1, 7)
    counted d.applyNamed("select-inner-function", OpArgs(), clock) == eoMoved
    counted d.selected == "echo x"

suite "a fresh parse is not an indenter":
  test "Vim's == and Kakoune's = refuse with a parse, and leave the text":
    # REGRESSION. `reindent-selection` was gated on the bare parse flag and,
    # past it, gave every selected line one indent unit. Once the terminal
    # installed parses, `==` flattened `echo 1` to one level, which in Nim
    # moves it out of the `if`. It refuses until an indenter answers. The
    # body is two levels deep at either usual unit (two or four spaces), so
    # one unit would change it.
    const Nested = "proc f() =\n    if x:\n        echo 1\n"
    for keymap in [bkVim, bkKakoune]:
      var d = initEditingDocument("demo.nim", Nested, keymap,
                                  terminalWrapSettings(), 20, Desktop)
      counted d.install(treeOf(Nested.len,
                               [(0, Nested.len, -1, "module", true)])) ==
              roApplied
      d.moveCaretTo(2, 10)                  # on `echo 1`
      var ran: seq[string] = @[]
      for key in (if keymap == bkVim: @["=", "="] else: @["="]):
        ran.add d.press(key).operations
      counted "reindent-selection" in ran
      counted d.text == Nested
      counted d.state.hasFreshParse         # nothing was edited
      let named = applyOperation(d.state, "reindent-selection", OpArgs(),
                                 d.settings)
      counted named.outcome == ooRefused
      counted named.refusal == rrHostRequired

# ===========================================================================
# A PARSE'S OFFSETS ARE BYTES; A SELECTION'S ARE CLUSTER BOUNDARIES
# ===========================================================================
#
# Every tree below is the vendored Cadence grammar's parse of its text,
# node for node, as the terminal's highlighter builds it.

const CrlfComment = "// hi\r\nlet x = 1\r\n"
  ## `hi` is 3..4, the first CR is at 5 and its LF at 6; `let` is 7..9, `x`
  ## at 11, `1` at 15, the second CR at 16 and its LF at 17. A CR and the LF
  ## after it are ONE grapheme cluster (UAX #29 GB3,
  ## https://www.unicode.org/reports/tr29/#GB3), so 6 and 17 are not
  ## cluster boundaries and no selection may end there.

proc crlfCommentTree(): SyntaxTree =
  ## Cadence's line comment is `token(seq('//', /[^\n]*/))`, which keeps
  ## the CR, so the comment's node ends at 6, between the CR and its LF.
  treeOf(CrlfComment.len, [
    (0, 18, -1, "source_file", true),
    (0, 6, 0, "line_comment", true),
    (7, 16, 0, "variable_declaration", true),
    (7, 10, 2, "let", false),
    (11, 12, 2, "identifier", true),
    (13, 14, 2, "=", false),
    (15, 16, 2, "primary_expression", true),
    (15, 16, 6, "integer_literal", true)])

const Decomposed = "let x = cafe\u0301 * 2\n"
  ## The `é` is DECOMPOSED: an `e` at 11 and U+0301, the combining acute
  ## accent, at 12..13, one grapheme cluster `[11, 14)` (UAX #29 GB9,
  ## https://www.unicode.org/reports/tr29/#GB9), so 12 and 13 are not
  ## cluster boundaries. `café` is 8..13, `*` is at 15 and `2` at 17.

proc decomposedTree(): SyntaxTree =
  ## Cadence's identifiers are ASCII (`/[a-zA-Z_][a-zA-Z0-9_]*/`), so the
  ## identifier is `cafe` and ends at 12, inside the `é`; the mark it stops
  ## before is an ERROR node, which starts there.
  treeOf(Decomposed.len, [
    (0, 19, -1, "source_file", true),
    (0, 18, 0, "variable_declaration", true),
    (0, 3, 1, "let", false),
    (4, 5, 1, "identifier", true),
    (6, 7, 1, "=", false),
    (8, 18, 1, "binary_expression", true),
    (8, 12, 5, "primary_expression", true),
    (8, 12, 6, "identifier", true),          # `cafe`
    (12, 14, 5, "ERROR", true),              # the mark
    (12, 14, 8, "ERROR", true),
    (15, 16, 5, "*", false),
    (17, 18, 5, "primary_expression", true),
    (17, 18, 11, "integer_literal", true)])

func trailingComment(eol: string): string =
  ## A binary expression broken after its operator, with a comment there.
  ## `1` is at 8, `+` at 10 and `// hi` is 12..16; `eol` starts at 17.
  "let x = 1 + // hi" & eol & "  2" & eol

proc trailingCommentTree(eol: string): SyntaxTree =
  ## Cadence puts the comment INSIDE the expression it interrupts. With
  ## CRLF the comment keeps the CR, ending at 18; with LF it ends at 17.
  let k = eol.len                           # 1 for LF, 2 for CRLF
  treeOf(trailingComment(eol).len, [
    (0, 20 + 2 * k, -1, "source_file", true),
    (0, 20 + k, 0, "variable_declaration", true),
    (0, 3, 1, "let", false),
    (4, 5, 1, "identifier", true),
    (6, 7, 1, "=", false),
    (8, 20 + k, 1, "binary_expression", true),
    (8, 9, 5, "primary_expression", true),
    (8, 9, 6, "integer_literal", true),
    (10, 11, 5, "+", false),
    (12, 16 + k, 5, "line_comment", true),
    (19 + k, 20 + k, 5, "primary_expression", true),
    (19 + k, 20 + k, 10, "integer_literal", true)])

func splitsCrlf(text: string; p: int): bool =
  ## Whether offset `p` falls between a CR and the LF after it.
  p > 0 and p < text.len and text[p - 1] == '\r' and text[p] == '\n'

func selectionSplitsCrlf(d: EditingDocument): bool =
  for r in d.state.selection:
    if splitsCrlf(d.text, r.rangeFrom) or splitsCrlf(d.text, r.rangeTo):
      return true
  false

suite "a parse's offsets reach the selection on cluster boundaries":
  test "Expand never stops between a CR and its LF":
    # REGRESSION. Expand took the comment's node as it was, `[0, 6)`, so
    # the third press ended between the CR and the LF. On boundaries the
    # node ends at the CR, with its line's text, which the second press has
    # selected by then, so the line with its terminator is next.
    var d = docOf(CrlfComment)
    counted d.install(crlfCommentTree()) == roApplied
    d.moveCaretTo(0, 3)                     # on `hi`
    var steps: seq[string] = @[]
    var splits = 0
    for _ in 1 .. 5:
      steps.add d.expandSteps(1)
      if d.selectionSplitsCrlf: inc splits
    counted splits == 0
    counted steps == @["hi", "// hi", "// hi\r\n", "// hi\r\nlet x = 1",
                       CrlfComment]

  test "Expand climbs past a comment its CR made no larger, as with LF":
    # REGRESSION. With the comment selected, the LF parse's node around it
    # is the expression. The CRLF parse's is the comment again, `[12, 18)`,
    # which on boundaries is `// hi` itself: Expand turned it down and took
    # the line's text, `let x = 1 + // hi`, never selecting the expression.
    for eol in ["\n", "\r\n"]:
      var d = docOf(trailingComment(eol))
      counted d.install(trailingCommentTree(eol)) == roApplied
      d.selectSpan(12, 17)                  # `// hi`
      counted d.expandSteps(1) == @["1 + // hi" & eol & "  2"]

  test "typing over the expanded comment leaves no bare LF":
    # The review's reproduction: three presses, then `z`, gave
    # `z\nlet x = 1\r\n` — a CRLF file with an LF-only line in it.
    var d = docOf(CrlfComment)
    counted d.install(crlfCommentTree()) == roApplied
    d.moveCaretTo(0, 3)
    discard d.expandSteps(3)
    discard d.press("z")
    counted d.text == "zlet x = 1\r\n"

  test "Shrink into that node stops before the CR":
    # REGRESSION. With no expansion to walk back, Shrink takes the first
    # named node inside the range — here the comment — and took it as it
    # was, ending between the CR and the LF.
    var d = docOf(CrlfComment)
    counted d.install(crlfCommentTree()) == roApplied
    d.selectSpan(0, 7)                      # the first line, with its CRLF
    counted d.shrinkSteps(1) == @["// hi"]
    counted not d.selectionSplitsCrlf

  test "syntax-right moves past the CRLF the node ends inside":
    # REGRESSION. The comment's end, 6, was snapped BACK, to 5: from 5 the
    # motion landed where it began and reported a move. A rightward motion
    # snaps forward, to the start of the next line.
    var d = docOf(CrlfComment)
    counted d.install(crlfCommentTree()) == roApplied
    for column in [3, 5]:                   # on `hi`, and just before the CR
      d.moveCaretTo(0, column)
      let r = applyOperation(d.state, "move-syntax-right", OpArgs(),
                             d.settings)
      counted r.outcome == ooActed
      counted r.state.selection.mainRange.head == 7

  test "Expand keeps a decomposed character whole":
    # REGRESSION. The identifier `cafe` ends inside the `é`: taken as it
    # was, the first press selected `cafe`, splitting the accent from its
    # letter. A node's end goes forward to the end of its character, so the
    # first press selects `café`, as the word does.
    var d = docOf(Decomposed)
    counted d.install(decomposedTree()) == roApplied
    d.moveCaretTo(0, 9)                     # on the `a` of `café`
    counted d.expandSteps(4) == @["cafe\u0301", "cafe\u0301 * 2",
                                  "let x = cafe\u0301 * 2", Decomposed]

  test "Shrink keeps it whole too":
    var d = docOf(Decomposed)
    counted d.install(decomposedTree()) == roApplied
    d.selectSpan(8, 18)                     # `café * 2`
    counted d.shrinkSteps(1) == @["cafe\u0301"]

  test "so do the syntax-node object and syntax-right":
    # The text objects snapped a node's end BACK, so around this identifier
    # they selected `caf`, and syntax-right stopped before the `é`.
    var d = docOf(Decomposed)
    counted d.install(decomposedTree()) == roApplied
    d.moveCaretTo(0, 9)
    counted d.applyNamed("select-around-syntax-node", OpArgs(), clock) ==
            eoMoved
    counted d.selected == "cafe\u0301"
    d.moveCaretTo(0, 9)
    counted d.applyNamed("move-syntax-right", OpArgs(), clock) == eoMoved
    counted d.state.selection.mainRange.head == 14   # after the `é`

suite "a parse is only believed for the text it read":
  test "an edit retires the installed parse":
    var d = docOf(Assignment)
    discard d.install(assignmentTree())
    d.moveCaretTo(0, 13)
    discard d.press("z")
    counted d.text == "x = a + b * cz\n"
    counted d.state.parse == pfStale
    counted not d.state.hasFreshParse
    let r = applyOperation(d.state, "move-syntax-left", OpArgs(), d.settings)
    counted r.outcome == ooRefused
    counted r.refusal == rrStaleParse
    # …and Expand Selection still answers, from the text.
    counted d.expandSteps(1) == @["cz"]

  test "a parse of an older version is dropped, and counted":
    var d = docOf(Assignment)
    let parsed = d.version                  # what the parser was handed
    d.moveCaretTo(0, 13)
    discard d.press("z")                    # typed while it was parsing
    var rep: StalenessReport
    counted d.installSyntaxTree(parsed, assignmentTree(), rep) == roDropped
    counted rep.reasonCount(drEvidenceEdited) == 1
    counted d.state.parse == pfStale
    counted d.state.syntax.isNil

  test "typing at the end of the file drops it too: a tree is not mapped":
    # `reconcile` lets an edit that only abuts a region through; a tree's
    # root spans the whole text, so the bytes it never saw would be in it.
    var d = docOf("x = 1")
    let parsed = d.version
    let tree = treeOf(5, [(0, 5, -1, "module", true)])
    d.moveCaretTo(0, 5)
    discard d.press("2")
    counted d.text == "x = 12"
    var rep: StalenessReport
    counted d.installSyntaxTree(parsed, tree, rep) == roDropped
    counted rep.reasonCount(drEvidenceEdited) == 1

  test "a selection step in between does not make it stale":
    # Expanding and shrinking change no text, so a parse of the version
    # before them still describes the document.
    var d = docOf(Assignment)
    let parsed = d.version
    d.moveCaretTo(0, 8)
    discard d.expandSteps(2)
    discard d.shrinkSteps(1)
    var rep: StalenessReport
    counted d.installSyntaxTree(parsed, assignmentTree(), rep) == roApplied
    counted d.state.hasFreshParse

  test "a version from the future and a tree of another text raise":
    var d = docOf(Assignment)
    var rep: StalenessReport
    var raised = 0
    discard d.press("z")
    let future = d.version
    var e = docOf(Assignment)
    try:
      discard e.installSyntaxTree(future, assignmentTree(), rep)
    except VersionError:
      inc raised
    try:
      discard d.installSyntaxTree(d.version, assignmentTree(), rep)
    except SyntaxTreeError:
      inc raised                            # 14 bytes; the text has 15
    try:
      discard d.installSyntaxTree(d.version, nil, rep)
    except SyntaxTreeError:
      inc raised
    counted raised == 3
    counted rep.total(pkTreeSitter) == 0    # nothing was counted for them

  test "a tree that is not in pre-order, or outside its text, is refused":
    var raised = 0
    let t = newSyntaxTree(10)
    discard t.addNode(0, 10, -1, "root", true)
    discard t.addNode(0, 4, 0, "a", true)
    discard t.addNode(5, 9, 0, "b", true)
    try:
      discard t.addNode(1, 2, 1, "late child of a", true)
    except SyntaxTreeError:
      inc raised
    try:
      discard t.addNode(6, 11, 0, "past the text", true)
    except SyntaxTreeError:
      inc raised
    try:
      discard t.addNode(4, 6, 2, "outside its parent", true)
    except SyntaxTreeError:
      inc raised
    counted raised == 3
    counted t.len == 3
    # A REFUSED NODE LEAVES THE TREE AS IT WAS: its type name was not
    # interned either, so the tree still equals one that never saw it.
    let twin = newSyntaxTree(10)
    discard twin.addNode(0, 10, -1, "root", true)
    discard twin.addNode(0, 4, 0, "a", true)
    discard twin.addNode(5, 9, 0, "b", true)
    counted t == twin

  test "a type is interned once, and a node names an interned type":
    let t = newSyntaxTree(6)
    let root = t.internKind("call")
    counted t.internKind("call") == root      # the same name, the same index
    let arg = t.internKind("argument")
    counted arg != root
    discard t.addNode(0, 6, -1, root, true)
    discard t.addNode(2, 3, 0, arg, true)
    counted t.kindOf(0) == "call"
    counted t.kindOf(1) == "argument"
    # By index or by name, the same tree.
    let named = newSyntaxTree(6)
    discard named.addNode(0, 6, -1, "call", true)
    discard named.addNode(2, 3, 0, "argument", true)
    counted t == named
    var raised = 0
    for unknown in [-1, 2]:
      try:
        discard t.addNode(3, 4, 0, unknown, true)
      except SyntaxTreeError:
        inc raised
    counted raised == 2
    counted t.len == 2

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
