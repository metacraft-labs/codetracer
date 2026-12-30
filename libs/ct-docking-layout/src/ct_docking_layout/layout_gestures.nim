## layout_gestures.nim — the arrangement gestures tiling window managers,
## multiplexers and editors share, as pure queries over a layout.
##
## Every gesture that CHANGES a layout is one `LayoutCommand` through
## `layout_model.apply` (swap, axis, tabbed ⇄ split, zoom, equalize, rotate
## and reverse are commands there). What lives here is the geometry that
## decides WHICH command a directional gesture means:
##
##   * `unitRegionsOf` — the regions a layout projects to over the unit
##     square, from its weights alone (no medium, no cells, no pixels);
##   * `neighbourOf` — the pane one step in a direction (`none`: at the edge);
##   * `moveCommandFor` — the command that moves a pane one step;
##   * `resizeStepFor` — the divider step that grows or shrinks a pane's
##     region towards a side;
##   * `edgeQuery` / `entryTarget` — the same answers in the shape a window
##     manager nesting this layout asks them: can the app do it, or is it at
##     its edge, and which pane does focus land on when it comes in;
##   * `nearestDividerOf` — which divider a modifier right-drag inside a pane
##     resizes (Layout-Gestures §5.5, §7.1a).
##
## Each takes regions OR derives them: a front end passes the rectangles it
## painted (any unit — cells, pixels), so the answer matches what the user
## sees; a caller with nothing painted (a window manager, a test) uses the
## unit regions. Pure: no focus history (a caller passes `preferred`, its
## most-recently-used panes first), no clock, no configuration — the step of
## a keyboard resize and the default share of an open dock are parameters.

import std/[options]

import ./layout_model
import ./layout_interaction

type
  Direction* = enum
    dirLeft = "left"
    dirRight = "right"
    dirUp = "up"
    dirDown = "down"

  PaneRect* = object
    ## One painted region: the pane it shows (a stack's ACTIVE tab) and where
    ## it is, in the caller's unit. `x` grows rightwards, `y` downwards.
    id*: PaneId
    x*, y*, w*, h*: float

  MoveAnswerKind* = enum
    maCommand
      ## `command` is one existing command that performs the move.
    maAtEdge
      ## The pane already spans that side of the layout: nothing inside the
      ## layout can move it further.
    maRefused
      ## `problem` says why (the pane is docked or absent).

  MoveAnswer* = object
    kind*: MoveAnswerKind
    command*: Option[LayoutCommand]
    problem*: Option[LayoutProblem]

  NestedOp* = enum
    noFocus = "focus"
    noMove = "move"
    noSwap = "swap"
    noResizeGrow = "resize-grow"
    noResizeShrink = "resize-shrink"
    noZoom = "zoom"
      ## Direction ignored.

  EdgeAnswerKind* = enum
    eaInside = "inside"
      ## The layout can do it; `command` (or `target`, for `noFocus`) says
      ## what it would do.
    eaAtEdge = "at-edge"
      ## Nothing inside the layout can do it on that side: pass it outwards.
    eaRefused = "refused"
      ## The layout will not do it, and whoever asked should not either.

  EdgeAnswer* = object
    kind*: EdgeAnswerKind
    command*: Option[LayoutCommand]
    target*: Option[PaneId]
    problem*: Option[LayoutProblem]

const
  Eps = 1e-9
    ## Region coordinates are sums of quotients; two edges closer than this
    ## are the same edge.
  DividerMinShare* = 0.02
    ## The smallest share of its container a region keeps when a keyboard
    ## resize step is clamped — the same floor a divider drag keeps
    ## (`layout_interaction`).

func axisOf*(dir: Direction): SplitAxis =
  ## The axis a direction moves along: a row for left and right.
  if dir in {dirLeft, dirRight}: saRow else: saColumn

func farSide*(dir: Direction): SplitSide =
  ## The side of a split that lies in `dir`.
  if dir in {dirLeft, dirUp}: ssBefore else: ssAfter

# ---------------------------------------------------------------------------
# Unit regions
# ---------------------------------------------------------------------------

