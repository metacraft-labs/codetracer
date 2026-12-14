## headless_app/layout_gesture_ops.nim — what each tiling-gesture operation
## of Layout-Gestures §5.2 does to a layout, for every front end.
##
## The docking-layout core answers geometry and applies commands; WHICH
## command an operation is — which neighbour a swap takes, which divider a
## grow moves, what "toggle tabbed" means for the focused pane — is
## CodeTracer's policy, and it lives here so the terminal, the desktop, GPUI
## and zgui cannot disagree about it. A front end resolves a key to an
## operation (its keymap router), asks `gestureFor`, and performs the answer
## through its own layout binding (one undo entry per command; a zoom never
## enters the log).
##
## Pure: no clock, no front-end type.

import std/[options, strutils]

import ct_docking_layout/[layout_model, layout_gestures]
import ./codetracer_panes

type
  GestureAnswerKind* = enum
    gaCommand = "command"
      ## Apply `command`.
    gaZoom = "zoom"
      ## Toggle zoom on the focused pane in `zoomMode`.
    gaFocus = "focus"
      ## Give the focus to `focus`.
    gaNote = "note"
      ## Nothing to do; `note` says why, for the status line.
    gaNotGesture = "not-a-gesture"
      ## The operation is not one of §5.2's tiling gestures.

  GestureAnswer* = object
    kind*: GestureAnswerKind
    command*: Option[LayoutCommand]
    zoomMode*: ZoomMode
    focus*: Option[PaneId]
    note*: string

  GestureContext* = object
    ## What a front end knows that the layout does not.
    focused*: PaneId
    preferred*: seq[PaneId]
      ## Most recently focused first (`layout_focus_history.preferredOf`):
      ## directional ties and `layout.focus-last`.
    stepPercent*: float
      ## The `resize-step` setting (D11, default 5).
    dockShare*: int
      ## The open share an open docked pane is drawn at
      ## (`DefaultDockOpenSharePercent`).
    edgeFallback*: bool
      ## A grow / shrink step at the outer edge, where the pane has no
      ## divider on that side, acts on the opposite divider instead — Vim's
      ## `CTRL-W +` on its last window (Layout-Gestures §5.3, `+ - < >`).

const LayoutGestureOperations* = [
  "layout.focus-last", "layout.next-tab", "layout.previous-tab",
  "layout.move-left", "layout.move-right", "layout.move-up", "layout.move-down",
  "layout.move-to-edge-left", "layout.move-to-edge-right",
  "layout.move-to-edge-up", "layout.move-to-edge-down",
  "layout.swap-left", "layout.swap-right", "layout.swap-up", "layout.swap-down",
  "layout.swap-next",
  "layout.grow-left", "layout.grow-right", "layout.grow-up", "layout.grow-down",
  "layout.shrink-left", "layout.shrink-right", "layout.shrink-up",
  "layout.shrink-down", "layout.split-out-right", "layout.split-out-down",
  "layout.toggle-axis", "layout.toggle-tabbed", "layout.zoom",
  "layout.zoom-window", "layout.equalize", "layout.equalize-all",
  "layout.rotate", "layout.rotate-back", "layout.reverse",
  "layout.dock-toggle"]
  ## The §5.2 operations `gestureFor` answers. Directional focus, undo and
  ## redo, the arrange mode's own operations and moving a pane to a new
  ## window are the front end's.

const DefaultResizeStepPercent* = 5.0
  ## D11: a keyboard resize step is 5% of the container.

func initGestureContext*(focused: PaneId;
                         preferred: seq[PaneId] = @[]): GestureContext =
  GestureContext(focused: focused, preferred: preferred,
                 stepPercent: DefaultResizeStepPercent,
                 dockShare: DefaultDockOpenSharePercent)

func command(c: LayoutCommand): GestureAnswer =
  GestureAnswer(kind: gaCommand, command: some(c))

func note(text: string): GestureAnswer =
  GestureAnswer(kind: gaNote, note: text)

func directionOf(word: string): Option[Direction] =
  case word
  of "left": some(dirLeft)
  of "right": some(dirRight)
  of "up": some(dirUp)
  of "down": some(dirDown)
  else: none(Direction)

