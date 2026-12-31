## test_editor_frame_model.nim — the shared editor's frame derived from the
## editing core's document (`view_vocabulary/editor_frame_model`), the one
## derivation the desktop's shared editor and the zgui front end draw from.
##
## The cases hold:
##
##   * the visible lines for a scroll position and height, each with its
##     Monarch spans, the caret line's highlight and the gutter geometry;
##   * an edit through the core moves the line index by the change set (it
##     equals a rebuild) and re-tokenizes only the changed lines, keeping the
##     cache below — Monaco's rule, the large-file case's invariant;
##   * a spent token budget draws from the nearest state and says so, and
##     tokenizing ahead makes the frame exact;
##   * soft wrap: a long line's display rows, its row starts in the frame and
##     one `.view-line` per row (with `data-row`) in the written DOM;
##   * a view zone and a fold move the lines below.
##
## ## THE ONE STAND-IN, AND WHY IT IS NOT A MOCK
##
## `MockRenderer` (the wrap case) is IsoNim's in-memory renderer: it records
## the element tree the operations build, which is what that case reads.
## Everything else is the shipped type over a real `EditingDocument`.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/testing/mock_dom

import ../../editing_core
import ../../editor/[document_version, operations]
import ../../../view_vocabulary/editor_frame_model
import ../../syntax/[lexical, token_class]
import ../../../test_support/editor_dom_frame_hooks

var countedAssertions = 0
const ExpectedAssertions = 29

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Source = block:
  var s = "fn main() {\n"
  for i in 1 .. 40: s.add "    let x" & $i & " = " & $i & "; // n\n"
  s.add "}\n"
  s

proc modelOf(text: string; height = 200): EditorFrameModel =
  let doc = initEditingDocument("src/main.rs", text)
  result = newEditorFrameModel(doc, editorLexerFor("src/main.rs", "rust"),
    FrameOptions(lineHeight: 20, glyphPx: GlyphMarginPx, decoPx: LineDecorationsPx,
                 foldPx: FoldingPx, lineNumbersMinChars: -1,
                 highlightCurrentLine: true, darkTheme: true), 10.0)
  result.width = 800
  result.height = height

suite "the frame of a viewport":
  test "the visible lines, their spans and the caret line":
    let m = modelOf(Source)
    m.scrollTop = 40
    let f = m.frameOf()
    # 200 px from y = 40: lines 3 .. 12.
    ck f.visible[0] == 3 and f.visible[^1] == 12
    ck f.frame.lines.len == 10
    let l3 = f.frame.lines[0]
    ck l3.top == 40
    ck textOfSpans(l3.spans) == "    let x2 = 2; // n"
    ck l3.spans.len > 2      # tokens, not one run
    ck not f.tokensBehind
    ck f.frame.geometry.gutterPx == gutterWidthPx(10.0, m.index.lineCount, GlyphMarginPx,
                                                  LineDecorationsPx, FoldingPx)
    m.scrollTop = 0
    let top = m.frameOf()
    ck top.frame.lines[0].active and top.frame.lines[0].currentLine
    ck not top.frame.lines[1].active

suite "an edit through the core":
  test "the index moves by the change, the tokens by the changed lines":
    let m = modelOf(Source)
    m.height = 2000
    discard m.frameOf()               # the whole file tokenized
    let cached = m.tokenizedLines
    ck cached >= 41
    let before = m.doc.timeline.version
    let beforeText = m.doc.state.doc
    m.doc.moveCaretTo(5, 8)
    discard m.doc.applyNamed("insert-text", OpArgs(text: "y"), 0)
    ck m.doc.timeline.version != before
    m.followChange(before, beforeText)
    ck m.index.allStarts == buildLineIndex(m.doc.state.doc, m.doc.timeline.version).starts
    ck m.linesRetokenized == 1
    ck m.tokenizedLines == cached
    let f = m.frameOf()
    ck textOfSpans(f.frame.lines[5].spans) == "    let yx5 = 5; // n"
    # A newline: one more line, the cache below kept and shifted.
    let b2 = m.doc.timeline.version
    let t2 = m.doc.state.doc
    discard m.doc.applyNamed("insert-text", OpArgs(text: "\n"), 0)
    m.followChange(b2, t2)
    ck m.index.lineCount == 44
    ck m.linesRetokenized == 2
    ck m.tokenizedLines == cached + 1

suite "the token budget":
  test "a spent budget draws from the nearest state and says so":
    let m = modelOf(Source)
    m.scrollTop = 600
    let spent = TokenBudget(exhausted: proc(): bool = true)
    let f = m.frameOf(spent)
    ck f.tokensBehind
    ck m.tokenizeAhead(f.visible[^1], unbounded())
    ck not m.frameOf(spent).tokensBehind

suite "soft wrap":
  test "a long line's rows, in the frame and in the DOM":
    let m = modelOf("short\n" & repeat("abcdefghij", 3) & "\nend\n")
    m.wrapCols = 12
    let f = m.frameOf()
    let long = f.frame.lines[1]
    ck long.rowStarts.len == 3
    ck f.frame.lines[2].top == 20 * 4     # after the wrapped line's three rows
    let r = MockRenderer()
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      lineHeight: 20, fontSize: 14))
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, f.frame)
    ck nodes.lineElements[1].len == 3
    ck nodes.lineElements[1][2].attributes["data-row"] == "2" and
       nodes.lineElements[1][2].styles["top"] == "60px"
    var text = ""
    for row in nodes.lineElements[1]: text.add row.textContent
    ck text == repeat("abcdefghij", 3)

suite "zones and folds":
  test "a view zone and a fold move the lines below":
    let m = modelOf(Source, height = 400)
    m.zones = @[ZoneSpec(id: 1, afterLine: 2, heightPx: 50)]
    let f = m.frameOf()
    ck f.frame.lines[2].line1 == 3 and f.frame.lines[2].top == 2 * 20 + 50
    m.zones = @[]
    m.doc.state.folded = @[0]
    let folded = m.frameOf()
    ck folded.frame.lines[0].folded
    ck folded.frame.lines.len == 3 and folded.frame.lines[1].line1 == 42

  whenEveryTestRan "the suite ran every assertion":
    check countedAssertions == ExpectedAssertions
