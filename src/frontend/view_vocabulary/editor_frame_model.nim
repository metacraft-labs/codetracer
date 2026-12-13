## view_vocabulary/editor_frame_model.nim — the shared editor's frame,
## derived once for every front end that draws it.
##
## The desktop's shared editor (`ui/shared_editor`) and the zgui front end draw
## the same editor DOM (`editor_frame_view`). What that DOM shows for one
## viewport — which lines, at which tops, cut into which token and decoration
## spans, with which gutter row — is derived here, from the editing core's
## document and nothing renderer-specific, so both front ends derive it with
## the same code:
##
##   * the LINE INDEX of the document, moved through each edit by the change
##     set rather than rebuilt (`followChange`, `updatedLineIndex`);
##   * the TOKENIZER CACHE: each line's Monarch runs and the state the next
##     line starts in, tokenized ahead under a budget the host sets
##     (`TokenBudget`: the desktop's is time-based, a native host's can be
##     unbounded), moved through an edit by Monaco's rule (a change that leaves
##     the state it found re-tokenizes only its own lines), and dropped and
##     rebuilt when the timeline has forgotten the version it was taken at;
##   * SOFT WRAP's display rows per line, counted once per version and width;
##   * the VERTICAL LAYOUT: folds and hidden areas taken out, view zones and
##     wrapped rows put in;
##   * the FRAME (`frameOf`): the visible lines with their decorations, spans,
##     row starts, caret highlight and gutter label, and the gutter geometry.
##
## What stays the host's: measuring (the text's x, the font's cell), the
## second write (selection, carets, widgets, zone nodes), Monaco's options
## (read into `FrameOptions`), scrolling's limits and input routing.
##
## ## NO MOCKS
##
## Everything here is the shipped type over a real `EditingDocument`
## (`test_editor_frame_model.nim`).

import std/[math, tables]

import ../viewmodel/editing_core
import ../viewmodel/editor/[change_set, document_version, selection]
from ../viewmodel/viewmodels/word_wrap_setting import wrapRowsOf, DisplayRow
from ./diff_regions import mergeSpans
import ../tui/app/syntax/[lexical, token_class]
import ./editor_frame_view

export editor_frame_view

type
  TokenBudget* = object
    ## How far a frame may tokenize ahead of the cache. `exhausted` nil: no
    ## limit (a native host, a test); the desktop passes its time budget.
    exhausted*: proc(): bool

  FrameOptions* = object
    ## The options the frame derivation reads, as plain values: the desktop
    ## reads them out of Monaco's options object, a native host sets them.
    lineHeight*: int
    glyphPx*, decoPx*, foldPx*: int
    lineNumbersMinChars*: int
      ## -1: not set.
    monacoGutter*: bool
      ## Monaco's own gutter width rule and range `className`s drawn over
      ## their columns (the unified diff's editors).
    highlightCurrentLine*: bool
      ## `renderLineHighlight` is not `none`.
    foldGlyphText*: bool
    darkTheme*: bool
    paddingTopPx*, paddingBottomPx*: int
      ## Monaco's `padding`, laid out as zones (`monacoGutter` editors).
    numberLabel*: proc(line1: int): tuple[label: string; markup: bool]
      ## The number cell of a line; nil: the line's number.
    chrome*: EditorChromeSettings
      ## The scrollbar's overview ruler and the gutter's chrome; the zero value
      ## draws the defaults (`effectiveChrome`).

  EditorFrameModel* = ref object
    doc*: EditingDocument
    index*: LineIndex
    decos*: DecorationTable
    lexer*: LexerId
    options*: FrameOptions
    charWidth*: float
    width*, height*: int
      ## The editor's size (the gutter included; the text area's height).
    scrollTop*, scrollLeft*: int
    zones*: seq[ZoneSpec]
    overviewMarkers*: seq[OverviewMarker]
      ## The markers the scrollbar's overview ruler projects.
    hiddenAreas*: seq[tuple[first, last: int]]
    wrapCols*: int
      ## Columns a display row holds (0: no soft wrap).
    semanticVersion*: DocumentVersion
    semanticSpans*: Table[int, seq[tuple[fromCol, toCol: int; cls: string]]]
    contexts: seq[string]
    lineRuns: seq[seq[TokenRun]]
    contextsValid: int
    linesRetokenized*: int
      ## How many lines the last `followChange` re-tokenized.
    wrapRows: seq[int]
    wrapRowsVersion: DocumentVersion
    wrapRowsCols, wrapRowsLen: int

  FrameResult* = object
    frame*: EditorFrame
    visible*: seq[int]
      ## The 1-based lines drawn.
    layout*: VerticalLayout
    tokensBehind*: bool
      ## A drawn line was tokenized from a state the cache had not reached:
    ## the host tokenizes on (`tokenizeAhead`) and draws again.
    widestColumns*: int
      ## The widest drawn line's columns.

