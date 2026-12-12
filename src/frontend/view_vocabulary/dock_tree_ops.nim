## view_vocabulary/dock_tree_ops.nim — **what GoldenLayout 2.6.0 does to its
## item tree when a tab is activated or closed, done to the docking core's
## tree** (the native layout renderer, `ui/native_dock`).
##
## The native renderer's contract is to behave as GoldenLayout behaves, so the
## rules here are GoldenLayout's, not the core's own collapse rules
## (Layout-ViewModel §2.4), which differ in how the freed room is shared:
##
## * **Activating** a tab makes it its stack's active tab (`Stack
##   .setActiveComponentItem`).
## * **Closing** a tab removes it from its stack (`Stack.removeChild`); when
##   it was the active one, the tab before it becomes active, or the tab after
##   it when it was the first. A stack left empty is removed from its parent
##   (`ContentItem.removeChild`). A row or column that loses a child gives the
##   room to the others in proportion to their sizes — GoldenLayout resolves
##   the remaining sizes as percentages and scales them to 100
##   (`RowOrColumn.calculateRelativeSizes`) — and a row or column left with ONE
##   child is replaced by that child, which takes the container's size
##   (`RowOrColumn.removeChild` → `replaceChild`). The root is a container like
##   any other (the ground item replaces it).
##
## * **Dropping** a dragged tab (the tab was taken out first, as a close takes
##   it, without disposing of its pane: `DragProxy` removes it with
##   `keepChild`) does what the drop target's `onDrop` does:
##   - on a stack's header, at an index: the tab joins the stack there and
##     becomes its active tab (`Stack.onDrop` → `addChild`);
##   - on a stack's left, top, right or bottom: when the stack's parent is a
##     row (left, right) or a column (top, bottom), a new stack holding the
##     tab goes beside it and the two share the stack's size equally; else
##     the stack is replaced by a new row or column holding the two at 50%
##     each, which takes the stack's size (`Stack.onDrop`);
##   - on a side of the whole layout (`GroundItem.onDrop`): when the layout's
##     top is a row (left, right) or a column (top, bottom), a new stack goes
##     first or last and takes half of the neighbour's size; else the top is
##     put into a new row or column beside the new stack, 50% each.
##
## * **Dragging a splitter** (`RowOrColumn.onSplitterDragStart`,
##   `onSplitterDrag`, `onSplitterDragStop`) moves only the splitter while
##   the pointer is held, within limits fixed when the drag starts: the child
##   before it may shrink to the total of ITS OWN children's minimum sizes,
##   and so may the child after it — a stack counts one pane's minimum per
##   tab, a bare pane (a stack of one) one, a nested row or column the
##   container's default minimum (`defaultMinItemWidth` in a row,
##   `defaultMinItemHeight` in a column) per child. A pane's minimum is its
##   `minSize`, which the desktop sets to 200 px on every pane
##   (`DockDimensions.componentMinSize`), else that default. The limits are
##   not ordered: a side already under its minimum pushes the splitter away
##   as soon as it moves. On release the two children share
##   their combined size in the ratio of the pixels either side of where the
##   splitter was let go; the other children keep theirs.
##
## Pure functions of the tree, so the C and JS backends test them headless.

import ct_docking_layout/[layout_model, golden_layout_hit]
import ./dock_dom_frame

proc parentPath(root, target: LayoutNode; path: var seq[LayoutNode]): bool =
  ## The containers from `root` down to `target`'s parent, in order.
  if root.isNil: return false
  for c in root.children:
    if c == target:
      path.add root
      return true
    if c.kind != lnPane:
      path.add root
      if parentPath(c, target, path): return true
      discard path.pop()
  false

proc stackOf*(root, leaf: LayoutNode): LayoutNode =
  ## The stack `leaf` is a tab of, or nil when it is a bare pane (drawn as a
  ## stack of one) or not in the tree.
  var path: seq[LayoutNode] = @[]
  if parentPath(root, leaf, path) and path[^1].kind == lnStack: path[^1]
  else: nil

