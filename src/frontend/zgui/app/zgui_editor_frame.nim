## zgui/app/zgui_editor_frame.nim — the zgui app's source editor, drawn as the
## desktop's shared editor draws it.
##
## The desktop's replay editor holds the whole file (Electron's editor is the
## reference where front ends disagree, Viewport-Driven-Loading VDL-AREQ2), and
## the shared editor draws a viewport of it as Monaco's DOM
## (`view_vocabulary/editor_frame_view`). This module does the same over zgui:
##
##   * the DOCUMENT is the whole file the source service fetched (the provider's
##     `fileLines`), read-only, as the desktop's replay tab is;
##   * the FRAME is `editor_frame_model.frameOf`, the derivation the desktop's
##     shared editor and the zgui story host use;
##   * the REPLAY FACTS (the execution line, the gutter marks, the flow's line
##     classes) are the editor surface's rows turned into the desktop's
##     decorations (`editor_replay_classes.replayRowRequests`);
##   * the GUTTER is the app's (`monaco_appearance.editorGutterLineMarkup`),
##     with the execution arrow on the stopped line.
##
## What stays the host's, as on the desktop: the editor's size, the font's
## cell width (measured in the skeleton's own measuring span), the scroll
## position and where a press lands.
##
## Run-test slots and the diff gutter classes are not drawn: the zgui app has
## no test runner or review data to put in them.

import std/[strutils, tables]

import isonim_zgui/[bindings, renderer]

import ../../lib/monaco_appearance
import ../../view_vocabulary/[editor_dom_frame, editor_frame_model, editor_replay_classes]
import ../../viewmodel/editing_core
import ../../viewmodel/editor/[document_version, selection]
from ../../viewmodel/viewmodels/diff_document import editorLanguageForPath
from ../../viewmodel/viewmodels/word_wrap_setting import rowOfByte
from ../../viewmodel/editor/selection import columnAt
import ../../viewmodel/viewmodels/[editor_settings, editor_display]
import ../../../common/view_vocabulary/editor_rows

type
  ZguiEditorFrame* = ref object
    renderer*: ZguiRenderer
    layers*: EditorLayers[ZguiNode]
    model*: EditorFrameModel
    nodes*: EditorFrameNodes[ZguiNode]
    last*: FrameResult
    path*: string
    text*: string
    executionLine*: int
      ## The line the surface's rows put the execution pointer on (0: none).
    factIds: seq[string]
    layerIds: Table[string, seq[string]]
      ## The ids of each decoration layer's decorations (`setDecorationLayer`).
    dark: bool
    charWidth*: float
      ## The code font's cell, measured; 0 until measured.
    drawn: bool
      ## A frame has been written into the layers (a later one updates it).
    written*: int
      ## The lines the last draw wrote (the rest kept their elements).
    display*: EditorSettings
      ## The editor settings the frame draws with (`setDisplay`): the
      ## document's tab size and indentation, `editor.lineNumbers` in the
      ## gutter and `editor.renderWhitespace`'s marks (`editor_display`).
    caretLine*: int
      ## The caret's 1-based line for relative line numbers; 0: no caret
      ## (every line its own number).

const FallbackCellEm = 0.6
  ## The shared editor's cell width, in ems, until it has measured its font.

const DisplayDecorationLayer* = "editor-display"
  ## The decoration layer `editor.renderWhitespace`'s marks are drawn in.

proc lineHeightPx*(): int =
  defaultLineHeight(DefaultEditorFontSize, mac = defined(macosx))

proc newZguiEditorFrame*(r: ZguiRenderer; host: ZguiNode; dark: bool): ZguiEditorFrame =
  ## The editor's skeleton, in `host`, as the shared editor builds it.
  result = ZguiEditorFrame(renderer: r, dark: dark,
                           display: defaultEditorSettings())
  result.layers = buildEditorSkeleton[ZguiRenderer, ZguiNode](r, EditorSkeletonSpec(
    languageId: "", path: "", darkTheme: dark, fontSize: DefaultEditorFontSize,
    lineHeight: lineHeightPx(), fontFamily: massagedFontFamily(CodeFontFamily)))
  r.appendChild(host, result.layers.root)

proc measureCell*(f: ZguiEditorFrame): float =
  ## The font's cell width, measured as the shared editor measures it: 100
  ## cells of `x` in the skeleton's measuring span.
  let r = f.renderer
  r.setTextContent(f.layers.measureSpan, repeat('x', 100))
  let box = borderBox(f.layers.measureSpan)
  r.setTextContent(f.layers.measureSpan, "")
  if box.ok and box.w > 0: f.charWidth = float(box.w) / 100.0
  if f.charWidth > 0: f.charWidth else: FallbackCellEm * float(DefaultEditorFontSize)