proc unbounded*(): TokenBudget = TokenBudget()

proc spent(b: TokenBudget): bool = not b.exhausted.isNil and b.exhausted()

proc newEditorFrameModel*(doc: EditingDocument; lexer: LexerId;
                          options: FrameOptions; charWidth: float): EditorFrameModel =
  EditorFrameModel(doc: doc, lexer: lexer, options: options, charWidth: charWidth,
    decos: initDecorationTable(doc.timeline.version),
    index: buildLineIndex(doc.state.docText, doc.timeline.version))

proc ensureIndex*(m: EditorFrameModel) =
  let v = m.doc.timeline.version
  if not m.index.built or m.index.version != v or m.index.textLen != m.doc.state.docText.textLen:
    m.index = buildLineIndex(m.doc.state.docText, v)

# ---------------------------------------------------------------------------
# Tokens
# ---------------------------------------------------------------------------

proc invalidateTokensFrom*(m: EditorFrameModel; line0: int) =
  m.contextsValid = min(m.contextsValid, max(0, line0))
  if m.contexts.len > m.contextsValid + 1: m.contexts.setLen(m.contextsValid + 1)
  if m.lineRuns.len > m.contextsValid: m.lineRuns.setLen(m.contextsValid)

func tokenizedLines*(m: EditorFrameModel): int =
  ## How many lines from the top the cache holds the state of.
  m.contextsValid

proc contextAt*(m: EditorFrameModel; line0: int;
                budget: TokenBudget): tuple[ctx: string; exact: bool] =
  ## The tokenizer state at the start of `line0`, tokenizing forward from the
  ## last known state until the budget is spent.
  if m.lexer == lxNone: return ("", true)
  if m.contexts.len == 0:
    m.contexts = @[""]
    m.contextsValid = 0
  while m.contextsValid < line0:
    if budget.spent: return (m.contexts[m.contextsValid], false)
    var ctx = m.contexts[m.contextsValid]
    let runs = tokenRuns(m.lexer, m.index.lineText(m.doc.state.docText, m.contextsValid), ctx)
    if m.lineRuns.len <= m.contextsValid: m.lineRuns.add runs
    else: m.lineRuns[m.contextsValid] = runs
    if m.contexts.len <= m.contextsValid + 1: m.contexts.add ctx
    else: m.contexts[m.contextsValid + 1] = ctx
    inc m.contextsValid
  (m.contexts[line0], true)

proc tokenizeAhead*(m: EditorFrameModel; line0: int; budget: TokenBudget): bool =
  ## The cache moved toward `line0` under `budget`; true once it is there.
  m.ensureIndex()
  m.contextAt(clamp(line0, 0, m.index.lineCount), budget).exact

