## test_dock_tree_ops.nim — **activating and closing a tab on the native
## layout renderer does to the tree what GoldenLayout 2.6.0 does to its
## items.**
##
## Run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_dock_tree_ops.nim
##   (and under `nim js -d:nodejs` for the vm-unit-js lane)
##
## What it asserts, against the real `view_vocabulary/dock_tree_ops` and
## `dock_dom_frame`, each case worked from GoldenLayout's source
## (`items/stack.ts`, `items/row-or-column.ts`, `items/content-item.ts`):
##
##   1. Activating makes the tab its stack's active one; activating the
##      active tab changes nothing.
##   2. Closing the active tab activates the one before it, or the one after
##      it when it was the first (`Stack.removeChild`); closing another tab
##      keeps the active tab active.
##   3. A stack left empty is removed; the row's other children take its room
##      in proportion to their sizes; a row or column left with one child is
##      replaced by it, which takes the container's size; the root folds the
##      same way, and the last pane leaves an empty tree.
##   4. A dropped tab lands where GoldenLayout's `onDrop` puts it: on a
##      header at the index (and active), beside a stack in its row or column
##      sharing its size, in a new row or column with it at 50% each, or on a
##      side of the whole layout (`Stack.onDrop`, `GroundItem.onDrop`).
##   5. The frame draws GoldenLayout's focus: `lm_focused` on the focused
##      pane's tab, its title and its stack's header, and nowhere else.
##
## No mocks: every case is a pure function of values.

import std/unittest

import ct_docking_layout/[layout_model, golden_layout_hit]
import ../../../headless_app/codetracer_panes
import ../../../view_vocabulary/[dock_dom_frame, dock_tree_ops]

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc walk(e: DockElem; visit: proc (e: DockElem)) =
  visit(e)
  for c in e.children: walk(c, visit)

suite "dock_tree_ops":
  test "activating a tab makes it the stack's active one":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let s = stack([a, b], activeIndex = 0)
    let root = row([s, pane(paneCalltrace)])
    ck activateLeaf(root, b)
    ck s.activeIndex == 1
    ck not activateLeaf(root, b)
    ck not activateLeaf(root, pane(paneScratchpad))

  test "closing the active tab activates the one before it, or after the first":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let c = pane(paneScratchpad)
    let s = stack([a, b, c], activeIndex = 2)
    var root = row([s, pane(paneCalltrace)])
    ck closeLeaf(root, c)
    ck s.children == @[a, b]
    ck s.activeIndex == 1          # the one before it
    s.activeIndex = 0
    ck closeLeaf(root, a)
    ck s.children == @[b]
    ck s.activeIndex == 0          # the first closed: the one after it

  test "closing another tab keeps the active tab active":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let c = pane(paneScratchpad)
    let s = stack([a, b, c], activeIndex = 2)
    var root = row([s, pane(paneCalltrace)])
    ck closeLeaf(root, a)
    ck s.children[s.activeIndex] == c

  test "an emptied stack goes, and the row's others share its room by size":
    let lone = pane(paneTerminalOutput)
    let s = stack([lone])
    let x = pane(paneState, weight = 30.0)
    let y = pane(paneEventLog, weight = 50.0)
    s.weight = 20.0
    var root = row([x, s, y])
    ck closeLeaf(root, lone)
    ck root.kind == lnRow
    ck root.children == @[x, y]
    # 30 and 50 of the 80 left, scaled to 100: 37.5 and 62.5.
    ck abs(x.weight - 37.5) < 1e-9
    ck abs(y.weight - 62.5) < 1e-9

  test "a column left with one child is replaced by it, which takes its size":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let col = column([a, b], weight = 40.0)
    let other = pane(paneCalltrace, weight = 60.0)
    var root = row([col, other])
    ck closeLeaf(root, b)
    ck root.children[0] == a
    ck abs(a.weight - 40.0) < 1e-9
    ck abs(other.weight - 60.0) < 1e-9

  test "the root folds into its last child, and the last pane empties the tree":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    var root = row([a, b])
    ck closeLeaf(root, b)
    ck root == a
    ck closeLeaf(root, a)
    ck root.isNil
    var r2 = row([pane(paneState)])
    ck not closeLeaf(r2, pane(paneEventLog))

  test "the planted twin: closing does not leave a one-child row behind":
    # The check above must be able to fail: a row of one is a row GoldenLayout
    # never keeps.
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let c = pane(paneCalltrace)
    var root = row([column([a, b]), c])
    ck closeLeaf(root, b)
    var oneChildContainers = 0
    proc count(n: LayoutNode) =
      if n.kind in {lnRow, lnColumn} and n.children.len == 1: inc oneChildContainers
      for k in n.children: count(k)
    count(root)
    ck oneChildContainers == 0

  test "the frame draws GoldenLayout's focus on one tab, its title and its header":
    let t = row([stack([pane(paneState), pane(paneEventLog)], activeIndex = 1),
                 pane(paneCalltrace)])
    let frame = dockFrame(t, 1000, 600, focusedLeaf = 1)
    var focused: seq[DockElemKind] = @[]
    walk(frame, proc (e: DockElem) =
      if "lm_focused" in e.classes: focused.add e.kind)
    ck focused == @[deHeader, deTab, deTitle]
    var unfocused = 0
    walk(dockFrame(t, 1000, 600), proc (e: DockElem) =
      if "lm_focused" in e.classes: inc unfocused)
    ck unfocused == 0