proc treeRegions(node: LayoutNode; x, y, w, h: float;
                 into: var seq[PaneRect]) =
  if node.isNil:
    return
  case node.kind
  of lnPane:
    into.add PaneRect(id: node.id, x: x, y: y, w: w, h: h)
  of lnStack:
    if node.activeIndex >= 0 and node.activeIndex < node.children.len:
      into.add PaneRect(id: node.children[node.activeIndex].id,
                        x: x, y: y, w: w, h: h)
  of lnRow, lnColumn:
    var total = 0.0
    for c in node.children:
      total += effectiveWeight(c)
    var at = 0.0
    for c in node.children:
      let part = effectiveWeight(c) / total
      if node.kind == lnRow:
        treeRegions(c, x + at * w, y, part * w, h, into)
      else:
        treeRegions(c, x, y + at * h, w, part * h, into)
      at += part

proc treeArea*(layout: Layout; defaultDockShare: int):
    tuple[x, y, w, h: float] =
  ## The part of the unit square the TREE takes: all of it, less an open
  ## docked pane's band (`openSharePercent`) at its edge.
  result = (0.0, 0.0, 1.0, 1.0)
  let open = layout.openDocked
  if open.isSome:
    let share = float(open.get.openSharePercent(defaultDockShare)) / 100.0
    case open.get.edge
    of leLeft: result = (share, 0.0, 1.0 - share, 1.0)
    of leRight: result = (0.0, 0.0, 1.0 - share, 1.0)
    of leTop: result = (0.0, share, 1.0, 1.0 - share)
    of leBottom: result = (0.0, 0.0, 1.0, 1.0 - share)

proc unitRegionsOf*(layout: Layout; defaultDockShare: int): seq[PaneRect] =
  ## The regions `layout` projects to over the unit square, in projection
  ## order: each placed region (a stack's active tab), and an open docked
  ## pane's band. Derived from the weights in floating point; collapsed dock
  ## labels and hidden tabs are no region. Zoom is not applied — directional
  ## gestures use the unzoomed geometry, so a direction means the same pane
  ## zoomed or not.
  let area = treeArea(layout, defaultDockShare)
  treeRegions(layout.tree, area.x, area.y, area.w, area.h, result)
  let open = layout.openDocked
  if open.isSome:
    let share = float(open.get.openSharePercent(defaultDockShare)) / 100.0
    let r =
      case open.get.edge
      of leLeft: PaneRect(x: 0.0, y: 0.0, w: share, h: 1.0)
      of leRight: PaneRect(x: 1.0 - share, y: 0.0, w: share, h: 1.0)
      of leTop: PaneRect(x: 0.0, y: 0.0, w: 1.0, h: share)
      of leBottom: PaneRect(x: 0.0, y: 1.0 - share, w: 1.0, h: share)
    var withId = r
    withId.id = open.get.id
    result.add withId

# ---------------------------------------------------------------------------
# N2 — the neighbour in a direction
# ---------------------------------------------------------------------------

func isBeyond(dir: Direction; cur, other: PaneRect): bool =
  ## `other` lies STRICTLY on `dir`'s side of `cur`.
  case dir
  of dirLeft: other.x + other.w <= cur.x + Eps
  of dirRight: other.x >= cur.x + cur.w - Eps
  of dirUp: other.y + other.h <= cur.y + Eps
  of dirDown: other.y >= cur.y + cur.h - Eps

func nearness(dir: Direction; other: PaneRect): float =
  ## Larger is nearer to the facing edge.
  case dir
  of dirLeft: other.x + other.w
  of dirRight: -other.x
  of dirUp: other.y + other.h
  of dirDown: -other.y

func crossDistance(dir: Direction; cur, other: PaneRect): float =
  case dir
  of dirLeft, dirRight: abs((cur.y + cur.h / 2) - (other.y + other.h / 2))
  of dirUp, dirDown: abs((cur.x + cur.w / 2) - (other.x + other.w / 2))

func rankIn(preferred: openArray[PaneId]; id: PaneId): int =
  for i, p in preferred:
    if p == id:
      return i
  preferred.len

proc neighbourIndex*(regions: openArray[PaneRect]; fromIndex: int;
                     dir: Direction;
                     preferred: openArray[PaneId] = []): int =
  ## The index of the region one step `dir` of `regions[fromIndex]`, or -1.
  ## The rule, in order: strictly beyond the facing edge; the nearest facing
  ## edge; among those tied there, the earliest in `preferred` (a caller's
  ## most-recently-used panes, first first); then the least distance between
  ## centres across the axis; then the earlier region. With `preferred`
  ## empty this is exactly the terminal's directional focus.
  if fromIndex < 0 or fromIndex >= regions.len:
    return -1
  let cur = regions[fromIndex]
  result = -1
  for i, r in regions:
    if i == fromIndex or not isBeyond(dir, cur, r):
      continue
    if result < 0:
      result = i
      continue
    let b = regions[result]
    let na = nearness(dir, b)
    let nb = nearness(dir, r)
    if nb > na + Eps:
      result = i
    elif abs(nb - na) <= Eps:
      let pa = rankIn(preferred, b.id)
      let pb = rankIn(preferred, r.id)
      if pb < pa:
        result = i
      elif pb == pa and
           crossDistance(dir, cur, r) < crossDistance(dir, cur, b) - Eps:
        result = i

