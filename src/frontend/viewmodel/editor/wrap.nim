## wrap.nim — PLAT-27: the coordinate model under soft wrap.
##
## Owns: Editor-ViewModel.md §9. Everything above this module — `gj`/`gk`,
## screen-line `0`/`$`, a gutter that has to decide which display rows carry a
## line number, a renderer that has to paint rows — asks THIS module and never
## re-derives wrapping for itself.
##
## =========================================================================
## THE DECISION §5 AND §9 DISAGREED ABOUT, SETTLED: WRAP CONFIGURATION IS A
## PARAMETER TO A PROJECTION, NOT A FIELD OF THE STATE
## =========================================================================
##
## Editor-ViewModel.md §5 said `EditorState` carries the wrap configuration;
## §3.1 and §9 said the per-renderer settings *"enter as parameters"*. Those
## are two designs and they collide at one place: **two front-ends showing one
## document at different widths**, which is PLAT-34. A shared state holding one
## wrap column fails at the moment the second front-end attaches.
##
## **The settled answer is the parameter.** The document, the selection and the
## decorations are the shared state; display geometry is a PROJECTION taken per
## renderer at that renderer's own settings. `WrapSettings` is an argument to
## every routine here and is a field of `WrapCache`, which is a per-renderer
## value — never of `EditorState`.
##
## That keeps §9's claim intact (display questions are answered in the model,
## so `gj` is written once) while dropping the implication that one answer
## serves everyone. §9's claim is about WHERE the code lives, not about how
## many answers there are.
##
## **The cost, stated rather than discovered:**
##
## 1. **The cache cannot live in the shared state either**, because it is keyed
##    by the settings. Each front-end owns a `WrapCache` and each must be handed
##    the change set — so invalidation is N calls rather than one, and a
##    front-end that forgets one holds a stale projection. That is mitigated
##    and not merely noted: `WrapCache` records the BYTE LENGTH of the document
##    it was built from and `refuseStaleCache` RAISES when it is asked about a
##    different one. It is a guard, not a proof — two documents of the same
##    byte length pass it, and the guard checks the LENGTH ONLY even though the
##    cache also carries a line count, because a second cheap field buys
##    nothing a fingerprint would not buy properly. The residual is stated here
##    rather than in a comment nobody reaches. `LAW-C6` is the real check.
## 2. **Every display-dependent operation grows a settings parameter.** The
##    vocabulary census in Editor-Model-Conformance-Suite.md §7.2 measured that
##    set at **24 of 224** operations, so the widening is bounded and known
##    rather than open-ended. The twelve display motions below are the ones this
##    milestone adds.
## 3. **Two projections of one document can disagree about a display row and
##    both be right.** Anything that names a display row across a process
##    boundary — a scroll sync, a shared cursor — must carry the settings with
##    it or name a LOGICAL position instead. PLAT-33's convergence is over
##    logical positions for exactly this reason, which is the same answer
##    arrived at from the other end.
##
## =========================================================================
## TAB STOPS BELONG TO THE LOGICAL LINE, AND WRAPPING PARTITIONS THE CELLS
## =========================================================================
##
## A tab advances to the next multiple of `tabSize` **counted from the start of
## the logical line**, and soft wrap then cuts the resulting cell sequence into
## rows. The alternative — restarting the tab grid at each display row — makes a
## cluster's width depend on where the wrap put it, which makes the wrap depend
## on itself for any line whose first row ends inside a run of tabs.
##
## So the width of every cluster is fixed before any row boundary is chosen, and
## `DisplayRow.startColumn` carries the logical-line column the row begins at,
## which is what makes a display column convertible back into a line column by
## one addition.
##
## **`tabSize = 0` is a real setting and it means "a tab is a cluster like any
## other".** `clusterDisplayWidth` reports a tab as 0 cells — it is a control
## character, not a glyph — so `tabSize = 0` is exactly `isonim-tui`'s model,
## and it is what `DIFF-2` runs at so that the model and the terminal are
## compared on WRAPPING rather than on tab policy. The tab policy has its own
## matrix (tab sizes {2, 4, 8} x four wrap columns over the two class-8
## documents), and the suite asserts two-sidedly that at `tabSize = 4` the model
## and the terminal DISAGREE on exactly the tab-bearing documents — a `DIFF-2`
## that passed because both sides ignored tabs would be §7b's negative control
## wearing a comparison.
##
## =========================================================================
## THE WIDTH FUNCTION IS THE PURE `func`, NEVER THE THREADVAR OVERLOAD
## =========================================================================
##
## `isonim_tui/text/width` exports both `func clusterDisplayWidth(cluster,
## ambiguous)` and a `proc` overload that reads a `threadvar`. Only the `func`
## is called here. A model whose answer depended on a global would make
## `LAW-C5`'s two-sided arm a test of process state, and would make two
## projections at two policies impossible in one process — which is the same
## thing the decision above is about.
##
## =========================================================================
## THE BIJECTION IS BETWEEN TWO SETS THAT HAD TO BE NAMED, AND ONE OF THEM IS
## SMALLER THAN "EVERY POSITION"
## =========================================================================
##
## `LAW-C1` is published as *"logical→display→logical is the identity, at every
## position"*. On `(row, column)` that is **false**, and it is false by a
## measured amount rather than in principle-only: a zero-width cluster occupies
## no cell, so it shares its column with whatever follows it. Two logical
## positions at one display column cannot both come back from that column.
##
## **THE COUNT IS POLICY-DEPENDENT, AND THE TWO FIGURES ARE NOT THE SAME ONE.**
## `clusterDisplayWidth` reports **7,352** clusters of the pinned corpus as
## zero-width, and that figure INCLUDES the corpus's 659 tabs, because a tab is
## a control character to the width function (see `TabsAsClusters` above). It is
## therefore the count at `tabSize = 0`. Every position the laws sweep is swept
## at `tabSize = 4`, where `cellsOf` expands a tab to a positive number of cells
## and a tab absorbs nothing. The clusters that actually collapse a column there
## number **6,693** — 7,352 less the 659 tabs — and at five wrap columns per
## document that is `6,693 x 5 =` **33,465** absorbed boundaries, which is the
## figure `LAW-C1` reports. Quoting 7,352 as the cause of 33,465 would be a
## measurement taken at a policy the law is not run at.
##
## The repair is to the statement, with the measurement beside it
## (Verification-Harness-Traps §36 — repair the assertion, never the killer),
## and it is recorded in Editor-Model-Conformance-Suite.md §3.3a. What this
## module provides, and what the suite asserts:
##
## * `toDisplay` is **total** over every byte position of every line, including
##   positions inside a cluster: a byte inside a cluster answers with the
##   cluster's own column. That is deliverable 2's *"the answer for a position
##   that is not a cluster boundary"*.
## * `toLogical` is **total** over every `(row, column)` with `0 <= column <=
##   row.width`, and always returns a cluster boundary.
## * The two are **mutually inverse on a bijection that is stated as one**:
##   `columnCanonical` logical positions — cluster boundaries that are not
##   followed by a zero-width cluster sharing their column — against canonical
##   display positions that are cluster boundaries. The suite asserts the two
##   CARDINALITIES are equal, per document, per wrap column, which is what makes
##   it a bijection claim rather than two round-trip claims.
##
## The arithmetic that makes the cardinalities checkable without running either
## direction, and which the suite uses as an independent derivation:
##
##     canonical display positions in a line  == line display width + 1
##     of which are cluster boundaries        == positive-width clusters + 1
##     the rest are interior cells of wide clusters
##
## and the first of those is independent of the wrap column, which is `LAW-C4`'s
## partition claim in a second form.

import std/[algorithm, options, strutils]

import isonim_tui/text/width as widthMod

import ./change_set
import ./selection
import ./selection_ops
import ./text_store
import ./rope
import ./word_classifier

export selection, selection_ops, text_store
export widthMod.AmbiguousWidth   ## the enum, and with it `awNarrow`/`awWide`

