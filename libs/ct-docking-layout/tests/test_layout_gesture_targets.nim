## test_layout_gesture_targets.nim — WHICH region, pane, command or target
## the gesture queries choose, as each query's documentation states it.
##
## The gesture laws hold the queries to one another (an edge is an edge for
## every op); this suite holds each answer to its own documented choice, on
## the sample product's default arrangement:
##
##   * `treeArea` is the unit square less an open docked pane's band at its
##     edge, and `unitRegionsOf` tiles the unit square: the band at that edge,
##     the tree's regions in the rest, no two of them overlapping;
##   * `neighbourOf` takes, in order: a region strictly beyond the facing
##     edge, the nearest facing edge, the earliest in `preferred`, the least
##     distance between centres across the axis, the earlier region; a hidden
##     tab answers for its stack's region, and an open band is a neighbour;
##   * `moveCommandFor` splits the neighbour with the pane on its far side,
##     lifts a pane with no neighbour to that side of the whole layout, moves
##     a tab out of its stack, answers `maAtEdge` for the outermost region and
##     `maRefused` for a pane the tree does not hold;
##   * `resizeStepFor` moves the divider on the direction's side of the
##     nearest ancestor that has one, by `stepPercent` of that container's
##     total, clamped so the far side keeps `DividerMinShare`;
##   * `edgeQuery` answers with what it would do: focus with the neighbour as
##     `target`, swap with `cmdSwapPanes`, move and resize with their own
##     query's command, zoom with the next rung of the ladder; a swap with an
##     open band, or any op on a docked pane, is refused;
##   * `entryTarget` lands on the outermost region covering the entry point,
##     settles a tie on a boundary by `preferred` and then the earlier region,
##     falls back to the outermost region nearest the entry point, and is the
##     empty id when there are no regions.

