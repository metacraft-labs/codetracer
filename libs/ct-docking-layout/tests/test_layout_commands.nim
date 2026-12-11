## test_layout_commands.nim — what the layout commands promise about the
## shares, titles, axes and open state they leave behind, and what
## `validate` reports about a stack's active tab.
##
## Laws, each over a small layout of the sample product's panes:
##
##   * `cmdEqualize` with `recursive` gives the named container and every
##     row and column below it equal shares, each container keeping its
##     total, and never reaches up past the named one; without it only the
##     named container's children change;
##   * a non-moving `cmdSplit` whose new pane comes from outside the product
##     (`fromOutside`) needs the vocabulary's OPEN namespace: an id spelled
##     like one of the product's own panes is refused by kind
##     (`lpUnknownPane`), while the product itself may split that pane in;
##   * `cmdSplitRootMove` along the root's own axis joins the root at that
##     end, the newcomer taking HALF of the end sibling's share and every
##     other sibling keeping its share;
##   * `cmdDock` records the share the pane had (`DockedPane.weight`; 0 when
##     it had none), a save and restore keeps it, and `cmdRestoreDocked`
##     gives it back;
##   * `cmdCloseDocked` collapses only the pane it names: closing a pane that
##     is already collapsed is `loNoOp` and leaves the open one open, while
##     `cmdOpenDocked` closes any other open docked pane;
##   * `cmdSwapPanes` trades the occupants, each pane keeping its own title,
##     while each position keeps its weight — between two regions and
##     between two tabs of one stack;
##   * `cmdUnstack` spreads the tabs into a row for `saRow` and a column for
##     `saColumn`, in tab order, with equal shares;
##   * `cmdRotateSiblings` forward moves the last child to the front and
##     backward the first child to the back, weights travelling with them —
##     a row's children and (level -1) a stack's tabs alike;
##   * `validate` reports `lpActiveIndexOutOfRange` for a stack whose active
##     tab does not exist, at either end, and not for its last tab.

