## wrap_generator.nim — PLAT-27's POPULATION, which is a declared cross product
## rather than a sample, and is a subject like any other.
##
## NOT-A-TEST-LANE-FILE: the population's constructor and its classifier. The
## assertions are in `../unit/test_editor_wrap_laws.nim`.
##
## =========================================================================
## THE DECLARED MATRIX LEFT A THIRD OF THE CORPUS UNWRAPPED, AND THAT WAS
## MEASURED RATHER THAN SUPPOSED
## =========================================================================
##
## Editor-Model-Conformance-Suite.md §6 declares the population as *"every
## corpus document x every wrap column in the matrix x every position"*, with
## the matrix `{20, 40, 80, 120}`. Building it and then COUNTING the realised
## classes — Verification-Harness-Traps §34's own remedy — produced this:
##
##     of the 72 declared cells, 35 have no wrapped line at all,
##     and SIX documents (c1/c2/c3/c4/c5/c6-short) never wrap at ANY
##     column of the declared matrix, because their widest line is
##     narrower than 20 cells.
##
## For those six, `LAW-C1` … `LAW-C4` are true because a display row is a
## logical line — which is precisely the trap: *"a generator producing only
## documents narrower than the wrap column, so no line ever wraps and every
## coordinate law is trivially true"*. Every law stays green and the milestone's
## subject is never exercised on a third of its corpus.
##
## **THE REPAIR IS A FIFTH COLUMN PER DOCUMENT, DERIVED FROM THE DOCUMENT.**
## `witnessWrapColumn` is `max(2, widestLine div 3)` and every document is
## asserted to realise **all three** of the wrapped, exactly-at-boundary and
## multi-row classes there. The declared matrix is not touched — the floor's
## `18 x 4` term still reads off it — and the population is the declared cross
## product PLUS eighteen witness cells, which is 90.
##
## The divisor is 3 and not 2 because 2 was tried and measured: **ten of the
## eighteen documents realised no multi-row line at it**, and an eleventh
## (`c5-cjk-long`) realised no exactly-at-boundary row — so eleven of eighteen
## failed to witness all three classes. At 3 all eighteen do. A constant chosen
## without that run would be a population that LOOKED repaired, which is the
## same defect one level up.
##
## =========================================================================
## THE CLASSIFIER IS NOT THE CONSTRUCTOR
## =========================================================================
##
## §34's third rule. `classifyCell` reads a built `WrapCache` back and says what
## it FOUND; nothing here labels its own output. A generator agreeing with
## itself is invisible to a histogram, in principle.

import std/[algorithm, strutils]

import isonim_tui/widgets/textarea as tui

import ../../editor/change_set
import ../../editor/wrap
import ../corpus/unicode_corpus
import ./shrinking

export wrap, unicode_corpus, shrinking

type
  WrapClass* = enum
    ## The declared shape classes of a `(document, wrap column)` cell. They are
    ## a SET rather than an enumeration — `wcWrapped` and `wcMultiRow` co-occur
    ## by construction, and `wcExactBoundary` is orthogonal to both — and
    ## `wcNoWrap` is the one that excludes the others.
    wcNoWrap          ## every logical line is exactly one display row
    wcWrapped         ## some logical line spans two or more display rows
    wcExactBoundary   ## some display row ends EXACTLY on the wrap column
    wcMultiRow        ## some logical line spans three or more display rows

  WrapCell* = object
    ## One member of the population.
    docId*: string
    docIndex*: int
    column*: int
    isWitness*: bool   ## true for the per-document fifth column

  WrapCase* = object
    ## **ONE CASE OF A COORDINATE LAW, CARRIED WHOLE** — the input §4.5's
    ## shrinker reduces, and everything a law needs to re-run it with no PRNG
    ## and no corpus index.
    ##
    ## A `WrapCell` names its document by its place in the corpus, and a
    ## reduced document is in no corpus, so a case carries the TEXT.
    docId*: string
      ## The corpus document the text was cut from. Reported, never reduced.
    text*: string
    settings*: WrapSettings
      ## The wrap column, tab size and width policy the law ran at. FIXED
      ## while shrinking: the same text at another column is another cell's
      ## case, not a smaller one of this cell's.
    steps*: seq[seq[Edit]]
      ## `LAW-C6`'s stream: each step's edits, positioned in the document
      ## the steps before it produced, so a case replays the cache's history
      ## rather than one splice out of context. Empty for every other law.