suite "dock_tree_ops: drops":
  test "a header drop inserts at the index and makes the tab active":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let s = stack([a, b], activeIndex = 0)
    var root = row([s, pane(paneCalltrace)])
    let moved = pane(paneScratchpad)
    dropOnHeader(root, s, moved, 1)
    ck s.children == @[a, moved, b]
    ck s.activeIndex == 1

  test "reordering within a strip is a take-out then a header drop":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let c = pane(paneScratchpad)
    let s = stack([a, b, c], activeIndex = 0)
    var root = row([s, pane(paneCalltrace)])
    ck closeLeaf(root, a)
    dropOnHeader(root, s, a, 2)
    ck s.children == @[b, c, a]
    ck s.activeIndex == 2

  test "a header drop on a bare pane makes it a stack, keeping its size":
    let lone = pane(paneState, weight = 30.0)
    var root = row([lone, pane(paneEventLog, weight = 70.0)])
    let moved = pane(paneScratchpad)
    dropOnHeader(root, lone, moved, 1)
    ck root.children[0].kind == lnStack
    ck root.children[0].children == @[lone, moved]
    ck abs(root.children[0].weight - 30.0) < 1e-9

  test "a side drop beside a stack in a matching row shares the stack's size":
    let a = stack([pane(paneState)], weight = 40.0)
    let b = stack([pane(paneEventLog)], weight = 60.0)
    var root = row([a, b])
    let moved = pane(paneScratchpad)
    dropOnSegment(root, b, moved, segLeft)
    ck root.children.len == 3
    ck root.children[1].kind == lnStack and root.children[1].children == @[moved]
    ck abs(a.weight - 40.0) < 1e-9
    ck abs(root.children[1].weight - 30.0) < 1e-9
    ck abs(b.weight - 30.0) < 1e-9

  test "a top drop on a stack in a row makes a column of the two at 50% each":
    let a = stack([pane(paneState)], weight = 40.0)
    let b = stack([pane(paneEventLog)], weight = 60.0)
    var root = row([a, b])
    let moved = pane(paneScratchpad)
    dropOnSegment(root, b, moved, segTop)
    let col = root.children[1]
    ck col.kind == lnColumn
    ck abs(col.weight - 60.0) < 1e-9
    ck col.children[0].children == @[moved]
    ck col.children[1] == b
    ck abs(col.children[0].weight - 50.0) < 1e-9 and abs(b.weight - 50.0) < 1e-9

  test "a layout-side drop on a matching top halves the neighbour":
    let a = stack([pane(paneState)], weight = 40.0)
    let b = stack([pane(paneEventLog)], weight = 60.0)
    var root = row([a, b])
    dropOnSide(root, pane(paneScratchpad), gsRight)
    ck root.children.len == 3
    ck abs(b.weight - 30.0) < 1e-9
    ck abs(root.children[2].weight - 30.0) < 1e-9

  test "a layout-side drop across the top's axis wraps the top at 50%":
    let a = stack([pane(paneState)], weight = 40.0)
    let b = stack([pane(paneEventLog)], weight = 60.0)
    var root = row([a, b])
    let oldRoot = root
    dropOnSide(root, pane(paneScratchpad), gsBottom)
    ck root.kind == lnColumn
    ck root.children[0] == oldRoot
    ck abs(oldRoot.weight - 50.0) < 1e-9

echo "CHECKS: ", CHECKS
