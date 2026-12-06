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