proc indexOfPane(regions: openArray[PaneRect]; id: PaneId): int =
  for i, r in regions:
    if r.id == id:
      return i
  -1

proc representative(layout: Layout; pane: PaneId): PaneId =
  ## The id that stands for `pane`'s region in its regions: itself, or its
  ## stack's active tab when it is a hidden tab.
  let leaf = layout.tree.find(pane)
  if leaf.isNil:
    return pane
  let parent = parentOf(layout.tree, leaf)
  if not parent.isNil and parent.kind == lnStack and
      parent.activeIndex >= 0 and parent.activeIndex < parent.children.len:
    parent.children[parent.activeIndex].id
  else:
    pane

proc neighbourOf*(regions: openArray[PaneRect]; pane: PaneId; dir: Direction;
                  preferred: openArray[PaneId] = []): Option[PaneId] =
  ## The pane one step `dir` of `pane`'s region in the caller's painted
  ## `regions`; `none` at the edge (or when `pane` is not among them).
  let i = neighbourIndex(regions, indexOfPane(regions, pane), dir, preferred)
  if i < 0: none(PaneId) else: some(regions[i].id)

proc neighbourOf*(layout: Layout; pane: PaneId; dir: Direction;
                  defaultDockShare: int;
                  preferred: openArray[PaneId] = []): Option[PaneId] =
  ## `neighbourOf` over the layout's unit regions. A hidden tab answers for
  ## its stack's region.
  neighbourOf(unitRegionsOf(layout, defaultDockShare),
              representative(layout, pane), dir, preferred)

# ---------------------------------------------------------------------------
# N3 — moving a pane one step
# ---------------------------------------------------------------------------

proc refusal(kind: LayoutProblemKind; id: PaneId): LayoutProblem =
  LayoutProblem(kind: kind, path: "", id: some(id))

proc moveCommandFor*(layout: Layout; pane: PaneId; dir: Direction;
                     defaultDockShare: int): MoveAnswer =
  ## The command that moves `pane` one step `dir` (i3's `move`), over the
  ## layout's unit regions:
  ##
  ##   * a neighbour in `dir`: split it with the pane on its far side
  ##     (`cmdSplitMove`) — the pane passes it;
  ##   * no neighbour, and the pane's region does not span that whole side of
  ##     the layout: lift it out to that side of the whole layout
  ##     (`cmdSplitRootMove`);
  ##   * otherwise it is the outermost region on that side: `maAtEdge`.
  ##
  ## A tab moved this way leaves its stack (JetBrains' *Split and Move*). A
  ## docked or absent pane is `maRefused` (`lpPaneNotPlaced`).
  if not layout.tree.contains(pane):
    return MoveAnswer(kind: maRefused,
                      problem: some(refusal(lpPaneNotPlaced, pane)))
  # Only placed regions are passed: an open docked band is not a place a
  # pane can be split into.
  var regions: seq[PaneRect] = @[]
  let area = treeArea(layout, defaultDockShare)
  treeRegions(layout.tree, area.x, area.y, area.w, area.h, regions)
  let me = representative(layout, pane)
  let n = neighbourOf(regions, me, dir)
  if n.isSome:
    return MoveAnswer(kind: maCommand, command: some(
      cmdSplitMove(n.get, pane, axisOf(dir), farSide(dir))))
  let r = regions[indexOfPane(regions, me)]
  let spans =
    case dir
    of dirLeft, dirRight:
      r.y <= area.y + Eps and r.y + r.h >= area.y + area.h - Eps
    of dirUp, dirDown:
      r.x <= area.x + Eps and r.x + r.w >= area.x + area.w - Eps
  if spans:
    MoveAnswer(kind: maAtEdge)
  else:
    MoveAnswer(kind: maCommand, command: some(
      cmdSplitRootMove(pane, axisOf(dir), farSide(dir))))

