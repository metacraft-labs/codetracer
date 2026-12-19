## test_editor_frame_view.nim — the shared editor's DOM written through a
## renderer (`view_vocabulary/editor_frame_view`), held element by element.
##
## The desktop's shared editor (`ui/shared_editor`) draws Monaco's DOM; this
## module writes the same tree from frame values through any IsoNim renderer.
## The cases hold:
##
##   * the number cell's markup (the app's gutter,
##     `lib/monaco_appearance.editorGutterLineMarkup`) parsed into the tree the
##     browser's `innerHTML` builds: the elements, their attributes in order and
##     verbatim (a trailing space in a class, a bare attribute value, an inline
##     handler), character references and void elements;
##   * a frame's first write: the layers' geometry, a `.view-line` per drawn
##     line holding a span per frame span whose texts concatenate to the line,
##     the injected `after` content (a value chip) as its own span, the gutter
##     row (current-line highlight, the decoration cell, the number, the fold
##     control) and the overlay row (`cdr` per whole-line class, the
##     `.current-line` box), and the returned nodes parallel to the frame;
##   * a second frame rebuilds every layer rather than adding to it;
##   * the second write's pieces (`renderOverlayRect`, `renderEditorCarets`,
##     `renderEditorScroll`, `placeEditorZone`) as the shared editor writes
##     them.
##
## ## THE ONE STAND-IN, AND WHY IT IS NOT A MOCK
##
## `MockRenderer` is IsoNim's in-memory renderer: it keeps the element tree
## the operations build, exactly as called, and nothing else. What is under
## test is that tree, so it is the instrument, not a replacement for a
## collaborator. The zgui suite (`zgui/tests/test_zgui_story_mount.nim`) draws
## the same module through zgui's real document, and the desktop's shared
## editor suites through the browser's.