proc lineTokenRuns*(m: EditorFrameModel; line0: int; lt: string;
                    budget: TokenBudget; behind: var bool): seq[TokenRun] =
  ## Line `line0`'s tokens (its text `lt`): the cache's, or tokenized from the
  ## nearest state when the cache has not reached it (`behind` set).
  if m.lexer != lxNone and lt.len > 0:
    let (_, exact) = m.contextAt(line0 + 1, budget)
    if exact and line0 < m.lineRuns.len:
      result = m.lineRuns[line0]
    else:
      behind = true
      var (ctx, _) = m.contextAt(line0, budget)
      result = tokenRuns(m.lexer, lt, ctx)
  else:
    result = @[TokenRun(text: lt, class: tcPlain)]

proc retokenizeChange(m: EditorFrameModel; first0, oldLast0, lineDelta: int;
                      budget: TokenBudget) =
  ## The cache moved by a change that replaced the old lines `first0 ..
  ## oldLast0` with the new lines `first0 .. oldLast0 + lineDelta`: the lines
  ## above kept, the replaced ones re-tokenized, the lines below kept and
  ## shifted when the last new line ends in the state the old next line
  ## started in (Monaco's rule); otherwise the cache ends after the change.
  m.linesRetokenized = 0
  if m.lexer == lxNone or first0 >= m.contextsValid:
    m.invalidateTokensFrom(first0)
    return
  let newLast0 = oldLast0 + lineDelta
  var ctx = m.contexts[first0]
  var runs: seq[seq[TokenRun]] = @[]
  var states: seq[string] = @[]
  var l0 = first0
  while l0 <= newLast0:
    runs.add tokenRuns(m.lexer, m.index.lineText(m.doc.state.docText, l0), ctx)
    states.add ctx
    inc l0
    if budget.spent and l0 <= newLast0: break
  m.linesRetokenized = runs.len
  let done = l0 > newLast0
  let oldValid = m.contextsValid
  if done and oldLast0 + 1 <= oldValid and ctx == m.contexts[oldLast0 + 1]:
    var lr = m.lineRuns[0 ..< first0]
    lr.add runs
    lr.add m.lineRuns[oldLast0 + 1 .. ^1]
    m.lineRuns = lr
    var cx = m.contexts[0 .. first0]
    cx.add states
    cx.add m.contexts[oldLast0 + 2 .. ^1]
    m.contexts = cx
    m.contextsValid = oldValid + lineDelta
  else:
    m.contexts.setLen(first0 + 1)
    m.lineRuns.setLen(first0)
    for i in 0 ..< runs.len:
      m.lineRuns.add runs[i]
      m.contexts.add states[i]
    m.contextsValid = first0 + runs.len

proc rebuildTokens(m: EditorFrameModel; budget: TokenBudget) =
  ## The cache dropped whole and re-tokenized from the first line, for a
  ## change it cannot be moved through (`followChange` when the timeline has
  ## forgotten the version the cache was taken at). `m.index` is already the
  ## new text's.
  ##
  ## Every state and run of the old text goes, whatever the budget: an entry
  ## kept here would be drawn over a new line as that line's tokens, and a
  ## kept state is what the lines below it are tokenized from. The budget
  ## only bounds how far the rebuild gets: as far as the cache reached
  ## before, in lines, and no further (the lines past that were not
  ## tokenized before either). What it leaves, `contextAt` tokenizes on
  ## demand from the states put back.
  let reached = min(m.contextsValid, m.index.lineCount)
  m.invalidateTokensFrom(0)
  discard m.contextAt(reached, budget)
  m.linesRetokenized = m.contextsValid