const
  WrapMatrix* = [20, 40, 80, 120]
    ## §6's declared matrix, transcribed. It is ALSO read out of the spec at run
    ## time by `ci/test/editor-model-case-floor.sh PLAT-27`, so this is a cache
    ## of a published fact rather than a second source of it.

  WrapMatrixCount* = WrapMatrix.len
  TabSizes* = [2, 4, 8]
    ## §6's tab matrix, *"where the document's class makes tab size relevant"* —
    ## which is class 8, and the suite runs it there.
  TabSizeCount* = TabSizes.len
  WrapClassCount* = ord(high(WrapClass)) - ord(low(WrapClass)) + 1
  CorpusDocCount* = CorpusDocs.len
  WitnessDivisor* = 3
    ## See the header. Measured, not chosen.

proc widestLine*(c: WrapCache): int =
  result = 0
  for i in 0 ..< c.lineCount:
    let w = c.metricsOf(i).width
    if w > result: result = w

proc witnessWrapColumn*(c: WrapCache): int =
  ## The per-document fifth column. Derived from the document's own widest line,
  ## so it moves when the corpus does instead of being a constant that silently
  ## stops wrapping when a document is regenerated.
  max(2, c.widestLine div WitnessDivisor)

proc classifyCell*(c: WrapCache; column: int): set[WrapClass] =
  ## **THE CLASSIFIER.** It reads the built cache and reports what is there.
  ## Nothing in this file tells it what the cell was supposed to be.
  result = {}
  var anyWrapped = false
  for line in 0 ..< c.lineCount:
    let n = c.rowsInLine(line)
    if n >= 2:
      anyWrapped = true
      result.incl wcWrapped
    if n >= 3: result.incl wcMultiRow
    let base = c.firstRowOf(line)
    for k in 0 ..< n:
      if column > 0 and c.rowAt(base + k).width == column:
        result.incl wcExactBoundary
  if not anyWrapped: result.incl wcNoWrap

proc columnsFor*(c: WrapCache): seq[int] =
  ## The five columns of one document: the four declared, then its witness.
  ##
  ## The witness is appended rather than substituted, and it is never one of the
  ## four even by accident — if the derived value collides with a declared one
  ## the NEXT smaller column is taken, because a population of five cells that
  ## is really four would be §4b's partial set wearing the right label.
  result = @[]
  for w in WrapMatrix: result.add w
  var w = witnessWrapColumn(c)
  while w > 2 and w in result: dec w
  result.add w

iterator cells*(): WrapCell =
  ## The whole population, in a declared order. Eighteen documents, five columns
  ## each: **90 cells**, of which the first four of every document are §6's
  ## declared cross product.
  for i in 0 ..< CorpusDocs.len:
    let base = initWrapCache(CorpusDocs[i].text,
                             wrapSettings(WrapMatrix[0], 4, awNarrow))
    var k = 0
    for col in columnsFor(base):
      yield WrapCell(docId: CorpusDocs[i].id, docIndex: i, column: col,
                     isWitness: k >= WrapMatrixCount)
      inc k

proc caseOf*(cell: WrapCell; tabSize = 4; ambiguous = awNarrow): WrapCase =
  ## The case one cell names: its document's text at its settings. `cellCache`
  ## is built from this, so the case a failing cell shrinks is the one it ran.
  WrapCase(docId: cell.docId, text: CorpusDocs[cell.docIndex].text,
           settings: wrapSettings(cell.column, tabSize, ambiguous))

proc cellCache*(cell: WrapCell; tabSize = 4;
                ambiguous = awNarrow): WrapCache =
  ## The cache one cell names. Built fresh rather than carried on the cell, so
  ## a caller that wants a different tab size or width policy gets one rather
  ## than a cached answer at the wrong settings.
  let x = caseOf(cell, tabSize, ambiguous)
  initWrapCache(x.text, x.settings)

