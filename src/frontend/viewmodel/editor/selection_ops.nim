## selection_ops.nim — PLAT-26: the apply-across-ranges helper, and the twelve
## primitives that exist at this milestone.
##
## Owns: Editor-ViewModel.md §7's fifth deliverable — *"the apply-across-ranges
## helper every editing operation is written on: run a per-range function in
## start-document coordinates, get back one merged change set, selection and
## effect list"* — and the operation set `LAW-S3` sweeps.
##
## =========================================================================
## THIS IS THE THIRD IN-TREE CALL SITE OF THE ONE REBASE PRIMITIVE
## =========================================================================
##
## `changeByRange` is `codemirror-state/src/state.ts:150-175`, the SECOND of
## the five places the reference hand-writes the strict double mapping:
##
##     let newMapped = newChanges.map(changes)          // before defaults false
##     let mapBy = changes.mapDesc(newChanges, true)
##
## Those two lines are `rebase(changes, newChanges)` and nothing else. PLAT-25
## recorded this site as *"PLAT-26's"* and left the deliverable's second clause
## unticked because the call site did not exist yet; it exists now, it calls
## `rebase`, and it does not spell `before` anywhere — there is no `before` to
## spell, because `mapOver` is private to `change_set.nim`. The source scan in
## `test_editor_change_algebra.nim` is what keeps that true, and it now reads
## this file too.
##
## =========================================================================
## WHY THE PER-RANGE FUNCTION TAKES ONE RANGE AND NOT A SELECTION
## =========================================================================
##
## Because that is the whole of "multi-cursor is the absence of a special
## case". An operation is written once, against one range, in start-document
## coordinates; `changeByRange` runs it over the set and reconciles the
## coordinate systems. **Nothing below this line asks how many ranges there
## are.** `LAW-S3` is the executable form of the claim, at K ∈ {1, 2, 3, 7},
## and its published killer — *"make one operation read `s.ranges[s.primary]`"*
## — is performed as an arm on `changeByRange` itself.
##
## =========================================================================
## THE TWELVE, AND WHY THE NUMBER IS ASSERTED RATHER THAN WRITTEN
## =========================================================================
##
## `SelectionOpCount` is derived from the enum. The milestone's floor has it as
## a multiplier (12 primitives x 4 values of K = 48 cases), and
## Editor-Model-Conformance-Suite.md §10.4 rule 3 says a sweep's multiplier
## must be an asserted cardinality rather than a round number: *"If the number
## of primitives changes, the assertion moves the floor rather than the floor
## hiding the change."* PLAT-30 brings the full 224-operation vocabulary; these
## twelve are what the model can express before it, and the sweep is over the
## enum rather than over a list somebody maintains beside it.

import std/[algorithm, options]

import isonim_tui/text/width as widthMod

import ./change_set
import ./selection
import ./text_store
import ./transaction

export selection, transaction

type
  SelectionOp* = enum
    ## The operation set at THIS milestone. Ten motions and two operators —
    ## and the point of the split is that the two operators consume whatever
    ## the ten motions produce, with no fused `delete-word-forward` anywhere.
    opMoveLeft          ## one grapheme cluster left, collapsing
    opMoveRight
    opExtendLeft        ## the head moves, the anchor stays
    opExtendRight
    opMoveLineStart
    opMoveLineEnd
    opMoveLineUp        ## vertical, through the goal column
    opMoveLineDown
    opCollapseToHead
    opSelectLine        ## extend to cover the whole line(s) the range touches
    opDeleteRange       ## the operator: delete what is selected
    opInsertText        ## the operator: replace what is selected

  RangeOutcome* = object
    ## What a per-range function returns.
    ##
    ## `edits` are in **start-document** coordinates — the coordinates the
    ## range itself is in — so an operation never has to know what the other
    ## ranges did. `range` is in the coordinates of the document with THIS
    ## range's edits applied and no others, which is the reference's contract
    ## and the reason `changeByRange` has two mappings to reconcile rather
    ## than one.
    edits*: seq[Edit]
    range*: SelectionRange
    effects*: seq[Effect]

  OpCtx* = object
    ## Everything an operation needs that is not the range: the document, its
    ## line index and the column policy.
    ##
    ## The cluster boundaries are not stored: a position's neighbouring
    ## boundaries are answered from the bytes around it (`prevBoundary`,
    ## `nextBoundary`, `boundaryAtOrBefore`) — at once between two ASCII
    ## bytes, and by segmenting the one line around it otherwise. A table of
    ## every boundary of the document cost a pass over the whole document per
    ## keystroke to keep (millions of entries at 200,000 lines); `boundaries`
    ## still answers the whole table, for a law that quantifies over it.
    text*: SharedText
      ## The document, by reference (`text_store.SharedText`); read it as
      ## `doc`.
    store*: TextStore
    policy*: ColumnPolicy
    inserted*: string     ## what `opInsertText` puts in