import std/[options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 58

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Eps = 1e-9

# ---------------------------------------------------------------------------
# Readers. Plain procs that compute values; every assertion stays a `ck` in a
# test body.
# ---------------------------------------------------------------------------

proc near(a, b: float): bool = abs(a - b) < Eps

proc near(a, b: seq[float]): bool =
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if not near(a[i], b[i]):
      return false
  true

proc shares(n: LayoutNode): seq[float] =
  ## Each child's share of `n`'s axis: its effective weight over the total,
  ## the proportion a renderer divides the container's extent in.
  var total = 0.0
  for c in n.children:
    total += effectiveWeight(c)
  for c in n.children:
    result.add effectiveWeight(c) / total

proc childTotal(n: LayoutNode): float =
  ## What `n`'s children's effective weights add up to.
  for c in n.children:
    result += effectiveWeight(c)

proc equalShares(n: LayoutNode): bool =
  ## Every child of `n` takes the same share.
  let s = shares(n)
  for x in s:
    if not near(x, s[0]):
      return false
  true

proc childIds(n: LayoutNode): seq[PaneId] =
  ## The ids of `n`'s children, in order (empty for a container child).
  for c in n.children:
    result.add c.id

proc childWeights(n: LayoutNode): seq[float] =
  for c in n.children:
    result.add c.weight

proc ids(kinds: openArray[PaneKind]): seq[PaneId] =
  for k in kinds:
    result.add paneId(k)

proc openId(l: Layout): Option[PaneId] =
  ## The docked pane shown open, by id.
  let d = l.openDocked
  if d.isSome: some(d.get.id) else: none(PaneId)

proc problemKinds(n: LayoutNode): seq[LayoutProblemKind] =
  for p in validate(n, SamplePanes):
    result.add p.kind

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

proc nestedUnequal(): Layout =
  ## Three levels, none of them equal: Editor 3 beside a column (share 1) of
  ## Call Trace 1 over a row (share 3) of State 1 beside Flow 3.
  initLayout(row([
    pane(paneEditor, "Editor", weight = 3.0),
    column([pane(paneCalltrace, "Call Trace", weight = 1.0),
            row([pane(paneState, "State", weight = 1.0),
                 pane(paneFlow, "Flow", weight = 3.0)], weight = 3.0)],
           weight = 1.0)]))

proc twoDocked(): Layout =
  ## Editor and State placed; Call Trace and Event Log docked on the left
  ## strip, both collapsed.
  initLayout(row([pane(paneEditor, "Editor"), pane(paneState, "State")]), @[
    DockedPane(id: paneId(paneCalltrace), title: "Call Trace", edge: leLeft,
               order: 0),
    DockedPane(id: paneId(paneEventLog), title: "Event Log", edge: leLeft,
               order: 1)])

const Tabs = [paneState, paneEventLog, paneFlow]

proc threeTabs(): Layout =
  ## Editor beside a three-tab stack, the middle tab shown.
  initLayout(row([
    pane(paneEditor, "Editor", weight = 2.0),
    stack([pane(paneState, "State"), pane(paneEventLog, "Event Log"),
           pane(paneFlow, "Flow")], activeIndex = 1, weight = 1.0)]))

proc spreadAlong(t: LayoutNode; kind: LayoutNodeKind): bool =
  ## Whether the three `Tabs` sit side by side in ONE container of `kind`,
  ## in tab order, with one equal share each.
  var order: seq[PaneId] = @[]
  for id in allPaneIds(t):
    if id in ids(Tabs):
      order.add id
  if order != ids(Tabs):
    return false
  let holder = parentOf(t, t.find(Tabs[0]))
  if holder.isNil or holder.kind != kind:
    return false
  let w = effectiveWeight(t.find(Tabs[0]))
  for k in Tabs:
    let leaf = t.find(k)
    if parentOf(t, leaf) != holder or not near(effectiveWeight(leaf), w):
      return false
  true

proc threeInARow(): Layout =
  initLayout(row([pane(paneEditor, "Editor", weight = 1.0),
                  pane(paneState, "State", weight = 2.0),
                  pane(paneCalltrace, "Call Trace", weight = 3.0)]))

# ---------------------------------------------------------------------------

suite "cmdEqualize: recursive reaches every container below the named one":

  test "a recursive equalize gives each nested row and column equal shares":
    let l = nestedUnequal()
    let o = apply(l, cmdEqualize(paneEditor, 0, recursive = true))
    ck o.kind == loApplied
    let root = o.layoutOr(l).tree
    let inner = root.children[1]
    let innermost = inner.children[1]
    # The named row, and every container below it, each end with equal
    # shares and the total they had.
    ck equalShares(root) and near(childTotal(root), childTotal(l.tree))
    ck equalShares(inner) and
       near(childTotal(inner), childTotal(l.tree.children[1]))
    ck equalShares(innermost) and
       near(childTotal(innermost),
            childTotal(l.tree.children[1].children[1]))
    # Equal all the way down already: the same command again changes nothing.
    ck apply(o.layoutOr(l),
             cmdEqualize(paneEditor, 0, recursive = true)).kind == loNoOp

  test "without recursive only the named container's children change":
    let l = nestedUnequal()
    let o = apply(l, cmdEqualize(paneEditor, 0))
    ck o.kind == loApplied
    let root = o.layoutOr(l).tree
    ck equalShares(root)
    ck near(shares(root.children[1]), shares(l.tree.children[1]))
    ck near(shares(root.children[1].children[1]),
            shares(l.tree.children[1].children[1]))

  test "a recursive equalize reaches down from the named container, never up":
    # Level 0 above State is the innermost row: it comes out equal, and the
    # column and the row above it keep their shares.
    let l = nestedUnequal()
    let o = apply(l, cmdEqualize(paneState, 0, recursive = true))
    ck o.kind == loApplied
    let root = o.layoutOr(l).tree
    ck equalShares(root.children[1].children[1])
    ck near(shares(root.children[1]), shares(l.tree.children[1])) and
       near(shares(root), shares(l.tree))

suite "cmdSplit from outside the product: only the open namespace":

  test "an outside id spelled like one of the product's own panes is refused":
    let l = initLayout(row([pane(paneEditor, "Editor"),
                            pane(paneState, "State")]))
    let claimed = apply(l, cmdSplit(paneEditor, paneId("calltrace"), saColumn,
                                    fromOutside = true))
    ck claimed.kind == loRefused and
       claimed.problem.kind == lpUnknownPane and
       claimed.problem.id == some(paneId("calltrace"))
    # The refusal is about where the id came from, not about the id: the
    # product splits its own pane in, and a well-formed outside id is split
    # in too.
    let own = apply(l, cmdSplit(paneEditor, paneCalltrace, saColumn))
    ck own.kind == loApplied and own.layout.tree.contains(paneCalltrace)
    let outside = apply(l, cmdSplit(paneEditor, paneId("acme/graph"), saColumn,
                                    fromOutside = true))
    ck outside.kind == loApplied and
       outside.layout.tree.contains(paneId("acme/graph"))

suite "cmdSplitRootMove along the root's axis: half of the end sibling":

  test "a pane dropped before the root row takes half of the first sibling's share":
    # Once Call Trace leaves it, the column collapses onto State, so the root
    # row the drop joins is Editor 3 : State 1 — Editor holds three quarters.
    let l = initLayout(row([
      pane(paneEditor, "Editor", weight = 3.0),
      column([pane(paneState, "State"), pane(paneCalltrace, "Call Trace")],
             weight = 1.0)]))
    let o = apply(l, cmdSplitRootMove(paneCalltrace, saRow, ssBefore))
    ck o.kind == loApplied
    let root = o.layoutOr(l).tree
    ck root.kind == lnRow and
       childIds(root) == ids([paneCalltrace, paneEditor, paneState])
    # Call Trace and Editor split Editor's three quarters; State keeps its own.
    ck near(shares(root), @[0.375, 0.375, 0.25])

  test "a docked pane dropped after the root row takes half of the last sibling's share":
    let l = initLayout(row([pane(paneEditor, "Editor", weight = 3.0),
                            pane(paneState, "State", weight = 1.0)]), @[
      DockedPane(id: paneId(paneCalltrace), title: "Call Trace", edge: leLeft,
                 order: 0)])
    let o = apply(l, cmdSplitRootMove(paneCalltrace, saRow, ssAfter))
    ck o.kind == loApplied
    let after = o.layoutOr(l)
    ck after.docked.len == 0 and
       childIds(after.tree) == ids([paneEditor, paneState, paneCalltrace])
    ck near(shares(after.tree), @[0.75, 0.125, 0.125])

suite "cmdDock and cmdRestoreDocked: the pane's share goes with it":

  test "docking records the pane's share, a save keeps it, a restore gives it back":
    let l = initLayout(row([pane(paneEditor, "Editor", weight = 3.0),
                            pane(paneState, "State", weight = 1.0),
                            pane(paneCalltrace, "Call Trace", weight = 2.0)]))
    let d = apply(l, cmdDock(paneCalltrace, leBottom))
    ck d.kind == loApplied
    let docked = d.layoutOr(l)
    ck docked.docked.len == 1 and docked.docked[0].weight == 2.0
    let reloaded = restoreLayoutDocument(saveLayout(docked))
    ck reloaded.docked.len == 1 and reloaded.docked[0].weight == 2.0
    let r = apply(docked, cmdRestoreDocked(paneCalltrace))
    ck r.kind == loApplied
    let back = r.layoutOr(docked).tree.find(paneCalltrace)
    ck not back.isNil and back.weight == 2.0

  test "a tab, which has no share of its own, is docked with none":
    let l = defaultReplayLayoutValue()
    let d = apply(l, cmdDock(paneEventLog, leBottom))
    ck d.kind == loApplied and d.layout.docked.len == 1 and
       d.layout.docked[0].weight == 0.0

suite "cmdOpenDocked and cmdCloseDocked: one docked pane open at a time":

  test "closing a pane that is already collapsed is a no-op and leaves the open one open":
    let l = twoDocked()
    let opened = apply(l, cmdOpenDocked(paneCalltrace)).layoutOr(l)
    ck opened.openId == some(paneId(paneCalltrace))
    let other = apply(opened, cmdCloseDocked(paneEventLog))
    ck other.kind == loNoOp
    ck other.layoutOr(opened).openId == some(paneId(paneCalltrace))

  test "closing the open pane collapses it; opening another closes the first":
    let l = twoDocked()
    let opened = apply(l, cmdOpenDocked(paneCalltrace)).layoutOr(l)
    let closed = apply(opened, cmdCloseDocked(paneCalltrace))
    ck closed.kind == loApplied and closed.layoutOr(opened).openId.isNone
    let switched = apply(opened, cmdOpenDocked(paneEventLog))
    ck switched.kind == loApplied
    let s = switched.layoutOr(opened)
    ck s.openId == some(paneId(paneEventLog)) and not s.docked[0].open

suite "cmdSwapPanes: the occupants trade, the positions stay":

  test "each pane keeps its own title, and each position keeps its weight":
    let l = initLayout(row([pane(paneEditor, "Editor", weight = 3.0),
                            pane(paneState, "Variables", weight = 1.0)]))
    let o = apply(l, cmdSwapPanes(paneEditor, paneState))
    ck o.kind == loApplied
    let t = o.layoutOr(l).tree
    ck childIds(t) == ids([paneState, paneEditor])
    ck childWeights(t) == @[3.0, 1.0]
    ck t.find(paneState).title == "Variables" and
       t.find(paneEditor).title == "Editor"

  test "within one stack the two tabs trade places, each with its own title":
    let l = defaultReplayLayoutValue()    # the stack: Variables | Event Log
    let o = apply(l, cmdSwapPanes(paneState, paneEventLog))
    ck o.kind == loApplied
    let t = o.layoutOr(l).tree
    let tabs = parentOf(t, t.find(paneState))
    ck tabs.kind == lnStack and childIds(tabs) == ids([paneEventLog, paneState])
    ck tabs.children[0].title == "Event Log" and
       tabs.children[1].title == "Variables"

suite "cmdUnstack: the tabs spread along the axis asked for":

  test "saRow spreads the tabs side by side, in tab order, with equal shares":
    let l = threeTabs()
    let o = apply(l, cmdUnstack(paneEventLog, saRow))
    ck o.kind == loApplied
    ck spreadAlong(o.layoutOr(l).tree, lnRow)

  test "saColumn spreads the tabs one above another, in tab order, with equal shares":
    let l = threeTabs()
    let o = apply(l, cmdUnstack(paneEventLog, saColumn))
    ck o.kind == loApplied
    ck spreadAlong(o.layoutOr(l).tree, lnColumn)

suite "cmdRotateSiblings: which way forward and backward turn":

  test "forward moves the last child to the front, its weight with it":
    let l = threeInARow()
    let o = apply(l, cmdRotateSiblings(paneEditor, 0, forward = true))
    ck o.kind == loApplied
    let t = o.layoutOr(l).tree
    ck childIds(t) == ids([paneCalltrace, paneEditor, paneState])
    ck childWeights(t) == @[3.0, 1.0, 2.0]

  test "backward moves the first child to the back, its weight with it":
    let l = threeInARow()
    let o = apply(l, cmdRotateSiblings(paneEditor, 0, forward = false))
    ck o.kind == loApplied
    let t = o.layoutOr(l).tree
    ck childIds(t) == ids([paneState, paneCalltrace, paneEditor])
    ck childWeights(t) == @[2.0, 3.0, 1.0]

  test "a stack's tabs (level -1) rotate the same way":
    let l = threeTabs()
    let fwd = apply(l, cmdRotateSiblings(paneState, -1, forward = true))
    let back = apply(l, cmdRotateSiblings(paneState, -1, forward = false))
    ck fwd.kind == loApplied and back.kind == loApplied
    let f = fwd.layoutOr(l).tree
    let b = back.layoutOr(l).tree
    ck childIds(parentOf(f, f.find(paneState))) ==
       ids([paneFlow, paneState, paneEventLog])
    ck childIds(parentOf(b, b.find(paneState))) ==
       ids([paneEventLog, paneFlow, paneState])

suite "validate: a stack's active tab must exist":

  test "an active index at the tab count, or below zero, is reported":
    let tabs = @[pane(paneState, "State"), pane(paneEventLog, "Event Log")]
    ck lpActiveIndexOutOfRange in problemKinds(stack(tabs, activeIndex = 2))
    ck lpActiveIndexOutOfRange in problemKinds(stack(tabs, activeIndex = -1))
    # Inside a whole layout too, at the stack's own path.
    let l = initLayout(row([pane(paneEditor, "Editor"),
                            stack(tabs, activeIndex = 2)]))
    var paths: seq[string] = @[]
    for p in validate(l, {}):
      if p.kind == lpActiveIndexOutOfRange:
        paths.add p.path
    ck paths == @["1"] and not l.isValid({})

  test "the last tab, and the first, are tabs that exist":
    let tabs = @[pane(paneState, "State"), pane(paneEventLog, "Event Log")]
    ck problemKinds(stack(tabs, activeIndex = 1)).len == 0
    ck problemKinds(stack(tabs, activeIndex = 0)).len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
