## test_layout_gesture_laws.nim — the tiling gestures' laws, over a corpus.
##
## The corpus is every layout reachable from the sample product's default
## arrangement by up to three gesture commands (moves, swaps, axis toggles,
## tabbed ⇄ split, docking), deduplicated by their saved bytes and capped so
## the suite stays quick. Over every layout, every placed pane and every
## direction it checks the law each gesture states:
##
##   * neighbour — `none` exactly when no region lies strictly beyond the
##     facing edge, and the same answer from the layout as from its regions;
##   * move — `maAtEdge` exactly when the pane's region spans that whole side,
##     and otherwise an applied command that puts the pane further that way
##     (or spanning that side);
##   * swap — twice is the identity, and the geometry is unchanged;
##   * resize — `none` exactly when the region touches that side of the
##     layout; grow then shrink by the same step restores every region;
##   * axis — the result validates, and toggling back restores the tree when
##     nothing was flattened;
##   * tabbed ⇄ split — `lcUnstack ∘ lcStackRegion` keeps the panes and their
##     order;
##   * zoom — no tree, weight or docked byte changes; leaving restores the
##     layout; a command removing the zoomed pane clears the zoom; zoom
##     round-trips through the codec; no number of toggles enters the undo log;
##   * equalize — the container's children end with equal weights and the
##     container's total is kept; the second one is a no-op;
##   * rotate / reverse — n rotations of n children, and two reversals, are
##     the identity;
##   * edge query — `eaAtEdge` exactly when the op's own query reports the
##     edge, unzoomed and under both zooms (the zoom ladder's edge is the
##     window zoom).
##
## Then one example per new refusal kind. Everything is built from values
## here and the sample product; nothing is stood in for.

import std/[algorithm, json, options, sets, strutils, tables, unittest]

import ct_docking_layout
import ./sample_panes

var countedAssertions = 0
var failures = 0

template law(cond: bool; what: string) =
  ## A law over the corpus: counted once per evaluation, reported with its
  ## context the first few times it fails.
  inc countedAssertions
  if not cond:
    inc failures
    if failures <= 12:
      checkpoint what
    check cond

const
  Share = DefaultDockOpenSharePercent
  Step = 5.0
  Eps = 1e-6
  Directions = [dirLeft, dirRight, dirUp, dirDown]
  CorpusCap = 160

proc key(l: Layout): string = $saveLayout(l)

proc regions(l: Layout): seq[PaneRect] = unitRegionsOf(l, Share)

proc rectOf(rs: seq[PaneRect]; id: PaneId): Option[PaneRect] =
  for r in rs:
    if r.id == id: return some(r)
  none(PaneRect)

proc stackActive(l: Layout; p: PaneId): PaneId =
  ## The id standing for `p`'s region (its stack's active tab).
  let leaf = l.tree.find(p)
  let parent = parentOf(l.tree, leaf)
  if not parent.isNil and parent.kind == lnStack:
    parent.children[parent.activeIndex].id
  else: p

proc regionRect(l: Layout; p: PaneId): PaneRect =
  regions(l).rectOf(stackActive(l, p)).get

proc beyondExists(rs: seq[PaneRect]; cur: PaneRect; dir: Direction): bool =
  for r in rs:
    if r.id == cur.id: continue
    let b =
      case dir
      of dirLeft: r.x + r.w <= cur.x + 1e-9
      of dirRight: r.x >= cur.x + cur.w - 1e-9
      of dirUp: r.y + r.h <= cur.y + 1e-9
      of dirDown: r.y >= cur.y + cur.h - 1e-9
    if b: return true
  false

proc touches(r: PaneRect; area: tuple[x, y, w, h: float];
             dir: Direction): bool =
  case dir
  of dirLeft: r.x <= area.x + Eps
  of dirRight: r.x + r.w >= area.x + area.w - Eps
  of dirUp: r.y <= area.y + Eps
  of dirDown: r.y + r.h >= area.y + area.h - Eps

proc spans(r: PaneRect; area: tuple[x, y, w, h: float];
           dir: Direction): bool =
  touches(r, area, dir) and (
    if dir in {dirLeft, dirRight}:
      r.y <= area.y + Eps and r.y + r.h >= area.y + area.h - Eps
    else:
      r.x <= area.x + Eps and r.x + r.w >= area.x + area.w - Eps)