proc activateLeaf*(root, leaf: LayoutNode): bool =
  ## Make `leaf` its stack's active tab. False when it already was, or is not
  ## a tab of a stack in `root`.
  let s = stackOf(root, leaf)
  if s.isNil: return false
  let i = s.children.find(leaf)
  if i < 0 or s.activeIndex == i: return false
  s.activeIndex = i
  true

proc resolvePercents*(container: LayoutNode) =
  ## The children's weights as GoldenLayout holds them once a layout is
  ## loaded: percentages (`calculateRelativeSizes`).
  var weights: seq[float] = @[]
  for c in container.children: weights.add c.weight
  let percents = goldenLayoutPercents(weights)
  for i, c in container.children: c.weight = percents[i]

proc removeChild(root: var LayoutNode; path: seq[LayoutNode]; depth: int;
                 child: LayoutNode) =
  ## Remove `child` from `path[depth]`, GoldenLayout's way, and carry the
  ## consequences up the tree.
  let container = path[depth]
  if container.kind in {lnRow, lnColumn}: resolvePercents(container)
  let index = container.children.find(child)
  if index < 0: return
  container.children.delete(index)
  if container.kind == lnStack:
    if container.children.len > 0:
      if container.activeIndex == index:
        container.activeIndex = if index == 0: 0 else: index - 1
      elif container.activeIndex > index:
        dec container.activeIndex
      return
  elif container.children.len > 0:
    resolvePercents(container)
    if container.children.len == 1:
      # Replaced by its one child, which takes the container's size.
      let only = container.children[0]
      only.weight = container.weight
      if depth == 0:
        root = only
      else:
        let parent = path[depth - 1]
        let at = parent.children.find(container)
        parent.children[at] = only
    return
  # The container is empty: it goes from its parent too.
  if depth == 0:
    root = nil
  else:
    removeChild(root, path, depth - 1, container)

proc closeLeaf*(root: var LayoutNode; leaf: LayoutNode): bool =
  ## Close the tab `leaf` as GoldenLayout closes it. `root` is replaced when
  ## the tree's top changes (a root container folded into its child, or the
  ## last pane closed: nil). False when `leaf` is not in the tree.
  if root.isNil: return false
  if root == leaf:
    root = nil
    return true
  var path: seq[LayoutNode] = @[]
  if not parentPath(root, leaf, path): return false
  removeChild(root, path, path.high, leaf)
  true

proc replaceNode(root: var LayoutNode; old, by: LayoutNode) =
  ## `replaceChild`: `by` takes `old`'s place and its size.
  by.weight = old.weight
  if root == old:
    root = by
    return
  var path: seq[LayoutNode] = @[]
  if not parentPath(root, old, path): return
  let parent = path[^1]
  parent.children[parent.children.find(old)] = by

proc parentOf(root, node: LayoutNode): LayoutNode =
  var path: seq[LayoutNode] = @[]
  if parentPath(root, node, path): path[^1] else: nil

proc dropOnHeader*(root: var LayoutNode; target, leaf: LayoutNode;
                   index: int) =
  ## `Stack.onDrop` on the header at `index`: `leaf` joins `target`'s tabs
  ## there and becomes active. `target` is a stack, or a bare pane (a stack
  ## of one), which becomes a stack.
  var s = target
  if target.kind == lnPane:
    s = stack([])
    replaceNode(root, target, s)
    target.weight = 0.0
    s.children = @[target]
  let at = max(0, min(index, s.children.len))
  s.children.insert(leaf, at)
  s.activeIndex = at

proc dropOnSegment*(root: var LayoutNode; target, leaf: LayoutNode;
                    segment: GlSegment) =
  ## `Stack.onDrop` on `target`'s left, top, right or bottom (a body drop, on
  ## an empty stack, is a header drop at 0).
  if segment in {segHeader, segBody, segCentre, segNone}:
    dropOnHeader(root, target, leaf, (if segment == segBody: 0 else: target.children.len))
    return
  let vertical = segment in {segTop, segBottom}
  let before = segment in {segTop, segLeft}
  let added = stack([leaf])
  let parent = parentOf(root, target)
  if not parent.isNil and ((vertical and parent.kind == lnColumn) or
                           (not vertical and parent.kind == lnRow)):
    resolvePercents(parent)
    let at = parent.children.find(target)
    parent.children.insert(added, if before: at else: at + 1)
    target.weight = target.weight * 0.5
    added.weight = target.weight
    resolvePercents(parent)
  else:
    let rc = if vertical: column([]) else: row([])
    replaceNode(root, target, rc)
    target.weight = 50.0
    added.weight = 50.0
    rc.children = if before: @[added, target] else: @[target, added]