proc followChange*(m: EditorFrameModel; before: DocumentVersion; beforeText: string;
                   budget = unbounded()) =
  ## The document moved from `before`, whose text was `beforeText`: the line
  ## index moves by the change set, the tokenizer cache by
  ## `retokenizeChange`, the decorations by the core's mapping.
  ##
  ## When the timeline no longer holds `before`, there is no change set to
  ## move anything by. That happens when more than `TimelineDepth` versions
  ## were minted between two frames, in one burst of edits or many. The index
  ## is then rebuilt from the text, and the tokenizer cache, which holds the
  ## old text's states and runs, is dropped and rebuilt (`rebuildTokens`)
  ## rather than kept.
  let now = m.doc.timeline.version
  if now == before: return
  if not m.doc.timeline.knows(before):
    m.index = buildLineIndex(m.doc.state.docText, now)
    m.rebuildTokens(budget)
    m.decos.followDocument(m.doc)
    return
  let cs = m.doc.timeline.delta(before)
  let oldIx = if m.index.built and m.index.version == before and
                 m.index.textLen == beforeText.len: m.index
              else: buildLineIndex(beforeText, before)
  var firstLine0 = high(int)
  var lastLine0 = -1
  for r in cs.changedRangeSeq(individual = true):
    firstLine0 = min(firstLine0, oldIx.lineOfOffset(r.fromA))
    lastLine0 = max(lastLine0, oldIx.lineOfOffset(r.toA))
  m.index = updatedLineIndex(oldIx, cs, m.doc.state.docText, now)
  if firstLine0 != high(int):
    m.retokenizeChange(firstLine0, lastLine0, m.index.lineCount - oldIx.lineCount, budget)
  m.decos.followDocument(m.doc)

# ---------------------------------------------------------------------------
# Geometry
# ---------------------------------------------------------------------------

proc allHidden*(m: EditorFrameModel): seq[tuple[first, last: int]] =
  ## The lines not drawn: the folds' and the hidden areas'.
  m.ensureIndex()
  let folded = hiddenRanges(m.index, m.doc.state.docText, m.doc.state.folded)
  if m.hiddenAreas.len == 0: return folded
  var areas: seq[tuple[first, last: int]] = @[]
  for a in m.hiddenAreas:
    let first = max(0, a.first)
    let last = min(m.index.lineCount - 1, a.last)
    if last >= first: areas.add (first, last)
  mergeSpans(folded, areas)

proc lineRows*(m: EditorFrameModel; line0: int): seq[DisplayRow] =
  ## Line `line0`'s display rows (one, unwrapped).
  m.ensureIndex()
  let lt = m.index.lineText(m.doc.state.docText, clamp(line0, 0, m.index.lineCount - 1))
  if m.wrapCols <= 0: @[DisplayRow(line: line0, startByte: 0, endByte: lt.len)]
  else: wrapRowsOf(lt, m.wrapCols, m.doc.settings.policy, line0)

proc wrapRowCounts*(m: EditorFrameModel): seq[int] =
  ## Every line's row count, counted once per version and column count. A
  ## line with no tab or multi-byte character and no more bytes than a row
  ## holds is one row without segmenting it.
  if m.wrapCols <= 0: return @[]
  m.ensureIndex()
  let text = m.doc.state.doc
  if m.wrapRows.len == m.index.lineCount and m.wrapRowsVersion == m.doc.timeline.version and
     m.wrapRowsCols == m.wrapCols and m.wrapRowsLen == text.len:
    return m.wrapRows
  var rows = newSeq[int](m.index.lineCount)
  for l0 in 0 ..< m.index.lineCount:
    let a = m.index.lineStart(l0)
    let b = m.index.lineEnd(l0)
    var simple = b - a <= m.wrapCols
    if simple:
      for i in a ..< b:
        if text[i] == '\t' or ord(text[i]) >= 0x80:
          simple = false
          break
    rows[l0] = if simple: 1
               else: wrapRowsOf(text[a ..< b], m.wrapCols, m.doc.settings.policy, l0).len
  m.wrapRows = rows
  m.wrapRowsVersion = m.doc.timeline.version
  m.wrapRowsCols = m.wrapCols
  m.wrapRowsLen = text.len
  rows

proc layout*(m: EditorFrameModel): VerticalLayout =
  ## Line tops with folds, hidden areas, zones, padding and wrapped rows.
  m.ensureIndex()
  var zs = m.zones
  if m.options.paddingTopPx > 0:
    zs.add ZoneSpec(id: -1, afterLine: 0, heightPx: m.options.paddingTopPx,
                    order: -1_000_000, showInHidden: true)
  if m.options.paddingBottomPx > 0:
    zs.add ZoneSpec(id: -2, afterLine: m.index.lineCount,
                    heightPx: m.options.paddingBottomPx, order: 1_000_000,
                    showInHidden: true)
  verticalLayout(m.index.lineCount, m.options.lineHeight, m.allHidden, zs, m.wrapRowCounts)

