## test_editor_frame_model_contracts.nim — the shared editor's frame
## derivation (`view_vocabulary/editor_frame_model`) held to promises its doc
## comments make that `test_editor_frame_model.nim` does not check:
##
##   * a token budget that runs out leaves `tokenizeAhead` short of the line
##     it was asked for, and it answers false until the cache is there ("true
##     once it is there");
##   * a delete that joins two lines moves the tokenizer cache by Monaco's
##     rule: the joined line is re-tokenized, the cache below is kept and
##     shifted, and the frame equals one tokenized from scratch;
##   * soft wrap's rows are "counted once per version and column count": a new
##     width at the same version recounts them, and the lines below move;
##   * with several carets only the primary's line has the active number,
##     while every caret's line is highlighted;
##   * Monaco's padding is laid out as zones above the first line and below
##     the last.
##
## ## NO MOCKS
##
## The shipped model over a real `EditingDocument`, edited through the core's
## own named operations.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../editing_core
import ../../editor/[document_version, operations]
import ../../../view_vocabulary/editor_frame_model

var countedAssertions = 0
const ExpectedAssertions = 30

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Source = block:
  var s = "fn main() {\n"
  for i in 1 .. 40: s.add "    let x" & $i & " = " & $i & "; // n\n"
  s.add "}\n"
  s

proc frameOptions(paddingTopPx = 0; paddingBottomPx = 0): FrameOptions =
  FrameOptions(lineHeight: 20, glyphPx: GlyphMarginPx, decoPx: LineDecorationsPx,
               foldPx: FoldingPx, lineNumbersMinChars: -1,
               highlightCurrentLine: true, darkTheme: true,
               paddingTopPx: paddingTopPx, paddingBottomPx: paddingBottomPx)

proc modelOf(text: string; options = frameOptions()): EditorFrameModel =
  ## A Rust document's model, its viewport tall enough to draw every line.
  let doc = initEditingDocument("src/main.rs", text)
  result = newEditorFrameModel(doc, editorLexerFor("src/main.rs", "rust"),
                               options, 10.0)
  result.width = 800
  result.height = 2000

suite "the token budget":
  test "a budget that runs out leaves tokenizeAhead short of the line, and it says so":
    let m = modelOf(Source)
    # Nothing to spend: the cache stays at the top, and the answer is no.
    let spent = TokenBudget(exhausted: proc(): bool = true)
    ck not m.tokenizeAhead(20, spent)
    ck m.tokenizedLines == 0
    # Enough for three lines: three are tokenized, and the answer is still no.
    var checks = 0
    let threeLines = TokenBudget(exhausted: proc(): bool =
      inc checks
      checks > 3)
    ck not m.tokenizeAhead(20, threeLines)
    ck m.tokenizedLines == 3
    # Unbounded, the cache reaches the line and the answer is yes; once it is
    # there, the answer is yes whatever is left to spend.
    ck m.tokenizeAhead(20, unbounded())
    ck m.tokenizedLines == 20
    ck m.tokenizeAhead(12, spent)

suite "an edit through the core":
  test "a delete that joins two lines re-tokenizes the joined line and keeps the cache below":
    let text = "fn main() {\n    let a = 1;\n    // a comment line\n" &
               "    let b = \"text\";\n}\n"
    let joined = "fn main() {\n    let a = 1;    // a comment line\n" &
                 "    let b = \"text\";\n}\n"
    let m = modelOf(text)
    discard m.frameOf()                 # every line drawn, so every line tokenized
    let cached = m.tokenizedLines
    ck cached == 5
    let before = m.doc.timeline.version
    let beforeText = m.doc.state.doc
    # Delete the newline at the end of line 2: lines 2 and 3 become one.
    m.doc.moveCaretTo(1, "    let a = 1;".len)
    discard m.doc.applyNamed("delete-char-forward", OpArgs(), 0)
    ck m.doc.state.doc == joined
    ck m.doc.timeline.knows(before)
    m.followChange(before, beforeText)
    # The two old lines are one new line: that line is re-tokenized, and the
    # cache below it is kept, one line higher.
    ck m.linesRetokenized == 1
    ck m.tokenizedLines == cached - 1
    # The moved cache draws exactly what tokenizing the new text afresh draws.
    let moved = m.frameOf().frame.lines
    let fresh = modelOf(joined).frameOf().frame.lines
    ck moved.len == 5 and fresh.len == 5
    var spansMatch = true
    for i in 0 ..< min(moved.len, fresh.len):
      if moved[i].spans != fresh[i].spans: spansMatch = false
    ck spansMatch
    ck textOfSpans(moved[1].spans) == "    let a = 1;    // a comment line"

suite "soft wrap":
  test "a new wrap width recounts the rows and moves the lines below":
    let m = modelOf("short\n" & repeat("abcdefghij", 3) & "\nend\n")
    m.wrapCols = 12
    ck m.wrapRowCounts() == @[1, 3, 1, 1]
    ck m.frameOf().frame.lines[2].top == 20 * 4       # "end" after 1 + 3 rows
    # Wider, at the same document version: the long line takes two rows.
    m.wrapCols = 15
    ck m.wrapRowCounts() == @[1, 2, 1, 1]
    let wider = m.frameOf()
    ck wider.frame.lines[1].rowStarts == @[0, 15]
    ck wider.frame.lines[2].top == 20 * 3
    # Wide enough for the whole line: one row each.
    m.wrapCols = 30
    ck m.wrapRowCounts() == @[1, 1, 1, 1]

suite "carets":
  test "with several carets only the primary's line has the active number":
    let text = "alpha\nbeta\ngamma\ndelta\n"
    let primary = text.find("delta") + 2
    let secondary = text.find("beta") + 1
    let frame = editorFrameOfText(text, initDecorationTable(DocumentVersion(0)),
      TextFrameInputs(path: "notes.txt", lineHeight: 20, charWidth: 10.0,
                      width: 400, lineNumbersMinChars: -1,
                      caretOffsets: @[primary, secondary],
                      highlightCurrentLine: true))
    ck frame.lines.len == 5
    ck frame.lines[3].active and frame.lines[3].highlighted
    # The other caret's line is highlighted, but its number is not the active one.
    ck frame.lines[1].highlighted and not frame.lines[1].active
    var activeLines: seq[int] = @[]
    for l in frame.lines:
      if l.active: activeLines.add l.line1
    ck activeLines == @[4]

suite "padding":
  test "Monaco's padding is laid out above the first line and below the last":
    let m = modelOf("alpha\nbeta\ngamma",
                    frameOptions(paddingTopPx = 8, paddingBottomPx = 30))
    let lay = m.layout
    ck lay.topOfLine(1) == 8
    ck lay.topOfLine(3) == 8 + 2 * 20
    ck lay.contentHeight == 8 + 3 * 20 + 30
    let f = m.frameOf()
    ck f.frame.lines.len == 3 and f.frame.lines[2].top == 8 + 2 * 20
    ck f.frame.geometry.contentHeight == 8 + 3 * 20 + 30

  whenEveryTestRan "the suite ran every assertion":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