const
  SelectionOpCount* = ord(high(SelectionOp)) - ord(low(SelectionOp)) + 1
    ## Derived from the enum. See the header.

proc clusterBoundariesOf*(s: string): seq[int] =
  ## Every grapheme-cluster boundary of `s`, ascending, including 0 and
  ## `s.len`. **Positions are byte offsets and cluster awareness composes
  ## above them** — this is that composition, and it is the only place in this
  ## module that segments anything.
  ##
  ## **AN ALL-ASCII TEXT IS ANSWERED WITHOUT THE SEGMENTER**, exactly: no ASCII
  ## byte is Extend, SpacingMark, Prepend, ZWJ or a regional indicator, so
  ## UAX #29 (https://unicode.org/reports/tr29/#Grapheme_Cluster_Boundary_Rules)
  ## puts a boundary at every position except GB3's CR × LF. Measured on a
  ## 40,000-line source file: 177 ms through the segmenter, and it ran on
  ## every edit (PLAT-42's frame budget).
  var ascii = true
  for ch in s:
    if ord(ch) >= 0x80:
      ascii = false
      break
  if ascii:
    result = newSeqOfCap[int](s.len + 1)
    for i in 0 .. s.len:
      if i > 0 and i < s.len and s[i - 1] == '\r' and s[i] == '\n':
        continue
      result.add i
    return
  result = @[0]
  for c in graphemeClusters(s):
    if c.stop > result[^1]: result.add c.stop
  if result[^1] != s.len: result.add s.len

when defined(js):
  template doc*(c: OpCtx): string = text(c.text)
    ## The document: the handle's bytes (`text_store.text`). Read in place,
    ## copied when bound to a name.
else:
  func doc*(c: OpCtx): lent string = c.text.text
    ## The document: the handle's bytes, not a copy.

proc initOpCtx*(doc: string; policy = DefaultColumnPolicy;
                inserted = "X"): OpCtx =
  OpCtx(text: sharedText(doc), store: toTextStore(doc), policy: policy,
        inserted: inserted)

# ---------------------------------------------------------------------------
# Cluster boundaries, answered locally
# ---------------------------------------------------------------------------
#
# UAX #29 always breaks after LF (GB4), so every line — its terminator
# included — segments on its own, and the boundaries around a position are
# those of the line around it. Between two ASCII bytes there is a boundary
# unless they are CR LF (GB3): no ASCII byte is Extend, SpacingMark, Prepend,
# ZWJ or a regional indicator (`clusterBoundariesOf`'s own fast path).
# These three are `clusterBoundariesOf(doc)` searched, without the table;
# `test_editor_selection_laws.nim` holds them to it at every position.

func isAsciiAt(doc: string; i: int): bool {.inline.} =
  ord(doc[i]) < 0x80

proc lineAround(doc: string; pos: int): tuple[first, stop: int] =
  ## The line holding `pos` (`0 <= pos < doc.len`): its first byte, and the
  ## byte after its terminating `\n` (or the document's end).
  var a = pos
  while a > 0 and doc[a - 1] != '\n': dec a
  var b = pos
  while b < doc.len and doc[b] != '\n': inc b
  (a, min(doc.len, b + 1))

proc boundaryAtOrBeforeIn*(doc: string; pos: int): int =
  ## The largest cluster boundary of `doc` not above `pos`.
  if pos <= 0: return 0
  if pos >= doc.len: return doc.len
  if isAsciiAt(doc, pos - 1) and isAsciiAt(doc, pos):
    return (if doc[pos - 1] == '\r' and doc[pos] == '\n': pos - 1 else: pos)
  let (a, b) = lineAround(doc, pos)
  result = a
  for x in clusterBoundariesOf(doc[a ..< b]):
    if a + x <= pos: result = a + x
    else: break