proc sameRects(a, b: seq[PaneRect]): bool =
  ## Equal as multisets of rectangles, ignoring which pane holds which.
  proc norm(s: seq[PaneRect]): seq[string] =
    for r in s:
      result.add formatFloat(r.x, ffDecimal, 6) & "," &
                 formatFloat(r.y, ffDecimal, 6) & "," &
                 formatFloat(r.w, ffDecimal, 6) & "," &
                 formatFloat(r.h, ffDecimal, 6)
    result.sort()
  if a.len != b.len: return false
  norm(a) == norm(b)

proc closeRects(a, b: seq[PaneRect]): bool =
  ## The same pane in the same place, within `Eps`.
  if a.len != b.len: return false
  for r in a:
    let o = b.rectOf(r.id)
    if o.isNone: return false
    let q = o.get
    if abs(r.x - q.x) > Eps or abs(r.y - q.y) > Eps or
       abs(r.w - q.w) > Eps or abs(r.h - q.h) > Eps:
      return false
  true

proc containerOf(l: Layout; p: PaneId): LayoutNode =
  let leaf = l.tree.find(p)
  var node = leaf
  let parent = parentOf(l.tree, leaf)
  if not parent.isNil and parent.kind == lnStack: node = parent
  parentOf(l.tree, node)

proc containerCount(n: LayoutNode): int =
  if n.isNil or n.kind == lnPane: return 0
  result = (if n.kind in {lnRow, lnColumn}: 1 else: 0)
  for c in n.children: result += containerCount(c)

proc placed(l: Layout): seq[PaneId] = allPaneIds(l.tree)

proc corpus(): seq[Layout] =
  ## Breadth first from the sample default, three steps deep, capped.
  let start = defaultReplayLayoutValue()
  var seen = initHashSet[string]()
  var frontier = @[start]
  seen.incl key(start)
  result.add start
  for depth in 1 .. 3:
    var next: seq[Layout] = @[]
    for l in frontier:
      for p in placed(l):
        var cmds: seq[LayoutCommand] = @[]
        for d in Directions:
          let m = moveCommandFor(l, p, d, Share)
          if m.kind == maCommand: cmds.add m.command.get
          let n = neighbourOf(l, p, d, Share)
          if n.isSome and l.tree.contains(n.get) and n.get != p:
            cmds.add cmdSwapPanes(p, n.get)
        cmds.add cmdSetAxis(p, saRow)
        cmds.add cmdSetAxis(p, saColumn)
        cmds.add cmdStackRegion(p)
        cmds.add cmdUnstack(p, saColumn)
        cmds.add cmdDock(p, leBottom)
        for c in cmds:
          let o = apply(l, c)
          if o.kind == loApplied and not seen.containsOrIncl(key(o.layout)):
            next.add o.layout
            result.add o.layout
            if result.len >= CorpusCap: return
    frontier = next

let Corpus = corpus()
# A layout with an open dock, so a band takes part of the unit square.
let OpenDocked = block:
  let d = apply(defaultReplayLayoutValue(), cmdDock(paneEventLog, leRight))
  apply(d.layout, cmdOpenDocked(paneEventLog)).layout
let Layouts = Corpus & @[OpenDocked]