proc corpusClassOf*(id: string): int =
  ## The corpus class (1 … 9) of a document, read off its id — the same
  ## derivation `unicode_corpus.docsOfClass` uses, spelled once here so a caller
  ## that needs the number does not re-parse the name.
  parseInt($id[1])

proc classOf*(cell: WrapCell): int = corpusClassOf(cell.docId)

# ---------------------------------------------------------------------------
# The reference wrap — a SECOND DERIVATION, for `LAW-C6`'s cache arm
# ---------------------------------------------------------------------------

proc referenceRows*(doc: string; settings: WrapSettings): seq[wrap.DisplayRow] =
  ## Every display row of `doc`, computed from scratch with no cache at all.
  ##
  ## This is `LAW-C6`'s oracle. It calls `initWrapCache`, which IS the full
  ## computation — the law compares the INCREMENTAL path (`updateWrapCache`)
  ## against the full one, so the oracle being the full computation is the
  ## claim, not a circularity. What would be circular is comparing
  ## `updateWrapCache` against itself, which is what a cache that validated its
  ## own entries would do.
  let c = initWrapCache(doc, settings)
  result = @[]
  for i in 0 ..< c.rowCount: result.add c.rowAt(i)

# ---------------------------------------------------------------------------
# Shrinking — §4.5
# ---------------------------------------------------------------------------
#
# A coordinate law that fails on a 60 KB corpus document reports a case too
# big to debug from. These reductions turn a failing `WrapCase` into the few
# lines and clusters that still fail, and never into a document the
# population could not hold: a cut takes whole lines or whole grapheme
# clusters — never half of one, never half of a CRLF — and the edits of a
# `LAW-C6` stream stay cluster-aligned change sets over the document they
# apply to. The loop that drives them is `shrinking.greedyShrink`.

type
  ByteCut = tuple[a, b: int]
    ## Bytes `[a, b)` of a case's text, to be taken out.

  UnitRun = tuple[i, j: int]
    ## Units `[i, j)` — lines, or clusters — to be taken out together.

const
  ShrinkRunsPerSize = 32
    ## The most runs of one size a step offers. Taking out halves, then
    ## quarters and so on reaches a small case in a few steps, but
    ## `greedyShrink` builds a step's whole candidate list before trying the
    ## first, and at single lines a 60 KB document would copy itself hundreds
    ## of times per step. The sizes refine as the case shrinks: under this many
    ## lines or clusters every single one is offered, so the end point is
    ## minimal against taking out any one of them.

  DescribedTextBytes = 160
    ## How much of a case's text `describe` prints: a shrunk case whole, an
    ## original its head.

proc editsOf*(cs: ChangeSet): seq[Edit] =
  ## The edits a change set makes, one per changed section — what a `LAW-C6`
  ## cell records of the stream it drew. For the separated edits
  ## `change_generator.genSimple` draws, `changeSet(len, editsOf(cs))` is the
  ## same mapping again.
  result = @[]
  for r in cs.changedRangeSeq(individual = true):
    result.add Edit(fromPos: r.fromA, toPos: r.toA, insert: r.inserted)

func caseSize*(x: WrapCase): (int, int, int, int) =
  ## The measure every reduction strictly lowers, compared lexicographically:
  ## the steps, then the edits, then the bytes they delete and insert, then the
  ## text. Natural numbers under that order cannot fall forever, which is why
  ## the shrink loop ends by itself.
  var edits = 0
  var editBytes = 0
  for step in x.steps:
    edits += step.len
    for e in step: editBytes += e.toPos - e.fromPos + e.insert.len
  (x.steps.len, edits, editBytes, x.text.len)

proc lineSpans(text: string): seq[ByteCut] =
  ## `[start, stop)` of every logical line with its `'\n'` left out: the lines
  ## `wrap.documentLines` splits, by offset.
  result = @[]
  var start = 0
  for i, ch in text:
    if ch == '\n':
      result.add (start, i)
      start = i + 1
  result.add (start, text.len)