proc nextBoundaryIn*(doc: string; pos: int): int =
  ## The smallest cluster boundary of `doc` above `pos`, or the document end.
  if pos < 0: return 0
  if pos >= doc.len: return doc.len
  if isAsciiAt(doc, pos) and (pos + 1 == doc.len or isAsciiAt(doc, pos + 1)):
    if doc[pos] == '\r' and pos + 1 < doc.len and doc[pos + 1] == '\n':
      return pos + 2
    return pos + 1
  let (a, b) = lineAround(doc, pos)
  for x in clusterBoundariesOf(doc[a ..< b]):
    if a + x > pos: return a + x
  b

proc prevBoundaryIn*(doc: string; pos: int): int =
  ## The largest cluster boundary of `doc` strictly below `pos`, or 0.
  if pos <= 0: 0 else: boundaryAtOrBeforeIn(doc, min(pos, doc.len + 1) - 1)

when true:
  proc lineBytesAround(ctx: OpCtx; pos: int): tuple[first: int; bytes: string] =
    ## The line holding `pos` (`0 <= pos < len`) and its terminator, read from
    ## the line index (a rope) instead of the flat document: PLAT-94, a handle
    ## made by an edit has no flat bytes, and a motion must not build them.
    let line = ctx.store.posOf(pos).line
    let first = ctx.store.offsetOf(textPos(line, 0))
    var bytes = ctx.store.lineText(line)
    if line < ctx.store.lineCount - 1: bytes.add '\n'
    (first, bytes)

  proc localBoundary(ctx: OpCtx; pos: int; forward: bool): int =
    ## `boundaryAtOrBeforeIn` (or `nextBoundaryIn`) over the one line around
    ## `pos`. Every line segments on its own (GB4), so the answer is the
    ## whole document's.
    let n = ctx.store.len
    if forward:
      if pos < 0: return 0
      if pos >= n: return n
    else:
      if pos <= 0: return 0
      if pos >= n: return n
    let (a, bytes) = lineBytesAround(ctx, pos)
    if forward: a + nextBoundaryIn(bytes, pos - a)
    else: a + boundaryAtOrBeforeIn(bytes, pos - a)

  template flatOrLocal(ctx: OpCtx; flatCall, localCall: untyped): untyped =
    if ctx.text.hasFlatText: flatCall else: localCall

proc boundaries*(ctx: OpCtx): seq[int] =
  ## Every cluster boundary of the document — the whole table, built on each
  ## call; for a law that quantifies over it, not for an operation.
  clusterBoundariesOf(ctx.doc)

proc prevBoundary*(ctx: OpCtx; pos: int): int =
  ## The largest cluster boundary strictly below `pos`, or 0.
  when true:
    flatOrLocal(ctx, prevBoundaryIn(ctx.doc, pos),
                (if pos <= 0: 0
                 else: localBoundary(ctx, min(pos, ctx.store.len + 1) - 1, false)))

proc nextBoundary*(ctx: OpCtx; pos: int): int =
  ## The smallest cluster boundary strictly above `pos`, or the document end.
  when true: flatOrLocal(ctx, nextBoundaryIn(ctx.doc, pos), localBoundary(ctx, pos, true))

proc boundaryAtOrBefore*(ctx: OpCtx; pos: int): int =
  ## The largest cluster boundary not above `pos`. `pos` itself when it is one.
  when true:
    flatOrLocal(ctx, boundaryAtOrBeforeIn(ctx.doc, pos),
                localBoundary(ctx, pos, false))

proc lineOf(ctx: OpCtx; offset: int): int =
  ctx.store.posOf(offset).line

proc lineStart(ctx: OpCtx; line: int): int =
  ## Always a cluster boundary: a line starts immediately after a `\n`, and
  ## UAX #29 always breaks after LF (GB4). No clamp is needed and none is
  ## applied, because a clamp here would hide a line index that had drifted.
  ctx.store.offsetOf(textPos(line, 0))

