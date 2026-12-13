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
##   * a burst of more edits between two frames than the timeline remembers
##     (`TimelineDepth`): the version the first frame was drawn at is
##     forgotten, there is no change set to move the cache by, and the second
##     frame's tokens and the cache are still a fresh tokenization's of the
##     final text — nothing the cache held for the old text survives, under
##     an unbounded budget or a spent one;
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
import ../../../tui/app/syntax/[lexical, token_class]

var countedAssertions = 0
const ExpectedAssertions = 47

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

const BurstEdits = 300
  ## More edits than the document's timeline remembers (`TimelineDepth`),
  ## each one version, all between two frames.

const Burst = block:
  # An unclosed block comment typed over several lines: the burst changes the
  # lines it types AND the state every line below it starts in, so a cache
  # entry kept for an untouched line below is as wrong as one for a typed line.
  var s = "/* "
  var k = 0
  while s.len < BurstEdits:
    s.add "y" & $k
    s.add(if k mod 6 == 5: "\n" else: " ")
    inc k
  s[0 ..< BurstEdits]

type BurstCase = object
  ## A model whose first frame tokenized the whole file, with `Burst` typed
  ## into its document since, one edit at a time, and nothing followed yet.
  m: EditorFrameModel
  before: DocumentVersion
  beforeText: string
  linesBefore, cachedBefore: int
    ## The old text's lines, and the lines the cache held for it.
  endStateBefore: string
    ## The state the old text's last line ends in.

proc burstAfterFirstFrame(): BurstCase =
  let m = modelOf(Source)
  m.height = 4000                     # every line drawn, so every line tokenized
  discard m.frameOf()                 # the first frame
  result.endStateBefore = m.contextAt(m.index.lineCount, unbounded()).ctx
  result.linesBefore = m.index.lineCount
  result.cachedBefore = m.tokenizedLines
  result.before = m.doc.timeline.version
  result.beforeText = m.doc.state.doc
  m.doc.moveCaretTo(2, 0)
  for c in Burst:
    discard m.doc.applyNamed("insert-text", OpArgs(text: $c), 0)
  result.m = m

proc freshTokenizationOf(m: EditorFrameModel): EditorFrameModel =
  ## The oracle: a model that never saw the old text, over `m`'s text, with
  ## every line tokenized.
  result = modelOf(m.doc.state.doc, height = 4000)
  discard result.tokenizeAhead(result.index.lineCount, unbounded())

proc diffLines[T](a, b: openArray[T]): seq[int] =
  ## The indices where `a` and `b` differ (an index only one of them has
  ## counts), for a check that names the lines it found wrong.
  for i in 0 ..< max(a.len, b.len):
    if i >= a.len or i >= b.len or a[i] != b[i]: result.add i

proc staleCacheLines(m, fresh: EditorFrameModel): tuple[states, runs: seq[int]] =
  ## The 0-based lines whose start state (`states`) or token runs (`runs`)
  ## the cache of `m` holds and the fresh tokenization does not have: every
  ## entry the cache holds, read with a spent budget so that reading
  ## tokenizes nothing.
  let readOnly = TokenBudget(exhausted: proc(): bool = true)
  let held = min(m.tokenizedLines, m.index.lineCount)
  var states, freshStates: seq[tuple[ctx: string; exact: bool]] = @[]
  for l0 in 0 .. held:
    states.add m.contextAt(l0, readOnly)
    freshStates.add fresh.contextAt(l0, readOnly)
  var runs, freshRuns: seq[tuple[runs: seq[TokenRun]; behind: bool]] = @[]
  for l0 in 0 ..< held:
    let lt = m.index.lineText(m.doc.state.docText, l0)
    var behind, freshBehind = false
    let r = m.lineTokenRuns(l0, lt, readOnly, behind)
    let fr = fresh.lineTokenRuns(l0, lt, readOnly, freshBehind)
    runs.add (r, behind)
    freshRuns.add (fr, freshBehind)
  result = (diffLines(states, freshStates), diffLines(runs, freshRuns))
  # A cache longer than the text holds states of lines the text does not have.
  for l0 in held + 1 .. m.tokenizedLines: result.states.add l0

proc spansOf(f: FrameResult): seq[seq[FrameSpan]] =
  ## Every drawn line's spans (text and token class), in frame order.
  for l in f.frame.lines: result.add l.spans

suite "an edit burst the timeline no longer holds":
  test "300 edits between two frames: the tokens and the cache are the final text's":
    let b = burstAfterFirstFrame()
    let m = b.m
    ck b.cachedBefore == b.linesBefore    # the first frame tokenized every line
    # One version per edit, more than the timeline keeps: the version the
    # first frame was drawn at is forgotten, so no change set leads from it.
    ck BurstEdits > TimelineDepth
    ck distanceBetween(b.before, m.doc.timeline.version) == BurstEdits
    ck not m.doc.timeline.knows(b.before)
    m.followChange(b.before, b.beforeText)
    ck m.index.allStarts == buildLineIndex(m.doc.state.doc, m.doc.timeline.version).starts
    let fresh = freshTokenizationOf(m)
    # The burst moved the state the last line ends in, so it reached the
    # lines below it, not only the ones it typed.
    ck fresh.contextAt(fresh.index.lineCount, unbounded()).ctx != b.endStateBefore
    # Right after `followChange`, under an unbounded budget: the cache is
    # rebuilt as far as it reached, and holds nothing of the old text.
    ck m.tokenizedLines == min(b.cachedBefore, m.index.lineCount)
    let followed = staleCacheLines(m, fresh)
    checkpoint "after followChange: stale states " & $followed.states &
      ", stale runs " & $followed.runs
    ck followed.states.len == 0 and followed.runs.len == 0
    # The second frame draws every line in the final text's tokens.
    let second = m.frameOf()
    ck second.frame.lines.len == m.index.lineCount
    let wrongLines = diffLines(spansOf(second), spansOf(fresh.frameOf()))
    checkpoint "lines drawn with stale tokens (0-based): " & $wrongLines
    ck wrongLines.len == 0
    # And the whole cache, once it covers the file, is the fresh one.
    ck m.tokenizeAhead(m.index.lineCount, unbounded())
    ck m.tokenizedLines == fresh.tokenizedLines
    let whole = staleCacheLines(m, fresh)
    checkpoint "whole cache: stale states " & $whole.states &
      ", stale runs " & $whole.runs
    ck whole.states.len == 0 and whole.runs.len == 0

  test "the same burst followed under a spent budget keeps nothing of the old text":
    let b = burstAfterFirstFrame()
    let m = b.m
    ck not m.doc.timeline.knows(b.before)
    let spent = TokenBudget(exhausted: proc(): bool = true)
    m.followChange(b.before, b.beforeText, spent)
    let fresh = freshTokenizationOf(m)
    # Nothing could be tokenized, and still nothing of the old text is held:
    # the budget bounds the rebuild, never the dropping of what is stale.
    let followed = staleCacheLines(m, fresh)
    checkpoint "after followChange: stale states " & $followed.states &
      ", stale runs " & $followed.runs
    ck followed.states.len == 0 and followed.runs.len == 0
    # The frame drawn under the spent budget says it is behind, and
    # tokenizing on brings the cache to the fresh tokenization.
    ck m.frameOf(spent).tokensBehind
    ck m.tokenizeAhead(m.index.lineCount, unbounded())
    let whole = staleCacheLines(m, fresh)
    checkpoint "whole cache: stale states " & $whole.states &
      ", stale runs " & $whole.runs
    ck whole.states.len == 0 and whole.runs.len == 0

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