proc parentOf(node: LayoutNode; id: PaneId): LayoutNode =
  ## The node whose child is `id`'s leaf, or nil.
  if node.isNil or node.kind == lnPane:
    return nil
  for c in node.children:
    if c.kind == lnPane and c.id == id:
      return node
    let p = parentOf(c, id)
    if not p.isNil:
      return p
  nil

proc regionOf(tree: LayoutNode; id: PaneId): LayoutNode =
  ## `id`'s region: its stack, or its leaf.
  let p = parentOf(tree, id)
  if not p.isNil and p.kind == lnStack:
    return p
  if not p.isNil:
    for c in p.children:
      if c.kind == lnPane and c.id == id:
        return c
  tree

proc containerOfRegion(tree: LayoutNode; id: PaneId): LayoutNode =
  ## The row or column directly holding `id`'s region, or nil.
  let region = regionOf(tree, id)
  proc walk(n: LayoutNode): LayoutNode =
    if n.isNil or n.kind == lnPane:
      return nil
    for c in n.children:
      if c == region:
        return (if n.kind in {lnRow, lnColumn}: n else: nil)
      let w = walk(c)
      if not w.isNil:
        return w
    nil
  walk(tree)

proc depthOfRegion(tree: LayoutNode; id: PaneId): int =
  ## How many rows and columns hold `id`'s region (0 when it is the root).
  let region = regionOf(tree, id)
  proc walk(n: LayoutNode; d: int): int =
    if n == region:
      return d
    if n.isNil or n.kind == lnPane:
      return -1
    for c in n.children:
      let r = walk(c, d + (if n.kind in {lnRow, lnColumn}: 1 else: 0))
      if r >= 0:
        return r
    -1
  max(0, walk(tree, 0))

proc nearestEdge(layout: Layout; ctx: GestureContext): LayoutEdge =
  ## The outer edge the focused region is nearest to: where `dock-toggle`
  ## docks it.
  for r in unitRegionsOf(layout, ctx.dockShare):
    if r.id == ctx.focused:
      let d = [(r.x, leLeft), (1.0 - r.x - r.w, leRight),
               (r.y, leTop), (1.0 - r.y - r.h, leBottom)]
      var best = d[0]
      for e in d:
        if e[0] < best[0] - 1e-9:
          best = e
      return best[1]
  leBottom