proc lineEnd(ctx: OpCtx; line: int): int =
  ## **THE LINE INDEX AND THE SEGMENTER DISAGREE ON A CRLF LINE, AND THIS IS
  ## WHERE THAT IS RESOLVED.**
  ##
  ## `TextStore` is `\n`-delimited (PLAT-24: `lineCount` is `newlineCount + 1`
  ## and `lineLen` excludes only the terminating `\n`), so the "end" of a line
  ## ending `\r\n` is the offset BETWEEN the CR and the LF. UAX #29 GB3 keeps
  ## CR LF together as ONE grapheme cluster, so that offset is inside a
  ## cluster — and a caret inside a CRLF pair is exactly the half-deleted-emoji
  ## defect §9 names, in its least glamorous form.
  ##
  ## Found by PLAT-26's own corpus sweep rather than reasoned about in advance:
  ## the case *"every motion lands on a cluster boundary, over all eighteen
  ## corpus documents"* reported `c6-terminators-short`, `opMoveLineEnd`,
  ## landing at offset 7 of a window whose bytes are `...two\r\n...`. Clamping
  ## back to the last boundary puts the caret before the CR, which is where
  ## every editor puts it.
  ctx.boundaryAtOrBefore(ctx.store.offsetOf(textPos(line, ctx.store.lineLen(line))))

proc goalOf(ctx: OpCtx; r: SelectionRange): int =
  ## The goal column a vertical motion should use: the one the range is
  ## carrying, or — if it carries none — the column its head is at NOW.
  ##
  ## **`LAW-S5`'s published killer is "recompute the goal from the landed
  ## column", and this is the function it lands on.** The goal is read here
  ## and carried through unchanged by `verticalMove` below; a version that
  ## re-derived it after landing would collapse the column on the first short
  ## line, which is the entire reason the field exists.
  if r.goalColumn.isSome: return r.goalColumn.get
  let line = ctx.lineOf(r.head)
  columnAt(ctx.store.lineText(line), r.head - ctx.lineStart(line), ctx.policy)

proc verticalMove(ctx: OpCtx; r: SelectionRange; delta: int): RangeOutcome =
  let goal = ctx.goalOf(r)
  let line = ctx.lineOf(r.head)
  let target = clamp(line + delta, 0, ctx.store.lineCount - 1)
  let text = ctx.store.lineText(target)
  # `offsetAtColumn` returns a cluster boundary OF THE LINE, and for a line
  # ending `\r\n` the line's own last boundary is the offset between the CR and
  # the LF in the DOCUMENT — see `lineEnd`. Clamping against the document's
  # boundaries is what makes "a cluster boundary of the line" and "a cluster
  # boundary of the document" the same claim.
  let landed = ctx.boundaryAtOrBefore(
    ctx.lineStart(target) + offsetAtColumn(text, goal, ctx.policy))
  RangeOutcome(edits: @[], effects: @[],
               range: caret(landed, assocBefore, none(BidiLevel), some(goal)))

proc applyRangeOp*(ctx: OpCtx; op: SelectionOp; r: SelectionRange): RangeOutcome =
  ## **THE PER-RANGE FUNCTION.** One range in, one outcome out, in
  ## start-document coordinates. There is no `EditorSelection` in this
  ## signature and that is the design, not an omission.
  ##
  ## The goal column is CLEARED by every horizontal motion and PRESERVED by
  ## the two vertical ones and by the collapse — which is the reference's rule
  ## and the only one under which `LAW-S5` is a statement about vertical
  ## motion rather than about motion in general.
  case op
  of opMoveLeft:
    RangeOutcome(edits: @[], effects: @[],
                 range: caret(ctx.prevBoundary(r.head)))
  of opMoveRight:
    RangeOutcome(edits: @[], effects: @[],
                 range: caret(ctx.nextBoundary(r.head)))
  of opExtendLeft:
    RangeOutcome(edits: @[], effects: @[],
                 range: spanRange(r.anchor, ctx.prevBoundary(r.head)))
  of opExtendRight:
    RangeOutcome(edits: @[], effects: @[],
                 range: spanRange(r.anchor, ctx.nextBoundary(r.head)))
  of opMoveLineStart:
    RangeOutcome(edits: @[], effects: @[],
                 range: caret(ctx.lineStart(ctx.lineOf(r.head))))
  of opMoveLineEnd:
    RangeOutcome(edits: @[], effects: @[],
                 range: caret(ctx.lineEnd(ctx.lineOf(r.head))))
  of opMoveLineUp:
    verticalMove(ctx, r, -1)
  of opMoveLineDown:
    verticalMove(ctx, r, 1)
  of opCollapseToHead:
    RangeOutcome(edits: @[], effects: @[],
                 range: caret(r.head, assocBefore, none(BidiLevel),
                              r.goalColumn))
  of opSelectLine:
    let a = ctx.lineStart(ctx.lineOf(r.rangeFrom))
    let b = ctx.lineEnd(ctx.lineOf(r.rangeTo))
    RangeOutcome(edits: @[], effects: @[], range: spanRange(a, b))
  of opDeleteRange:
    # THE OPERATOR, over whatever a motion produced. An empty range has
    # nothing selected, so it takes the cluster behind it — which is what
    # makes `d` and backspace one operation rather than two.
    let a = if r.isEmpty: ctx.prevBoundary(r.pos) else: r.rangeFrom
    let b = r.rangeTo
    if a == b:
      RangeOutcome(edits: @[], effects: @[], range: caret(a))
    else:
      RangeOutcome(edits: @[Edit(fromPos: a, toPos: b, insert: "")],
                   effects: @[], range: caret(a))
  of opInsertText:
    let a = r.rangeFrom
    let b = r.rangeTo
    RangeOutcome(
      edits: @[Edit(fromPos: a, toPos: b, insert: ctx.inserted)],
      effects: @[], range: caret(a + ctx.inserted.len))