proc dropOnSide*(root: var LayoutNode; leaf: LayoutNode; side: GlSide) =
  ## `GroundItem.onDrop` on a side of the whole layout.
  let added = stack([leaf])
  if root.isNil:
    root = added
    return
  let rowKind = side in {gsLeft, gsRight}
  let before = side in {gsLeft, gsTop}
  let kind = if rowKind: lnRow else: lnColumn
  if root.kind != kind:
    let rc = if rowKind: row([]) else: column([])
    let top = root
    root = rc
    top.weight = 50.0
    added.weight = 50.0
    rc.children = if before: @[added, top] else: @[top, added]
  else:
    resolvePercents(root)
    let sibling = root.children[if before: 0 else: root.children.high]
    root.children.insert(added, if before: 0 else: root.children.len)
    sibling.weight = sibling.weight * 0.5
    added.weight = sibling.weight
    resolvePercents(root)

proc addTopLevel*(root, node: LayoutNode; index: int): bool =
  ## `RowOrColumn.addChild` on the layout's top container: `node` goes in at
  ## `index` and gets `1/n` of it, and every other child is scaled by
  ## `(100 - that) / 100`, the sizes first resolved to percentages as
  ## GoldenLayout holds them. False when the top is not a row or column
  ## (GoldenLayout refuses then too: `utils.openNewLayoutContainer`).
  if root.isNil or root.kind notin {lnRow, lnColumn}: return false
  var weights: seq[float] = @[]
  for c in root.children: weights.add c.weight
  let percents = goldenLayoutPercents(weights)
  let n = root.children.len + 1
  let share = (1.0 / float(n)) * 100.0
  for i, c in root.children:
    c.weight = percents[i] * ((100.0 - share) / 100.0)
  node.weight = share
  root.children.insert(node, max(0, min(index, root.children.len)))
  true

proc addItemToTop*(root: var LayoutNode; leaf: LayoutNode; atStart: bool) =
  ## GoldenLayout's `addItem(config, index)` on the layout's top item (the
  ## ground item's first child), at index 0 (`atStart`) or at the end:
  ## - a top row or column gets a new stack holding `leaf`, sized as
  ##   `RowOrColumn.addChild` sizes it (`addTopLevel`);
  ## - a top stack, or a bare pane, gets `leaf` as a tab there, made active
  ##   (`Stack.addChild`);
  ## - an empty layout gets the stack as its top.
  ## The placement of an unpinned pane (`auto_hide`'s unpin) and of a pane
  ## arriving from another window (`panel_transfer.handlePanelAttach`, which
  ## adds at index 0: its `addItem` binding's default index).
  if root.isNil:
    root = stack([leaf])
  elif root.kind in {lnRow, lnColumn}:
    discard addTopLevel(root, stack([leaf]),
                        if atStart: 0 else: root.children.len)
  else:
    let n = if root.kind == lnStack: root.children.len else: 1
    dropOnHeader(root, root, leaf, if atStart: 0 else: n)

type
  SplitterSpan* = object
    ## What a splitter drag reads when it starts: the splitter's container
    ## and place in it, and the pixel sizes GoldenLayout reads from the
    ## inline styles of the children either side (and of all of them).
    container*: int
      ## `DockElem.container`.
    index*: int
      ## The splitter divides child `index` from child `index + 1`.
    beforePx*, afterPx*: int
    childrenPx*: int
      ## The container's extent less its splitters: what its children share.
    horizontal*: bool
      ## A row's splitter (moves along x); a column's moves along y.