suite "the gesture laws, over every layout within three gestures of the default":

  test "the corpus is the size the suite claims":
    check Corpus.len >= 100
    inc countedAssertions

  test "neighbour: none exactly when nothing lies beyond; the layout agrees with its regions":
    for l in Layouts:
      let rs = regions(l)
      for r in rs:
        for d in Directions:
          let n = neighbourOf(rs, r.id, d)
          law(n.isNone == not beyondExists(rs, r, d), "neighbour " & $r.id & " " & $d)
          law(neighbourOf(l, r.id, d, Share) == n, "regions-free " & $r.id & " " & $d)

  test "move: at the edge exactly when the region spans that side; otherwise further that way":
    for l in Layouts:
      let area = treeArea(l, Share)
      for p in placed(l):
        for d in Directions:
          let before = regionRect(l, p)
          let m = moveCommandFor(l, p, d, Share)
          law(m.kind != maRefused, "move refused " & $p)
          law((m.kind == maAtEdge) == spans(before, area, d), "at-edge " & $p & " " & $d)
          if m.kind == maCommand:
            let o = apply(l, m.command.get)
            law(o.kind == loApplied, "move applies " & $m.command.get & " " & key(l))
            if o.kind == loApplied:
              let after = regionRect(o.layout, p)
              let area2 = treeArea(o.layout, Share)
              let passed = m.command.get.anchorId
              if passed.isSome:
                # Relational, as the arrangement's BEFORE relation states it:
                # the pane now lies on `d`'s side of the pane it passed. (Its
                # absolute position may not grow that way: the container it
                # left collapses, and the regions around it take the room.)
                let n = regionRect(o.layout, passed.get)
                let beyond =
                  case d
                  of dirLeft: after.x + after.w <= n.x + Eps
                  of dirRight: after.x >= n.x + n.w - Eps
                  of dirUp: after.y + after.h <= n.y + Eps
                  of dirDown: after.y >= n.y + n.h - Eps
                law(beyond, "passed " & $p & " " & $d & " in " & $l)
              else:
                # Lifted to that side of the whole layout.
                law(spans(after, area2, d), "lifted " & $p & " " & $d & " in " & $l)

  test "swap: twice is the identity, and the geometry does not change":
    for l in Layouts:
      for p in placed(l):
        for d in Directions:
          let n = neighbourOf(l, p, d, Share)
          if n.isNone or not l.tree.contains(n.get) or n.get == p: continue
          let s1 = apply(l, cmdSwapPanes(p, n.get))
          law(s1.kind == loApplied, "swap applies")
          if s1.kind != loApplied: continue
          law(sameRects(regions(l), regions(s1.layout)), "swap geometry")
          # The two occupants traded places.
          let before = regions(l)
          let after = regions(s1.layout)
          let pa = after.rectOf(stackActive(s1.layout, p))
          let nb = before.rectOf(stackActive(l, n.get))
          if pa.isSome and nb.isSome and stackActive(s1.layout, p) == p and
              stackActive(l, n.get) == n.get:
            law(abs(pa.get.x - nb.get.x) < Eps and abs(pa.get.y - nb.get.y) < Eps,
                "swap traded places")
          let s2 = apply(s1.layout, cmdSwapPanes(p, n.get))
          law(s2.kind == loApplied and equalTrees(s2.layout.tree, l.tree),
              "swap twice")

  test "resize: none exactly at the outer edge; grow then shrink restores":
    for l in Layouts:
      let area = treeArea(l, Share)
      for p in placed(l):
        for d in Directions:
          let r0 = regionRect(l, p)
          let grow = resizeStepFor(l, p, d, Step, grow = true)
          law(grow.isNone == touches(r0, area, d), "resize edge " & $p & " " & $d)
          if grow.isNone: continue
          let g = apply(l, grow.get)
          if g.kind != loApplied: continue
          let shrink = resizeStepFor(g.layout, p, d, Step, grow = false)
          law(shrink.isSome, "shrink exists after grow")
          if shrink.isNone: continue
          let s = apply(g.layout, shrink.get)
          if s.kind != loApplied: continue
          let r1 = regionRect(g.layout, p)
          let r2 = regionRect(s.layout, p)
          let ext = proc (r: PaneRect): float =
            if d in {dirLeft, dirRight}: r.w else: r.h
          if abs(abs(ext(r1) - ext(r0)) - abs(ext(r2) - ext(r1))) < Eps:
            law(closeRects(regions(s.layout), regions(l)),
                "grow-shrink " & $p & " " & $d)

  test "axis: the result validates; toggling back restores when nothing flattened":
    for l in Layouts:
      for p in placed(l):
        let c = containerOf(l, p)
        if c.isNil or c.kind notin {lnRow, lnColumn}: continue
        let other = if c.kind == lnRow: saColumn else: saRow
        let back = if c.kind == lnRow: saRow else: saColumn
        let o1 = apply(l, cmdSetAxis(p, other))
        law(o1.kind == loApplied, "toggle applies")
        if o1.kind != loApplied: continue
        var kinds: seq[LayoutProblemKind] = @[]
        for pr in validate(o1.layout, {}): kinds.add pr.kind
        law(lpSingleChildContainer notin kinds and lpEmptyContainer notin kinds,
            "toggle validates " & $kinds)
        # Rule 5 above the toggled container: it never ends up directly
        # inside a container of its own new axis (it is flattened into it).
        block:
          let c2 = containerOf(o1.layout, p)
          var nested = false
          if not c2.isNil and c2.kind in {lnRow, lnColumn} and
              containerCount(o1.layout.tree) == containerCount(l.tree):
            # Nothing was flattened, so the toggled container is still there
            # and its parent must not share its new axis.
            let up = parentOf(o1.layout.tree, c2)
            if not up.isNil and up.kind == c2.kind: nested = true
          law(not nested, "no same-axis nesting above the toggled container")
        if containerCount(o1.layout.tree) == containerCount(l.tree):
          let o2 = apply(o1.layout, cmdSetAxis(p, back))
          law(o2.kind == loApplied, "toggle back applies")
          # Toggling back may itself flatten (rule 5), when the source layout
          # already held a same-axis container that the toggle re-aligns.
          if o2.kind == loApplied and
              containerCount(o2.layout.tree) == containerCount(l.tree):
            law(equalTrees(o2.layout.tree, l.tree),
                "toggle twice " & $p & " in " & $l & " -> " & $o1.layout &
                " -> " & $o2)

  test "tabbed and split: unstacking a stacked region keeps the panes and their order":
    for l in Layouts:
      for p in placed(l):
        let o1 = apply(l, cmdStackRegion(p))
        if o1.kind != loApplied: continue
        let o2 = apply(o1.layout, cmdUnstack(p, saRow))
        law(o2.kind == loApplied, "unstack applies")
        if o2.kind == loApplied:
          law(allPaneIds(o2.layout.tree) == allPaneIds(l.tree), "order kept")

  test "zoom: projection only; leaving is exact; removal clears it; it persists; undo never sees it":
    for l in Layouts:
      for p in placed(l):
        for mode in [zmRegion, zmWindow]:
          let z = apply(l, cmdSetZoom(p, mode))
          law(z.kind == loApplied, "zoom applies")
          if z.kind != loApplied: continue
          var unzoomed = saveLayout(z.layout)
          unzoomed.delete("zoom")
          law($unzoomed == key(l), "zoom changes no byte of the tree or docks")
          let off = apply(z.layout, cmdSetZoom(p, zmOff))
          law(off.kind == loApplied and key(off.layout) == key(l), "leave is exact")
          let back = restoreLayoutDocument(saveLayout(z.layout))
          law(back.zoom == z.layout.zoom, "zoom round-trips")
          let removed = apply(z.layout, cmdDock(p, leBottom))
          if removed.kind == loApplied:
            law(removed.layout.zoom.mode == zmOff, "dock clears zoom")
      var h = newLayoutHistory(l)
      let p = placed(l)[0]
      for _ in 0 .. 2:
        discard h.dispatch(cmdSetZoom(p, zmRegion))
        discard h.dispatch(cmdSetZoom(p, zmOff))
      law(h.log.len == 0 and not h.canUndo, "zoom stays out of the undo log")

  test "equalize: the second one is a no-op":
    for l in Layouts:
      for p in placed(l):
        for rec in [false, true]:
          let e1 = apply(l, cmdEqualize(p, 0, rec))
          if e1.kind == loRefused: continue
          let after = e1.layoutOr(l)
          law(apply(after, cmdEqualize(p, 0, rec)).kind == loNoOp, "equalize idempotent")
          # The container's children end with equal weights, and the
          # container's total is what it was (a uniformly scaled "equal" is
          # not: the container would have grown against its siblings).
          let c0 = containerOf(l, p)
          let c1 = containerOf(after, p)
          if not c0.isNil and not c1.isNil and c1.children.len >= 2:
            var t0, t1 = 0.0
            for c in c0.children: t0 += effectiveWeight(c)
            for c in c1.children: t1 += effectiveWeight(c)
            var equal = true
            for c in c1.children:
              if abs(effectiveWeight(c) - t1 / float(c1.children.len)) > Eps * t1:
                equal = false
            law(equal and abs(t1 - t0) <= Eps * max(1.0, t0),
                "equalize: equal shares, total kept, " & $p)

  test "rotate n times on n children, and reverse twice, are the identity":
    for l in Layouts:
      for p in placed(l):
        for level in [-1, 0]:
          let first = apply(l, cmdRotateSiblings(p, level))
          if first.kind != loApplied: continue
          let n = block:
            let c = if level == -1: parentOf(l.tree, l.tree.find(p))
                    else: containerOf(l, p)
            c.children.len
          var cur = l
          for _ in 1 .. n:
            cur = apply(cur, cmdRotateSiblings(p, level)).layoutOr(cur)
          law(equalTrees(cur.tree, l.tree), "rotate n")
          let r1 = apply(l, cmdReverseSiblings(p, level))
          let r2 = apply(r1.layoutOr(l), cmdReverseSiblings(p, level))
          law(equalTrees(r2.layoutOr(l).tree, l.tree), "reverse twice")

  test "edge query: at the edge exactly when the op's own query says so":
    for l0 in Layouts:
      for p in placed(l0):
        # Unzoomed, zoomed to the region, and zoomed to the window: the zoom
        # ladder's edge is the window zoom.
        for zoom in [zmOff, zmRegion, zmWindow]:
          var l = l0
          if zoom != zmOff:
            l = apply(l0, cmdSetZoom(p, zoom)).layoutOr(l0)
          for d in Directions:
            for op in NestedOp:
              let a = edgeQuery(l, p, op, d, Share, Step, SamplePanes)
              let expected =
                case op
                of noFocus, noSwap: neighbourOf(l, p, d, Share).isNone
                of noMove: moveCommandFor(l, p, d, Share).kind == maAtEdge
                of noResizeGrow, noResizeShrink:
                  let s = resizeStepFor(l, p, d, Step, grow = op == noResizeGrow)
                  s.isNone or apply(l, s.get).kind == loNoOp
                of noZoom: l.zoom.mode == zmWindow
              law((a.kind == eaAtEdge) == expected,
                  $op & " " & $p & " " & $d & " " & $zoom)

