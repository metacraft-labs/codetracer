## test_layout_nearest_divider.nim — `nearestDividerOf`, the divider a
## `Ctrl+Alt` + right-drag inside a pane resizes (Layout-Gestures §5.5, §7.1a).
##
## The desktop chose that divider with a JavaScript rule over GoldenLayout's
## splitters (`installModifierPaneResize` in `src/frontend/ui/layout.nim`).
## The cases below are the ones that rule decides, stated over pixel regions
## as the desktop paints them, and the answer must not change now that the
## core decides:
##
##   * the quadrant picks the side: the right or left edge, the bottom or top;
##   * a vertical divider within reach wins even when a horizontal one is
##     nearer;
##   * otherwise a horizontal one within reach;
##   * beyond reach, still the nearest vertical one, then horizontal;
##   * a divider counts only where its extent covers the press, within slack;
##   * equal distances go to the earlier divider in document (pre-)order.
##
## Then: nested rows and columns are named by the container's path,
## a point outside every region and a lone pane have no divider, a region
## the tree does not place has none, and the answer drives
## `beginResizeDivider`, in pixels or over the unit regions alike.

import std/[options, unittest]

import ct_docking_layout

proc p(s: string): PaneId = paneId(s)
proc rect(id: string; x, y, w, h: float): PaneRect =
  PaneRect(id: p(id), x: x, y: y, w: w, h: h)

proc names(answer: Option[DividerRef]; path: string; index: int;
           axis: SplitAxis): bool =
  answer.isSome and answer.get.containerPath == path and
    answer.get.index == index and answer.get.axis == axis

# row[a, b], 200 x 100.
let twoAcross = initLayout(row([leaf(p"a", weight = 1.0), leaf(p"b", weight = 1.0)]))
let twoAcrossPx = @[rect("a", 0, 0, 100, 100), rect("b", 100, 0, 100, 100)]

# column[row[a, b], c], 200 x 100: a and b on top, c across the bottom.
let nested = initLayout(column([
  row([leaf(p"a", weight = 1.0), leaf(p"b", weight = 1.0)], weight = 1.0),
  leaf(p"c", weight = 1.0)]))
let nestedPx = @[rect("a", 0, 0, 100, 50), rect("b", 100, 0, 100, 50),
                 rect("c", 0, 50, 200, 50)]

# column[row[a, b], row[c, d]]: two vertical dividers on one line, x = 100.
let twoRows = initLayout(column([
  row([leaf(p"a", weight = 1.0), leaf(p"b", weight = 1.0)], weight = 1.0),
  row([leaf(p"c", weight = 1.0), leaf(p"d", weight = 1.0)], weight = 1.0)]))
let twoRowsPx = @[rect("a", 0, 0, 100, 50), rect("b", 100, 0, 100, 50),
                  rect("c", 0, 50, 100, 50), rect("d", 100, 50, 100, 50)]

suite "the desktop's quadrant rule, kept":
  test "the right half picks the right edge's divider":
    check nearestDividerOf(twoAcross, twoAcrossPx, (80.0, 50.0)).names("", 0, saRow)
    check nearestDividerOf(twoAcross, twoAcrossPx, (80.0, 50.0)).get.distance == 0.0

  test "a press on the midline counts as the right half":
    check nearestDividerOf(twoAcross, twoAcrossPx, (50.0, 50.0)).get.distance == 0.0

  test "the left half measures from the left edge; beyond reach the vertical divider still answers":
    let a = nearestDividerOf(twoAcross, twoAcrossPx, (10.0, 50.0))
    check a.names("", 0, saRow)
    check a.get.distance == 100.0

  test "a vertical divider within reach wins over a nearer horizontal one":
    # In a's bottom-right quadrant: the row's divider is 0 away, the column's
    # 0 away too, and vertical goes first.
    check nearestDividerOf(nested, nestedPx, (90.0, 40.0)).names("0", 0, saRow)
    # a 60 wide, pressed in its bottom-left quadrant: the vertical divider is
    # 60 from the left edge (within 64), the horizontal one 0 from the
    # bottom edge. Vertical still wins.
    let shifted = @[rect("a", 0, 0, 60, 50), rect("b", 60, 0, 140, 50),
                    rect("c", 0, 50, 200, 50)]
    let a = nearestDividerOf(nested, shifted, (10.0, 40.0))
    check a.names("0", 0, saRow)
    check a.get.distance == 60.0

  test "the bottom-left quadrant, vertical out of reach, takes the horizontal divider":
    let a = nearestDividerOf(nested, nestedPx, (10.0, 40.0))
    check a.names("", 0, saColumn)
    check a.get.distance == 0.0

  test "a divider counts only where its extent covers the press, within slack":
    # c's top-right: the row's divider ends at y = 50; y = 60 is within the
    # 24 of slack, but 100 away from c's right edge, so the column's wins.
    check nearestDividerOf(nested, nestedPx, (150.0, 60.0)).names("", 0, saColumn)
    # c's bottom half, y = 95: the row's divider is out of its slack, and the
    # bottom edge (100) is 50 from the column's divider: within reach.
    let a = nearestDividerOf(nested, nestedPx, (150.0, 95.0))
    check a.names("", 0, saColumn)
    check a.get.distance == 50.0
    # Slack 0: at y = 60 the row's divider no longer covers the press.
    check nearestDividerOf(nested, nestedPx, (190.0, 60.0), slack = 0.0).names("", 0, saColumn)

  test "reach is the caller's":
    # Left half of a: 100 from the divider. Within a reach of 120 it is the
    # first choice; it is also the fallback, so the answer is the same.
    check nearestDividerOf(twoAcross, twoAcrossPx, (10.0, 50.0), reach = 120.0).names("", 0, saRow)
    # nested, a's bottom-left with reach 120: vertical (100) now within reach,
    # so it wins over the horizontal one at 0.
    check nearestDividerOf(nested, nestedPx, (10.0, 40.0), reach = 120.0).names("0", 0, saRow)

  test "equal distances go to the earlier divider in pre-order":
    # Both rows' dividers lie on x = 100; at y = 30 the lower one's extent
    # (50..100) covers the press within slack (26). Both are 0 from a's
    # right edge: the first row's wins.
    check nearestDividerOf(twoRows, twoRowsPx, (90.0, 30.0)).names("0", 0, saRow)
    # From d, the second row's is the only one covering y = 90.
    check nearestDividerOf(twoRows, twoRowsPx, (110.0, 90.0)).names("1", 0, saRow)