proc showFile*(f: ZguiEditorFrame; path, text: string) =
  ## Show `text` as `path`'s whole document; the same text again keeps the
  ## model (its token cache and line index).
  if not f.model.isNil and path == f.path and text == f.text: return
  f.path = path
  f.text = text
  var doc = initEditingDocument(path, text)
  doc.setReadOnly(true)
  # The tab size and indentation (`editor.tabSize`, `editor.insertSpaces`,
  # `editor.detectIndentation`), detected from the text as Monaco does.
  f.display.configureDocument(doc)
  let exec = proc(line1: int): tuple[label: string; markup: bool] =
    # `editor.lineNumbers` (`editor_display.lineNumberLabel`): "" while off.
    let label = lineNumberLabel(f.display.lineNumbers, line1, f.caretLine)
    (editorGutterLineMarkup(label, executionLine = line1 == f.executionLine), true)
  f.model = newEditorFrameModel(doc, editorLexerFor(path, editorLanguageForPath(path, "")),
    FrameOptions(lineHeight: lineHeightPx(), glyphPx: GlyphMarginPx,
      decoPx: LineDecorationsPx, foldPx: FoldingPx,
      lineNumbersMinChars: max(4, len($(text.count('\n') + 1)) + 2),
      numbersHidden: f.display.lineNumbers == lnOff,
      highlightCurrentLine: true, darkTheme: f.dark, numberLabel: exec),
    if f.charWidth > 0: f.charWidth else: FallbackCellEm * float(DefaultEditorFontSize))
  f.factIds = @[]
  f.drawn = false
  f.layerIds = initTable[string, seq[string]]()

proc showFacts*(f: ZguiEditorFrame; rows: openArray[EditorRow]) =
  ## The replay's facts the surface's rows carry, as the desktop's decorations,
  ## replacing the ones shown before.
  if f.model.isNil: return
  f.executionLine = 0
  for row in rows:
    if row.pointer == eptExecution: f.executionLine = row.line
  f.model.ensureIndex()
  let reqs = replayRowRequests(rows, f.model.index, f.model.doc.state.doc)
  f.factIds = f.model.decos.deltaDecorations(f.factIds, reqs)

proc setDecorationLayer*(f: ZguiEditorFrame; name: string;
                         reqs: openArray[DecoRequest]) =
  ## The decorations of the layer `name` (the find session's matches, say),
  ## replacing the ones that layer showed before; the other layers and the
  ## replay's facts stay.
  if f.model.isNil: return
  f.layerIds[name] = f.model.decos.deltaDecorations(
    f.layerIds.getOrDefault(name), reqs)

proc setDisplay*(f: ZguiEditorFrame; display: EditorSettings) =
  ## The editor settings to draw with. A change of the tab size or the
  ## indentation rules makes the next `showFile` build the document again
  ## under them; the line numbers and the whitespace marks are read at draw.
  if display.tabSize != f.display.tabSize or
     display.insertSpaces != f.display.insertSpaces or
     display.detectIndentation != f.display.detectIndentation:
    f.text = ""
  f.display = display
  # `editor.lineNumbers: off` drops the gutter's number field, as the
  # terminal's and GPUI's do; the width is read at every frame.
  if not f.model.isNil:
    f.model.options.numbersHidden = display.lineNumbers == lnOff

proc setDisplayMarks*(f: ZguiEditorFrame; height: int) =
  ## `editor.renderWhitespace`'s marks (`editor_display.whitespaceMarks`) on
  ## the lines about to be drawn, as the desktop's shared editor draws them:
  ## one `ct-whitespace` mark per blank, its glyph the stylesheet's
  ## (`editor_frame_view.editorFrameStylesheet`).
  if f.model.isNil: return
  var reqs: seq[DecoRequest] = @[]
  let mode = f.display.renderWhitespace
  if mode != rwNone:
    f.model.ensureIndex()
    template ix: untyped = f.model.index
    let lay = f.model.layout
    let first = max(1, lay.lineAtY(f.model.scrollTop))
    let bottom = lay.lineAtY(f.model.scrollTop + max(0, height))
    let last = min(ix.lineCount, max(first, bottom) + 1)
    let sel = f.model.doc.selectionCells
    for line1 in first .. last:
      var cols: seq[tuple[a, b: int]] = @[]
      for c in sel:
        if c.line == line1: cols.add (c.fromColumn - 1, c.toColumn - 1)
      let start = ix.lineStart(line1 - 1)
      for m in whitespaceMarks(ix.lineText(f.model.doc.state.doc, line1 - 1),
                               f.model.doc.viewPolicy, mode, cols):
        reqs.add DecoRequest(fromOffset: start + m.byteInLine,
          toOffset: start + m.byteInLine + 1,
          options: DecoOptions(inlineClassName: "ct-whitespace " &
            (if m.tab: "ct-whitespace-tab" else: "ct-whitespace-space")))
  f.setDecorationLayer(DisplayDecorationLayer, reqs)