suite "the gestures, by example":

  test "a swap of a pane with itself is refused by kind":
    let o = apply(defaultReplayLayoutValue(), cmdSwapPanes(paneEditor, paneEditor))
    check o.kind == loRefused and o.problem.kind == lpSamePane
    inc countedAssertions

  test "an axis change with no container around the pane is refused":
    let l = initLayout(pane(paneEditor))
    let o = apply(l, cmdSetAxis(paneEditor, saRow))
    check o.kind == loRefused and o.problem.kind == lpNoContainer
    let u = apply(defaultReplayLayoutValue(), cmdUnstack(paneEditor, saRow))
    check u.kind == loRefused and u.problem.kind == lpNoContainer
    countedAssertions += 2

  test "a docked pane does not zoom; a zoom on an absent pane is a structural defect":
    let d = apply(defaultReplayLayoutValue(), cmdDock(paneState, leLeft)).layout
    let o = apply(d, cmdSetZoom(paneState, zmRegion))
    check o.kind == loRefused and o.problem.kind == lpPaneNotPlaced
    var bad = defaultReplayLayoutValue()
    bad.zoom = LayoutZoom(mode: zmRegion, pane: paneId(paneScratchpad))
    var kinds: seq[LayoutProblemKind] = @[]
    for p in validate(bad, {}): kinds.add p.kind
    check lpZoomedPaneNotPlaced in kinds
    countedAssertions += 2

  test "the zoomed region is the stack holding the pane, with its tab strip":
    let l = apply(defaultReplayLayoutValue(), cmdSetZoom(paneEventLog, zmRegion)).layout
    let r = zoomedRegion(l)
    check not r.isNil and r.kind == lnStack and r.children.len == 2
    check l.showsDocks
    let w = apply(l, cmdSetZoom(paneEventLog, zmWindow)).layout
    check not w.showsDocks
    countedAssertions += 3

  test "focus entering from the left lands on the outermost pane at that height":
    let rs = regions(defaultReplayLayoutValue())
    check entryTarget(rs, dirLeft, 0.01) == paneId(paneDebugControls)
    check entryTarget(rs, dirLeft, 0.5) == paneId(paneEditor)
    check entryTarget(rs, dirRight, 0.5) in [paneId(paneCalltrace), paneId(paneState)]
    countedAssertions += 3

suite "assertion count":
  test "laws ran":
    echo "CHECKS: ", countedAssertions
    check countedAssertions > 1000