proc contentClusters*(text: string): seq[ByteCut] =
  ## Every cluster a reduction may take out on its own: each line segmented as
  ## the projection segments it (`wrap.lineMetrics`), less the cluster that
  ## ends a line in the CR of a CRLF. That CR is half of the line's terminator,
  ## so it goes with its line or not at all. Exported because the shrinker's
  ## planted test counts clusters by the same definition the shrinker removes
  ## them by.
  result = @[]
  let spans = lineSpans(text)
  for k, s in spans:
    let crlf = k < spans.high and s.b > s.a and text[s.b - 1] == '\r'
    for c in graphemeClusters(text[s.a ..< s.b]):
      if crlf and s.a + c.stop == s.b: continue
      result.add (s.a + c.start, s.a + c.stop)

iterator runsToRemove(n: int): UnitRun =
  ## Runs of `n` units to take out, the largest first: all of them, then
  ## halves, quarters and so on down to single units — each size only while it
  ## needs at most `ShrinkRunsPerSize` runs.
  var size = n
  while size >= 1 and (n + size - 1) div size <= ShrinkRunsPerSize:
    var i = 0
    while i < n:
      yield (i, min(n, i + size))
      i += size
    if size == 1: break
    size = (size + 1) div 2

func lineRunCut(text: string; spans: seq[ByteCut]; run: UnitRun): ByteCut =
  ## The bytes that take lines `[run.i, run.j)` out whole. Each line goes with
  ## the LF that ends it; a run that reaches the last line goes with the
  ## terminator BEFORE it instead, CR and all, so no CRLF is split.
  if run.j < spans.len:
    (spans[run.i].a, spans[run.j].a)
  elif run.i > 0:
    var a = spans[run.i].a - 1
    if a - 1 >= spans[run.i - 1].a and text[a - 1] == '\r': dec a
    (a, text.len)
  else:
    (0, text.len)

func shifted(p: int; cuts: openArray[ByteCut]): int =
  ## Where offset `p` lands once `cuts` are taken out of the text before it.
  result = p
  for c in cuts:
    if c.a < p: result -= min(c.b, p) - c.a

proc addCut(into: var seq[WrapCase]; x: WrapCase; cuts: openArray[ByteCut]) =
  ## `x` with `cuts` (ascending, disjoint) taken out of its text, added to
  ## `into` when that removes anything.
  ##
  ## A case with ONE step has its edits moved onto the text that is left. A
  ## cut that would take a byte one of them deletes is not made: narrowing an
  ## edit is a reduction of its own, and this would change what the edit does
  ## rather than where. A case with more steps is never cut, because its later
  ## steps sit in documents the earlier ones produced; folding its first step
  ## into the text is how it gets down to one.
  if x.steps.len > 1: return
  var removed = 0
  for c in cuts: removed += c.b - c.a
  if removed <= 0: return
  var y = WrapCase(docId: x.docId, text: "", settings: x.settings)
  var at = 0
  for c in cuts:
    y.text.add x.text[at ..< c.a]
    at = c.b
  y.text.add x.text[at ..< x.text.len]
  if x.steps.len == 1:
    var moved: seq[Edit] = @[]
    for e in x.steps[0]:
      for c in cuts:
        if e.fromPos < e.toPos and c.a < e.toPos and e.fromPos < c.b: return
      moved.add Edit(fromPos: shifted(e.fromPos, cuts),
                     toPos: shifted(e.toPos, cuts), insert: e.insert)
    y.steps = @[moved]
  into.add y

proc clusterPrefix(s: string; clusters: int): string =
  ## The first `clusters` whole clusters of `s`: an inserted string is
  ## shortened by clusters, never by bytes, or the shrunk case would be about
  ## a half cluster the shrinker made.
  var stop = 0
  var k = 0
  for c in graphemeClusters(s):
    if k == clusters: break
    stop = c.stop
    inc k
  s[0 ..< stop]

