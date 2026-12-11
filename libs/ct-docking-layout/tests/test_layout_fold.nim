## test_layout_fold.nim — `foldLayout`, which folds an authored default
## (`SharedLayout`: a tree and its fold order) into fewer regions, and the
## queries its laws are stated with: `regionOf`, `visibleRegionCount` and
## `maxFoldDepth`.
##
## Laws, over every depth of a fold order built on the sample product's
## default arrangement (`defaultReplayLayout`), whose steps include one whose
## two regions are already one and one naming a pane the tree does not place:
##
##   1. every pane of the input is in every output, exactly once: a folded
##      pane becomes a tab of the region it folds into, never dropped;
##   2. depth 0, and any negative depth, is the identity;
##   3. folding is monotone: a step leaves one visible region fewer, or
##      changes nothing when its two regions are already one or one of its
##      panes is absent;
##   4. every output validates;
##
## and `foldLayout` is pure and total: the input is never changed, the result
## is a tree of its own, and a depth beyond the order (`maxFoldDepth`) is the
## deepest fold.
##
## `regionOf` is a tab's stack or a pane's own leaf when it is not a tab, and
## nil for a pane that is not placed; `visibleRegionCount` counts exactly
## those regions — stacks, and leaves that are not tabs.

import std/[sets, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 26

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc authored(): SharedLayout =
  ## The sample default with a fold order of five steps: Call Trace folds
  ## into the Variables | Event Log stack; Event Log into Call Trace (by then
  ## one region already); the Shell, which the tree does not place, into the
  ## editor; Debug Controls into the editor; and the stack into the editor.
  SharedLayout(
    tree: defaultReplayLayout(),
    folds: @[
      FoldStep(region: paneId(paneCalltrace), into: paneId(paneState)),
      FoldStep(region: paneId(paneEventLog), into: paneId(paneCalltrace)),
      FoldStep(region: paneId(paneShell), into: paneId(paneEditor)),
      FoldStep(region: paneId(paneDebugControls), into: paneId(paneEditor)),
      FoldStep(region: paneId(paneState), into: paneId(paneEditor))])

proc distinctRegions(tree: LayoutNode): seq[LayoutNode] =
  ## The regions of the placed panes, each once.
  for p in allPaneIds(tree):
    let r = regionOf(tree, p)
    if r notin result:
      result.add r

suite "regionOf and visibleRegionCount: the regions that occupy space":

  test "a tab's region is its stack, any other pane's is its own leaf":
    let t = defaultReplayLayout()
    let tabs = regionOf(t, paneState)
    ck not tabs.isNil and tabs.kind == lnStack
    ck regionOf(t, paneEventLog) == tabs
    ck regionOf(t, paneEditor) == t.find(paneEditor)
    ck regionOf(t, paneShell).isNil

  test "visibleRegionCount counts stacks and the leaves that are not tabs":
    let t = defaultReplayLayout()
    ck visibleRegionCount(t) == 4
    ck visibleRegionCount(t) == distinctRegions(t).len
    ck visibleRegionCount(pane(paneEditor)) == 1
    ck visibleRegionCount(stack([pane(paneState), pane(paneEventLog)])) == 1
    ck visibleRegionCount(row([pane(paneEditor), pane(paneState)])) == 2
    ck visibleRegionCount(nil) == 0

suite "foldLayout: the fold's four laws over every depth":

  test "every pane of the input is in every output, exactly once":
    let s = authored()
    let input = allPaneIds(s.tree)
    var kept = true
    for depth in 0 .. maxFoldDepth(s):
      let panes = allPaneIds(foldLayout(s, depth))
      checkpoint("depth " & $depth & ": " & $foldLayout(s, depth))
      if panes.len != input.len or panes.toHashSet != input.toHashSet:
        kept = false
    ck kept

  test "depth 0 and any negative depth are the identity":
    let s = authored()
    ck equalTrees(foldLayout(s, 0), s.tree)
    ck equalTrees(foldLayout(s, -3), s.tree)

  test "each step leaves one region fewer, or none when its regions are already one or a pane is absent":
    let s = authored()
    var counts: seq[int] = @[]
    for depth in 0 .. maxFoldDepth(s):
      counts.add visibleRegionCount(foldLayout(s, depth))
    ck counts == @[4, 3, 3, 3, 2, 1]
    ck equalTrees(foldLayout(s, 2), foldLayout(s, 1))
    ck equalTrees(foldLayout(s, 3), foldLayout(s, 2))

  test "every output validates":
    let s = authored()
    var valid = true
    for depth in 0 .. maxFoldDepth(s):
      let l = initLayout(foldLayout(s, depth))
      checkpoint("depth " & $depth & ": " & $l)
      if not l.isValid({}):
        valid = false
    ck valid

  test "a folded pane becomes a tab of the region it folds into":
    let s = authored()
    let once = foldLayout(s, 1)
    let callTrace = regionOf(once, paneCalltrace)
    ck callTrace.kind == lnStack
    ck callTrace == regionOf(once, paneState)
    let deepest = foldLayout(s, maxFoldDepth(s))
    ck distinctRegions(deepest).len == 1

suite "foldLayout is pure and total":

  test "the input is never changed, and the result is a tree of its own":
    let s = authored()
    let before = clone(s.tree)
    for depth in 0 .. maxFoldDepth(s) + 1:
      discard foldLayout(s, depth)
    ck equalTrees(s.tree, before)
    let mine = foldLayout(s, 0)
    mine.children[0].title = "Renamed"
    ck s.tree.children[0].title == before.children[0].title

  test "a depth beyond the order is the deepest fold":
    let s = authored()
    ck maxFoldDepth(s) == s.folds.len
    ck equalTrees(foldLayout(s, maxFoldDepth(s) + 4),
                  foldLayout(s, maxFoldDepth(s)))
    let bare = SharedLayout(tree: pane(paneEditor, "Editor"))
    ck maxFoldDepth(bare) == 0
    ck equalTrees(foldLayout(bare, 3), bare.tree)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