# ---------------------------------------------------------------------------
# N5 — keyboard resize
# ---------------------------------------------------------------------------

proc resizeStepFor*(layout: Layout; pane: PaneId; dir: Direction;
                    stepPercent: float; grow = true): Option[LayoutCommand] =
  ## The divider step that GROWS `pane`'s region towards `dir` (or, with
  ## `grow = false`, shrinks it from that side): `cmdSetDivider` on the
  ## divider on `dir`'s side of the nearest ancestor of the region that has
  ## one, moved by `stepPercent` of that container's extent and clamped so
  ## neither side falls below `DividerMinShare`. `none` when no ancestor has
  ## a divider on that side — the region touches the layout's outer edge
  ## there. A step clamped to no change is still returned; `apply` answers
  ## `loNoOp` for it.
  let leaf = layout.tree.find(pane)
  if leaf.isNil:
    return none(LayoutCommand)
  var node = leaf
  var level = 0
  let parent0 = parentOf(layout.tree, leaf)
  if not parent0.isNil and parent0.kind == lnStack:
    node = parent0
    level = 1
  let want = if axisOf(dir) == saRow: lnRow else: lnColumn
  while true:
    let parent = parentOf(layout.tree, node)
    if parent.isNil:
      return none(LayoutCommand)
    if parent.kind == want:
      let at = block:
        var k = -1
        for i, c in parent.children:
          if c == node: k = i
        k
      let across = if farSide(dir) == ssBefore: at - 1 else: at + 1
      if across >= 0 and across < parent.children.len:
        var total = 0.0
        for c in parent.children:
          total += effectiveWeight(c)
        let sibling = parent.children[across]
        let pair = effectiveWeight(node) + effectiveWeight(sibling)
        let floor = DividerMinShare * total
        let delta = stepPercent / 100.0 * total * (if grow: 1.0 else: -1.0)
        let wanted = clamp(effectiveWeight(node) + delta, floor, pair - floor)
        return some(cmdSetDivider(pane, wanted, farSide(dir), level))
    node = parent
    inc level

# ---------------------------------------------------------------------------
# The nested-tiling edge query
# ---------------------------------------------------------------------------

proc edgeQuery*(layout: Layout; focused: PaneId; op: NestedOp;
                dir: Direction; defaultDockShare: int;
                stepPercent: float; vocab: PaneVocabulary;
                preferred: openArray[PaneId] = []): EdgeAnswer =
  ## Can the layout carry out `op` in `dir` from `focused`, or is it at its
  ## edge? Pure: asking changes nothing, and the caller applies `command`
  ## only when it decides to act. "At the edge" is, by construction, exactly
  ## what the op's own query reports:
  ##
  ##   * focus and swap — `neighbourOf` is `none`;
  ##   * move — `moveCommandFor` answers `maAtEdge`;
  ##   * resize — `resizeStepFor` is `none`, or its step changes nothing;
  ##   * zoom — already zoomed in the widest mode (`zmWindow`); otherwise
  ##     the next rung of the ladder (`zmRegion`, then `zmWindow`).
  if not layout.tree.contains(focused):
    return EdgeAnswer(kind: eaRefused,
                      problem: some(refusal(lpPaneNotPlaced, focused)))
  case op
  of noFocus, noSwap:
    let n = neighbourOf(layout, focused, dir, defaultDockShare, preferred)
    if n.isNone:
      return EdgeAnswer(kind: eaAtEdge)
    if op == noFocus:
      EdgeAnswer(kind: eaInside, target: n)
    elif not layout.tree.contains(n.get):
      # The neighbour is an open docked band: nothing to swap places with.
      EdgeAnswer(kind: eaRefused,
                 problem: some(refusal(lpPaneNotPlaced, n.get)))
    else:
      EdgeAnswer(kind: eaInside, command: some(cmdSwapPanes(focused, n.get)))
  of noMove:
    let m = moveCommandFor(layout, focused, dir, defaultDockShare)
    case m.kind
    of maCommand: EdgeAnswer(kind: eaInside, command: m.command)
    of maAtEdge: EdgeAnswer(kind: eaAtEdge)
    of maRefused: EdgeAnswer(kind: eaRefused, problem: m.problem)
  of noResizeGrow, noResizeShrink:
    let step = resizeStepFor(layout, focused, dir, stepPercent,
                             grow = op == noResizeGrow)
    if step.isNone or apply(layout, step.get, vocab).kind == loNoOp:
      EdgeAnswer(kind: eaAtEdge)
    else:
      EdgeAnswer(kind: eaInside, command: step)
  of noZoom:
    case layout.zoom.mode
    of zmWindow: EdgeAnswer(kind: eaAtEdge)
    of zmRegion:
      EdgeAnswer(kind: eaInside, command: some(cmdSetZoom(focused, zmWindow)))
    of zmOff:
      EdgeAnswer(kind: eaInside, command: some(cmdSetZoom(focused, zmRegion)))

