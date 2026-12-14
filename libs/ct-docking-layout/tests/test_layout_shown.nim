## test_layout_shown.nim — `shownLayout`: what a front end draws for a
## layout under zoom (Layout-Gestures §6).
##
## Laws, over every placed pane of the sample default and both zoom modes:
##
##   * unzoomed, the shown layout is the layout;
##   * zoomed, the shown tree is the zoomed pane's region (`zoomedRegion`)
##     with the full share, and it holds the zoomed pane;
##   * the region zoom keeps the docked panes, the window zoom hides them;
##   * showing never changes the layout itself (leaving the zoom is exact);
##   * a zoom naming a pane the tree does not hold shows the layout.

import std/[json, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 6

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc key(l: Layout): string = $saveLayout(l)

suite "shownLayout: the zoomed region, drawn alone":

  test "unzoomed shows the layout; zoomed shows the region with its share":
    let l = defaultReplayLayoutValue()
    ck key(shownLayout(l)) == key(l)
    var region, holds, untouched = true
    for p in allPaneIds(l.tree):
      for mode in [zmRegion, zmWindow]:
        var z = l
        z.zoom = LayoutZoom(mode: mode, pane: p)
        let before = key(z)
        let shown = shownLayout(z)
        inc lawChecks
        let expected = clone(zoomedRegion(z))
        expected.weight = 1.0
        if not equalTrees(shown.tree, expected) or shown.tree.weight != 1.0:
          region = false
        if not shown.tree.contains(p): holds = false
        if key(z) != before: untouched = false
    ck region
    ck holds
    ck untouched

  test "the region zoom keeps the docks, the window zoom hides them":
    var l = defaultReplayLayoutValue()
    let p = allPaneIds(l.tree)[0]
    let o = apply(l, cmdDock(allPaneIds(l.tree)[^1], leBottom))
    if o.kind == loApplied: l = o.layout
    check l.docked.len > 0
    l.zoom = LayoutZoom(mode: zmRegion, pane: p)
    let keeps = shownLayout(l).docked.len == l.docked.len
    l.zoom = LayoutZoom(mode: zmWindow, pane: p)
    ck keeps and shownLayout(l).docked.len == 0

  test "a zoom on a pane the tree does not hold shows the layout":
    var l = defaultReplayLayoutValue()
    l.zoom = LayoutZoom(mode: zmRegion, pane: paneId("nowhere"))
    ck shownLayout(l).tree.allPaneIds == l.tree.allPaneIds

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