# ===========================================================================
# THE APPLY-ACROSS-RANGES HELPER — §7's fifth deliverable
# ===========================================================================

var changeByRangeFastEnabled* = true
  ## Off, every call takes the general loop: how the differential test
  ## compares the two paths on the same input.

var changeByRangeFastPaths* = 0
  ## How many `changeByRange` calls were reconciled by `fastReconcile`
  ## rather than by the per-range rebase loop: what a test reads to know
  ## which path a case took.

func spanOf(r: SelectionRange): tuple[lo, hi: int] =
  case r.kind
  of srEmpty: (r.pos, r.pos)
  of srNonEmpty: (r.lo, r.hi)

func shifted(r: SelectionRange; d: int): SelectionRange =
  result = r
  case result.kind
  of srEmpty: result.pos += d
  of srNonEmpty:
    result.lo += d
    result.hi += d

func effectSpan(e: Effect): tuple[has: bool; lo, hi: int] =
  case e.kind
  of efRevealRange: (true, e.rangeFrom, e.rangeTo)
  of efMoveCaretTo: (true, e.caret, e.caret)
  else: (false, 0, 0)

func shiftedEffect(e: Effect; d: int): Effect =
  case e.kind
  of efRevealRange:
    Effect(kind: efRevealRange, rangeFrom: e.rangeFrom + d, rangeTo: e.rangeTo + d)
  of efMoveCaretTo: Effect(kind: efMoveCaretTo, caret: e.caret + d)
  else: e

type Reconciled = tuple[changes: ChangeSet; ranges: seq[SelectionRange];
                         effects: seq[Effect]]

proc fastReconcile(docLen: int; results: seq[RangeOutcome]): Option[Reconciled] =
  ## The per-range results reconciled in ONE pass, when no result's edits
  ## or positions come near another's: then rebasing each new result over
  ## the accumulated ones is a shift by the length change of the edits
  ## before it, and the change set is the edits taken together.
  ##
  ## The preconditions, checked here per call, in start-document
  ## coordinates, for every result k after the first:
  ##   * its edits begin strictly after every earlier result's last edit
  ##     ends: no two touch, so no tie has an order to decide;
  ##   * its range and positioned effects lie strictly after every earlier
  ##     result's last edit, so the shift moves them whole;
  ##   * every earlier result's range and positioned effects lie strictly
  ##     before its edits, so its edits do not move them.
  ## Anything else is `none`, and `changeByRange` takes its general loop.
  ## Empty edits (nothing deleted, nothing inserted) change nothing and are
  ## left out of both the checks and the change set.
  var allEdits: seq[Edit] = @[]
  var ranges = newSeqOfCap[SelectionRange](results.len)
  var effects: seq[Effect] = @[]
  var lastEditEnd = -1      # the end of the latest earlier edit (old coords)
  var earlierReach = -1     # the furthest earlier position, as old coords
  var shift = 0             # the earlier edits' total length change
  for k in 0 ..< results.len:
    template res: untyped = results[k]
    var first = high(int)
    var delta = 0
    var anyEdit = false
    for e in res.edits:
      if e.toPos == e.fromPos and e.insert.len == 0: continue
      if e.fromPos <= lastEditEnd: return none(Reconciled)
      first = min(first, e.fromPos)
      delta += e.insert.len - (e.toPos - e.fromPos)
      anyEdit = true
    if anyEdit and first <= earlierReach: return none(Reconciled)
    let span = spanOf(res.range)
    var lo = span.lo
    var hi = span.hi
    for e in res.effects:
      let s = effectSpan(e)
      if s.has:
        lo = min(lo, s.lo)
        hi = max(hi, s.hi)
    if lo <= lastEditEnd: return none(Reconciled)
    for e in res.edits:
      if not (e.toPos == e.fromPos and e.insert.len == 0):
        allEdits.add e
        lastEditEnd = max(lastEditEnd, e.toPos)
    # This result's furthest position, in old coordinates. A position past
    # its own edits stands `delta` further on than in the old text, one
    # before them does not; whichever is further is the bound kept.
    earlierReach = max(earlierReach, max(hi, hi - delta))
    if anyEdit: earlierReach = max(earlierReach, lastEditEnd)
    ranges.add res.range.shifted(shift)
    for e in res.effects: effects.add e.shiftedEffect(shift)
    shift += delta
  inc changeByRangeFastPaths
  some((changeSet(docLen, allEdits), ranges, effects))