proc setCaret*(f: ZguiEditorFrame; line, column: int) =
  ## The caret at `line`:`column` (1-based; line 0 leaves it where it is).
  if f.model.isNil or line <= 0: return
  # The document places a 0-based line and cluster column (`moveCaretTo`).
  f.model.doc.moveCaretTo(line - 1, max(0, column - 1))

proc revealLine*(f: ZguiEditorFrame; line1, height: int) =
  ## Scroll so `line1` is in the centre, as the desktop reveals the stopped
  ## line (`revealLineInCenter`, no scrolling past the last line).
  if f.model.isNil or line1 <= 0: return
  let lh = lineHeightPx()
  let content = f.model.layout.contentHeight
  f.model.scrollTop = clamp(f.model.layout.topOfLine(line1) - (height - lh) div 2,
                            0, max(0, content - height))

proc draw*(f: ZguiEditorFrame; width, height: int) =
  ## The frame for the editor's size: the first write, then the caret and the
  ## scrollbar.
  if f.model.isNil: return
  let r = f.renderer
  f.model.charWidth = f.measureCell()
  f.model.width = width
  f.model.height = height
  let next = frameOf(f.model)
  if f.drawn:
    # The editor's next frame: only the lines that changed are written.
    let u = updateEditorFrame[ZguiRenderer, ZguiNode](r, f.layers, f.last.frame,
                                                      f.nodes, next.frame)
    f.nodes = u.nodes
    f.written = u.written
  else:
    f.nodes = renderEditorFrame[ZguiRenderer, ZguiNode](r, f.layers, next.frame)
    f.written = next.frame.lines.len
    f.drawn = true
  f.last = next
  let g = f.last.frame.geometry
  # The caret on the display row that draws its column, at its column within
  # that row, as the desktop's shared editor places it (`rowOfByte`).
  let doc = f.model.doc
  let head = clamp(doc.state.primaryHead, 0, doc.state.doc.len)
  let line0 = f.model.index.lineOfOffset(head)
  let byteCol = head - f.model.index.lineStart(line0)
  let rows = f.model.lineRows(line0)
  let row = rowOfByte(rows, byteCol)
  let lineText = f.model.index.lineText(doc.state.doc, line0)
  let col = columnAt(lineText, byteCol, doc.viewPolicy) -
            columnAt(lineText, rows[row].startByte, doc.viewPolicy)
  renderEditorCarets[ZguiRenderer, ZguiNode](r, f.layers, [EditorCaret(line1: line0 + 1,
    x: float(col) * f.model.charWidth,
    top: f.model.layout.topOfLine(line0 + 1) + row * g.lineHeight,
    primary: true)], g.lineHeight)
  renderEditorScroll[ZguiRenderer, ZguiNode](r, f.layers, g.contentHeight, height, g.scrollTop)

proc drawnLines*(f: ZguiEditorFrame): seq[int] =
  ## The 1-based lines the last frame drew.
  f.last.visible

proc lineElementsOf*(f: ZguiEditorFrame; line1: int): seq[ZguiNode] =
  ## The `.view-line`s the last frame drew for `line1` (one per display row).
  for i, l in f.last.frame.lines:
    if l.line1 == line1 and i < f.nodes.lineElements.len:
      return f.nodes.lineElements[i]

proc positionAt*(f: ZguiEditorFrame; x, y: float): tuple[line, column: int] =
  ## The line and column under a point, read off the spans the frame drew:
  ## the display row whose box holds `y`, the column from that row's span
  ## under `x` (its first column plus the cells into it). Line 0: no line
  ## there. Under soft wrap only the row's own spans are read: every row of a
  ## wrapped line starts at the same x.
  for i, l in f.last.frame.lines:
    if i >= f.nodes.lineElements.len: break
    for r, row in f.nodes.lineElements[i]:
      let b = borderBox(row)
      if not b.ok or y < float(b.y) or y >= float(b.y + b.h): continue
      let first = if r < l.rowStarts.len: l.rowStarts[r] else: 0
      let next = if r + 1 < l.rowStarts.len: l.rowStarts[r + 1] else: high(int)
      var column = first + 1
      for k, sp in l.spans:
        if sp.kind != skText or k >= f.nodes.spanElements[i].len: continue
        if sp.fromCol < first or sp.fromCol >= next: continue
        let sb = borderBox(f.nodes.spanElements[i][k])
        if not sb.ok: continue
        if x >= float(sb.x) and x < float(sb.x + sb.w) and sp.text.len > 0:
          let cell = float(sb.w) / float(sp.text.len)
          return (l.line1, sp.fromCol + int((x - float(sb.x)) / cell) + 1)
        if x >= float(sb.x + sb.w): column = sp.fromCol + sp.text.len + 1
      return (l.line1, column)
  (0, 0)