import std/[strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/testing/mock_dom

import ../../editor/document_version
import ../../../view_vocabulary/editor_frame_model
import ../../../lib/monaco_appearance

var countedAssertions = 0
const ExpectedAssertions = 94

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc cls(n: MockNode): string = n.attributes.getOrDefault("class")

proc byClass(n: MockNode; c: string; into: var seq[MockNode]) =
  if n.kind == mnkElement and c in n.cls.splitWhitespace: into.add n
  for ch in n.children: byClass(ch, c, into)

proc byClass(n: MockNode; c: string): seq[MockNode] = byClass(n, c, result)

const Source = "fn main() {\n    let x = 1;\n    if x {\n        x\n    }\n}\n"

proc frameOf(text: string; decos: DecorationTable; caret: int;
             folded: seq[int] = @[]; height = 0): EditorFrame =
  editorFrameOfText(text, decos, TextFrameInputs(
    path: "src/main.rs", languageId: "rust", lineHeight: 20, charWidth: 10.0,
    width: 800, height: height, lineNumbersMinChars: -1,
    caretOffsets: @[caret], highlightCurrentLine: true, folded: folded,
    darkTheme: true))

suite "the number cell's markup":
  test "the app's gutter parses into the tree innerHTML builds":
    let nodes = parseMarkup(editorGutterLineMarkup("7", executionLine = true))
    ck nodes.len == 1
    let g = nodes[0]
    ck g.kind == mkElement and g.tag == "div"
    # Attribute values verbatim, in document order: the class keeps its
    # trailing space, the bare `data-line` value is read to the `>`.
    ck g.attributes == @[("class", "gutter "), ("data-line", "7")]
    ck g.children.len == 3
    ck g.children[0].attributes == @[("class", "gutter-highlight-active")]
    ck g.children[1].children.len == 1 and
       g.children[1].children[0].kind == mkText and
       g.children[1].children[0].text == "7"
    ck g.children[2].attributes ==
       @[("class", "diff-line"), ("onmousedown", "event.stopPropagation()")]

  test "references, void elements, self-closing tags and stray end tags":
    let nodes = parseMarkup("a &amp; b<br><span title=\"x &lt; y\"/>c</i>&#8226;")
    ck nodes.len == 4
    ck nodes[0].text == "a & b"
    ck nodes[1].tag == "br" and nodes[1].children.len == 0
    ck nodes[2].tag == "span" and nodes[2].attributes == @[("title", "x < y")]
    ck nodes[3].kind == mkText and nodes[3].text == "c•"

suite "a frame's first write":
  test "the layers, the lines, the gutter and the overlay rows":
    let r = MockRenderer()
    var decos = initDecorationTable(DocumentVersion(0))
    let line2 = Source.find("    let")
    let line3 = Source.find("    if")
    discard decos.deltaDecorations([], [
      DecoRequest(fromOffset: line2, toOffset: line2,
        options: DecoOptions(isWholeLine: true, className: "on on-2",
                             linesDecorationsClassName: "ct-mark")),
      DecoRequest(fromOffset: line2 + "    let x = 1;".len,
        toOffset: line2 + "    let x = 1;".len,
        options: DecoOptions(afterContent: "x = 1", afterClass: "ct-value-chip",
                             showIfCollapsed: true))])
    let frame = frameOf(Source, decos, line2 + 8)
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      languageId: "rust", path: "src/main.rs", darkTheme: true, fontSize: 14,
      lineHeight: 20, fontFamily: massagedFontFamily("SpaceMono, monospace")))
    ck layers.root.cls == "monaco-editor ct-shared-editor no-user-select vs-dark"
    ck layers.root.attributes[SharedEditorAttribute] == "1"
    ck layers.root.styles["--ct-shared-editor-line-height"] == "20px"
    ck layers.linesContent.children.len == 5   # overlays, zones, lines, widgets, cursors
    ck layers.linesContent.children[2] == layers.linesLayer
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, frame)
    let g = frame.geometry
    ck g.gutterGapPx == 0
    ck layers.margin.styles["width"] == $g.gutterPx & "px"
    ck layers.gutterSeparator.styles["left"] == $(g.gutterPx - g.foldPx) & "px"
    ck g.gutterPx <= 76 and g.contentLeftPx == g.gutterPx
    ck layers.scrollable.styles["left"] == $g.contentLeftPx & "px"
    ck layers.scrollable.styles["width"] == $(800 - g.contentLeftPx) & "px"
    ck layers.linesLayer.styles["height"] == $(7 * 20) & "px"
    # Every line of the file (no height: every line is drawn), each a
    # `.view-line` whose spans hold exactly its text.
    ck frame.lines.len == 7
    ck layers.linesLayer.children.len == 7
    ck nodes.lineElements.len == 7 and nodes.spanElements.len == 7
    ck nodes.overlayRows.len == 7 and nodes.gutterRows.len == 7
    let lines = Source.split('\n')
    var textsMatch = true
    for i, l in frame.lines:
      let vl = layers.linesLayer.children[i]
      if vl.cls != "view-line" or vl.attributes["data-line"] != $l.line1 or
         vl.styles["top"] != $((l.line1 - 1) * 20) & "px":
        textsMatch = false
      var text = ""
      for s in nodes.spanElements[i]:
        if s.attributes["data-kind"] == "skText": text.add s.textContent
      if text != lines[i]: textsMatch = false
    ck textsMatch
    # Tokens: Monaco's numbered class and the kind, the colour inline.
    let fnSpan = nodes.spanElements[0][0]
    ck fnSpan.textContent == "fn"
    ck fnSpan.cls.startsWith("mtk") and "mtk-tcKeyword" in fnSpan.cls
    ck fnSpan.styles["color"] == tokenColour(tcKeyword, true)
    ck fnSpan.attributes["data-col"] == "0"
    # The value chip: injected content after the line's text.
    let chips = byClass(nodes.lineElements[1][0], "ct-value-chip")
    ck chips.len == 1
    ck chips[0].attributes["data-kind"] == "skInjected" and chips[0].textContent == "x = 1"
    ck chips[0].attributes["data-col"] == $"    let x = 1;".len
    # The caret's line: the gutter's highlight and active number, the
    # overlay's `cdr` and `.current-line` boxes.
    let row2 = nodes.gutterRows[1]
    ck row2.cls == "current-line-margin"
    ck row2.children[0].cls == "current-line current-line-margin-both"
    ck row2.children[1].cls == "cldr ct-mark"
    ck row2.children[2].cls == "line-numbers active-line-number"
    ck row2.children[2].textContent == "2"
    ck nodes.gutterRows[0].children[0].cls == "line-numbers"
    let ov2 = nodes.overlayRows[1][0]
    ck ov2.children.len == 2
    ck ov2.children[0].cls == "cdr on on-2" and ov2.children[1].cls == "current-line"
    # The fold control where a block starts.
    let fold = byClass(nodes.gutterRows[0], "ct-fold-toggle")
    ck fold.len == 1 and fold[0].attributes["data-folded"] == "false"
    ck byClass(nodes.gutterRows[1], "ct-fold-toggle").len == 0
    discard line3

  test "a second frame rebuilds every layer; a fold hides its block":
    let r = MockRenderer()
    let decos = initDecorationTable(DocumentVersion(0))
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      lineHeight: 20, fontSize: 14))
    discard renderEditorFrame[MockRenderer, MockNode](r, layers, frameOf(Source, decos, 0))
    let folded = frameOf(Source, decos, 0, folded = @[2])
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, folded)
    # `if x {` folds its indented body (line 4) away; its closing brace,
    # at the head's indentation, stays. Nothing of the first frame is left.
    ck layers.linesLayer.children.len == 6
    ck layers.marginOverlays.children.len == 6
    ck layers.glyphLayer.children.len == 6
    ck layers.overlays.children.len == 6
    let ifLine = nodes.lineElements[2][0]
    ck byClass(ifLine, "inline-folded").len == 1
    ck byClass(nodes.gutterRows[2], "codicon-folding-collapsed").len == 1
    ck nodes.lineElements[3][0].attributes["data-line"] == "5"
    ck nodes.lineElements[3][0].styles["top"] == "60px"

  test "the second write's pieces: a rectangle, the carets, a zone":
    let r = MockRenderer()
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      lineHeight: 20, fontSize: 14))
    let row = r.createElement("div")
    let rect = renderOverlayRect[MockRenderer, MockNode](r, row, "cslr selected-text", 12.5, 0.0)
    ck rect.cls == "cslr selected-text" and rect.styles["width"] == "1.0px" and
       rect.styles["left"] == "12.5px"
    renderEditorCarets[MockRenderer, MockNode](r, layers,
      [EditorCaret(line1: 3, x: 40.0, top: 40, primary: true),
       EditorCaret(line1: 5, x: 0.0, top: 80, primary: false)], 20)
    ck layers.cursorsLayer.children.len == 2 and
       layers.cursorsLayer.children[0].cls == "cursor ct-primary-cursor" and
       layers.cursorsLayer.children[1].styles["top"] == "80px"
    let zone = r.createElement("div")
    r.setStyle(zone, "width", "640px")
    placeEditorZone[MockRenderer, MockNode](r, zone,
      EditorZonePlacement(top: 60, heightPx: 30))
    renderEditorScroll[MockRenderer, MockNode](r, layers, 400, 100, 0)
    ck layers.vbar.styles["display"] == "block" and
       layers.vslider.styles["height"] == "25.0px" and
       layers.linesContent.styles["height"] == "400px"
    # Placed, and its width is still its owner's.
    ck zone.styles["top"] == "60px" and zone.styles["height"] == "30px" and
       zone.styles["width"] == "640px" and zone.styles["display"] == "block"

  test "scrollable clips before vbar when content overflows, and vbar stacks above scrollable":
    let r = MockRenderer()
    let decos = initDecorationTable(DocumentVersion(0))
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      lineHeight: 20, fontSize: 14))
    ck layers.scrollable.styles["z-index"] == "1"
    ck layers.vbar.styles["z-index"] == "10"
    ck ScrollbarPx == 10 and GutterTextGapPx == 10
    ck not layers.vslider.styles.hasKey("width")
    let clipped = frameOf(Source, decos, 0, height = 60)
    discard renderEditorFrame[MockRenderer, MockNode](r, layers, clipped)
    ck layers.scrollable.styles["width"] ==
       $(800 - clipped.geometry.contentLeftPx - ScrollbarPx) & "px"
    let fits = frameOf(Source, decos, 0, height = 200)
    discard renderEditorFrame[MockRenderer, MockNode](r, layers, fits)
    ck layers.scrollable.styles["width"] ==
       $(800 - fits.geometry.contentLeftPx) & "px"

  test "fallback fold chevron is a crisp inline SVG, margin-scrolled tracks scrollLeft, and assembly highlights":
    let r = MockRenderer()
    let decos = initDecorationTable(DocumentVersion(0))
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      languageId: "assembly", path: "main.s", darkTheme: true, fontSize: 14, lineHeight: 20))
    let foldedFrame = editorFrameOfText(Source, decos, TextFrameInputs(
      path: "src/main.rs", languageId: "rust", lineHeight: 20, charWidth: 10.0,
      width: 800, height: 200, scrollLeft: 24, lineNumbersMinChars: -1,
      caretOffsets: @[0], highlightCurrentLine: true, folded: @[2],
      darkTheme: true, foldGlyphText: true))
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, foldedFrame)
    ck "margin-scrolled" in layers.margin.cls.splitWhitespace
    let expandedFold = byClass(nodes.gutterRows[0], "ct-fold-toggle")[0]
    ck expandedFold.textContent == ""
    ck expandedFold.children.len == 1 and expandedFold.children[0].tag == "svg"
    ck expandedFold.children[0].children[0].attributes["d"] == FoldChevronExpandedPath
    let collapsedFold = byClass(nodes.gutterRows[2], "ct-fold-toggle")[0]
    ck collapsedFold.children.len == 1 and
       collapsedFold.children[0].children[0].attributes["d"] == FoldChevronCollapsedPath
    let asmText = "main:\n  push %rbp\n  je .L2\n  mov $0x2a, %eax ; answer\n"
    let asmFrame = editorFrameOfText(asmText, decos, TextFrameInputs(
      path: "main.s", languageId: "assembly", lineHeight: 20, charWidth: 8.0,
      width: 800, height: 200, scrollLeft: 0, lineNumbersMinChars: -1,
      caretOffsets: @[0], darkTheme: true))
    let asmNodes = renderEditorFrame[MockRenderer, MockNode](r, layers, asmFrame)
    ck "margin-scrolled" notin layers.margin.cls.splitWhitespace
    ck "mtk-tcTag" in asmNodes.spanElements[0][0].cls
    ck "mtk-tcType" in asmNodes.spanElements[1][1].cls
    ck "mtk-tcKeyword" in asmNodes.spanElements[2][1].cls
    ck byClass(asmNodes.lineElements[3][0], "mtk-tcNumber").len == 1 and
       byClass(asmNodes.lineElements[3][0], "mtk-tcVariable").len == 1

  test "overview ruler ticks, VCS gutter bars, and chrome config attributes":
    let r = MockRenderer()
    var decos = initDecorationTable(DocumentVersion(0))
    let line2 = Source.find("    let")
    let line3 = Source.find("    if")
    discard decos.deltaDecorations([], [
      DecoRequest(fromOffset: line2, toOffset: line2,
        options: DecoOptions(isWholeLine: true, className: "line-diff-added")),
      DecoRequest(fromOffset: line3, toOffset: line3,
        options: DecoOptions(isWholeLine: true, className: "line-diff-modified"))])
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      languageId: "rust", path: "src/main.rs", darkTheme: true, fontSize: 14,
      lineHeight: 20))
    var chrome = DefaultEditorChromeSettings
    chrome.gutter.showFoldControls = fcmAlways
    let frame = editorFrameOfText(Source, decos, TextFrameInputs(
      path: "src/main.rs", languageId: "rust", lineHeight: 20, charWidth: 10.0,
      width: 800, height: 120, lineNumbersMinChars: -1, caretOffsets: @[line2],
      highlightCurrentLine: true, darkTheme: true, chrome: chrome,
      overviewMarkers: @[
        OverviewMarker(line1: 1, kind: omGitAdded),
        OverviewMarker(line1: 2, kind: omBreakpoint),
        OverviewMarker(line1: 3, kind: omError, tooltip: "Line 3: bad token"),
        OverviewMarker(line1: 5, kind: omExecutionLine)]))
    let nodes = renderEditorFrame[MockRenderer, MockNode](r, layers, frame)
    ck layers.root.attributes["data-ct-scrollbar-visibility"] == "auto"
    ck layers.root.attributes["data-ct-overview-ruler"] == "true"
    ck layers.root.attributes["data-ct-overview-lanes"] == "3"
    ck layers.root.attributes["data-ct-fold-controls"] == "always"
    ck layers.root.attributes["data-ct-gutter-git-changes"] == "true"
    ck layers.root.attributes["data-ct-gutter-active-line-number"] == "true"
    ck byClass(nodes.gutterRows[1], "ct-gutter-vcs-added").len == 1
    ck byClass(nodes.gutterRows[2], "ct-gutter-vcs-modified").len == 1
    let ticks = byClass(layers.overviewRuler, "ct-overview-tick")
    ck ticks.len == 4
    ck byClass(layers.overviewRuler, "ct-overview-tick-git-added")[0].attributes["data-lane"] == "0"
    ck byClass(layers.overviewRuler, "ct-overview-tick-breakpoint")[0].attributes["data-lane"] == "1"
    ck byClass(layers.overviewRuler, "ct-overview-tick-error")[0].attributes["data-lane"] == "2"
    # Turning off scrollbar (`never`) gives scrollable full width and hides ticks when ruler disabled.
    chrome.scrollbar.visibility = svNever
    chrome.scrollbar.overviewRuler.enabled = false
    let hiddenFrame = editorFrameOfText(Source, decos, TextFrameInputs(
      path: "src/main.rs", languageId: "rust", lineHeight: 20, charWidth: 10.0,
      width: 800, height: 60, lineNumbersMinChars: -1, caretOffsets: @[0],
      darkTheme: true, chrome: chrome,
      overviewMarkers: @[OverviewMarker(line1: 3, kind: omError)]))
    discard renderEditorFrame[MockRenderer, MockNode](r, layers, hiddenFrame)
    ck layers.scrollable.styles["width"] == $(800 - hiddenFrame.geometry.contentLeftPx) & "px"
    ck byClass(layers.overviewRuler, "ct-overview-tick").len == 0

  test "a later frame rewrites only the lines that changed":
    # The zgui window draws each step's frame over the last (`updateEditorFrame`):
    # a line drawn the same way keeps its elements; the execution line moving
    # from line 2 to line 3 rewrites those two lines and no other.
    let r = MockRenderer()
    let layers = buildEditorSkeleton[MockRenderer, MockNode](r, EditorSkeletonSpec(
      languageId: "rust", path: "src/main.rs", darkTheme: true, fontSize: 14,
      lineHeight: 20))
    let line2 = Source.find("    let")
    let line3 = Source.find("    if")
    var decosA = initDecorationTable(DocumentVersion(0))
    discard decosA.deltaDecorations([], [DecoRequest(fromOffset: line2, toOffset: line2,
      options: DecoOptions(isWholeLine: true, className: "on on-2"))])
    var decosB = initDecorationTable(DocumentVersion(0))
    discard decosB.deltaDecorations([], [DecoRequest(fromOffset: line3, toOffset: line3,
      options: DecoOptions(isWholeLine: true, className: "on on-3"))])
    let a = frameOf(Source, decosA, 0)
    let b = frameOf(Source, decosB, 0)
    let first = renderEditorFrame[MockRenderer, MockNode](r, layers, a)
    let linesBefore = layers.linesLayer.children.len
    let u = updateEditorFrame[MockRenderer, MockNode](r, layers, a, first, b)
    ck u.written == 2
    ck layers.linesLayer.children.len == linesBefore
    ck u.nodes.lineElements[0][0] == first.lineElements[0][0]   # line 1 kept
    ck u.nodes.lineElements[1][0] != first.lineElements[1][0]   # line 2 rewritten
    ck u.nodes.lineElements[3][0] == first.lineElements[3][0]   # line 4 kept
    # The same frame again writes nothing.
    let again = updateEditorFrame[MockRenderer, MockNode](r, layers, b, u.nodes, b)
    ck again.written == 0

  whenEveryTestRan "the suite ran every assertion":
    check countedAssertions == ExpectedAssertions
