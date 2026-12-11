## test_layout_interaction_edges.nim — the edges of the interaction model's
## documented promises: a node path one step past the tree, the root band a
## front end names by its edge, the clamp on a resize share, and the
## legality of a drop that GoldenLayout's hit-test decided.
##
## Laws:
##
##   * `nodeAtPath` is "the node a path names, or nil": every node's path
##     round-trips through `nodePath`, and a child index one past the last
##     child names nothing — `nodeAtPath` is nil, `nodeInfoAtPath` is none,
##     and what a hit-test resolves through them (`dropTargetsFor`,
##     `hoveredTarget`, `beginResizeDivider`, `equalizeContainerCommand`)
##     offers nothing;
##   * `rootZoneOf(edge)` is the root band ON `edge`, a zone that names no
##     node: a pointer there hovers a `dtSplitRoot` on `edge`, drawn as that
##     band (`dropIndicationOf`), and committing it puts the dragged pane on
##     that side of the whole layout;
##   * `proposeShare` clamps a share into an open interval inside (0, 1),
##     symmetric about one half, "so a divider dragged to the border cannot
##     ask for a zero or an infinite weight": every share past a border asks
##     for that border's weight, in a one-node resize and in a divider drag
##     (where the pair's sum is kept);
##   * `targetOfGolden` names a target only when `apply` would accept its
##     command ("a highlighted target is always one that can be dropped
##     on"), over every decision GoldenLayout's port can name; for the one
##     pane of a layout and for a pane the layout does not hold every
##     decision names nothing, so `hoverGolden` highlights nothing and
##     `commit` issues nothing.