proc replayed(x: WrapCase; steps: int): string =
  ## The text after the case's first `steps` steps. Raises `ChangeSetError`
  ## when a step does not fit the document before it.
  result = x.text
  for k in 0 ..< steps:
    let cs = changeSet(result.len, x.steps[k])
    result = cs.apply(result)

proc withLastStep(x: WrapCase; edits: seq[Edit]): WrapCase =
  result = x
  result.steps[^1] = edits

proc shrinkCandidates*(x: WrapCase): seq[WrapCase] =
  ## Smaller cases to try, roughly the largest reduction first. Each is
  ## strictly smaller by `caseSize`, and none changes the name or the
  ## settings.
  ##
  ## 1. The stream: fold the first step into the text, or drop the last step.
  ## 2. The last step's edits: drop one; narrow a deletion to its first or its
  ##    last cluster, or to nothing when the edit also inserts; shorten an
  ##    insertion to half its clusters, or to one fewer.
  ## 3. The text, for a case with at most one step: runs of whole lines, then
  ##    runs of whole clusters (`contentClusters`), sized by `runsToRemove`.
  result = @[]
  if x.steps.len >= 2:
    try:
      var y = x
      y.text = replayed(x, 1)
      y.steps = x.steps[1 .. ^1]
      result.add y
    except ChangeSetError:
      discard
  if x.steps.len >= 1:
    var y = x
    y.steps.setLen(x.steps.len - 1)
    result.add y
    var before = ""
    var fits = true
    try:
      before = replayed(x, x.steps.high)
    except ChangeSetError:
      fits = false
    if fits:
      let edits = x.steps[^1]
      let bs = clusterBoundariesOf(before)
      for i in 0 ..< edits.len:
        var es = edits
        es.delete(i)
        result.add withLastStep(x, es)
      for i in 0 ..< edits.len:
        let e = edits[i]
        if e.toPos <= e.fromPos: continue
        var inner: seq[int] = @[]
        for b in bs:
          if b > e.fromPos and b < e.toPos: inner.add b
        var narrowed: seq[(int, int)] = @[]
        if inner.len > 0:
          narrowed.add (e.fromPos, inner[0])
          narrowed.add (inner[^1], e.toPos)
        if e.insert.len > 0:
          narrowed.add (e.fromPos, e.fromPos)
        for (f, t) in narrowed:
          var es = edits
          es[i].fromPos = f
          es[i].toPos = t
          result.add withLastStep(x, es)
      for i in 0 ..< edits.len:
        let n = graphemeClusterCount(edits[i].insert)
        var targets: seq[int] = @[]
        for t in [n div 2, n - 1]:
          if t >= 0 and t < n and t notin targets: targets.add t
        for t in targets:
          var es = edits
          es[i].insert = clusterPrefix(edits[i].insert, t)
          result.add withLastStep(x, es)
  if x.steps.len <= 1:
    let spans = lineSpans(x.text)
    for run in runsToRemove(spans.len):
      result.addCut(x, [lineRunCut(x.text, spans, run)])
    let units = contentClusters(x.text)
    for run in runsToRemove(units.len):
      var cuts: seq[ByteCut] = @[]
      for k in run.i ..< run.j:
        if cuts.len > 0 and cuts[^1].b == units[k].a: cuts[^1].b = units[k].b
        else: cuts.add units[k]
      result.addCut(x, cuts)

proc isValidCase*(x: WrapCase): bool =
  ## Whether a candidate is still a case the population could hold: every
  ## step a change set over the document before it, every edit boundary a
  ## grapheme-cluster boundary of that document — the alignment the stream's
  ## generator draws to. A cut can merge the two clusters either side of an
  ## edit's boundary; such a candidate is refused rather than run.
  ##
  ## Exported because the shrinker's own test asserts local minimality by
  ## exhausting `shrinkCandidates` itself rather than trusting the loop.
  var doc = x.text
  for edits in x.steps:
    let bs = clusterBoundariesOf(doc)
    for e in edits:
      if bs.binarySearch(e.fromPos) < 0 or bs.binarySearch(e.toPos) < 0:
        return false
    try:
      let cs = changeSet(doc.len, edits)
      doc = cs.apply(doc)
    except ChangeSetError:
      return false
  true

