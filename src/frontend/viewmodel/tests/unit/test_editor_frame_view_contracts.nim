## test_editor_frame_view_contracts.nim — the shared editor's DOM
## (`view_vocabulary/editor_frame_view`) held to promises its doc comments make
## that `test_editor_frame_view.nim` does not check:
##
##   * a Monaco-ruled gutter (the unified diff's) is as wide as the larger of
##     `lineNumbersMinChars` and the document's digit count, plus the lanes;
##   * the text area starts one gutter gap to the right of the gutter, held
##     against the gap itself rather than against `contentLeftPx`;
##   * a markup fragment's unclosed elements end with the fragment, as the
##     browser's parser closes them;
##   * a line's glyph cell carries its decorations' glyph-margin classes (the
##     breakpoint and tracepoint glyphs);
##   * each `.view-line` row of a soft-wrapped line holds the spans that start
##     in that row;
##   * the overlay's `.current-line` box is drawn only on a caret's line with
##     no selection and the current-line highlight on;
##   * a later frame (`updateEditorFrame`) removes a rewritten line's overlay
##     rows along with its text;
##   * a hidden view zone is not displayed;
##   * Monaco's numbered token classes start at `mtk1`, the default colour.
##
## ## THE ONE STAND-IN, AND WHY IT IS NOT A MOCK
##
## `MockRenderer` is IsoNim's in-memory renderer: it keeps the element tree the
## operations build, exactly as called, and that tree is what these cases read.
## The frames are the shipped derivation's (`editorFrameOfText`) or plain
## `EditorFrame` values.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/testing/mock_dom

import ../../editor/document_version
import ../../../view_vocabulary/editor_frame_model
import ../../../tui/app/syntax/[lexical, token_class]

var countedAssertions = 0
const ExpectedAssertions = 34

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc cls(n: MockNode): string = n.attributes.getOrDefault("class")

proc byClass(n: MockNode; c: string; into: var seq[MockNode]) =
  if n.kind == mnkElement and c in n.cls.splitWhitespace: into.add n
  for ch in n.children: byClass(ch, c, into)

proc byClass(n: MockNode; c: string): seq[MockNode] = byClass(n, c, result)

const Source = "fn main() {\n    let x = 1;\n    if x {\n        x\n    }\n}\n"

proc noDecorations(): DecorationTable = initDecorationTable(DocumentVersion(0))

proc wholeLine(at: int; options: DecoOptions): DecorationTable =
  ## One decoration on the line holding byte `at`.
  result = noDecorations()
  discard result.deltaDecorations([], [DecoRequest(fromOffset: at, toOffset: at,
                                                   options: options)])

proc textFrame(decos: DecorationTable; caret: int; highlightCurrentLine = true;
               hasSelection = false): EditorFrame =
  ## `Source`'s frame with every line drawn and one caret at byte `caret`.
  editorFrameOfText(Source, decos, TextFrameInputs(
    path: "src/main.rs", languageId: "rust", lineHeight: 20, charWidth: 10.0,
    width: 800, lineNumbersMinChars: -1, caretOffsets: @[caret],
    hasSelection: hasSelection, highlightCurrentLine: highlightCurrentLine,
    darkTheme: true))

proc skeleton(r: MockRenderer): EditorLayers[MockNode] =
  buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
    languageId: "rust", path: "src/main.rs", darkTheme: true, fontSize: 14,
    lineHeight: 20))

proc shape(nodes: openArray[MarkupNode]): string =
  ## A parsed fragment as text: `<tag name=value>children</tag>`, a text
  ## node in brackets.
  for n in nodes:
    case n.kind
    of mkText: result.add "[" & n.text & "]"
    of mkElement:
      result.add "<" & n.tag
      for (k, v) in n.attributes: result.add " " & k & "=" & v
      result.add ">" & shape(n.children) & "</" & n.tag & ">"

proc firstSpanColumn(row: MockNode): string =
  ## The `data-col` of the first span a `.view-line` row draws ("-": none).
  if row.children.len > 0 and row.children[0].children.len > 0:
    row.children[0].children[0].attributes.getOrDefault("data-col", "-")
  else: "-"