type
  WrapIndent* = enum
    ## Where a CONTINUATION row's text starts (VS Code's `wrappingIndent`,
    ## Vim's `breakindent`, Helix's `max-indent-retain`). The cells before it
    ## belong to the row and hold no text; the first row of a line is never
    ## indented.
    wiNone = "none"
      ## Column 0. The default, and the only behaviour before this existed.
    wiSame = "same"
      ## The column the line's own text starts at (its leading blanks).
    wiIndent = "indent"
      ## That, plus one tab stop (`policy.tabSize`).
    wiDeepIndent = "deepIndent"
      ## That, plus two tab stops.

  WrapSettings* = object
    ## **THE PER-RENDERER SETTINGS, AND THEY ARE A PARAMETER.** See the header:
    ## this object is never a field of `EditorState`.
    wrapColumn*: int
      ## Cells per display row. `0` or negative means no soft wrap, and then a
      ## display row IS a logical line — which is the configuration the TUI runs
      ## today, and the one under which every display motion below degenerates
      ## into its PLAT-26 logical counterpart.
    policy*: ColumnPolicy
      ## `tabSize` and the ambiguous-width policy, reused from PLAT-26 rather
      ## than re-declared: a second object with the same two fields is a second
      ## place for a default to drift.
    breakAtWords*: bool
      ## Break a row after the last blank that fits rather than at the last
      ## cluster that fits, so a word is not cut in two (every editor's
      ## default soft wrap; `viewmodels/word_wrap_setting.wrapSettingsFor`).
      ## A word longer than the row is still broken at its last fitting
      ## cluster. False keeps the greedy cluster wrap the laws were stated
      ## over.
    displayVertical*: bool
      ## Up and Down (`line-up` / `line-down` and their forms) move by display
      ## row while `wrapColumn > 0` — VS Code's and Emacs's behaviour. Set by
      ## `editing_core` for the bases that move by what is drawn; Vim and
      ## Kakoune keep `j` / `k` logical and have `gj` / `gk`.
    wrapIndent*: WrapIndent
      ## How far continuation rows are indented (`continuationIndentOf`).
      ## **IT IS GEOMETRY, SO IT IS HERE**: the cells of the indent are cells
      ## a row cannot use for text, which moves every later row boundary, and
      ## a display column counts them, so `gj` from column 10 of a line's
      ## first row lands under column 10 of the continuation row as drawn.
      ## `wiNone` (the zero value) leaves every row exactly as before.

  ClusterCell* = object
    ## One grapheme cluster of one logical line, with the cells it occupies and
    ## the logical-line column it begins at. Computed once per (line, policy)
    ## and reused at every wrap column — `rewrap` below is the reason that
    ## matters.
    startByte*: int   ## byte offset WITHIN the line
    stopByte*: int
    cells*: int
    column*: int      ## logical-line display column of `startByte`
    blank*: bool      ## a space or a tab: a row may break after it

  LineMetrics* = object
    clusters*: seq[ClusterCell]
    byteLen*: int
    width*: int       ## the column the line ends at

  DisplayRow* = object
    ## One row a renderer paints. Byte offsets are WITHIN the logical line, not
    ## document offsets, so a row survives an edit on another line unchanged —
    ## which is what makes the cache splice below a splice rather than a
    ## renumbering.
    line*: int
    startByte*, endByte*: int
    startColumn*: int   ## logical-line column this row begins at
    width*: int
      ## Cells, the continuation indent included.
    indent*: int
      ## Leading cells of a continuation row that hold no text (`wrapIndent`);
      ## 0 on a line's first row and whenever `wrapIndent` is `wiNone`. A
      ## display column below it names the row's first text position.

  DisplayPos* = object
    row*: int       ## GLOBAL display row index, 0-based
    column*: int    ## cells from the row's left edge

  LinePiece = object
    ## A stretch of a long line, measured on its own: its clusters' bytes are
    ## counted from the piece's first byte and their columns from the column
    ## the piece starts at, so a piece the edit did not touch moves with no
    ## change to it. It begins and ends at `word_classifier.isClusterCut`
    ## cuts, so its clusters are the line's.
    byteLen: int
    width: int
    hasTab: bool      ## its width depends on the column it starts at
    clusters: seq[ClusterCell]

  PieceRef = ref LinePiece

  LineEntry = object
    ## One logical line: its cluster metrics and its display rows.
    ##
    ## **A LONG LINE OF A VIEW THAT DOES NOT WRAP IS KEPT IN PIECES**
    ## (`PiecedLineBytes`): `pieces` holds its clusters, `metrics` only its
    ## byte length and width, and the prefix sums say where each piece
    ## starts. An edit re-measures the pieces it touched and moves the rest;
    ## re-measuring the whole line cost a keystroke ~120 ms on a one-megabyte
    ## line. `flatMetricsOf` gives the line's metrics whole for the questions
    ## that want them.
    metrics: LineMetrics
    rows: seq[DisplayRow]
    pieces: seq[PieceRef]
    pieceByte: seq[int]     ## len == pieces.len + 1: the byte piece k starts at
    pieceColumn: seq[int]   ## len == pieces.len + 1: the column it starts at
    pieceCluster: seq[int]  ## len == pieces.len + 1: the clusters before it

  EntryRef = ref LineEntry
    ## By reference inside its chunk too: a splice that rebuilds a chunk
    ## copies its lines' references, not their clusters (one 10 kB line
    ## holds 10,000 of them).

  Chunk = ref object
    ## Up to `ChunkLines` consecutive lines and their local prefix sums. A
    ## chunk is never written after the cache holding it is built, so a
    ## splice shares every chunk the edit did not touch.
    ##
    ## PLAT-94 deliverable 3: an UNWRAPPED document's chunk may be built
    ## `pending` — its lines' lengths and one row each, but not their cluster
    ## metrics, which are measured from `src` the first time any line of the
    ## chunk is asked about (`fillChunk`). Opening a large file then measures
    ## the lines a frame shows, not every line. Filling is a memo: it
    ## computes exactly what an eager build would have stored.
    lines: seq[EntryRef]
    pending: bool
    src: SharedText
    srcByte: int
    settings: WrapSettings
    rowOff: seq[int]    ## len == lines.len + 1: rows before line j
    byteOff: seq[int]   ## len == lines.len + 1: bytes (with '\n') before line j

  WrapCache* = object
    ## The projection of one document at one renderer's settings.
    ##
    ## **It is invalidated by change set, never recomputed** — Editor-ViewModel
    ## §9 names the cost it exists to remove: `allDisplayRows` re-wraps the
    ## whole document on every call and five entry points call it.
    ##
    ## **THE LINES ARE STORED IN CHUNKS** of up to `ChunkLines`, with prefix
    ## sums per chunk and over the chunks. A splice rebuilds the chunks the
    ## edit touched and the per-chunk sums, and shares every other chunk by
    ## reference, so a keystroke costs the edited chunk plus one entry per
    ## chunk, not one per line. Per-line storage cost a keystroke a pass over
    ## every line (a deep copy of every line's clusters until 2026-12-01:
    ## ~150 ms at 100,000 lines and seconds at 1,000,000).
    settings: WrapSettings
    chunks: seq[Chunk]
    chunkLine: seq[int]   ## len == chunks.len + 1: the first line of chunk k
    chunkRow: seq[int]    ## len == chunks.len + 1: the first global row of chunk k
    chunkByte: seq[int]   ## len == chunks.len + 1: the document offset of chunk k
    docLen: int
    lineCount: int
    hasWidgets: bool
      ## Whether any line's metrics carry a cluster of ZERO bytes and positive
      ## cells — which is what PLAT-28's `inlay.nim` injects and what nothing
      ## a segmenter produces can be. It exists for exactly one reason:
      ## `updateWrapCache` recomputes a touched line's metrics FROM THE TEXT,
      ## so splicing a decorated cache would silently drop the widgets on the
      ## edited lines. It RAISES instead (§36a) and names the routine that
      ## does it properly.

  GutterFacts* = object
    ## §9's *"which display rows of a wrapped logical line carry a line number
    ## is a RENDERING POLICY, and the model supplies the facts it is decided
    ## from"*. The model states the facts; it takes no view.
    line*: int
    rowInLine*: int       ## 0 for the first row of the logical line
    rowsInLine*: int
    isContinuation*: bool ## `rowInLine > 0`

  DisplayMotion* = enum
    ## The four motions that are defined over DISPLAY lines and are therefore
    ## unimplementable at the model layer unless the model owns wrapping.
    dispRowUp            ## Vim `gk`
    dispRowDown          ## Vim `gj`
    dispRowStart         ## screen-line `0`
    dispRowEnd           ## screen-line `$`

  DisplayForm* = enum
    ## The three forms each motion takes. Vim's own three: normal mode moves,
    ## visual mode extends, operator-pending yields the span crossed.
    formMove
    formExtend
    formSpan

  DisplayOp* = object
    motion*: DisplayMotion
    form*: DisplayForm

  DisplayCtx* = object
    ## Everything a display motion needs that is not the range.
    text*: SharedText
      ## The document, by reference (`text_store.SharedText`); read it as
      ## `doc`.
    store*: TextStore
    cache*: WrapCache
    settings*: WrapSettings

  WrapError* = object of ValueError

const
  DisplayMotionCount* = ord(high(DisplayMotion)) - ord(low(DisplayMotion)) + 1
  DisplayFormCount* = ord(high(DisplayForm)) - ord(low(DisplayForm)) + 1
  DisplayOpCount* = DisplayMotionCount * DisplayFormCount
    ## **TWELVE, DERIVED FROM TWO ENUMS.** The milestone's floor multiplies it
    ## by three wrap columns; §10.4's third rule says a sweep's multiplier must
    ## be an asserted cardinality rather than a round number, and this is the
    ## cardinality it is asserted against.

  TabsAsClusters* = 0
    ## The `tabSize` at which a tab is an ordinary zero-width cluster — the
    ## terminal's model. Named rather than spelled `0` at the call sites, so a
    ## reader of `DIFF-2` sees a decision instead of a magic number.

func displayOps*(): seq[DisplayOp] =
  ## The twelve, enumerated. **An enumeration, not a draw** — §36's third rule:
  ## an arm whose kill depends on which operation the seed happened to pick is
  ## an arm that is sometimes a survivor.
  result = @[]
  for m in DisplayMotion:
    for f in DisplayForm:
      result.add DisplayOp(motion: m, form: f)

func `$`*(op: DisplayOp): string =
  $op.motion & "/" & $op.form

func `==`*(a, b: DisplayRow): bool =
  a.line == b.line and a.startByte == b.startByte and a.endByte == b.endByte and
    a.startColumn == b.startColumn and a.width == b.width and
    a.indent == b.indent

func `$`*(r: DisplayRow): string =
  "row(line " & $r.line & " bytes [" & $r.startByte & "," & $r.endByte &
    ") col " & $r.startColumn & " w " & $r.width &
    (if r.indent > 0: " indent " & $r.indent else: "") & ")"

func `==`*(a, b: DisplayPos): bool = a.row == b.row and a.column == b.column

func `$`*(d: DisplayPos): string = "(" & $d.row & "," & $d.column & ")"

func wrapSettings*(wrapColumn: int; tabSize = 4;
                   ambiguous = awNarrow): WrapSettings =
  WrapSettings(wrapColumn: wrapColumn,
               policy: ColumnPolicy(tabSize: tabSize, ambiguous: ambiguous))

# ===========================================================================
# CELLS — the one place a cluster's width is decided
# ===========================================================================

func cellsOf*(cluster: string; atColumn: int; policy: ColumnPolicy): int =
  ## The cells `cluster` occupies when it begins at logical-line column
  ## `atColumn`.
  ##
  ## **A TAB IS THE ONLY CLUSTER WHOSE WIDTH DEPENDS ON WHERE IT SITS**, which
  ## is why this takes a column and `clusterDisplayWidth` does not. At
  ## `tabSize <= 0` a tab is not expanded at all and falls through to the width
  ## function like any other control character — see `TabsAsClusters`.
  if cluster == "\t" and policy.tabSize > 0:
    ((atColumn div policy.tabSize) + 1) * policy.tabSize - atColumn
  else:
    clusterDisplayWidth(cluster, policy.ambiguous)

