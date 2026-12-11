## test_editor_change_by_range_fast.nim — `changeByRange`'s one-pass
## reconciliation gives what its per-range rebase loop gives.
##
## `selection_ops.fastReconcile` answers a multi-range operation in one pass
## when no range's edits or positions come near another's, and declines
## otherwise. Every case here runs twice on the same input, once as built
## and once with the fast path switched off (`changeByRangeFastEnabled`),
## and the two transactions must be equal: the change set, the selection
## and the effects. `changeByRangeFastPaths` says which cases the fast path
## took, so a case meant to take it, or meant to decline, is checked to
## have done so.

import std/[options, random, strutils, unittest]

import ../../editor/[change_set, selection, selection_ops, transaction]

proc both(docLen: int; sel: EditorSelection;
          f: proc (r: SelectionRange): RangeOutcome): tuple[fast, slow: Transaction; took: bool] =
  let before = changeByRangeFastPaths
  result.fast = changeByRange(docLen, sel, f)
  result.took = changeByRangeFastPaths > before
  changeByRangeFastEnabled = false
  try:
    result.slow = changeByRange(docLen, sel, f)
  finally:
    changeByRangeFastEnabled = true

proc same(a, b: Transaction): bool =
  a.changes == b.changes and a.selection == b.selection and a.effects == b.effects

proc carets(ps: openArray[int]): EditorSelection =
  var rs: seq[SelectionRange] = @[]
  for p in ps: rs.add caret(p)
  editorSelection(rs, 0)

suite "the one-pass reconciliation gives the rebase loop's transaction":

  test "the selection operations, at many cursors over random documents":
    var r = initRand(20261211)
    var took, declined = 0
    for round in 0 ..< 400:
      var lines: seq[string] = @[]
      for i in 0 ..< r.rand(3 .. 40):
        lines.add repeat("ab cd", r.rand(0 .. 6))
      let doc = lines.join("\n")
      let ctx = initOpCtx(doc, inserted = (if r.rand(3) == 0: "" else: "xy"))
      var rs: seq[SelectionRange] = @[]
      for c in 0 ..< r.rand(1 .. 60):
        let a = r.rand(0 .. doc.len)
        if r.rand(2) == 0: rs.add caret(a)
        else:
          let b = r.rand(0 .. doc.len)
          if a != b: rs.add spanRange(a, b)
          else: rs.add caret(a)
      let sel = editorSelection(rs, 0)
      let op = SelectionOp(r.rand(ord(high(SelectionOp))))
      let res = both(doc.len, sel, proc (x: SelectionRange): RangeOutcome =
        applyRangeOp(ctx, op, x))
      check same(res.fast, res.slow)
      if res.took: inc took else: inc declined
    echo "    fast path took ", took, " of 400, declined ", declined
    check took > 50 and declined > 0

  test "typing at 1,000 cursors, one per line, takes the fast path":
    var lines: seq[string] = @[]
    for i in 0 ..< 1_000: lines.add "line " & $i
    let doc = lines.join("\n")
    var ps: seq[int] = @[]
    var at = 0
    for l in lines:
      ps.add at + l.len           # each line's end
      at += l.len + 1
    let ctx = initOpCtx(doc, inserted = "y")
    let res = both(doc.len, carets(ps), proc (x: SelectionRange): RangeOutcome =
      applyRangeOp(ctx, opInsertText, x))
    check res.took
    check same(res.fast, res.slow)

suite "the boundaries: what the fast path takes and what it declines":

  test "carets one byte apart are not touching: taken, and equal":
    let res = both(10, carets([2, 4]), proc (x: SelectionRange): RangeOutcome =
      let p = x.head
      RangeOutcome(edits: @[Edit(fromPos: p, toPos: p, insert: "Z")],
                   range: caret(p + 1)))
    check res.took and same(res.fast, res.slow)

  test "edits that touch (one ends where the next begins) decline":
    let res = both(10, carets([2, 4]), proc (x: SelectionRange): RangeOutcome =
      let p = x.head
      # Each deletes the two bytes before its caret: [0,2) and [2,4) touch.
      RangeOutcome(edits: @[Edit(fromPos: p - 2, toPos: p, insert: "")],
                   range: caret(p - 2)))
    check not res.took and same(res.fast, res.slow)

  test "empty inserts at a caret change nothing and are left out: taken, and equal":
    let res = both(10, carets([3, 7]), proc (x: SelectionRange): RangeOutcome =
      let p = x.head
      RangeOutcome(edits: @[Edit(fromPos: p, toPos: p, insert: "")],
                   range: caret(p)))
    check res.took and same(res.fast, res.slow)

  test "a range at the document's end: taken, and equal":
    let res = both(10, carets([1, 10]), proc (x: SelectionRange): RangeOutcome =
      let p = x.head
      RangeOutcome(edits: @[Edit(fromPos: p, toPos: p, insert: "end")],
                   range: caret(p + 3)))
    check res.took and same(res.fast, res.slow)

  test "an effect reaching back to an earlier range's edits declines":
    let res = both(10, carets([2, 6]), proc (x: SelectionRange): RangeOutcome =
      let p = x.head
      RangeOutcome(edits: @[Edit(fromPos: p, toPos: p, insert: "Z")],
                   range: caret(p + 1),
                   # Revealing from the document's start: over the first
                   # range's edit, which a shift cannot move correctly.
                   effects: @[Effect(kind: efRevealRange, rangeFrom: 0,
                                     rangeTo: p + 1)]))
    check not res.took and same(res.fast, res.slow)

  test "a result range reaching into a later range's edit declines":
    let res = both(12, carets([2, 6]), proc (x: SelectionRange): RangeOutcome =
      let p = x.head
      RangeOutcome(edits: @[Edit(fromPos: p, toPos: p, insert: "Z")],
                   range: spanRange(p, p + 6)))
    check not res.took and same(res.fast, res.slow)