proc gutterPx*(m: EditorFrameModel): int =
  ## The gutter as wide as the largest line number needs, the
  ## `lineNumbersMinChars` floor and the lanes.
  m.ensureIndex()
  let o = m.options
  gutterWidthPx(m.charWidth, m.index.lineCount, o.glyphPx, o.decoPx, o.foldPx,
                o.lineNumbersMinChars, o.monacoGutter)

func visualColumns(s: string; tabSize = 4): int =
  ## The columns a line draws in: one per code point, a tab to its next stop.
  for c in s:
    if c == '\t': result += tabSize - (result mod tabSize)
    elif (ord(c) and 0xC0) != 0x80: inc result

# ---------------------------------------------------------------------------
# The frame
# ---------------------------------------------------------------------------

proc frameOf*(m: EditorFrameModel; budget = unbounded();
              contentWidthPx = 0; layerHeightPx = -1): FrameResult =
  ## The frame of the viewport at `scrollTop` / `height`. `contentWidthPx`:
  ## the host's running width of the drawn lines (the layers are at least
  ## that wide); `layerHeightPx`: the layers' height when the host's content
  ## height differs from the layout's (-1: the layout's rule).
  m.ensureIndex()
  m.decos.followDocument(m.doc)
  let o = m.options
  let lay = m.layout
  result.layout = lay
  let gutter = m.gutterPx
  let lines = lay.visibleLines(m.scrollTop, max(0, m.height))
  result.visible = lines
  let firstL0 = if lines.len > 0: lines[0] - 1 else: 0
  let lastL0 = if lines.len > 0: lines[^1] - 1 else: 0
  let byLine = m.decos.decorationsByLine(m.index, firstL0, lastL0, ranges = o.monacoGutter)
  let caretLine0 = m.index.lineOfOffset(m.doc.state.primaryHead)
  var hasSelection = false
  var caretLines0: seq[int] = @[caretLine0]
  for r in m.doc.state.selection.ranges:
    if not r.isEmpty: hasSelection = true
    let l0 = m.index.lineOfOffset(r.head)
    if l0 notin caretLines0: caretLines0.add l0
  var behind = false
  for line1 in lines:
    let line0 = line1 - 1
    let lt = m.index.lineText(m.doc.state.docText, line0)
    result.widestColumns = max(result.widestColumns, visualColumns(lt))
    var deco = byLine.getOrDefault(line0)
    if m.semanticVersion == m.doc.timeline.version and m.semanticSpans.hasKey(line0):
      for sp in m.semanticSpans[line0]:
        deco.inline.add (sp.fromCol, sp.toCol, sp.cls)
    var rowStarts: seq[int] = @[0]
    if m.wrapCols > 0:
      let rows = wrapRowsOf(lt, m.wrapCols, m.doc.settings.policy, line0)
      for k in 1 ..< rows.len: rowStarts.add rows[k].startByte
    let runs = m.lineTokenRuns(line0, lt, budget, behind)
    var label = ($line1, false)
    if not o.numberLabel.isNil: label = o.numberLabel(line1)
    result.frame.lines.add EditorFrameLine(line1: line1, top: lay.topOfLine(line1),
      spans: lineSpans(lt, runs, deco, rowStarts[1 .. ^1]), deco: deco,
      rowStarts: rowStarts,
      active: line0 == caretLine0, highlighted: line0 in caretLines0,
      currentLine: line0 in caretLines0 and not hasSelection and o.highlightCurrentLine,
      foldable: isFoldable(m.index, m.doc.state.docText, line0),
      folded: line0 in m.doc.state.folded,
      numberLabel: label[0], numberMarkup: label[1])
  result.tokensBehind = behind
  let contentWidth = max(contentWidthPx,
                         int(float(result.widestColumns + 2) * m.charWidth))
  let box = layerBox(lay.contentHeight, m.scrollTop, m.height, m.width,
                     gutter + GutterTextGapPx, contentWidth)
  result.frame.geometry = EditorFrameGeometry(lineHeight: o.lineHeight, gutterPx: gutter,
    gutterGapPx: GutterTextGapPx,
    glyphPx: o.glyphPx, decoPx: o.decoPx, foldPx: o.foldPx, width: m.width,
    viewportHeight: m.height,
    scrollTop: m.scrollTop, scrollLeft: m.scrollLeft,
    chrome: o.chrome, lineCount: m.index.lineCount,
    layerHeightPx: if layerHeightPx >= 0: layerHeightPx else: box.h,
    layerWidthPx: box.w, contentHeight: lay.contentHeight,
    foldGlyphText: o.foldGlyphText)
  result.frame.tokenColours = tokenColours(o.darkTheme)
  result.frame.overviewMarkers = m.overviewMarkers