func expandTabs*(text: string; policy: ColumnPolicy;
                 startColumn = 0): string =
  ## `text` as a renderer draws it: every tab replaced by the spaces that take
  ## it to the next tab stop (`cellsOf`), counted from `startColumn` — the
  ## logical-line column `text[0]` sits at, so a row cut out of the middle of
  ## a line keeps the line's tab grid. Everything else is copied unchanged,
  ## so a renderer that measures cells of the result measures the columns the
  ## editing core's motions, wrap rows and selection cells are stated in.
  ##
  ## At `tabSize <= 0` (`TabsAsClusters`) a tab is not expanded and the text
  ## is returned as it is. A text with no tab is returned without a copy.
  if cellsOf("\t", 0, policy) <= 0:
    return text   # `TabsAsClusters`: a tab is not expanded
  var hasTab = false
  for ch in text:
    if ch == '\t':
      hasTab = true
      break
  if not hasTab:
    return text
  result = newStringOfCap(text.len + 8)
  var col = startColumn
  for c in graphemeClusters(text):
    let w = cellsOf(c.text, col, policy)
    if c.text == "\t":
      for _ in 0 ..< w: result.add ' '
    else:
      result.add c.text
    col += w

var bytesMeasured* = 0
  ## Every byte the module has segmented into clusters, ever: what the suite
  ## bounds to show that an edit of a long line re-measures the pieces it
  ## touched and not the line.

proc measureInto(text: string; startColumn: int; policy: ColumnPolicy;
                 clusters: var seq[ClusterCell]): tuple[width: int; hasTab: bool] =
  ## Segment `text`, which starts at logical-line column `startColumn`, and
  ## append its clusters with columns counted from `startColumn`.
  {.cast(noSideEffect).}:
    bytesMeasured += text.len
  var col = startColumn
  for c in graphemeClusters(text):
    let w = cellsOf(c.text, col, policy)
    clusters.add ClusterCell(startByte: c.start, stopByte: c.stop,
                             cells: w, column: col - startColumn,
                             blank: c.text == " " or c.text == "\t")
    if c.text == "\t": result.hasTab = true
    col += w
  result.width = col - startColumn

proc lineMetrics*(line: string; policy: ColumnPolicy): LineMetrics =
  ## Segment one logical line once and record every cluster's cells and column.
  ##
  ## This is the only segmentation in the module. `LAW-C1` at every byte of a
  ## 67 KB corpus document would otherwise re-segment a line per position, and
  ## the JS lane is where that shows up first.
  result.byteLen = line.len
  result.clusters = @[]
  result.width = measureInto(line, 0, policy, result.clusters).width

const
  PieceBytes* = 2048
    ## About how many bytes of a long line one piece holds (`LinePiece`): an
    ## edit re-measures one or two of them, ~0.1 ms natively.
  PiecedLineBytes* = 2 * PieceBytes
    ## A line longer than this, in a cache that does not wrap, is kept in
    ## pieces.

proc piecesOf(text: string; startColumn: int;
              policy: ColumnPolicy): seq[PieceRef] =
  ## `text` — a line, or a stretch of one between two cuts — measured in
  ## pieces of about `PieceBytes`, each ending at a cut. The text starts at
  ## logical-line column `startColumn`, which a tab's width depends on.
  var a = 0
  var col = startColumn
  while a < text.len:
    let b = if text.len - a <= PieceBytes + PieceBytes div 2: text.len
            else: cutAtOrAfter(text, 0, text.len, a + PieceBytes)
    let p = PieceRef(byteLen: b - a)
    (p.width, p.hasTab) = measureInto(text[a ..< b], col, policy, p.clusters)
    result.add p
    col += p.width
    a = b

func continuationIndentOf*(m: LineMetrics; wrapColumn: int;
                           wrapIndent: WrapIndent; tabStop: int): int =
  ## The cells a continuation row of the line `m` measures is indented by.
  ##
  ## The base is the column the line's text starts at (its leading blank
  ## clusters); `wiIndent` and `wiDeepIndent` add one and two tab stops. VS
  ## Code's guard is kept: when the indent would leave a row no room for a
  ## full-width character (two cells), continuation rows are not indented at
  ## all, rather than wrapping one cell at a time.
  if wrapIndent == wiNone or wrapColumn <= 0: return 0
  var base = m.width
  for cl in m.clusters:
    if not cl.blank:
      base = cl.column
      break
  let step = max(0, tabStop)
  result = case wrapIndent
    of wiNone: 0
    of wiSame: base
    of wiIndent: base + step
    of wiDeepIndent: base + 2 * step
  if result + 2 > wrapColumn: result = 0

func wrapLine*(m: LineMetrics; line, wrapColumn: int;
               breakAtWords = false; indent = 0): seq[DisplayRow] =
  ## One logical line's display rows, greedily.
  ##
  ## **A CLUSTER IS NEVER SPLIT**, which is the whole reason this is written
  ## over `LineMetrics` and not over bytes or cells. A cluster WIDER than the
  ## wrap column occupies a row of its own and overflows it — the alternative is
  ## to split it, and half a CJK ideograph is the defect the corpus exists to
  ## catch. `isonim-tui`'s `wrapLineToRows` reaches the same answer through an
  ## explicit branch; the two are compared row by row in `DIFF-2`.
  ##
  ## With `breakAtWords` a row that would overflow ends after the last blank
  ## it holds (the blank stays on the row it ends, as VS Code keeps it), and
  ## only a row with no blank past its first cluster breaks mid-word.
  ##
  ## `indent` (`continuationIndentOf`) is the cells every row after the first
  ## starts with: such a row holds `wrapColumn - indent` cells of text.
  result = @[]
  var startByte = 0
  var startColumn = 0
  var cells = 0
  var startIndex = 0
  var rowIndent = 0
  if wrapColumn > 0:
    var i = 0
    while i < m.clusters.len:
      let c = m.clusters[i]
      if cells > 0 and cells + c.cells > wrapColumn - rowIndent:
        var cut = i
        if breakAtWords and not c.blank:
          var j = i - 1
          while j > startIndex and not m.clusters[j].blank:
            dec j
          if m.clusters[j].blank and j + 1 < i:
            cut = j + 1
        let cc = m.clusters[cut]
        result.add DisplayRow(line: line, startByte: startByte,
                              endByte: cc.startByte, startColumn: startColumn,
                              width: rowIndent + cc.column - startColumn,
                              indent: rowIndent)
        startByte = cc.startByte
        startColumn = cc.column
        startIndex = cut
        cells = 0
        rowIndent = max(0, indent)
        i = cut
        continue
      cells += c.cells
      inc i
  else:
    cells = m.width
  # The tail row, and the ONLY row of a line that does not wrap. An empty line
  # produces exactly one row of width 0 — a document of N lines has at least N
  # rows, which is `LAW-C4`'s partition holding at its degenerate end.
  result.add DisplayRow(line: line, startByte: startByte, endByte: m.byteLen,
                        startColumn: startColumn,
                        width: (if wrapColumn > 0:
                                  rowIndent + m.width - startColumn
                                else: cells),
                        indent: rowIndent)

func wrapLineWith*(m: LineMetrics; line: int; settings: WrapSettings): seq[DisplayRow] =
  ## `wrapLine` at `settings`: its wrap column, word breaking and
  ## continuation indent.
  wrapLine(m, line, settings.wrapColumn, settings.breakAtWords,
           continuationIndentOf(m, settings.wrapColumn, settings.wrapIndent,
                                cellsOf("\t", 0, settings.policy)))

# ===========================================================================
# THE CACHE
# ===========================================================================

proc documentLines*(doc: string): seq[string] =
  ## `'\n'`-delimited, the same convention `TextStore` uses: `lineCount` is
  ## `newlineCount + 1` and a trailing newline means a final empty line. Spelled
  ## here rather than imported from `strutils.splitLines`, which also splits on
  ## a lone CR and would give this module a different line count from the store
  ## it must agree with (PLAT-24's `unrepresentable.tsv`, row 1).
  result = @[]
  var start = 0
  for i, ch in doc:
    if ch == '\n':
      result.add doc[start ..< i]
      start = i + 1
  result.add doc[start .. ^1]

proc piecedEntry(pieces: sink seq[PieceRef]; line: int;
                 settings: WrapSettings): EntryRef =
  ## A line held in `pieces`, with its prefix sums and its one row.
  result = EntryRef(pieces: pieces)
  let n = result.pieces.len
  result.pieceByte = newSeq[int](n + 1)
  result.pieceColumn = newSeq[int](n + 1)
  result.pieceCluster = newSeq[int](n + 1)
  for k in 0 ..< n:
    let p = result.pieces[k]
    result.pieceByte[k + 1] = result.pieceByte[k] + p.byteLen
    result.pieceColumn[k + 1] = result.pieceColumn[k] + p.width
    result.pieceCluster[k + 1] = result.pieceCluster[k] + p.clusters.len
  result.metrics = LineMetrics(byteLen: result.pieceByte[n],
                               width: result.pieceColumn[n], clusters: @[])
  result.rows = wrapLineWith(result.metrics, line, settings)

func flatMetricsOf(e: LineEntry): LineMetrics =
  ## The line's metrics whole: its own, or its pieces' joined.
  if e.pieces.len == 0: return e.metrics
  result.byteLen = e.metrics.byteLen
  result.width = e.metrics.width
  result.clusters = newSeqOfCap[ClusterCell](e.pieceCluster[^1])
  for k, p in e.pieces:
    for cl in p.clusters:
      result.clusters.add ClusterCell(
        startByte: cl.startByte + e.pieceByte[k],
        stopByte: cl.stopByte + e.pieceByte[k], cells: cl.cells,
        column: cl.column + e.pieceColumn[k], blank: cl.blank)