proc splitterSpan*(frame, splitter: DockElem): SplitterSpan =
  ## The span of `splitter`, an element of `frame`. `container` is -1 when
  ## the splitter is not in the frame.
  result.container = -1
  proc search(e: DockElem; r: var SplitterSpan): bool =
    if e.kind in {deRow, deColumn}:
      let at = e.children.find(splitter)
      if at > 0 and at + 1 < e.children.len:
        r.container = e.container
        r.index = splitter.splitIndex
        r.horizontal = e.kind == deRow
        let before = e.children[at - 1]
        let after = e.children[at + 1]
        r.beforePx = if r.horizontal: before.width else: before.height
        r.afterPx = if r.horizontal: after.width else: after.height
        r.childrenPx = 0
        for c in e.children:
          if c.kind != deSplitter:
            r.childrenPx += (if r.horizontal: c.width else: c.height)
        return true
    for c in e.children:
      if search(c, r): return true
    false
  discard search(frame, result)

proc minItemAlong(container: LayoutNode; dims: DockDimensions): int =
  ## `calculateContentItemMinSize` of an item without its own `minSize`.
  if container.kind == lnColumn: dims.minItemHeight else: dims.minItemWidth

proc childrenMinSize(child: LayoutNode; minItem: int;
                     dims: DockDimensions): int =
  ## `calculateContentItemsTotalMinSize(item.contentItems)`: one minimum per
  ## child of the item. A stack's children are panes (a bare pane is
  ## GoldenLayout's stack of one), each with its `minSize` when it has one; a
  ## row's or a column's are containers, with the default.
  let pane = if dims.componentMinSize > 0: dims.componentMinSize else: minItem
  case child.kind
  of lnPane: pane
  of lnStack: child.children.len * pane
  else: child.children.len * minItem

proc splitterLimits*(container: LayoutNode; span: SplitterSpan;
                     dims: DockDimensions): tuple[lo, hi: float] =
  ## `onSplitterDragStart`: how far the splitter may move, in pixels from
  ## where it is (`lo` <= 0 <= `hi` unless a child is already under its
  ## minimum).
  let minItem = minItemAlong(container, dims)
  let before = container.children[span.index]
  let after = container.children[span.index + 1]
  (lo: -float(span.beforePx - childrenMinSize(before, minItem, dims)),
   hi: float(span.afterPx - childrenMinSize(after, minItem, dims)))

proc clampSplitter*(offset: float; limits: tuple[lo, hi: float]): float =
  ## `onSplitterDrag`: the pointer's offset along the container's axis, held
  ## within the limits (the lower one first, as GoldenLayout applies them).
  min(max(offset, limits.lo), limits.hi)

const ZeroPercent* = 1e-300
  ## GoldenLayout's 0% as a core weight (where 0 means unsized): no extent is
  ## large enough for its share to reach a pixel, and adding it to 100 leaves
  ## 100.

proc releaseSplitter*(container: LayoutNode; span: SplitterSpan;
                      position: float; dims: DockDimensions) =
  ## `onSplitterDragStop` with the splitter let go `position` pixels from
  ## where it was (already clamped): the children either side share their
  ## combined size in the ratio of the pixels either side of it. The sizes
  ## are the ones GoldenLayout holds — percentages, after its last
  ## `respectMinItemSize` — and every child keeps that form.
  var weights: seq[float] = @[]
  for c in container.children: weights.add c.weight
  let held = respectMinItemPercents(span.childrenPx,
                                    goldenLayoutPercents(weights),
                                    minItemAlong(container, dims))
  for i, c in container.children: c.weight = held[i]
  let before = container.children[span.index]
  let after = container.children[span.index + 1]
  let inRange = (position + float(span.beforePx)) /
                float(span.beforePx + span.afterPx)
  let total = before.weight + after.weight
  before.weight = inRange * total
  after.weight = (1.0 - inRange) * total
  # A side let go at a limit of 0 px (a column's default minimum) is 0% on
  # GoldenLayout, but a weight of 0 is the core's "unsized", which shares
  # what the sized siblings leave: hold it as the least share instead, which
  # every step of GoldenLayout's arithmetic floors to the same 0 px.
  if before.weight <= 0.0: before.weight = ZeroPercent
  if after.weight <= 0.0: after.weight = ZeroPercent