proc changeByRange*(docLen: int; sel: EditorSelection;
                    f: proc (r: SelectionRange): RangeOutcome): Transaction =
  ## Run `f` over every range of `sel` and reconcile the results into ONE
  ## transaction: one change set, one normalised selection, one effect list.
  ##
  ## Each call to `f` is independent and expressed against the start document.
  ## What has to be reconciled is that range *i*'s answer knows nothing about
  ## ranges 0..i-1's edits and vice versa — so at each step the accumulated
  ## change set and the new one are **rebased over each other**, the already
  ## collected ranges and effects move forward over the new change, and the new
  ## range and effects move forward over the accumulated one.
  ##
  ## THE PRIMITIVE IS CALLED ONCE PER STEP AND BOTH ARMS ARE USED. Writing
  ## either arm by hand is impossible from here: `mapOver` does not leave
  ## `change_set.nim`.
  if sel.rangeCount == 0:
    raise newException(SelectionError, "changeByRange: an empty selection")
  # Each range's result, computed once, against the start document.
  var results = newSeqOfCap[RangeOutcome](sel.rangeCount)
  for i in 0 ..< sel.rangeCount: results.add f(sel[i])
  var changes: ChangeSet
  var ranges: seq[SelectionRange]
  var effects: seq[Effect]
  let fast = if results.len > 1 and changeByRangeFastEnabled:
               fastReconcile(docLen, results)
             else: none(Reconciled)
  if fast.isSome:
    (changes, ranges, effects) = fast.get
  else:
    let first = results[0]
    changes = changeSet(docLen, first.edits)
    ranges = @[first.range]
    effects = first.effects
    for i in 1 ..< sel.rangeCount:
      template res: untyped = results[i]
      let newChanges = changeSet(docLen, res.edits)
      let rb = rebase(changes, newChanges)
      # `bOverA` is the new change re-expressed to apply after everything
      # accumulated so far; `aOverB` is everything accumulated re-expressed to
      # apply after the new change. The reference spells those two as
      # `newChanges.map(changes)` and `changes.mapDesc(newChanges, true)`.
      let newMapped = rb.bOverA
      let mapBy = rb.aOverB
      for j in 0 ..< ranges.len:
        ranges[j] = mapRange(ranges[j], newMapped)
      ranges.add mapRange(res.range, mapBy)
      effects = mapEffects(effects, newMapped) & mapEffects(res.effects, mapBy)
      changes = compose(changes, newMapped)
  transaction(changes, some(editorSelection(ranges, sel.primaryIndex)), effects)

proc changeByRange*(doc: string; sel: EditorSelection;
                    f: proc (r: SelectionRange): RangeOutcome): Transaction =
  ## `changeByRange` over a document of `doc.len` bytes; it reads nothing
  ## else of the document.
  changeByRange(doc.len, sel, f)

proc runOp*(ctx: OpCtx; op: SelectionOp; sel: EditorSelection): Transaction =
  ## One named operation over a whole selection set. The closure is the only
  ## thing that knows which operation it is; `changeByRange` does not.
  changeByRange(ctx.text.textLen, sel, proc (r: SelectionRange): RangeOutcome =
    applyRangeOp(ctx, op, r))

proc applyOp*(ctx: OpCtx; op: SelectionOp;
              sel: EditorSelection): (string, EditorSelection) =
  ## The observable outcome: the document after, and the selection after.
  let t = runOp(ctx, op, sel)
  (t.changes.apply(ctx.doc), t.selection.get)