const ChunkLines* = 256
  ## Lines per chunk of a `WrapCache`. A splice re-chunks the touched chunks
  ## and rebuilds one prefix entry per chunk, so the cost of a keystroke is
  ## about `ChunkLines + lineCount / ChunkLines` entries.

func newChunk(lines: sink seq[EntryRef]): Chunk =
  result = Chunk(lines: lines)
  result.rowOff = newSeq[int](result.lines.len + 1)
  result.byteOff = newSeq[int](result.lines.len + 1)
  for j in 0 ..< result.lines.len:
    result.rowOff[j + 1] = result.rowOff[j] + result.lines[j].rows.len
    result.byteOff[j + 1] = result.byteOff[j] +
                            result.lines[j].metrics.byteLen + 1

func chunked(lines: openArray[EntryRef]): seq[Chunk] =
  var i = 0
  while i < lines.len:
    let j = min(lines.len, i + ChunkLines)
    result.add newChunk(@(lines[i ..< j]))
    i = j

proc installChunks(c: var WrapCache; chunks: sink seq[Chunk]) =
  ## The chunks, and the prefix sums over them: one entry per chunk.
  c.chunks = chunks
  c.chunkLine = newSeq[int](c.chunks.len + 1)
  c.chunkRow = newSeq[int](c.chunks.len + 1)
  c.chunkByte = newSeq[int](c.chunks.len + 1)
  for k in 0 ..< c.chunks.len:
    let ch = c.chunks[k]
    c.chunkLine[k + 1] = c.chunkLine[k] + ch.lines.len
    c.chunkRow[k + 1] = c.chunkRow[k] + ch.rowOff[^1]
    c.chunkByte[k + 1] = c.chunkByte[k] + ch.byteOff[^1]
  c.lineCount = c.chunkLine[^1]

func chunkOfLine(c: WrapCache; line: int): int {.inline.} =
  c.chunkLine.upperBound(line) - 1

var linesMeasured* = 0
  ## Every line whose cluster metrics the wrap cache has computed, ever
  ## (PLAT-94 deliverable 3): opening a file and showing a screen of it
  ## should measure that screen's lines, not the file's.

proc measuredLine(ch: Chunk; j: int): EntryRef =
  ## Line `j` of a pending chunk, measured from the chunk's document: whole,
  ## or in pieces when it is long (`PiecedLineBytes`).
  let a = ch.srcByte + ch.byteOff[j]
  let n = ch.lines[j].metrics.byteLen
  let text = ch.src.sliceText(a, a + n)
  if n > PiecedLineBytes:
    result = piecedEntry(piecesOf(text, 0, ch.settings.policy), 0, ch.settings)
  else:
    result = EntryRef(metrics: lineMetrics(text, ch.settings.policy))
    result.rows = wrapLineWith(result.metrics, 0, ch.settings)
  if result.rows.len != 1 or result.metrics.byteLen != n:
    raise newException(WrapError,
      "wrap cache: a pending chunk's line measured " & $result.rows.len &
      " row(s) and " & $result.metrics.byteLen & " bytes; it was built as " &
      "one row of " & $n & ". Only an unwrapped cache is lazy.")
  {.cast(noSideEffect).}:
    linesMeasured += 1

proc fillChunk(ch: Chunk) =
  ## Measure a pending chunk's lines from its document (see `Chunk`).
  if not ch.pending: return
  for j in 0 ..< ch.lines.len:
    let e = measuredLine(ch, j)
    ch.lines[j].metrics = e.metrics
    ch.lines[j].rows = e.rows
    ch.lines[j].pieces = e.pieces
    ch.lines[j].pieceByte = e.pieceByte
    ch.lines[j].pieceColumn = e.pieceColumn
    ch.lines[j].pieceCluster = e.pieceCluster
  ch.pending = false
  ch.src = nil

proc carriedLines(ch: Chunk; j0, j1: int): seq[EntryRef] =
  ## Lines `j0 ..< j1` of `ch`, for a splice that carries them into a new
  ## chunk. A pending chunk's are measured for the new cache and the chunk
  ## is left as it was, so the lines the splice replaces — a one-megabyte
  ## line on the first keystroke after opening it — are not measured first.
  for j in j0 ..< j1:
    result.add(if ch.pending: measuredLine(ch, j) else: ch.lines[j])

func entryRefAt(c: WrapCache; line: int): EntryRef =
  let k = c.chunkOfLine(line)
  {.cast(noSideEffect).}:
    fillChunk(c.chunks[k])
  c.chunks[k].lines[line - c.chunkLine[k]]

template entryAt(c: WrapCache; line: int): untyped =
  ## The line's entry, in place (a location, not a copy); a pending chunk
  ## is measured first.
  entryRefAt(c, line)[]

func rowBaseAt(c: WrapCache; line: int): int =
  ## The first global row of `line`; `rowBaseAt(lineCount)` is the row count.
  if line >= c.lineCount: return c.chunkRow[^1]
  let k = c.chunkOfLine(line)
  c.chunkRow[k] + c.chunks[k].rowOff[line - c.chunkLine[k]]

func lineStartAt(c: WrapCache; line: int): int =
  ## The document offset `line` begins at.
  let k = c.chunkOfLine(line)
  c.chunkByte[k] + c.chunks[k].byteOff[line - c.chunkLine[k]]

func lineByteLenAt(c: WrapCache; line: int): int =
  ## The line's byte length, without measuring a pending chunk.
  let k = c.chunkOfLine(line)
  c.chunks[k].lines[line - c.chunkLine[k]].metrics.byteLen

func lineOfGlobalRow(c: WrapCache; row: int): int =
  let k = c.chunkRow.upperBound(row) - 1
  c.chunkLine[k] + c.chunks[k].rowOff.upperBound(row - c.chunkRow[k]) - 1

func lineAtOffset(c: WrapCache; offset: int): int =
  ## The line holding document offset `offset` (the last line whose start is
  ## at or before it).
  var k = c.chunkByte.upperBound(offset) - 1
  if k >= c.chunks.len: k = c.chunks.len - 1
  c.chunkLine[k] + c.chunks[k].byteOff.upperBound(offset - c.chunkByte[k]) - 1



func lineStartOffsetsOf*(doc: string): seq[int] =
  ## The DOCUMENT offset each logical line begins at, derived from
  ## `documentLines` so the line set is this module's rather than a second
  ## `split` with a different idea of what a line terminator is.
  ##
  ## The same accumulation `rebuildBase` performs over the metrics
  ## (`byteLen + 1` per line, the terminating newline included); exported
  ## because PLAT-28's `inlay.nim` has to place a decoration's DOCUMENT offset
  ## onto a line before it has a cache to ask.
  let ls = documentLines(doc)
  result = newSeq[int](ls.len)
  var off = 0
  for i in 0 ..< ls.len:
    result[i] = off
    off += ls[i].len + 1

proc wrapCacheOfMetrics*(doc: string; settings: WrapSettings;
                         metrics: seq[LineMetrics]): WrapCache =
  ## **THE PROJECTION, FROM METRICS SOMEBODY ELSE COMPUTED.** PLAT-28's seam,
  ## and it is one seam rather than a decoration parameter threaded through
  ## this module.
  ##
  ## Editor-ViewModel.md §8.3 claims an inline value is *"ordinary line
  ## content"* — it occupies columns, the wrap point moves, and the text after
  ## it reflows. If that claim is right then wrapping needs no knowledge of
  ## widgets at all: a widget is a cluster of zero bytes and W cells, and
  ## everything below this line — `wrapLine`, `toDisplay`, `toLogical`,
  ## `gutterFacts`, the twelve display motions — works on it unchanged.
  ##
  ## So this module gains a CONSTRUCTOR and not a feature, `viewmodel/editor/
  ## inlay.nim` supplies the metrics with the widgets already in them, and
  ## nothing here imports a decoration. **That is the architecture's claim
  ## arriving as a diff of about fifteen lines**, which is the measurement
  ## PLAT-28 exists to take.
  ##
  ## The metrics' byte lengths are CHECKED against the document rather than
  ## assumed, and a mismatch RAISES (§36a): `lineStart` is derived from
  ## `byteLen + 1` per line, so a metrics list that disagrees with the document
  ## would move every slice in the module by a plausible amount.
  let ls = documentLines(doc)
  if metrics.len != ls.len:
    raise newException(WrapError,
      "wrapCacheOfMetrics: " & $metrics.len & " line metrics for a document " &
      "of " & $ls.len & " line(s). Not repaired: the row index and the line " &
      "start offsets are both derived from this list.")
  for i in 0 ..< ls.len:
    if metrics[i].byteLen != ls[i].len:
      raise newException(WrapError,
        "wrapCacheOfMetrics: line " & $i & "'s metrics claim " &
        $metrics[i].byteLen & " bytes and the document has " & $ls[i].len &
        ". A widget adds CELLS and never BYTES; a metrics list whose byte " &
        "length moved is measuring a different document.")
  result.settings = settings
  result.docLen = doc.len
  var lines = newSeq[EntryRef](metrics.len)
  for i in 0 ..< metrics.len:
    lines[i] = EntryRef(metrics: metrics[i])
    lines[i].rows = wrapLineWith(lines[i].metrics, i, settings)
    for cl in lines[i].metrics.clusters:
      if cl.startByte == cl.stopByte and cl.cells > 0:
        result.hasWidgets = true
  result.installChunks(chunked(lines))

var linesRewrapped* = 0

  ## How many logical lines the last wrap cache built or moved recomputed:
  ## every line for `initWrapCache`, the lines the change touched for
  ## `updateWrapCache`.

