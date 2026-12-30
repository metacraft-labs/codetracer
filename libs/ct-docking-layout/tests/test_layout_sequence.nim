## test_layout_sequence.nim — several commands as one: `lcSequence`, and the
## history's `squashSince` / `revertTo` that a gesture made of steps (a
## keyboard resize session) is committed or abandoned with.
##
## Laws, over every placed pane of the sample default and every direction:
##
##   * a sequence applies exactly what its steps applied one by one;
##   * a sequence with a refused step is refused and changes nothing;
##   * the empty sequence is a no-op;
##   * squashing N ≥ 2 entries leaves the layout and makes ONE undo entry
##     that takes all N back; the squashed log replays to the same layout;
##   * reverting to a mark restores the layout at the mark and leaves no redo.

import std/[json, options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 9

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Step = 5.0

proc key(l: Layout): string = $saveLayout(l)

proc stepsFor(l: Layout; p: PaneId): seq[LayoutCommand] =
  ## Every resize step of `p`'s region that applies, grow and shrink.
  for d in Direction:
    for grow in [true, false]:
      let c = resizeStepFor(l, p, d, Step, grow)
      if c.isSome and apply(l, c.get).kind == loApplied:
        result.add c.get

suite "lcSequence and the history's squash and revert":

  test "a sequence is its steps; a refused step refuses it; no-ops are a no-op":
    let l = defaultReplayLayoutValue()
    var sameAsSteps, refusedWhole, noOps = true
    for p in allPaneIds(l.tree):
      let steps = stepsFor(l, p)
      if steps.len == 0: continue
      var acc = l
      for s in steps:
        let o = apply(acc, s)
        if o.kind == loApplied: acc = o.layout
      let seqOut = apply(l, cmdSequence(steps))
      inc lawChecks
      if seqOut.kind != loApplied or key(seqOut.layout) != key(acc):
        sameAsSteps = false
      let bad = apply(l, cmdSequence(steps & @[cmdRemovePane(paneId("nowhere"))]))
      inc lawChecks
      if bad.kind != loRefused:
        refusedWhole = false
      # The empty sequence changes nothing.
      let idle = apply(l, cmdSequence(newSeq[LayoutCommand]()))
      inc lawChecks
      if idle.kind != loNoOp:
        noOps = false
    ck sameAsSteps
    ck refusedWhole
    ck noOps

  test "squash: one undo entry for the whole gesture, the layout unchanged":
    let l = defaultReplayLayoutValue()
    var oneEntry, sameLayout, undoesAll, replays = true
    for p in allPaneIds(l.tree):
      let steps = stepsFor(l, p)
      if steps.len < 2: continue
      var h = newLayoutHistory(l)
      let mark = h.mark
      for s in steps: discard h.dispatch(s)
      let n = h.log.len
      let before = key(h.value)
      h.squashSince(mark)
      inc lawChecks
      if n >= 2 and h.log.len != 1: oneEntry = false
      if key(h.value) != before: sameLayout = false
      var r = newLayoutHistory(l)
      for c in h.log: discard r.dispatch(c)
      if key(r.value) != before: replays = false
      discard h.undo()
      if key(h.value) != key(l) or h.canUndo: undoesAll = false
    ck oneEntry
    ck sameLayout
    ck undoesAll
    ck replays

  test "revert: the layout at the mark, and nothing to redo":
    let l = defaultReplayLayoutValue()
    var exact, noRedo = true
    for p in allPaneIds(l.tree):
      let steps = stepsFor(l, p)
      if steps.len == 0: continue
      var h = newLayoutHistory(l)
      discard h.dispatch(cmdSetZoom(p, zmRegion))
      let mark = h.mark
      for s in steps: discard h.dispatch(s)
      h.revertTo(mark)
      inc lawChecks
      if key(h.value) != key(apply(l, cmdSetZoom(p, zmRegion)).layout):
        exact = false
      if h.canRedo: noRedo = false
    ck exact
    ck noRedo

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
  check lawChecks > 0