proc shrink*(x: WrapCase; fails: proc (d: WrapCase): bool): WrapCase =
  ## A locally minimal failing case: `greedyShrink` over `shrinkCandidates`,
  ## with `isValidCase` refusing what a reduction can break. Reached through
  ## `shrinkFailure`, which is what the suite's cells call.
  greedyShrink(x, shrinkCandidates, isValidCase, fails)

proc describe*(x: WrapCase): string =
  ## The case, printed: where its text came from, how big it is, the settings
  ## it ran at, the text as an escaped Nim string literal (whole when it is
  ## short enough to paste into a reproduction), and the stream if it has one.
  let lines = x.text.count('\n') + 1
  result = x.docId & " [" & $x.text.len & " B, " & $lines &
           (if lines == 1: " line]" else: " lines]") &
           " w=" & $x.settings.wrapColumn &
           " tab=" & $x.settings.policy.tabSize &
           " " & $x.settings.policy.ambiguous
  if x.settings.breakAtWords: result.add " breakAtWords"
  if x.settings.wrapIndent != wiNone:
    result.add " wrapIndent=" & $x.settings.wrapIndent
  if x.text.len <= DescribedTextBytes:
    result.add " text=" & x.text.escape()
  else:
    result.add " text=" & x.text[0 ..< DescribedTextBytes].escape() &
               "... (" & $(x.text.len - DescribedTextBytes) & " more bytes)"
  if x.steps.len > 0:
    result.add " steps=" & $x.steps.len & ":"
    for step in x.steps:
      result.add " ["
      for i, e in step:
        if i > 0: result.add ", "
        result.add $e.fromPos & ".." & $e.toPos & " +" & e.insert.escape()
      result.add "]"

# ---------------------------------------------------------------------------
# The TUI's own wrap, reached through ITS types — `DIFF-2`'s second producer
# ---------------------------------------------------------------------------

func clusterIndexOfByte*(m: LineMetrics; byteInLine: int): int =
  ## The cluster index a byte offset sits at — the conversion `DIFF-2` needs
  ## because the model counts bytes and the terminal counts clusters.
  var i = 0
  for cl in m.clusters:
    if cl.startByte >= byteInLine: return i
    inc i
  m.clusters.len

proc terminalRowSpans*(doc: string; wrapColumn: int): seq[(int, int, int)] =
  ## `(line, startCluster, endCluster)` for every display row `isonim-tui`
  ## produces for `doc` at `wrapColumn`, in CLUSTER units, which is the unit its
  ## `DisplayRow` is in.
  ##
  ## **It drives the real widget**, not a copy of its algorithm: the import is
  ## `isonim_tui/widgets/textarea` and the call is `allDisplayRows`. A
  ## transcription here would be one producer wearing two hats, which is exactly
  ## what `DIFF-2` exists to avoid.
  ##
  ## The widget reads the THREADVAR width policy, and the suite sets it to
  ## `awNarrow` before calling — the model never does, which is the asymmetry
  ## §9 records and the reason the pure `func` overload is the one the model
  ## uses.
  ##
  ## The widget is built by assigning the three fields `wrapLineToRows` reads —
  ## `lines`, `width`, `softWrap`. It is NOT given a renderer, because
  ## `allDisplayRows` does not paint anything, and constructing one would drag a
  ## terminal into a suite that also compiles to JavaScript. The document is
  ## split the way the widget's own `setText` splits it (`doc.split('\n')`, with
  ## an empty document becoming one empty line), so the comparison is over the
  ## same line set the widget would have had.
  result = @[]
  var ls = doc.split('\n')
  if ls.len == 0: ls = @[""]
  let t = tui.TextAreaWidget(lines: ls, width: wrapColumn, softWrap: true,
                             tabSize: 4)
  for r in tui.allDisplayRows(t):
    result.add (r.lineIndex, r.startCluster, r.endCluster)