proc currentLineBoxes(frame: EditorFrame): seq[int] =
  ## The lines whose overlay rows hold a `.current-line` box, `frame` drawn
  ## into a new editor.
  let r = MockRenderer()
  let layers = skeleton(r)
  let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, frame)
  for i, rows in nodes.overlayRows:
    for ov in rows:
      if byClass(ov, "current-line").len > 0: result.add frame.lines[i].line1

suite "the gutter and the text area":
  test "a Monaco-ruled gutter takes lineNumbersMinChars or the document's digits, whichever is more":
    # lineNumbersMinChars is wider than the document's one digit: it decides.
    ck gutterWidthPx(10.0, 7, 0, 0, 0, minChars = 5, monacoGutter = true) == 50
    # Six digits are wider than lineNumbersMinChars: they decide.
    ck gutterWidthPx(10.0, 123456, 0, 0, 0, minChars = 5, monacoGutter = true) == 60
    # The lanes are added to the digits' width.
    ck gutterWidthPx(8.0, 1234, GlyphMarginPx, LineDecorationsPx, FoldingPx,
                     minChars = 2, monacoGutter = true) ==
       4 * 8 + GlyphMarginPx + LineDecorationsPx + FoldingPx
    # lineNumbersMinChars not set: the document's digits, two at least.
    ck gutterWidthPx(10.0, 7, 0, 0, 0, monacoGutter = true) == 20

  test "the text area starts one gutter gap right of the gutter":
    ck contentLeftPx(EditorFrameGeometry(gutterPx: 44, gutterGapPx: GutterTextGapPx)) ==
       44 + GutterTextGapPx
    let r = MockRenderer()
    let layers = skeleton(r)
    let frame = textFrame(noDecorations(), 0)
    discard renderEditorFrame[MockRenderer, MockNode](r, layers, frame)
    let g = frame.geometry
    ck g.gutterPx > 0 and g.gutterGapPx == GutterTextGapPx
    ck layers.margin.styles["width"] == $g.gutterPx & "px"
    ck layers.scrollable.styles["left"] == $(g.gutterPx + GutterTextGapPx) & "px"

suite "the number cell's markup":
  test "a fragment's unclosed elements end with the fragment":
    ck shape(parseMarkup("<b>bold <i>both")) == "<b>[bold ]<i>[both]</i></b>"
    ck shape(parseMarkup("x<span class=n>7")) == "[x]<span class=n>[7]</span>"
    # A closed element is unaffected: what follows it is its sibling.
    ck shape(parseMarkup("<b>x</b>y")) == "<b>[x]</b>[y]"