proc entryTarget*(regions: openArray[PaneRect]; fromSide: Direction;
                  along: float; preferred: openArray[PaneId] = []): PaneId =
  ## Which pane receives focus when focus ENTERS the layout from `fromSide`
  ## (focus coming in from the left enters on the left side), `along` being
  ## the entry point's position along that side in the regions' unit: the
  ## outermost region on that side whose extent covers `along`; among those
  ## that tie (an entry exactly on a boundary), the earliest in `preferred`,
  ## then the earlier region. With none covering `along`, the outermost
  ## region nearest to it. The empty id when there are no regions.
  if regions.len == 0:
    return PaneId("")
  var outer = 0.0
  var first = true
  for r in regions:
    let edge =
      case fromSide
      of dirLeft: -r.x
      of dirRight: r.x + r.w
      of dirUp: -r.y
      of dirDown: r.y + r.h
    if first or edge > outer: outer = edge
    first = false
  var best = -1
  var bestGap = Inf
  for i, r in regions:
    let edge =
      case fromSide
      of dirLeft: -r.x
      of dirRight: r.x + r.w
      of dirUp: -r.y
      of dirDown: r.y + r.h
    if abs(edge - outer) > Eps:
      continue
    let (lo, hi) =
      if fromSide in {dirLeft, dirRight}: (r.y, r.y + r.h) else: (r.x, r.x + r.w)
    let gap = if along < lo: lo - along elif along > hi: along - hi else: 0.0
    if best < 0 or gap < bestGap - Eps or
       (abs(gap - bestGap) <= Eps and
        rankIn(preferred, r.id) < rankIn(preferred, regions[best].id)):
      best = i
      bestGap = gap
  regions[best].id

# ---------------------------------------------------------------------------
# The nearest divider (Layout-Gestures §5.5, §7.1a: `Ctrl+Alt` + right-drag)
# ---------------------------------------------------------------------------

type
  DividerRef* = object
    ## One divider, named the way `layout_interaction.beginResizeDivider`
    ## takes it: the divider between children `index` and `index + 1` of the
    ## row or column at `containerPath` (`nodePath`'s spelling; `""` is the
    ## root).
    containerPath*: string
    index*: int
    axis*: SplitAxis
      ## `saRow`: a vertical divider, moved left and right; `saColumn`: a
      ## horizontal one, moved up and down.
    distance*: float
      ## From the pressed region's chosen side to the divider, in the
      ## regions' unit.

  DividerPlace = object
    reference: DividerRef
    at: float          ## x of a vertical divider, y of a horizontal one
    lo, hi: float      ## its extent along the other axis

proc boxOf(node: LayoutNode; regions: openArray[PaneRect]):
    Option[tuple[x0, y0, x1, y1: float]] =
  ## The bounding box of the regions `node` shows: a pane's own region, a
  ## stack's active tab's, a container's union. `none` when nothing of it is
  ## painted.
  if node.isNil:
    return
  var ids: seq[PaneId] = @[]
  case node.kind
  of lnPane:
    ids.add node.id
  of lnStack:
    if node.activeIndex >= 0 and node.activeIndex < node.children.len:
      ids.add node.children[node.activeIndex].id
  of lnRow, lnColumn:
    for c in node.children:
      let b = boxOf(c, regions)
      if b.isSome:
        if result.isNone:
          result = b
        else:
          var u = result.get
          u.x0 = min(u.x0, b.get.x0); u.y0 = min(u.y0, b.get.y0)
          u.x1 = max(u.x1, b.get.x1); u.y1 = max(u.y1, b.get.y1)
          result = some(u)
    return
  for r in regions:
    if r.id in ids:
      return some((r.x, r.y, r.x + r.w, r.y + r.h))