# ---------------------------------------------------------------------------
# A frame from a text, with no browser
# ---------------------------------------------------------------------------

type
  TextFrameInputs* = object
    ## What `editorFrameOfText` derives a frame from, besides the text.
    path*, languageId*: string
    lineHeight*: int
    charWidth*: float
      ## The font's cell width (the browser measures it; a fixed width
      ## stands in where nothing measures).
    width*, height*: int
      ## The editor's size; `height` <= 0 draws every line.
    scrollTop*, scrollLeft*: int
    lineNumbersMinChars*: int
      ## -1: not set.
    caretOffsets*: seq[int]
      ## The carets' byte offsets, the primary first.
    hasSelection*: bool
    highlightCurrentLine*: bool
    folded*: seq[int]
      ## The folded heads (0-based lines).
    darkTheme*: bool
    foldGlyphText*: bool
    numberLabel*: proc(line1: int): tuple[label: string; markup: bool]
      ## The number cell of a line (nil: the line's number).
    chrome*: EditorChromeSettings
      ## The overview ruler's and the gutter's chrome (zero: the defaults).
    overviewMarkers*: seq[OverviewMarker]
      ## The markers the overview ruler projects.

proc editorFrameOfText*(text: string; decos: DecorationTable;
                        inputs: TextFrameInputs): EditorFrame =
  ## The frame the shared editor draws for `text` at `inputs`: a model over a
  ## read-only document of `text` with `decos`, the carets and the folds,
  ## derived by `frameOf`.
  var doc = initEditingDocument(inputs.path, text)
  if inputs.caretOffsets.len > 0:
    var ranges: seq[SelectionRange] = @[]
    for o in inputs.caretOffsets: ranges.add spanRange(o, o)
    doc.state.selection = editorSelection(ranges, 0)
  doc.state.folded = inputs.folded
  let m = newEditorFrameModel(doc, editorLexerFor(inputs.path, inputs.languageId),
    FrameOptions(lineHeight: inputs.lineHeight, glyphPx: GlyphMarginPx,
      decoPx: LineDecorationsPx, foldPx: FoldingPx,
      lineNumbersMinChars: inputs.lineNumbersMinChars,
      highlightCurrentLine: inputs.highlightCurrentLine,
      foldGlyphText: inputs.foldGlyphText, darkTheme: inputs.darkTheme,
      numberLabel: inputs.numberLabel, chrome: inputs.chrome), inputs.charWidth)
  m.overviewMarkers = inputs.overviewMarkers
  m.decos = decos
  m.decos.version = doc.timeline.version
  m.width = inputs.width
  m.scrollTop = inputs.scrollTop
  m.scrollLeft = inputs.scrollLeft
  m.height = if inputs.height > 0: inputs.height else: m.layout.contentHeight
  result = frameOf(m).frame
  if inputs.hasSelection:
    for l in result.lines.mitems: l.currentLine = false