proc initWrapCache*(doc: string; settings: WrapSettings): WrapCache =
  ## The full computation, with no decorations. `LAW-C6`'s oracle is this
  ## function; the incremental path below is the thing under test.
  ##
  ## It is the undecorated ARM of `wrapCacheOfMetrics` rather than a second
  ## copy of the loop — §30, and it is also `LAW-C7`'s negative control: *"with
  ## the widget removed and nothing else changed"* has to be the same code path
  ## or the two arms differ in more than the widget.
  var ms: seq[LineMetrics] = @[]
  for line in documentLines(doc):
    ms.add lineMetrics(line, settings.policy)
  linesRewrapped = ms.len
  linesMeasured += ms.len
  wrapCacheOfMetrics(doc, settings, ms)

when true:
  proc initWrapCacheLazy*(text: SharedText; settings: WrapSettings): WrapCache =
    ## `initWrapCache` for an UNWRAPPED view, measuring no line: each line is
    ## one row, so the row and byte prefix sums need only the lines' lengths,
    ## and a chunk's cluster metrics wait until a line of it is asked about
    ## (`fillChunk`). Opening a 1,000,000-line file measured every line.
    if settings.wrapColumn > 0:
      return initWrapCache(text.text, settings)
    let doc = text.text
    result.settings = settings
    result.docLen = doc.len
    var chunks: seq[Chunk] = @[]
    var start = 0
    var lens: seq[int] = @[]
    var chunkStart = 0
    proc flush(chunks: var seq[Chunk]; lens: var seq[int]; chunkStart: int) =
      var ch = Chunk(pending: true, src: text, srcByte: chunkStart,
                     settings: settings)
      ch.lines = newSeq[EntryRef](lens.len)
      ch.rowOff = newSeq[int](lens.len + 1)
      ch.byteOff = newSeq[int](lens.len + 1)
      for j, n in lens:
        ch.lines[j] = EntryRef(metrics: LineMetrics(byteLen: n))
        ch.rowOff[j + 1] = j + 1
        ch.byteOff[j + 1] = ch.byteOff[j] + n + 1
      chunks.add ch
      lens.setLen(0)
    while true:
      let i = doc.find('\n', start)
      let stop = if i < 0: doc.len else: i
      lens.add stop - start
      if lens.len == ChunkLines:
        flush(chunks, lens, chunkStart)
        chunkStart = stop + 1
      if i < 0: break
      start = i + 1
    if lens.len > 0 or chunks.len == 0:
      flush(chunks, lens, chunkStart)
    linesRewrapped = 0
    result.installChunks(chunks)

proc rewrap*(c: WrapCache; wrapColumn: int): WrapCache =
  ## The same document at a DIFFERENT wrap column, reusing the cluster metrics.
  ##
  ## **This is PLAT-34's shape in one function**: two front-ends, one document,
  ## two widths. It is here rather than in the suite because it is the operation
  ## the decision at the top of this file makes cheap, and a decision whose
  ## benefit has no call site is a decision nobody can price.
  result = c
  result.settings.wrapColumn = wrapColumn
  var lines = newSeq[EntryRef](c.lineCount)
  for i in 0 ..< c.lineCount:
    let e = c.entryRefAt(i)
    if e.pieces.len > 0 and wrapColumn <= 0:
      # Still unwrapped: the pieces are the line's at any width.
      lines[i] = piecedEntry(e.pieces, i, result.settings)
    else:
      lines[i] = EntryRef(metrics: flatMetricsOf(e[]))
      lines[i].rows = wrapLineWith(lines[i].metrics, i, result.settings)
  result.installChunks(chunked(lines))

func settings*(c: WrapCache): WrapSettings = c.settings
func lineCount*(c: WrapCache): int = c.lineCount
func rowCount*(c: WrapCache): int = c.chunkRow[^1]
func firstRowOf*(c: WrapCache; line: int): int = c.rowBaseAt(line)
func rowsInLine*(c: WrapCache; line: int): int = c.entryAt(line).rows.len
func metricsOf*(c: WrapCache; line: int): LineMetrics =
  ## The line's metrics whole; a line held in pieces is joined (O(line)).
  flatMetricsOf(c.entryAt(line))
func lineStartOffset*(c: WrapCache; line: int): int = c.lineStartAt(line)

proc refuseStaleCache*(c: WrapCache; doc: string) =
  ## **A GUARD THAT RAISES, BECAUSE THE ALTERNATIVE IS A SILENT REPAIR**
  ## (Verification-Harness-Traps §36a). A cache handed a document it was not
  ## built from would otherwise answer plausibly and wrongly for as long as the
  ## two happened to have compatible shapes.
  ##
  ## Its residual is stated where it is, not where its result is quoted: a byte
  ## length is not a fingerprint, so two documents of the same length pass — and
  ## the line count the cache also holds is deliberately NOT added to the test,
  ## because a second cheap field narrows the gap without closing it and reads
  ## as though it had. Hashing every call would cost O(n) on a routine whose
  ## whole purpose is to avoid O(n). `LAW-C6` is the check that the cache
  ## CONTENT is right; this one is the check that the caller did not hand it the
  ## wrong book.
  if doc.len != c.docLen:
    raise newException(WrapError,
      "wrap cache: built from a document of " & $c.docLen &
      " bytes, asked about one of " & $doc.len &
      ". A projection is per renderer AND per document version; invalidate it " &
      "with the change set (`updateWrapCache`) rather than reusing it.")

func rowAt*(c: WrapCache; row: int): DisplayRow =
  ## The global row. Raises by name rather than clamping: every caller here
  ## derives the index from the cache itself, so an out-of-range value is a
  ## bookkeeping defect and a clamp would hide it (§36a).
  if row < 0 or row >= c.rowCount:
    raise newException(WrapError,
      "wrap cache: display row " & $row & " outside a document of " &
      $c.rowCount & " row(s)")
  let line = c.lineOfGlobalRow(row)
  result = c.entryAt(line).rows[row - c.rowBaseAt(line)]
  # The line is the one the row is stored under: `updateWrapCache` carries
  # the rows of the lines below an edit without re-stamping them.
  result.line = line

func lineOfRow*(c: WrapCache; row: int): int =
  if row < 0 or row >= c.rowCount:
    raise newException(WrapError,
      "wrap cache: display row " & $row & " outside a document of " &
      $c.rowCount & " row(s)")
  c.lineOfGlobalRow(row)

func gutterFacts*(c: WrapCache; row: int): GutterFacts =
  ## §9's gutter deliverable. The model says which logical line a row belongs
  ## to, which row of that line it is, and how many there are; **it does not say
  ## which row carries the number**, because that is a rendering policy and a
  ## model that took a view would make the TUI's `softWrap = false` a constraint
  ## again instead of a choice.
  let line = c.lineOfRow(row)
  let idx = row - c.rowBaseAt(line)
  GutterFacts(line: line, rowInLine: idx, rowsInLine: c.rowsInLine(line),
              isContinuation: idx > 0)

proc rowText*(c: WrapCache; doc: string; row: int): string =
  ## The bytes a renderer paints for `row`. `LAW-C4` concatenates these.
  ##
  ## Sliced out of the document through the cache's own line index rather than
  ## by splitting the document again: `LAW-C4` asks for every row of a 67 KB
  ## corpus document and an O(n) split per row would make the law a benchmark.
  c.refuseStaleCache(doc)
  let r = c.rowAt(row)
  let base = c.lineStartAt(r.line)
  doc[base + r.startByte ..< base + r.endByte]

# ===========================================================================
# INVALIDATION BY CHANGE SET — §9's second deliverable, and `LAW-C6`
# ===========================================================================

proc lineOfOffset(doc: string; offset: int): int =
  var n = 0
  let lim = min(offset, doc.len)
  for i in 0 ..< lim:
    if doc[i] == '\n': inc n
  n


when defined(js):
  proc shared[T](x: T): T {.importjs: "#".}
    ## `x` itself. On the JS backend binding a seq or an object holding seqs
    ## copies it deeply, and a splice that carries a line's metrics over
    ## "byte for byte" did exactly that for every line of the document on
    ## every keystroke (`nimCopy`, 70% of a key's time on a 1,000-line file,
    ## measured 2026-11-12 in node with `--cpu-prof`). The carried values are
    ## never written after the cache that holds them is built, so sharing
    ## them is the value semantics the copy was paying for.
else:
  template shared[T](x: T): T = x

template lenOf(s: string): int = s.len
template byteOf(s: string; i: int): char = s[i]
template sliceOf(s: string; a, b: int): string = s[a ..< b]
template lenOf(r: Rope): int = rope.len(r)
template byteOf(r: Rope; i: int): char = char(rope.byteAt(r, i))
template sliceOf(r: Rope; a, b: int): string = rope.sliceBytes(r, a, b)

func cutByte(r: Rope; i: int): char =
  ## A rope as a `word_classifier` line source, for the cut tests below.
  {.cast(noSideEffect).}:
    result = char(rope.byteAt(r, i))

func pieceHolding(e: LineEntry; byteInLine: int): int =
  ## The index of the piece of the line `e` (in pieces) that holds byte
  ## `byteInLine`; the line's end, which no piece holds, belongs to the last
  ## piece, which an edit there extends. A byte outside the line RAISES: as
  ## everywhere in this module, no clamp repairs a coordinate
  ## (`test_editor_wrap_laws`, "NO CLAMP REPAIRS A COORDINATE").
  let count = e.pieces.len
  if count == 0 or byteInLine < 0 or byteInLine > e.pieceByte[count]:
    raise newException(WrapError,
      "wrap: byte " & $byteInLine & " outside a line of " &
      $(if count == 0: 0 else: e.pieceByte[count]) & " byte(s) in " &
      $count & " piece(s)")
  if byteInLine == e.pieceByte[count]: count - 1
  else: e.pieceByte.upperBound(byteInLine) - 1