proc dividersOf(node: LayoutNode; path: string; regions: openArray[PaneRect];
                into: var seq[DividerPlace]) =
  ## Every divider of the tree that is painted, in pre-order (a container's
  ## own dividers, left to right or top to bottom, before its children's) —
  ## the document order of GoldenLayout's splitters, which the desktop's rule
  ## broke ties by. A divider sits midway between the two neighbouring boxes
  ## and spans its container's box.
  if node.isNil or node.kind notin {lnRow, lnColumn}:
    return
  let whole = boxOf(node, regions)
  if whole.isSome:
    for i in 0 ..< node.children.len - 1:
      let a = boxOf(node.children[i], regions)
      let b = boxOf(node.children[i + 1], regions)
      if a.isNone or b.isNone:
        continue
      if node.kind == lnRow:
        into.add DividerPlace(
          reference: DividerRef(containerPath: path, index: i, axis: saRow),
          at: (a.get.x1 + b.get.x0) / 2, lo: whole.get.y0, hi: whole.get.y1)
      else:
        into.add DividerPlace(
          reference: DividerRef(containerPath: path, index: i, axis: saColumn),
          at: (a.get.y1 + b.get.y0) / 2, lo: whole.get.x0, hi: whole.get.x1)
  for i, c in node.children:
    dividersOf(c, childPathOf(path, i), regions, into)

proc nearestDividerOf*(layout: Layout; regions: openArray[PaneRect];
                       at: tuple[x, y: float]; reach = 64.0;
                       slack = 24.0): Option[DividerRef] =
  ## The divider a `Ctrl+Alt` + right-drag pressed at `at` resizes, from the
  ## regions the caller painted (any unit; `reach` and `slack` are in it, and
  ## their defaults are the desktop's pixels). The rule is the desktop's
  ## GoldenLayout one, moved into the core so every front end answers the
  ## same press with the same divider:
  ##
  ## 1. The pressed region is the first region containing `at` (edges
  ##    included). None, or a region the tree does not place (an open docked
  ##    pane's band): `none`.
  ## 2. Its quadrant picks one vertical side (the right edge when `at` is in
  ##    the right half, a press on the midline counting as right) and one
  ##    horizontal side (the bottom edge in the bottom half).
  ## 3. Candidates are the painted dividers whose extent covers the press
  ##    within `slack`: vertical ones by `at.y`, horizontal ones by `at.x`.
  ##    Each is measured from the chosen side on its axis.
  ## 4. The nearest vertical divider wins if it is within `reach`; else the
  ##    nearest horizontal one within `reach`; else, beyond reach, the nearest
  ##    vertical one, then the nearest horizontal one. Vertical goes first
  ##    whatever the two distances, as on the desktop. Equal distances go to
  ##    the earlier divider in pre-order.
  ## 5. `none` when no divider covers the press: a lone pane, or a region with
  ##    no divider along either of its extents.
  ##
  ## The answer feeds `beginResizeDivider(layout, r.containerPath, r.index)`.
  var pressed = -1
  for i, r in regions:
    if at.x >= r.x - Eps and at.x <= r.x + r.w + Eps and
       at.y >= r.y - Eps and at.y <= r.y + r.h + Eps:
      pressed = i
      break
  if pressed < 0:
    return none(DividerRef)
  let r = regions[pressed]
  if layout.tree.find(r.id).isNil:
    return none(DividerRef)   # an open docked pane's band: no divider of the tree
  let sideX = if at.x >= r.x + r.w * 0.5: r.x + r.w else: r.x
  let sideY = if at.y >= r.y + r.h * 0.5: r.y + r.h else: r.y
  var places: seq[DividerPlace] = @[]
  dividersOf(layout.tree, "", regions, places)
  var bestV, bestH = -1
  var distV, distH = Inf
  for i, p in places:
    if p.reference.axis == saRow:
      if at.y >= p.lo - slack and at.y <= p.hi + slack:
        let d = abs(p.at - sideX)
        if d < distV:
          distV = d; bestV = i
    else:
      if at.x >= p.lo - slack and at.x <= p.hi + slack:
        let d = abs(p.at - sideY)
        if d < distH:
          distH = d; bestH = i
  let pick =
    if bestV >= 0 and distV <= reach: bestV
    elif bestH >= 0 and distH <= reach: bestH
    elif bestV >= 0: bestV
    else: bestH
  if pick < 0:
    return none(DividerRef)
  var answer = places[pick].reference
  answer.distance = if pick == bestV: distV else: distH
  some(answer)