suite "nested containers, and no divider":
  test "three across: the divider is the one between the pressed pane and its quadrant's side":
    let l = initLayout(row([leaf(p"a", weight = 1.0), leaf(p"b", weight = 1.0),
                            leaf(p"c", weight = 1.0)]))
    let px = @[rect("a", 0, 0, 100, 100), rect("b", 100, 0, 100, 100),
               rect("c", 200, 0, 100, 100)]
    check nearestDividerOf(l, px, (160.0, 50.0)).names("", 1, saRow)
    check nearestDividerOf(l, px, (140.0, 50.0)).names("", 0, saRow)

  test "a divider between two containers is named by the outer container":
    let l = initLayout(row([
      column([leaf(p"a", weight = 1.0), leaf(p"b", weight = 1.0)], weight = 1.0),
      column([leaf(p"c", weight = 1.0), leaf(p"d", weight = 1.0)], weight = 1.0)]))
    let px = @[rect("a", 0, 0, 100, 50), rect("b", 0, 50, 100, 50),
               rect("c", 100, 0, 100, 50), rect("d", 100, 50, 100, 50)]
    check nearestDividerOf(l, px, (90.0, 75.0)).names("", 0, saRow)
    # c's top-left: the outer divider is 0 from c's left edge.
    check nearestDividerOf(l, px, (110.0, 10.0)).names("", 0, saRow)
    # c's top-right: the outer divider is 100 away; the second column's
    # horizontal divider is 50 from c's top edge, so it answers.
    check nearestDividerOf(l, px, (190.0, 10.0)).names("1", 0, saColumn)

  test "a stack is one region: its hidden tabs add no divider":
    let l = initLayout(row([stack([leaf(p"a"), leaf(p"x")], weight = 1.0),
                            leaf(p"b", weight = 1.0)]))
    let px = @[rect("a", 0, 0, 100, 100), rect("b", 100, 0, 100, 100)]
    check nearestDividerOf(l, px, (80.0, 50.0)).names("", 0, saRow)

  test "a point outside every region has no divider":
    check nearestDividerOf(nested, nestedPx, (500.0, 500.0)).isNone
    check nearestDividerOf(nested, nestedPx, (-1.0, 10.0)).isNone

  test "a lone pane has no divider":
    let l = initLayout(leaf(p"a"))
    check nearestDividerOf(l, @[rect("a", 0, 0, 100, 100)], (90.0, 90.0)).isNone

  test "a region the tree does not place (a docked band) has no divider":
    let px = twoAcrossPx & @[rect("dock", 200, 0, 50, 100)]
    check nearestDividerOf(twoAcross, px, (210.0, 50.0)).isNone

suite "the answer drives the divider drag":
  test "every answer starts beginResizeDivider":
    for at in [(80.0, 50.0), (10.0, 50.0)]:
      let a = nearestDividerOf(twoAcross, twoAcrossPx, at)
      check beginResizeDivider(twoAcross, a.get.containerPath, a.get.index).isSome
    for at in [(90.0, 40.0), (10.0, 40.0), (150.0, 95.0)]:
      let a = nearestDividerOf(nested, nestedPx, at)
      check beginResizeDivider(nested, a.get.containerPath, a.get.index).isSome

  test "over the unit regions, with reach and slack in that unit, the answer is the pixel one":
    let rs = unitRegionsOf(nested, 25)
    # The pixel layout is 200 x 100; the presses are the pixel ones scaled to
    # the unit square, with reach and slack chosen in that unit.
    check nearestDividerOf(nested, rs, (0.45, 0.4), reach = 0.32, slack = 0.24).names("0", 0, saRow)
    check nearestDividerOf(nested, rs, (0.05, 0.4), reach = 0.32, slack = 0.24).names("", 0, saColumn)
    check nearestDividerOf(nested, rs, (0.75, 0.95), reach = 0.32, slack = 0.24).names("", 0, saColumn)