import std/[options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 51

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Share = DefaultDockOpenSharePercent
  Step = 5.0
  Eps = 1e-9
  Edges = [leLeft, leRight, leTop, leBottom]

proc near(a, b: float): bool = abs(a - b) <= Eps

proc isAt(r: PaneRect; x, y, w, h: float): bool =
  near(r.x, x) and near(r.y, y) and near(r.w, w) and near(r.h, h)

proc rectOf(rs: seq[PaneRect]; id: PaneId): PaneRect =
  for r in rs:
    if r.id == id:
      return r
  doAssert false, "no region for " & $id

proc withOpenBand(edge: LayoutEdge): Layout =
  ## The sample default with Event Log docked at `edge` and shown open.
  let docked = apply(defaultReplayLayoutValue(), cmdDock(paneEventLog, edge))
  doAssert docked.kind == loApplied, $docked
  let opened = apply(docked.layout, cmdOpenDocked(paneEventLog))
  doAssert opened.kind == loApplied, $opened
  opened.layout

proc bandShare(): float = float(Share) / 100.0

proc expectedArea(edge: LayoutEdge): PaneRect =
  ## What `treeArea` documents: all of the unit square less the band.
  let s = bandShare()
  case edge
  of leLeft: PaneRect(x: s, y: 0.0, w: 1.0 - s, h: 1.0)
  of leRight: PaneRect(x: 0.0, y: 0.0, w: 1.0 - s, h: 1.0)
  of leTop: PaneRect(x: 0.0, y: s, w: 1.0, h: 1.0 - s)
  of leBottom: PaneRect(x: 0.0, y: 0.0, w: 1.0, h: 1.0 - s)

proc expectedBand(edge: LayoutEdge): PaneRect =
  let s = bandShare()
  case edge
  of leLeft: PaneRect(x: 0.0, y: 0.0, w: s, h: 1.0)
  of leRight: PaneRect(x: 1.0 - s, y: 0.0, w: s, h: 1.0)
  of leTop: PaneRect(x: 0.0, y: 0.0, w: 1.0, h: s)
  of leBottom: PaneRect(x: 0.0, y: 1.0 - s, w: 1.0, h: s)

proc overlap(a, b: PaneRect): float =
  ## The area two rectangles share.
  let w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
  let h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
  if w <= 0.0 or h <= 0.0: 0.0 else: w * h

proc tilesUnitSquare(rs: seq[PaneRect]): bool =
  ## Every region inside the unit square, no two overlapping, and together
  ## all of it.
  var total = 0.0
  for i, r in rs:
    if r.x < -Eps or r.y < -Eps or r.x + r.w > 1.0 + Eps or
        r.y + r.h > 1.0 + Eps:
      return false
    total += r.w * r.h
    for j in 0 ..< i:
      if overlap(r, rs[j]) > Eps:
        return false
  near(total, 1.0)

proc isSplit(c: LayoutCommand; target, moved: PaneId; axis: SplitAxis;
             side: SplitSide; root: bool): bool =
  c.kind == lcSplit and c.splitMovesPane and c.splitTarget == target and
    c.splitNewPane == moved and c.splitAxis == axis and
    c.splitSide == side and c.splitRoot == root

proc isDivider(c: LayoutCommand; target: PaneId; weight: float;
               side: SplitSide; level: int): bool =
  c.kind == lcSetWeight and c.weightTarget == target and
    near(c.weightValue, weight) and c.weightDivider == some(side) and
    c.weightLevel == level

proc isZoom(c: Option[LayoutCommand]; target: PaneId; mode: ZoomMode): bool =
  c.isSome and c.get.kind == lcSetZoom and c.get.zoomPane == target and
    c.get.zoomMode == mode

proc ask(l: Layout; p: PaneId; op: NestedOp; dir: Direction;
         preferred: openArray[PaneId] = []): EdgeAnswer =
  edgeQuery(l, p, op, dir, Share, Step, SamplePanes, preferred)

suite "unitRegionsOf: the unit square, less an open docked band, tiled":

  test "the tree takes the unit square less the band, at each edge":
    var areas, bands, tiled = true
    for edge in Edges:
      let l = withOpenBand(edge)
      let a = treeArea(l, Share)
      let want = expectedArea(edge)
      if not (near(a.x, want.x) and near(a.y, want.y) and near(a.w, want.w) and
              near(a.h, want.h)):
        areas = false
      let rs = unitRegionsOf(l, Share)
      let band = expectedBand(edge)
      if rs[^1].id != paneId(paneEventLog) or
          not rs[^1].isAt(band.x, band.y, band.w, band.h):
        bands = false
      if not tilesUnitSquare(rs):
        tiled = false
    ck areas
    ck bands
    ck tiled

  test "with nothing docked open the tree's regions are the whole square":
    let l = defaultReplayLayoutValue()
    let a = treeArea(l, Share)
    ck near(a.x, 0.0) and near(a.y, 0.0) and near(a.w, 1.0) and near(a.h, 1.0)
    let rs = unitRegionsOf(l, Share)
    ck rs.len == 4 and tilesUnitSquare(rs)
    # A stack is one region, shown by its active tab.
    ck rs.rectOf(paneId(paneState)).isAt(0.6, 0.55, 0.4, 0.45)

suite "neighbourOf: the pane one step in a direction":

  test "a pane beside an open band has the band as its neighbour":
    var all = true
    for (edge, start, dir) in [(leLeft, paneEditor, dirLeft),
                              (leRight, paneCalltrace, dirRight),
                              (leTop, paneDebugControls, dirUp),
                              (leBottom, paneEditor, dirDown)]:
      let l = withOpenBand(edge)
      if neighbourOf(l, start, dir, Share) != some(paneId(paneEventLog)):
        all = false
    ck all

  test "the nearest facing edge, then preferred, then the cross distance, then the earlier":
    let l = defaultReplayLayoutValue()
    # Call Trace and Variables share the edge facing Editor's right side and
    # are as far across; the earlier region wins, or the preferred one.
    ck neighbourOf(l, paneEditor, dirRight, Share) ==
       some(paneId(paneCalltrace))
    ck neighbourOf(l, paneEditor, dirRight, Share, [paneId(paneState)]) ==
       some(paneId(paneState))
    # Editor and Call Trace share the edge below Debug Controls; Editor's
    # centre is nearer across, unless Call Trace is preferred.
    ck neighbourOf(l, paneDebugControls, dirDown, Share) ==
       some(paneId(paneEditor))
    ck neighbourOf(l, paneDebugControls, dirDown, Share,
                   [paneId(paneCalltrace)]) == some(paneId(paneCalltrace))
    # A preference never reaches past the nearest facing edge.
    let three = initLayout(row([pane(paneEditor), pane(paneCalltrace),
                                pane(paneState)]))
    ck neighbourOf(three, paneEditor, dirRight, Share, [paneId(paneState)]) ==
       some(paneId(paneCalltrace))
    ck neighbourOf(three, paneState, dirLeft, Share) ==
       some(paneId(paneCalltrace))

  test "a hidden tab answers for its stack's region; at the edge there is none":
    let l = defaultReplayLayoutValue()
    ck neighbourOf(l, paneEventLog, dirUp, Share) == some(paneId(paneCalltrace))
    ck neighbourOf(l, paneEventLog, dirLeft, Share) == some(paneId(paneEditor))
    ck neighbourOf(l, paneDebugControls, dirUp, Share).isNone
    ck neighbourOf(l, paneShell, dirLeft, Share).isNone

suite "moveCommandFor: the command that moves a pane one step":

  test "past a neighbour, out to the layout's side, or at the edge":
    let l = defaultReplayLayoutValue()
    let past = moveCommandFor(l, paneEditor, dirRight, Share)
    ck past.kind == maCommand and past.command.isSome and
       past.command.get.isSplit(paneId(paneCalltrace), paneId(paneEditor),
                                saRow, ssAfter, root = false)
    # Nothing left of Editor, and Debug Controls spans the top: Editor is
    # lifted to the left side of the whole layout.
    let lifted = moveCommandFor(l, paneEditor, dirLeft, Share)
    ck lifted.kind == maCommand and lifted.command.isSome and
       lifted.command.get.isSplit(paneId(paneEditor), paneId(paneEditor),
                                  saRow, ssBefore, root = true)
    ck moveCommandFor(l, paneDebugControls, dirUp, Share).kind == maAtEdge

  test "a tab moved leaves its stack; a pane the tree does not hold is refused":
    let l = defaultReplayLayoutValue()
    let tab = moveCommandFor(l, paneEventLog, dirUp, Share)
    ck tab.kind == maCommand and tab.command.isSome and
       tab.command.get.isSplit(paneId(paneCalltrace), paneId(paneEventLog),
                               saColumn, ssBefore, root = false)
    let docked = withOpenBand(leRight)
    let refused = moveCommandFor(docked, paneEventLog, dirLeft, Share)
    ck refused.kind == maRefused and refused.problem.isSome and
       refused.problem.get.kind == lpPaneNotPlaced and
       refused.problem.get.id == some(paneId(paneEventLog))
    ck moveCommandFor(l, paneShell, dirLeft, Share).kind == maRefused

suite "resizeStepFor: the divider step towards a side":

  test "the nearest divider on that side moves by the step of its container":
    let l = defaultReplayLayoutValue()
    # Editor | (Call Trace / Variables): the row's divider; the row totals 5.
    let grow = resizeStepFor(l, paneEditor, dirRight, Step)
    ck grow.isSome and grow.get.isDivider(paneId(paneEditor), 3.25, ssAfter, 0)
    let shrink = resizeStepFor(l, paneEditor, dirRight, Step, grow = false)
    ck shrink.isSome and
       shrink.get.isDivider(paneId(paneEditor), 2.75, ssAfter, 0)
    # Editor's upper divider belongs to the outer column (total 10), one
    # level above Editor's leaf.
    let up = resizeStepFor(l, paneEditor, dirUp, Step)
    ck up.isSome and up.get.isDivider(paneId(paneEditor), 9.5, ssBefore, 1)
    # A tab's region is its stack's: Variables' left divider is the row's,
    # two levels above the tab.
    let left = resizeStepFor(l, paneState, dirLeft, Step)
    ck left.isSome and left.get.isDivider(paneId(paneState), 2.25, ssBefore, 2)

  test "a step is clamped at DividerMinShare, and the outer edge has none":
    let l = defaultReplayLayoutValue()
    let huge = resizeStepFor(l, paneEditor, dirRight, 100.0)
    ck huge.isSome and huge.get.isDivider(paneId(paneEditor),
                                          5.0 - DividerMinShare * 5.0,
                                          ssAfter, 0)
    ck resizeStepFor(l, paneEditor, dirLeft, Step).isNone
    ck resizeStepFor(l, paneShell, dirLeft, Step).isNone

suite "edgeQuery: an inside answer says what the layout would do":

  test "focus answers the neighbour as its target; swap answers the swap":
    let l = defaultReplayLayoutValue()
    let n = neighbourOf(l, paneEditor, dirRight, Share)
    let focus = ask(l, paneEditor, noFocus, dirRight)
    ck focus.kind == eaInside and focus.target == n and focus.command.isNone
    let swap = ask(l, paneEditor, noSwap, dirRight)
    ck swap.kind == eaInside and swap.target.isNone and swap.command.isSome and
       swap.command.get.kind == lcSwapPanes and
       swap.command.get.swapA == paneId(paneEditor) and
       swap.command.get.swapB == paneId(paneCalltrace)
    # The caller's recently-used order reaches the answer.
    let preferred = ask(l, paneEditor, noFocus, dirRight, [paneId(paneState)])
    ck preferred.target == some(paneId(paneState))

  test "focus may enter an open band; a swap with it, or any op on it, is refused":
    let l = withOpenBand(leRight)
    let focus = ask(l, paneCalltrace, noFocus, dirRight)
    ck focus.kind == eaInside and focus.target == some(paneId(paneEventLog))
    let swap = ask(l, paneCalltrace, noSwap, dirRight)
    ck swap.kind == eaRefused and swap.command.isNone and
       swap.problem.isSome and swap.problem.get.kind == lpPaneNotPlaced and
       swap.problem.get.id == some(paneId(paneEventLog))
    let docked = ask(l, paneEventLog, noFocus, dirLeft)
    ck docked.kind == eaRefused and docked.problem.isSome and
       docked.problem.get.id == some(paneId(paneEventLog))

  test "move and resize answer their own query's command":
    let l = defaultReplayLayoutValue()
    let move = ask(l, paneEditor, noMove, dirRight)
    let own = moveCommandFor(l, paneEditor, dirRight, Share)
    ck move.kind == eaInside and move.command.isSome and
       $move.command.get == $own.command.get
    let grow = ask(l, paneEditor, noResizeGrow, dirRight)
    ck grow.kind == eaInside and grow.command.isSome and
       $grow.command.get == $resizeStepFor(l, paneEditor, dirRight, Step).get
    let shrink = ask(l, paneEditor, noResizeShrink, dirRight)
    ck shrink.kind == eaInside and shrink.command.isSome and
       $shrink.command.get ==
         $resizeStepFor(l, paneEditor, dirRight, Step, grow = false).get

  test "zoom climbs the ladder from the region to the window, then is at the edge":
    let l = defaultReplayLayoutValue()
    ck ask(l, paneEditor, noZoom, dirLeft).command.isZoom(paneId(paneEditor),
                                                          zmRegion)
    let region = apply(l, cmdSetZoom(paneEditor, zmRegion))
    doAssert region.kind == loApplied
    ck ask(region.layout, paneEditor, noZoom, dirLeft).command.isZoom(
      paneId(paneEditor), zmWindow)
    let window = apply(l, cmdSetZoom(paneEditor, zmWindow))
    doAssert window.kind == loApplied
    ck ask(window.layout, paneEditor, noZoom, dirLeft).kind == eaAtEdge

suite "entryTarget: where focus lands when it comes into the layout":

  test "the outermost region covering the entry point":
    let rs = unitRegionsOf(defaultReplayLayoutValue(), Share)
    let calltrace = rs.rectOf(paneId(paneCalltrace))
    let middle = calltrace.y + calltrace.h / 2
    ck entryTarget(rs, dirRight, middle) == paneId(paneCalltrace)
    ck entryTarget(rs, dirRight, middle, [paneId(paneState)]) ==
       paneId(paneCalltrace)
    ck entryTarget(rs, dirDown, 0.3) == paneId(paneEditor)

  test "a tie on a boundary goes to preferred, then to the earlier region":
    let rs = unitRegionsOf(defaultReplayLayoutValue(), Share)
    let calltrace = rs.rectOf(paneId(paneCalltrace))
    let boundary = calltrace.y + calltrace.h
    ck entryTarget(rs, dirRight, boundary) == paneId(paneCalltrace)
    ck entryTarget(rs, dirRight, boundary, [paneId(paneState)]) ==
       paneId(paneState)

  test "with no region covering the entry point, the nearest outermost one":
    let rs = unitRegionsOf(defaultReplayLayoutValue(), Share)
    ck entryTarget(rs, dirLeft, 1.5) == paneId(paneEditor)
    ck entryTarget(rs, dirDown, -0.5) == paneId(paneEditor)
    ck entryTarget(rs, dirDown, 2.0) == paneId(paneState)
    ck entryTarget(newSeq[PaneRect](), dirLeft, 0.5).isEmpty

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
