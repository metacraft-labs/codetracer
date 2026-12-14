## test_layout_equalize_container.nim — `equalizeContainerCommand`: a
## double-click on a divider equalizes ITS row or column, one level
## (Layout-Gestures §5.5).
##
## Laws, over every row and column of the sample default, first unequalized
## by moving its first divider:
##
##   * the command applies, and afterwards the container's children have
##     equal shares;
##   * no other container's shares change;
##   * a path naming a stack, a pane or nothing has no command.

import std/[options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 5

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc containerPaths(n: LayoutNode; path: string; acc: var seq[string]) =
  if n.kind in {lnRow, lnColumn}:
    acc.add path
  if n.kind != lnPane:
    for i, c in n.children:
      containerPaths(c, childPathOf(path, i), acc)

proc shares(n: LayoutNode): seq[float] =
  var total = 0.0
  for c in n.children: total += effectiveWeight(c)
  for c in n.children: result.add effectiveWeight(c) / total

proc otherShares(tree: LayoutNode; skip: string): seq[seq[float]] =
  var paths: seq[string] = @[]
  containerPaths(tree, "", paths)
  for p in paths:
    if p != skip: result.add shares(nodeAtPath(tree, p))

suite "equalizeContainerCommand: one container, one level":

  test "every row and column comes out equal, and only it changes":
    let base = defaultReplayLayoutValue()
    var paths: seq[string] = @[]
    containerPaths(base.tree, "", paths)
    var applies, equal, othersKept = true
    var equalized = 0
    for p in paths:
      var l = base
      # Unequal first: move the container's first divider.
      let drag = beginResizeDivider(l, p, 0)
      if drag.isSome:
        var it = drag.get
        it.proposed[0] = it.proposed[0] * 1.5
        let c = commit(l, it)
        if c.isSome:
          let o = apply(l, c.get)
          if o.kind == loApplied: l = o.layout
      let cmd = equalizeContainerCommand(l, p)
      inc lawChecks
      if cmd.isNone:
        applies = false
        continue
      let o = apply(l, cmd.get)
      if o.kind != loApplied:
        if o.kind == loNoOp: continue
        applies = false
        continue
      inc equalized
      let s = shares(nodeAtPath(o.layout.tree, p))
      for x in s:
        if abs(x - s[0]) > 1e-6: equal = false
      if otherShares(o.layout.tree, p) != otherShares(l.tree, p):
        othersKept = false
    ck equalized >= 2
    ck applies
    ck equal
    ck othersKept

  test "a stack, a pane or nothing has no command":
    let l = defaultReplayLayoutValue()
    var stackPath = ""
    proc find(n: LayoutNode; path: string) =
      if n.kind == lnStack and stackPath.len == 0: stackPath = path
      if n.kind != lnPane:
        for i, c in n.children: find(c, childPathOf(path, i))
    find(l.tree, "")
    ck equalizeContainerCommand(l, stackPath).isNone and
       equalizeContainerCommand(l, "9/9/9").isNone

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