proc splicedPieces[T](old: LineEntry; newDoc: T; s, n, ea, eb, delta: int;
                      policy: ColumnPolicy): seq[PieceRef] =
  ## The pieces of a long line after an edit of its bytes `ea ..< eb` (old
  ## offsets in the line) that moved what follows by `delta`: the line now
  ## holds `newDoc[s ..< s + n]`.
  ##
  ## The pieces the edit touched are re-measured between two piece edges
  ## that are still cuts of the new line, at least a few bytes clear of the
  ## edit so the code points beside each edge are the old ones. The pieces
  ## before are kept as they are. The pieces after are kept and move by the
  ## re-measured stretch's change of width — except that a tab's width
  ## depends on its column, so after a move that is not a whole number of
  ## tab stops the first piece holding a tab is re-measured too; past its
  ## first tab the columns are back on the old grid, and the rest are kept.
  const Clear = 8
  let count = old.pieces.len
  let last = s + n
  var k0 = old.pieceHolding(ea)
  while k0 > 0 and (old.pieceByte[k0] + Clear > ea or
                    not isClusterCut(newDoc, s, last, s + old.pieceByte[k0])):
    dec k0
  var k1 = old.pieceHolding(eb)
  while k1 < count - 1 and
        (old.pieceByte[k1 + 1] < eb + Clear or
         not isClusterCut(newDoc, s, last, s + old.pieceByte[k1 + 1] + delta)):
    inc k1
  result = old.pieces[0 ..< k0]
  var col = old.pieceColumn[k0]
  for p in piecesOf(sliceOf(newDoc, s + old.pieceByte[k0],
                            s + old.pieceByte[k1 + 1] + delta), col, policy):
    result.add p
    col += p.width
  let tabStop = cellsOf("\t", 0, policy)
    ## A tab's cells at column 0: the tab size when tabs are expanded, and
    ## then — only then — a tab's width depends on where it starts.
  for k in k1 + 1 ..< count:
    let p = old.pieces[k]
    let shift = col - old.pieceColumn[k]
    if p.hasTab and tabStop > 0 and shift mod tabStop != 0:
      for q in piecesOf(sliceOf(newDoc, s + old.pieceByte[k] + delta,
                                s + old.pieceByte[k + 1] + delta), col, policy):
        result.add q
        col += q.width
    else:
      result.add p
      col += p.width

proc updateWrapCacheOver[T](c: WrapCache; oldLen: int; cs: ChangeSet;
                            newDoc: T): WrapCache =
  ## `updateWrapCache`'s splice over any byte source: a string, or the new
  ## document's rope (PLAT-94), from which it reads only the edit's lines.
  let newLen = lenOf(newDoc)
  if oldLen != c.docLen:
    raise newException(WrapError,
      "wrap cache: built from a document of " & $c.docLen &
      " bytes, asked about one of " & $oldLen &
      ". A projection is per renderer AND per document version; invalidate it " &
      "with the change set (`updateWrapCache`) rather than reusing it.")
  if c.hasWidgets:
    # §36a AGAIN, AND THIS ONE IS A DROP RATHER THAN A CLAMP. A touched line's
    # metrics are recomputed FROM ITS TEXT below, and a widget is not in the
    # text — so splicing a decorated cache would quietly un-decorate exactly
    # the lines the user is editing, which is the one place a missing inline
    # value looks most like "there is nothing in scope here".
    raise newException(WrapError,
      "updateWrapCache: this cache carries inline widgets and the splice " &
      "recomputes a touched line's metrics from its text, which has no " &
      "widgets in it. Use `inlay.updateInlayCache`, which maps the decoration " &
      "set through the change set first and then re-projects.")
  if cs.length != oldLen:
    raise newException(WrapError,
      "wrap cache: the change set is over a document of " & $cs.length &
      " bytes and the cache over one of " & $oldLen)
  if cs.newLength != newLen:
    raise newException(WrapError,
      "wrap cache: the change set produces " & $cs.newLength &
      " bytes and the new document has " & $newLen)

  var loA = -1
  var hiA = -1
  var loB = -1
  var hiB = -1
  for ch in cs.changedRanges():
    if loA < 0 or ch.fromA < loA: loA = ch.fromA
    if hiA < 0 or ch.toA > hiA: hiA = ch.toA
    if loB < 0 or ch.fromB < loB: loB = ch.fromB
    if hiB < 0 or ch.toB > hiB: hiB = ch.toB
  if loA < 0:
    # The identity. Nothing moved, and re-wrapping would be the cost this
    # function exists to avoid.
    result = c
    result.docLen = newLen
    return

  # The touched lines, found through the cache's own line starts rather than
  # by splitting the document: the line holding `loA` starts at the same
  # offset in both documents, and the new document's lines from there run
  # to the line holding `hiB`. Only the changed span is read for newlines:
  # before it the first line's bytes are the old line's, after it the last
  # line's are, and a line holds no newline — so on a one-megabyte line a
  # keystroke reads the byte it typed, not the line.
  let firstLine = max(0, c.lineAtOffset(loA))
  let lastOldLine = max(0, c.lineAtOffset(hiA))
  let firstStart = c.lineStartAt(firstLine)
  let delta = newLen - oldLen
  let i = c.lineStartAt(lastOldLine) + c.lineByteLenAt(lastOldLine) + delta
  var spans: seq[tuple[a, b: int]] = @[]
  var lineBegin = firstStart
  for k in max(firstStart, loB) ..< min(hiB, i):
    if byteOf(newDoc, k) == '\n':
      spans.add (lineBegin, k)
      lineBegin = k + 1
  spans.add (lineBegin, i)
  let lastNewLine = firstLine + spans.len - 1
  # The line after the touched ones is the old line after `lastOldLine`,
  # moved by the length change; a splice that disagreed would leave the cache
  # describing other lines than the document's, so it RAISES rather than
  # carrying on (the same rule as the line count below).
  if lastOldLine + 1 < c.lineCount and
     c.lineStartAt(lastOldLine + 1) + delta != i + 1:
    raise newException(WrapError,
      "wrap cache: the line after the edit starts at " & $(i + 1) &
      " and the carried line at " & $(c.lineStartAt(lastOldLine + 1) + delta))
  if i > newLen or (i < newLen and byteOf(newDoc, i) != '\n'):
    raise newException(WrapError,
      "wrap cache: the edit's last line ends at byte " & $i &
      " of a document of " & $newLen & ", and not at a newline")

  result.settings = c.settings
  result.docLen = newLen
  # Above and below the edit: carried over, the rows unchanged — a row's
  # line is the index it is stored at (`rowAt` stamps it), so lines that
  # move need no re-stamping. The chunks the edit touched are rebuilt from
  # their untouched lines and the recomputed ones; every other chunk is
  # shared.
  let ca = c.chunkOfLine(firstLine)
  let cb = c.chunkOfLine(lastOldLine)
  var lines: seq[EntryRef] = @[]
  let chA = c.chunks[ca]
  for e in carriedLines(chA, 0, firstLine - c.chunkLine[ca]):
    lines.add e
  for k in 0 ..< spans.len:
    let (a, b) = spans[k]
    let line = firstLine + k
    if c.settings.wrapColumn <= 0 and b - a > PiecedLineBytes:
      # A long line of a view that does not wrap: in pieces. An edit inside
      # one line that was already in pieces re-measures the pieces it
      # touched (`splicedPieces`); otherwise the line is measured whole.
      let old = if spans.len == 1 and firstLine == lastOldLine and
                   not chA.pending:
                  chA.lines[firstLine - c.chunkLine[ca]]
                else: nil
      let pieces =
        if not old.isNil and old.pieces.len > 0:
          splicedPieces(old[], newDoc, a, b - a, loA - firstStart,
                        hiA - firstStart, delta, c.settings.policy)
        else:
          piecesOf(sliceOf(newDoc, a, b), 0, c.settings.policy)
      lines.add piecedEntry(pieces, line, c.settings)
    else:
      let e = EntryRef(metrics: lineMetrics(sliceOf(newDoc, a, b),
                                            c.settings.policy))
      e.rows = wrapLineWith(e.metrics, line, c.settings)
      lines.add e
  let chB = c.chunks[cb]
  for e in carriedLines(chB, lastOldLine - c.chunkLine[cb] + 1, chB.lines.len):
    lines.add e
  linesRewrapped = spans.len
  linesMeasured += spans.len
  var chunks = newSeqOfCap[Chunk](c.chunks.len + 2)
  for k in 0 ..< ca: chunks.add c.chunks[k]
  for ch in chunked(lines): chunks.add ch
  for k in cb + 1 ..< c.chunks.len: chunks.add c.chunks[k]
  result.installChunks(chunks)
  if lastOldLine + 1 >= c.lineCount and i != newLen:
    # Unreachable by construction, and it RAISES rather than truncating: a
    # cache that quietly held a different number of lines from its document
    # would answer every question plausibly and every one of them wrongly.
    raise newException(WrapError,
      "wrap cache: the splice produced " & $result.lineCount &
      " lines and ended at byte " & $i & " of a document of " & $newLen)
  if result.lineCount != c.lineCount + (lastNewLine - lastOldLine):
    raise newException(WrapError,
      "wrap cache: the splice produced " & $result.lineCount &
      " lines from " & $c.lineCount & ", replacing lines " & $firstLine &
      ".." & $lastOldLine & " with " & $spans.len)


proc updateWrapCache*(c: WrapCache; oldDoc: string; cs: ChangeSet;
                      newDoc: string): WrapCache =
  ## The cache, moved onto `newDoc`, recomputing **only the logical lines the
  ## change touched**.
  ##
  ## Lines above the first touched line keep their rows unchanged; lines below
  ## the last touched line keep their rows unchanged and move by whatever the
  ## line count changed by. Rows carry LINE-RELATIVE byte offsets precisely so
  ## that "unchanged" is literal rather than "unchanged after renumbering".
  ##
  ## `LAW-C6`'s published killer is *"skip invalidation for a region above the
  ## edit"*, and the region above an edit that is nonetheless invalidated by
  ## this function is **the part of the edit's own first line that precedes
  ## it**: an insert in the middle of a line re-wraps that line from its start,
  ## because a cluster added at column 40 moves every row boundary after it and
  ## a tab added anywhere moves the columns of everything after it on the line.
  ## The arm starts the recomputed span one line lower and that line keeps its
  ## stale rows.
  c.refuseStaleCache(oldDoc)
  updateWrapCacheOver(c, oldDoc.len, cs, newDoc)