proc proposedFor(operation: string; layout: Layout;
                 ctx: GestureContext): GestureAnswer =
  let p = ctx.focused
  let tree = layout.tree
  let docked = layout.dockedIndex(p) >= 0
  let placed = not tree.isNil and tree.contains(p)
  if not operation.startsWith("layout."):
    return GestureAnswer(kind: gaNotGesture)
  let name = operation["layout.".len .. ^1]
  let dash = name.rfind('-')
  let verb = if dash > 0: name[0 ..< dash] else: name
  let dir = if dash > 0: directionOf(name[dash + 1 .. ^1]) else: none(Direction)

  if name == "dock-toggle":
    if docked: return command(cmdRestoreDocked(p))
    if not placed: return note($p & " is not in the layout")
    return command(cmdDock(p, nearestEdge(layout, ctx)))
  if name in ["zoom", "maximize-pane"]:
    return GestureAnswer(kind: gaZoom, zoomMode: zmRegion)
  if name == "zoom-window":
    return GestureAnswer(kind: gaZoom, zoomMode: zmWindow)
  if name == "focus-last":
    for q in ctx.preferred:
      if q != p and (tree.contains(q) or layout.dockedIndex(q) >= 0):
        return GestureAnswer(kind: gaFocus, focus: some(q))
    return note("no pane had the focus before " & $p)

  if not placed:
    if verb in ["move", "move-to-edge", "swap", "grow", "shrink",
                "split-out"] or name in ["toggle-axis", "toggle-tabbed",
                "equalize", "equalize-all", "rotate", "rotate-back",
                "reverse", "next-tab", "previous-tab", "swap-next"]:
      return note($p & " is not placed in the layout")
    return GestureAnswer(kind: gaNotGesture)

  if dir.isSome:
    let d = dir.get
    case verb
    of "move":
      let a = moveCommandFor(layout, p, d, ctx.dockShare)
      return case a.kind
        of maCommand: command(a.command.get)
        of maAtEdge: note($p & " is already at the " & $d & " edge")
        of maRefused: note($p & " cannot move " & $d)
    of "swap":
      let n = neighbourOf(layout, p, d, ctx.dockShare, ctx.preferred)
      if n.isNone or n.get == p:
        return note("no pane " & $d & " of " & $p)
      return command(cmdSwapPanes(p, n.get))
    of "grow", "shrink":
      var c = resizeStepFor(layout, p, d, ctx.stepPercent,
                            grow = verb == "grow")
      if c.isNone and ctx.edgeFallback:
        let opposite = case d
          of dirLeft: dirRight
          of dirRight: dirLeft
          of dirUp: dirDown
          of dirDown: dirUp
        c = resizeStepFor(layout, p, opposite, ctx.stepPercent,
                          grow = verb == "grow")
      if c.isNone:
        return note($p & " has no divider on its " & $d & " side")
      return command(c.get)
    of "move-to-edge":
      let axis = if d in {dirLeft, dirRight}: saRow else: saColumn
      let side = if d in {dirLeft, dirUp}: ssBefore else: ssAfter
      return command(cmdSplitRootMove(p, axis, side))
    of "split-out":
      let stack = parentOf(tree, p)
      if stack.isNil or stack.kind != lnStack or stack.children.len < 2:
        return note($p & " is not a tab of a stack")
      var other = none(PaneId)
      for c in stack.children:
        if c.kind == lnPane and c.id != p:
          other = some(c.id)
          break
      if other.isNone:
        return note($p & " is not a tab of a stack")
      let axis = if d in {dirLeft, dirRight}: saRow else: saColumn
      let side = if d in {dirLeft, dirUp}: ssBefore else: ssAfter
      return command(cmdSplitMove(other.get, p, axis, side))
    else:
      discard

  case name
  of "toggle-axis":
    let c = containerOfRegion(tree, p)
    if c.isNil:
      return note($p & " is not in a row or a column")
    return command(cmdSetAxis(p, if c.kind == lnRow: saColumn else: saRow))
  of "toggle-tabbed":
    let s = parentOf(tree, p)
    if not s.isNil and s.kind == lnStack and s.children.len >= 2:
      return command(cmdUnstack(p, saRow))
    return command(cmdStackRegion(p))
  of "equalize":
    return command(cmdEqualize(p))
  of "equalize-all":
    return command(cmdEqualize(p, level = max(0, depthOfRegion(tree, p) - 1),
                               recursive = true))
  of "rotate":
    return command(cmdRotateSiblings(p, forward = true))
  of "rotate-back":
    return command(cmdRotateSiblings(p, forward = false))
  of "reverse":
    return command(cmdReverseSiblings(p))
  of "next-tab", "previous-tab":
    let s = parentOf(tree, p)
    if s.isNil or s.kind != lnStack or s.children.len < 2:
      return note($p & " is the only tab here")
    let n = s.children.len
    let step = if name == "next-tab": 1 else: n - 1
    let target = s.children[(s.activeIndex + step) mod n]
    if target.kind != lnPane:
      return note("the next tab is not a pane")
    return command(cmdActivateTab(target.id))
  of "swap-next":
    # The next pane in focus-cycle order: the regions' projection order.
    let rs = unitRegionsOf(layout, ctx.dockShare)
    for i, r in rs:
      if r.id == p and rs.len >= 2:
        let q = rs[(i + 1) mod rs.len].id
        if tree.contains(q) and q != p:
          return command(cmdSwapPanes(p, q))
    return note("no other pane to swap with")
  else:
    GestureAnswer(kind: gaNotGesture)

proc gestureFor*(operation: string; layout: Layout;
                 ctx: GestureContext): GestureAnswer =
  ## What `operation` does to `layout` with the focus on `ctx.focused`.
  ##
  ## A command the core would refuse is never proposed: it becomes a note
  ## naming the refusal, so a front end applies every `gaCommand` it is given
  ## and has nothing to explain after the fact.
  result = proposedFor(operation, layout, ctx)
  if result.kind == gaCommand:
    let o = apply(layout, result.command.get)
    if o.kind == loRefused:
      result = note(operation & " is refused here: " & $o.problem.kind)