import std/[options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 30

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc nodePaths(n: LayoutNode; path: string; acc: var seq[string]) =
  ## Every node's path under `n`, depth first. Collects; asserts nothing.
  if n.isNil:
    return
  acc.add path
  if n.kind != lnPane:
    for i, c in n.children:
      nodePaths(c, childPathOf(path, i), acc)

proc decisionsOver(shown: Layout): seq[GoldenDrop] =
  ## Every decision GoldenLayout's port can name over the drag layout
  ## `shown`: a root side on each edge and, per stack (`goldenStackPaths`),
  ## a split on each edge, the centre, and a header index at every
  ## insertion point and one past the last.
  for edge in LayoutEdge:
    result.add GoldenDrop(kind: gdRootSide, edge: edge)
  for path in goldenStackPaths(shown):
    let node = nodeAtPath(shown.tree, path)
    let tabs = if node.kind == lnStack: node.children.len else: 1
    for edge in LayoutEdge:
      result.add GoldenDrop(kind: gdSplit, edge: edge, stackPath: path)
    result.add GoldenDrop(kind: gdCentre, stackPath: path)
    for index in 0 .. tabs + 1:
      result.add GoldenDrop(kind: gdHeader, stackPath: path, index: index)

func shareAt(weights: seq[float]; at: int): float =
  ## `weights[at]` as a fraction of the weights' sum.
  var total = 0.0
  for w in weights:
    total += w
  weights[at] / total

proc threeToOne(): Layout =
  ## Two panes in a row, weighted 3 : 1.
  initLayout(row([pane(paneEditor, "Editor", weight = 3.0),
                  pane(paneState, "State", weight = 1.0)]))

suite "nodeAtPath: the node a path names, or nothing":

  test "every node's path round-trips, and one past the last child names nothing":
    let tree = defaultReplayLayoutValue().tree
    var paths: seq[string] = @[]
    nodePaths(tree, "", paths)
    var roundTrip, pastEnd, noInfo = true
    for p in paths:
      inc lawChecks
      let node = nodeAtPath(tree, p)
      if node.isNil or nodePath(tree, node) != some(p):
        roundTrip = false
        continue
      # A container's child index `len` is one past its last child; a pane
      # has no child 0.
      let beyond = childPathOf(p, node.children.len)
      if not nodeAtPath(tree, beyond).isNil:
        pastEnd = false
      if nodeInfoAtPath(tree, beyond).isSome:
        noInfo = false
    # The default: a column, a row in it, a column in that, a stack in
    # that, and five panes.
    ck paths.len == 9
    ck roundTrip
    ck pastEnd
    ck noInfo
    ck nodeAtPath(tree, "-1").isNil and nodeAtPath(tree, "x").isNil

  test "a pointer, a divider or an equalize on a path past the tree offers nothing":
    let l = defaultReplayLayoutValue()
    let inner = nodeAtPath(l.tree, "1")
    let beyond = @[childPathOf("", l.tree.children.len),
                   childPathOf("1", inner.children.len)]
    var offered = 0
    for p in beyond:
      for zone in [dzTabStrip, dzCentre, dzLeftEdge, dzRightEdge, dzTopEdge,
                   dzBottomEdge]:
        inc lawChecks
        let at = LayoutPointer(path: p, zone: zone)
        offered += dropTargetsFor(l, paneEditor, at).len
        if hoveredTarget(l, paneEditor, at).isSome:
          inc offered
      if beginResizeDivider(l, p, 0).isSome:
        inc offered
      if equalizeContainerCommand(l, p).isSome:
        inc offered
    ck offered == 0
    # Positive control: one index earlier, the same calls find the row.
    ck beginResizeDivider(l, "1", 0).isSome and
       equalizeContainerCommand(l, "1").isSome

suite "rootZoneOf: the root band on the named edge":

  test "a pointer in rootZoneOf(edge) hovers a root split on that edge, and the drop lands on that side":
    let l = defaultReplayLayoutValue()
    let drag = beginDragTab(l, paneCalltrace)
    ck drag.isSome
    var zones: set[DropZone] = {}
    var hovers, drawn, lands = true
    for edge in LayoutEdge:
      inc lawChecks
      let zone = rootZoneOf(edge)
      zones.incl zone
      let hovering = drag.get.hoverAt(l, LayoutPointer(path: "", zone: zone))
      let t = hovering.hover
      if t.isNone or t.get.kind != dtSplitRoot or t.get.edge != edge or
         t.get.region.kind != drRootBand or t.get.region.side != edge:
        hovers = false
      let shown = dropIndicationOf(hovering)
      if shown.kind != diRootBand or shown.side != edge:
        drawn = false
      let cmd = commit(l, hovering)
      if cmd.isNone:
        lands = false
        continue
      let o = apply(l, cmd.get)
      if o.kind != loApplied:
        lands = false
        continue
      # The whole layout is split along the edge's axis, and the dragged
      # pane is its first child for the left and top edges, its last for
      # the right and bottom ones.
      let root = o.layout.tree
      let axis = if edge in {leLeft, leRight}: lnRow else: lnColumn
      if root.kind != axis or root.children.len < 2:
        lands = false
        continue
      let side = if edge in {leLeft, leTop}: root.children[0]
                 else: root.children[^1]
      if not side.contains(paneCalltrace):
        lands = false
    ck zones == {dzRootLeft, dzRootRight, dzRootTop, dzRootBottom}
    ck hovers
    ck drawn
    ck lands

suite "proposeShare: a share is clamped inside the open unit interval":

  test "a share at or past either border asks for neither a zero nor an infinite weight":
    let l = threeToOne()
    let resize = beginResize(l, paneEditor)
    ck resize.isSome
    var finite, inside = true
    for share in [-5.0, 0.0, 1e-9, 0.5, 1.0 - 1e-9, 1.0, 7.0]:
      inc lawChecks
      let w = resize.get.proposeShare(l, share).proposed
      if not (w[0] > 0.0 and w[0] < Inf):
        finite = false
      let s = shareAt(w, 0)
      if not (s > 0.0 and s < 1.0):
        inside = false
    ck finite
    ck inside
    # Every share past a border asks for that border's weight, and the two
    # borders mirror each other about one half.
    let low = resize.get.proposeShare(l, 0.0).proposed
    let high = resize.get.proposeShare(l, 1.0).proposed
    ck resize.get.proposeShare(l, -5.0).proposed == low
    ck resize.get.proposeShare(l, 7.0).proposed == high
    ck abs(shareAt(low, 0) + shareAt(high, 0) - 1.0) < 1e-9
    # A release at the border commits that same finite weight.
    let cmd = commit(l, resize.get.proposeShare(l, 1.0))
    ck cmd.isSome and cmd.get.weightValue == high[0]

  test "in a divider drag a border share keeps both sides and the pair's sum":
    let l = threeToOne()
    let drag = beginResizeDivider(l, "", 0)
    ck drag.isSome
    var kept = true
    for share in [-5.0, 0.0, 1.0, 7.0]:
      inc lawChecks
      let w = drag.get.proposeShare(l, share).proposed
      if not (w[0] > 0.0 and w[1] > 0.0 and w[0] < Inf and w[1] < Inf) or
         abs(w[0] + w[1] - 4.0) > 1e-9:
        kept = false
    ck kept
    ck drag.get.proposeShare(l, 7.0).proposed ==
       drag.get.proposeShare(l, 1.0).proposed

suite "targetOfGolden: a highlighted target is one apply accepts":

  test "the one pane of a layout: every decision names nothing, highlights nothing and commits nothing":
    let l = initLayout(pane(paneEditor, "Editor"))
    # The last pane cannot be lifted out: the drag layout still holds it.
    let shown = dragLayoutFor(l, paneEditor)
    let drag = beginDragTab(l, paneEditor)
    ck drag.isSome
    let decisions = decisionsOver(shown)
    var named = 0
    for drop in decisions:
      inc lawChecks
      if targetOfGolden(l, shown, paneEditor, drop).isSome:
        inc named
      let hovering = drag.get.hoverGolden(l, shown, drop)
      if hovering.hover.isSome or dropIndicationOf(hovering).kind != diNone or
         commit(l, hovering).isSome:
        inc named
    # Four root sides; on the one pane four splits, the centre, and the
    # header before it, after it and one past that.
    ck decisions.len == 12
    ck named == 0

  test "a pane the layout does not hold is dropped nowhere":
    let l = defaultReplayLayoutValue()
    let shown = dragLayoutFor(l, paneScratchpad)
    let decisions = decisionsOver(shown)
    var named = 0
    for drop in decisions:
      inc lawChecks
      if targetOfGolden(l, shown, paneScratchpad, drop).isSome:
        inc named
    ck decisions.len > 0
    ck named == 0

  test "over every source and every decision, a named target's command is one apply accepts":
    let docked = block:
      let o = apply(defaultReplayLayoutValue(), cmdDock(paneEventLog, leBottom))
      if o.kind == loApplied: o.layout else: defaultReplayLayoutValue()
    var named, refused = 0
    for l in [initLayout(pane(paneEditor, "Editor")),
              defaultReplayLayoutValue(), docked]:
      for source in allPaneIds(l):
        let shown = dragLayoutFor(l, source)
        for drop in decisionsOver(shown):
          inc lawChecks
          let t = targetOfGolden(l, shown, source, drop)
          if t.isNone:
            continue
          inc named
          let cmd = commandFor(l, source, t.get)
          if cmd.isNone or apply(l, cmd.get).kind == loRefused:
            inc refused
    ck docked.docked.len == 1
    ck named > 0
    ck refused == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