proc updateWrapCache*(c: WrapCache; oldLen: int; cs: ChangeSet;
                      newDoc: Rope): WrapCache =
  ## The same splice, reading the new document's touched lines from its rope.
  updateWrapCacheOver(c, oldLen, cs, newDoc)

# ===========================================================================
# THE TWO MAPPINGS
# ===========================================================================

func clusterIndexAtOrBefore(m: LineMetrics; byteInLine: int): int =
  ## The index of the cluster containing `byteInLine`, or `-1` when the offset
  ## is the line's end (or the line is empty).
  if m.clusters.len == 0: return -1
  if byteInLine >= m.byteLen: return -1
  var lo = 0
  var hi = m.clusters.len - 1
  var best = 0
  while lo <= hi:
    let mid = (lo + hi) div 2
    if m.clusters[mid].startByte <= byteInLine:
      best = mid
      lo = mid + 1
    else:
      hi = mid - 1
  best

func clusterIndexIn(cl: openArray[ClusterCell]; byteInLine: int): int =
  ## The index of the cluster of `cl` (ordered, contiguous) holding
  ## `byteInLine`, which is inside them.
  var lo = 0
  var hi = cl.len - 1
  while lo < hi:
    let mid = (lo + hi + 1) div 2
    if cl[mid].startByte <= byteInLine: lo = mid
    else: hi = mid - 1
  lo

func columnOfByte*(m: LineMetrics; byteInLine: int): int =
  ## The logical-line display column at `byteInLine`. A byte that is NOT a
  ## cluster boundary answers with the column of the cluster it is inside —
  ## deliverable 2's *"the answer for a position that is not a cluster
  ## boundary"*, decided here and once.
  let i = clusterIndexAtOrBefore(m, byteInLine)
  if i < 0: m.width else: m.clusters[i].column

func entryColumnOfByte(e: LineEntry; byteInLine: int): int =
  ## `columnOfByte` of the line `e`, whole or in pieces. Both callers pass a
  ## byte of the line or its end, checked; one outside a line in pieces
  ## raises (`pieceHolding`).
  if e.pieces.len == 0: return columnOfByte(e.metrics, byteInLine)
  if byteInLine == e.metrics.byteLen: return e.metrics.width
  let k = e.pieceHolding(byteInLine)
  let p = e.pieces[k]
  e.pieceColumn[k] +
    p.clusters[clusterIndexIn(p.clusters, byteInLine - e.pieceByte[k])].column

func caretFactsAt*(c: WrapCache; pos: TextPos):
    tuple[clusters, column, width: int] =
  ## What a front end reads about the caret at `pos`, from the line's
  ## metrics rather than by segmenting the line again: how many of the line's
  ## clusters start before it (its cluster column), the cells of those
  ## clusters at the cache's policy (its display column, as
  ## `selection.columnAt` counts it — a byte inside a cluster is past it),
  ## and the line's width. A bisection, in a line of any length.
  if pos.line < 0 or pos.line >= c.lineCount:
    raise newException(WrapError,
      "wrap: line " & $pos.line & " outside a document of " &
      $c.lineCount & " line(s)")
  let e = c.entryRefAt(pos.line)
  let b = pos.column
  if b < 0 or b > e.metrics.byteLen:
    raise newException(WrapError,
      "wrap: byte column " & $b & " outside line " & $pos.line &
      " of " & $e.metrics.byteLen & " byte(s)")
  result.width = e.metrics.width
  if b == e.metrics.byteLen:
    result.clusters = if e.pieces.len > 0: e.pieceCluster[^1]
                      else: e.metrics.clusters.len
    result.column = e.metrics.width
    return
  var cl: ClusterCell
  if e.pieces.len > 0:
    let k = e[].pieceHolding(b)
    let p = e.pieces[k]
    let i = clusterIndexIn(p.clusters, b - e.pieceByte[k])
    cl = p.clusters[i]
    cl.startByte += e.pieceByte[k]
    cl.column += e.pieceColumn[k]
    result.clusters = e.pieceCluster[k] + i
  else:
    let i = clusterIndexIn(e.metrics.clusters, b)
    cl = e.metrics.clusters[i]
    result.clusters = i
  if cl.startByte == b:
    result.column = cl.column
  else:
    result.clusters += 1
    result.column = cl.column + cl.cells

proc toDisplay*(c: WrapCache; pos: TextPos): DisplayPos =
  ## Logical → display. Total over every byte of every line.
  ##
  ## **A POSITION EXACTLY AT A WRAP BOUNDARY RESOLVES TO THE START OF THE
  ## FOLLOWING ROW**, never to the end of the preceding one. It has to resolve
  ## to one of the two or the map is not a function, and the start of the next
  ## row is the choice every editor makes because it is where the caret is
  ## painted. The end-of-row position of a non-final row is therefore NOT a
  ## canonical display position, and `isCanonicalDisplayPos` says so — which is
  ## what keeps `LAW-C2` a statement about a bijection rather than about a
  ## set with a duplicated member.
  if pos.line < 0 or pos.line >= c.lineCount:
    raise newException(WrapError,
      "wrap: line " & $pos.line & " outside a document of " &
      $c.lineCount & " line(s)")
  let e = c.entryRefAt(pos.line)
  if pos.column < 0 or pos.column > e.metrics.byteLen:
    raise newException(WrapError,
      "wrap: byte column " & $pos.column & " outside line " & $pos.line &
      " of " & $e.metrics.byteLen & " byte(s)")
  let col = entryColumnOfByte(e[], pos.column)
  let rs = c.entryAt(pos.line).rows
  var idx = rs.len - 1
  for k in 0 ..< rs.len:
    if col < rs[k].startColumn + rs[k].width - rs[k].indent:
      idx = k
      break
  DisplayPos(row: c.rowBaseAt(pos.line) + idx,
             column: rs[idx].indent + col - rs[idx].startColumn)

proc toLogical*(c: WrapCache; d: DisplayPos): TextPos =
  ## Display → logical, and **it always returns a cluster boundary**.
  ##
  ## The answer for a column that falls INSIDE a wide cluster is that cluster's
  ## OWN start — the caret does not jump forward over a glyph because the
  ## pointer landed on its right-hand cell. The alternative is the cluster's
  ## END, which is `LAW-C2`'s published killer and which breaks the round trip
  ## at every cluster boundary rather than only at interior cells.
  ##
  ## The map stays monotone under this rule: over the columns of `"a漢b"` it
  ## answers bytes `0, 1, 1, 4`, which is non-decreasing — that is `LAW-C3`'s
  ## clause, and it is why "snap back" rather than "snap forward" is the choice
  ## that costs nothing.
  ##
  ## A run of zero-width clusters shares a column with what follows it, so this
  ## walks past them: the boundary returned for a column is the one a caret
  ## painted at that column would be at.
  let r = c.rowAt(d.row)
  if d.column < 0 or d.column > r.width:
    raise newException(WrapError,
      "wrap: display column " & $d.column & " outside row " & $d.row &
      " of width " & $r.width)
  let e = c.entryRefAt(r.line)
  # A column inside a continuation row's indent names the row's first text
  # position, as a click in the indent does in every editor that indents.
  let target = r.startColumn + max(0, d.column - r.indent)
  if e.pieces.len > 0:
    # A line in pieces is one row (an unwrapped view): the piece whose
    # columns reach past `target`, then the cluster in it, by bisection.
    if target >= e.metrics.width: return textPos(r.line, r.endByte)
    let k = e.pieceColumn.upperBound(target) - 1
    let p = e.pieces[k]
    let rel = target - e.pieceColumn[k]
    var lo = 0
    var hi = p.clusters.len - 1
    while lo < hi:
      let mid = (lo + hi) div 2
      if p.clusters[mid].column + p.clusters[mid].cells > rel: hi = mid
      else: lo = mid + 1
    return textPos(r.line, e.pieceByte[k] + p.clusters[lo].startByte)
  let m = e.metrics
  for cl in m.clusters:
    if cl.startByte < r.startByte: continue
    if cl.startByte >= r.endByte: break
    if cl.column + cl.cells > target:
      return textPos(r.line, cl.startByte)
  textPos(r.line, r.endByte)

func isLastRowOfLine*(c: WrapCache; row: int): bool =
  let line = c.lineOfRow(row)
  row == c.rowBaseAt(line) + c.rowsInLine(line) - 1

func lastColumnOf*(c: WrapCache; row: int): int =
  ## **THE LAST COLUMN A CARET CAN OCCUPY ON `row`**, which is NOT always the
  ## row's width — and the difference is the whole of what a screen-line `$`
  ## means on a wrapped line.
  ##
  ## On the FINAL row of a logical line the end-of-text position belongs to that
  ## row, so the answer is the row's width. On a CONTINUING row the position one
  ## past the last cell is the same point as column 0 of the NEXT row (see
  ## `toDisplay`), so it is not a position of this row at all; the last position
  ## that IS one is the start of the row's last cluster.
  ##
  ## Found by running the motions rather than by reasoning about them: with `$`
  ## returning the row's width, `gj`-then-`g$` on a wrapped line reported the
  ## FOLLOWING row, and the sweep asserting *"a screen-line motion stays on its
  ## display row"* went red on nine of its twelve cells. Vim does the same
  ## thing for the same reason — `g$` lands ON the last character.
  let r = c.rowAt(row)
  if c.isLastRowOfLine(row): return r.width
  let m = flatMetricsOf(c.entryAt(r.line))
  var best = r.indent
  for cl in m.clusters:
    if cl.startByte < r.startByte: continue
    if cl.startByte >= r.endByte: break
    best = r.indent + cl.column - r.startColumn
  best