suite "a frame's first write":
  test "a glyph cell carries its line's glyph-margin classes":
    let r = MockRenderer()
    let layers = skeleton(r)
    let frame = textFrame(wholeLine(Source.find("    let"), DecoOptions(
      isWholeLine: true, glyphMarginClassName: "ct-breakpoint-glyph")), 0)
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, frame)
    ck frame.lines[1].deco.glyphClasses == @["ct-breakpoint-glyph"]
    ck nodes.glyphCells[1].cls == "cgmr codicon ct-breakpoint-glyph"
    ck nodes.glyphCells[1].attributes["data-line"] == "2" and
       nodes.glyphCells[1].styles["top"] == $frame.lines[1].top & "px"
    ck nodes.glyphCells[0].cls == "cgmr codicon"

  test "each soft-wrap row holds the spans that start in it":
    let r = MockRenderer()
    let layers = skeleton(r)
    let text = repeat("abcdefghij", 3)
    let starts = @[0, 12, 24]
    let line = EditorFrameLine(line1: 1, top: 0, numberLabel: "1", rowStarts: starts,
      spans: lineSpans(text, [TokenRun(text: text, class: tcIdentifier)],
                       LineDecorations(), starts[1 .. ^1]))
    let frame = EditorFrame(lines: @[line], tokenColours: tokenColours(true),
      geometry: EditorFrameGeometry(lineHeight: 20, gutterPx: 40,
        gutterGapPx: GutterTextGapPx, width: 400, viewportHeight: 60,
        layerHeightPx: 60, layerWidthPx: 350, contentHeight: 60, lineCount: 1))
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, frame)
    ck nodes.lineElements[0].len == 3
    var texts, columns: seq[string]
    for row in nodes.lineElements[0]:
      texts.add row.textContent
      columns.add firstSpanColumn(row)
    ck texts == @["abcdefghijab", "cdefghijabcd", "efghij"]
    ck columns == @["0", "12", "24"]

  test "the current-line box needs a caret's line, no selection and the highlight on":
    let caret = Source.find("    let") + 4
    ck currentLineBoxes(textFrame(noDecorations(), caret)) == @[2]
    # `renderLineHighlight: none`: the caret's line is still highlighted in
    # the margin, but no box is drawn over its text.
    let off = textFrame(noDecorations(), caret, highlightCurrentLine = false)
    ck off.lines[1].highlighted and not off.lines[1].currentLine
    ck currentLineBoxes(off).len == 0
    # A selection: no box either.
    let selecting = textFrame(noDecorations(), caret, hasSelection = true)
    ck selecting.lines[1].highlighted and not selecting.lines[1].currentLine
    ck currentLineBoxes(selecting).len == 0

suite "a later frame":
  test "a rewritten line's overlay rows are removed with it":
    let r = MockRenderer()
    let layers = skeleton(r)
    let a = textFrame(wholeLine(Source.find("    let"),
                                DecoOptions(isWholeLine: true, className: "on on-2")), 0)
    let b = textFrame(wholeLine(Source.find("    if"),
                                DecoOptions(isWholeLine: true, className: "on on-3")), 0)
    let first = renderEditorFrame[MockRenderer, MockNode](r, layers, a)
    ck layers.overlays.children.len == 7
    let u = updateEditorFrame[MockRenderer, MockNode](r, layers, a, first, b)
    ck u.written == 2
    # The execution line moved from line 2 to line 3: line 2's box is gone.
    ck layers.overlays.children.len == 7
    ck byClass(layers.overlays, "on-2").len == 0 and
       byClass(layers.overlays, "on-3").len == 1
    ck layers.linesLayer.children.len == 7 and
       layers.marginOverlays.children.len == 7 and
       layers.glyphLayer.children.len == 7

suite "the second write's pieces":
  test "a hidden view zone is not displayed":
    let r = MockRenderer()
    let zone = r.createElement("div")
    placeEditorZone[MockRenderer, MockNode](r, zone,
      EditorZonePlacement(top: 60, heightPx: 30))
    ck zone.styles["display"] == "block" and zone.styles["top"] == "60px" and
       zone.styles["height"] == "30px"
    # Its anchor folded away: the same node, hidden.
    placeEditorZone[MockRenderer, MockNode](r, zone,
      EditorZonePlacement(hidden: true, top: 60, heightPx: 30))
    ck zone.styles["display"] == "none"

suite "token classes":
  test "Monaco's numbered token classes start at mtk1, the default colour":
    ck spanClass(FrameSpan(kind: skText, text: "x", tokenClass: tcPlain)) ==
       "mtk1 mtk-tcPlain"
    ck spanClass(FrameSpan(kind: skText, text: "fn", tokenClass: tcKeyword)) ==
       "mtk2 mtk-tcKeyword"
    # The decorations' classes follow the token's; an empty one adds nothing.
    ck spanClass(FrameSpan(kind: skText, text: "x", tokenClass: tcPlain,
                           classes: @["findMatch", ""])) == "mtk1 mtk-tcPlain findMatch"
    # Injected content is not a token: only its own class.
    ck spanClass(FrameSpan(kind: skInjected, text: "x = 1",
                           classes: @["ct-value-chip"])) == "ct-value-chip"

  whenEveryTestRan "the suite ran every assertion":
    echo "CHECKS: " & $countedAssertions
    check countedAssertions == ExpectedAssertions