func isCanonicalDisplayPos*(c: WrapCache; d: DisplayPos): bool =
  ## Whether `d` is the display space's own representative of its point. The
  ## end-of-row column of a NON-FINAL row is the same point as column 0 of the
  ## next row and is not canonical; every other `0 <= column <= width` is.
  if d.row < 0 or d.row >= c.rowCount: return false
  let r = c.rowAt(d.row)
  if d.column < 0 or d.column > r.width: return false
  # The indent's cells are not positions of their own: they all name the
  # row's first text position, whose representative is the indent's end.
  if d.column < r.indent: return false
  if d.column < r.width: return true
  let line = c.lineOfRow(d.row)
  d.row == c.rowBaseAt(line) + c.rowsInLine(line) - 1

proc isDisplayClusterBoundary*(c: WrapCache; d: DisplayPos): bool =
  ## Whether a cluster begins exactly at `d`. `LAW-C2` is the identity only
  ## here, and the COUNT of these is asserted separately — a model that called
  ## every display column a boundary would pass the round trip and be wrong
  ## about the thing the round trip exists to check.
  let r = c.rowAt(d.row)
  if d.column < 0 or d.column > r.width: return false
  if d.column < r.indent: return false
  let p = c.toLogical(d)
  entryColumnOfByte(c.entryAt(r.line), p.column) ==
    r.startColumn + d.column - r.indent

func columnCanonical*(m: LineMetrics; byteInLine: int): int =
  ## The logical space's own representative of the point `byteInLine` sits at:
  ## the first byte offset at or after it that is a cluster boundary with a
  ## COLUMN OF ITS OWN.
  ##
  ## Derived here from the cluster table, deliberately WITHOUT calling either
  ## mapping, so that the law comparing `toLogical(toDisplay(p))` against it is
  ## two derivations rather than one function agreeing with itself
  ## (Verification-Harness-Traps §30).
  for cl in m.clusters:
    if cl.stopByte <= byteInLine: continue
    if cl.cells > 0: return cl.startByte
  m.byteLen

# ===========================================================================
# DISPLAY-LINE MOTIONS — §9's reason the model owns wrapping
# ===========================================================================

func displayGoalOf(ctx: DisplayCtx; r: SelectionRange; at: DisplayPos): int =
  ## The goal column a vertical DISPLAY motion should use: the one the range
  ## carries, or the display column its head is at now.
  ##
  ## **`goalColumn` IS A TAB-EXPANDED COLUMN, NOT A PIXEL OFFSET** — §7 calls
  ## that *"the single largest simplification monospace buys us"*, and PLAT-26
  ## already put the field on `SelectionRange`. What this milestone settles is
  ## its UNIT: **the tab-expanded column within the row the motion steps
  ## between**. For a logical motion the row is the whole logical line, which is
  ## PLAT-26's meaning; for a display motion it is the display row. At
  ## `wrapColumn <= 0` a display row IS a logical line and the two coincide
  ## exactly, which the suite asserts rather than asserting the wording.
  ##
  ## **THE RESIDUAL THIS HEADER CARRIED IS CLOSED, AND THE CLOSURE IS PLAT-30's
  ## DESIGN DECISION RATHER THAN A CHANGE TO THIS FUNCTION.** Until 2026-09-19
  ## the paragraph here read: *"a caret whose goal was set by `opMoveLineUp` and
  ## then stepped with `gj` across a WRAPPED line reads a line-relative column
  ## as a row-relative one … it is not taken here"*, and beneath it *"PLAT-28
  ## inherits a worry, not a measurement"*. Both sentences were true when they
  ## were written and both were **stale from the day PLAT-30 landed**.
  ##
  ## What closed it: the residual exists only if the two motion families carry
  ## goal columns in two units. They do not. `operations.verticalLogical` —
  ## which is what `move-line-up` / `move-line-down` are — takes its goal from
  ## `cache.toDisplay(...).column`, and `operations.displayMotion` delegates to
  ## `landingOf`, which takes its goal from THIS function. Both are a
  ## `DisplayPos.column`: cells from the left edge of the caret's DISPLAY ROW.
  ## A goal set by one family and read by the other is therefore in the unit the
  ## reader expects, at every wrap column and not only at `0`.
  ##
  ## §2.2 A's rows for `line-up` / `line-down` are marked display-dependent AND
  ## say *"logical lines"*, and that pair is only satisfiable under this
  ## reading — which is why the decision was PLAT-30's to take and is recorded
  ## in its status with the alternative it refused.
  ##
  ## **WHAT IS STILL TRUE AND IS NOT A RESIDUAL.** `SelectionRange.goalColumn`
  ## does not carry its unit in its TYPE, so the units coincide by construction
  ## rather than by construction being impossible to break. Making it
  ## unbreakable changes PLAT-26's published shape and is still not taken here.
  ## The difference between that sentence and the one it replaces is the
  ## difference between "a type could say this" and "the two families disagree",
  ## and only the second is a defect.
  ##
  ## **NO NUMBER IS CLAIMED FOR ANY OF IT** (§36b). The old paragraph was
  ## careful to say the residual was unmeasured; this one does not replace an
  ## unmeasured worry with an unmeasured reassurance. The claim above is a
  ## SOURCE fact — two call sites, one unit — and `test_editor_keymap_laws.nim`
  ## asserts it as one, by requiring both goal-producing sites to read a
  ## `DisplayPos.column`.
  if r.goalColumn.isSome: r.goalColumn.get else: at.column

when defined(js):
  func doc*(c: DisplayCtx): string {.importjs: "ctSharedFlat(#.text)".}
else:
  func doc*(c: DisplayCtx): lent string = c.text.text

proc initDisplayCtx*(doc: string; settings: WrapSettings): DisplayCtx =
  DisplayCtx(text: sharedText(doc), store: toTextStore(doc),
             cache: initWrapCache(doc, settings), settings: settings)

proc boundaries*(ctx: DisplayCtx): seq[int] =
  ## Every cluster boundary of the document (PLAT-26's), built on each call:
  ## for a law that quantifies over the table. A display motion asks
  ## `selection_ops.boundaryAtOrBeforeIn`, which answers from the bytes
  ## around one position.
  clusterBoundariesOf(ctx.doc)

proc offsetOfDisplay(ctx: DisplayCtx; d: DisplayPos): int =
  ## A display position as a document byte offset, snapped to a document
  ## cluster boundary.
  ##
  ## The snap is not a repair: `toLogical` returns a boundary of its LINE, and
  ## for a line ending `\r\n` the line's last boundary is the offset between the
  ## CR and the LF in the DOCUMENT — PLAT-26's `lineEnd` found the same thing
  ## and resolved it the same way. Clamping against the document's boundaries is
  ## what makes "a cluster boundary of the line" and "a cluster boundary of the
  ## document" one claim.
  let p = ctx.cache.toLogical(d)
  let raw = ctx.store.offsetOf(p)
  boundaryAtOrBeforeIn(ctx.doc, raw)

proc displayPosOfOffset(ctx: DisplayCtx; offset: int): DisplayPos =
  ctx.cache.toDisplay(ctx.store.posOf(offset))

proc landingOf*(ctx: DisplayCtx; motion: DisplayMotion;
                r: SelectionRange): tuple[offset: int; goal: Option[int]] =
  ## Where `motion` puts the head, and what goal column the result carries.
  ##
  ## The vertical pair PRESERVE the goal and the two horizontal ones CLEAR it —
  ## the reference's rule, and the only one under which a goal column is a
  ## statement about vertical motion rather than about motion in general.
  let here = ctx.displayPosOfOffset(r.head)
  case motion
  of dispRowUp, dispRowDown:
    let goal = displayGoalOf(ctx, r, here)
    let delta = if motion == dispRowUp: -1 else: 1
    # **CLAMPING TO THE DOCUMENT'S FIRST AND LAST ROW IS SPECIFIED BEHAVIOUR**,
    # which is the one case §36a admits a clamp for: `gj` on the last row is a
    # no-op in every editor, and it has a name.
    let target = clamp(here.row + delta, 0, ctx.cache.rowCount - 1)
    # **A GOAL PAST THE TARGET ROW'S END LANDS AT ITS END — SPECIFIED, NAMED,
    # AND THE GOAL ITSELF IS NOT TOUCHED.** That last clause is `LAW-S5`'s
    # published killer (*"recompute the goal from the landed column"*) not being
    # committed here: the goal returned below is the one that came in.
    let col = min(goal, ctx.cache.lastColumnOf(target))
    (ctx.offsetOfDisplay(DisplayPos(row: target, column: col)), some(goal))
  of dispRowStart:
    (ctx.offsetOfDisplay(DisplayPos(row: here.row, column: 0)), none(int))
  of dispRowEnd:
    (ctx.offsetOfDisplay(
       DisplayPos(row: here.row, column: ctx.cache.lastColumnOf(here.row))),
     none(int))

proc applyDisplayOp*(ctx: DisplayCtx; op: DisplayOp;
                     r: SelectionRange): SelectionRange =
  ## **THE PER-RANGE FUNCTION**, the same shape PLAT-26's `applyRangeOp` has and
  ## for the same reason: one range in, one range out, no `EditorSelection` in
  ## the signature, so multi-cursor is the absence of a special case here too.
  let landed = ctx.landingOf(op.motion, r)
  case op.form
  of formMove:
    caret(landed.offset, assocBefore, none(BidiLevel), landed.goal)
  of formExtend:
    spanRange(r.anchor, landed.offset, landed.goal)
  of formSpan:
    spanRange(r.head, landed.offset, landed.goal)

proc runDisplayOp*(ctx: DisplayCtx; op: DisplayOp;
                   sel: EditorSelection): EditorSelection =
  ## The whole set. No branch anywhere below asks how many ranges there are.
  if sel.rangeCount == 0:
    raise newException(WrapError,
      "runDisplayOp: the zero-value selection holds no ranges")
  var xs: seq[SelectionRange] = @[]
  for r in sel: xs.add ctx.applyDisplayOp(op, r)
  editorSelection(xs, sel.primaryIndex)
