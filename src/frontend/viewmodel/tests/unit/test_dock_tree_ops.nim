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
##   6. A splitter drag does what `RowOrColumn`'s splitter handlers do: the
##      frame names each splitter's container and place; the drag's limits
##      are the pixels either side less the total of each side's OWN
##      children's minimums (a pane's 50 px on the desktop per tab of a
##      stack or for a bare pane, GoldenLayout's default per child of a nested
##      row or column: 10 px across a row, 0 down a column); the
##      offset is clamped to them; on release the two children share their
##      combined size in the ratio of the pixels either side of the release
##      point, the others keep theirs, and the sizes held are GoldenLayout's
##      percentages after `respectMinItemSize`.
##   7. A pane added to the top item (`addItemToTop`: an unpin, and a pane
##      arriving from another window) lands where GoldenLayout's `addItem` on
##      the ground item's first child puts it: a top row or column gets a new
##      stack at the start or the end with `1/n` of it, the others scaled into
##      the rest (`RowOrColumn.addChild`); a top stack, or a bare pane, gets
##      it as its last tab, active (`Stack.addChild`); an empty layout gets
##      the stack as its top.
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

suite "dock_tree_ops: adding to the top item":
  test "a top row gets a new stack at the end with 1/n, the others scaled":
    let a = stack([pane(paneState)], weight = 40.0)
    let b = stack([pane(paneEventLog)], weight = 60.0)
    var root = row([a, b])
    let arrived = pane(paneScratchpad)
    addItemToTop(root, arrived, atStart = false)
    ck root.kind == lnRow and root.children.len == 3
    ck root.children[2].kind == lnStack and root.children[2].children == @[arrived]
    ck abs(root.children[2].weight - 100.0 / 3.0) < 1e-9
    ck abs(a.weight - 40.0 * (200.0 / 3.0) / 100.0) < 1e-9
    ck abs(b.weight - 60.0 * (200.0 / 3.0) / 100.0) < 1e-9

  test "at the start, the new stack goes first":
    let a = stack([pane(paneState)], weight = 50.0)
    let b = stack([pane(paneEventLog)], weight = 50.0)
    var root = column([a, b])
    let arrived = pane(paneScratchpad)
    addItemToTop(root, arrived, atStart = true)
    ck root.kind == lnColumn and root.children.len == 3
    ck root.children[0].children == @[arrived]
    ck root.children[1] == a and root.children[2] == b

  test "a top stack gets it as its last tab, made active":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    var root = stack([a, b], activeIndex = 0)
    let arrived = pane(paneScratchpad)
    addItemToTop(root, arrived, atStart = false)
    ck root.kind == lnStack
    ck root.children == @[a, b, arrived]
    ck root.activeIndex == 2

  test "a bare pane at the top becomes a stack of the two":
    let lone = pane(paneState)
    var root = lone
    let arrived = pane(paneScratchpad)
    addItemToTop(root, arrived, atStart = false)
    ck root.kind == lnStack
    ck root.children == @[lone, arrived]
    ck root.activeIndex == 1

  test "an empty layout gets the stack as its top":
    var root: LayoutNode = nil
    let arrived = pane(paneScratchpad)
    addItemToTop(root, arrived, atStart = false)
    ck not root.isNil and root.kind == lnStack and root.children == @[arrived]

  test "the planted twin: the new stack does not take half the row":
    let a = stack([pane(paneState)], weight = 25.0)
    let b = stack([pane(paneEventLog)], weight = 25.0)
    let c = stack([pane(paneCalltrace)], weight = 50.0)
    var root = row([a, b, c])
    addItemToTop(root, pane(paneScratchpad), atStart = false)
    ck abs(root.children[3].weight - 25.0) < 1e-9
    ck abs(c.weight - 37.5) < 1e-9

proc splittersOf(frame: DockElem): seq[DockElem] =
  var found: seq[DockElem] = @[]
  walk(frame, proc (e: DockElem) =
    if e.kind == deSplitter: found.add e)
  found

proc extentsOf(frame: DockElem; kind: DockElemKind): seq[int] =
  ## The widths (a row) or heights (a column) of the first `kind`'s children.
  var found: DockElem
  walk(frame, proc (e: DockElem) =
    if found.isNil and e.kind == kind: found = e)
  for c in found.children:
    if c.kind != deSplitter:
      result.add(if kind == deRow: c.width else: c.height)

suite "dock_tree_ops: splitters":
  test "the frame names each splitter's container and place":
    let root = row([stack([pane(paneState)]),
                    column([pane(paneEventLog), pane(paneCalltrace)]),
                    pane(paneScratchpad)])
    let frame = dockFrame(root, 1008, 600)
    var containers: seq[LayoutNode] = @[]
    containersOf(root, containers)
    ck containers.len == 2
    ck containers[0] == root
    ck containers[1] == root.children[1]
    let sp = splittersOf(frame)
    ck sp.len == 3
    ck sp[0].container == 0 and sp[0].splitIndex == 0
    ck sp[1].container == 1 and sp[1].splitIndex == 0
    ck sp[2].container == 0 and sp[2].splitIndex == 1

  test "the span is the pixels either side, read from the frame":
    let root = row([stack([pane(paneState)], weight = 40.0),
                    pane(paneEventLog, weight = 60.0)])
    let frame = dockFrame(root, 1004, 600)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    ck span.container == 0
    ck span.index == 0
    ck span.horizontal
    ck span.beforePx == 400
    ck span.afterPx == 600
    ck span.childrenPx == 1000

  test "the limits leave each side its own children's minimums":
    # GoldenLayout's defaults alone (no pane minimum): a stack of two tabs
    # before, 2 x 10 px; a bare pane after, 10 px.
    var glDims = DesktopDockDimensions
    glDims.componentMinSize = 0
    let s = stack([pane(paneState), pane(paneCalltrace)], weight = 40.0)
    let root = row([s, pane(paneEventLog, weight = 60.0)])
    let frame = dockFrame(root, 1004, 600)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    let lim = splitterLimits(root, span, glDims)
    ck lim.lo == -380.0
    ck lim.hi == 590.0
    ck clampSplitter(1000.0, lim) == 590.0
    ck clampSplitter(-1000.0, lim) == -380.0
    ck clampSplitter(37.5, lim) == 37.5

  test "on the desktop every pane holds 50 px, one per tab":
    # `DesktopDockDimensions.componentMinSize` is `MIN_STACK_PX` (50 px).
    # Two tabs before hold 100 px of their 400, the pane after 50 of its 600.
    let s = stack([pane(paneState), pane(paneCalltrace)], weight = 40.0)
    let root = row([s, pane(paneEventLog, weight = 60.0)])
    let frame = dockFrame(root, 1004, 600)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    let lim = splitterLimits(root, span, DesktopDockDimensions)
    ck lim.lo == -300.0
    ck lim.hi == 550.0

  test "a nested row or column counts its container's default per child":
    let col = column([pane(paneState), pane(paneEventLog), pane(paneCalltrace)],
                     weight = 50.0)
    let root = row([col, pane(paneScratchpad, weight = 50.0)])
    let frame = dockFrame(root, 1004, 600)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    let lim = splitterLimits(root, span, DesktopDockDimensions)
    ck lim.lo == -float(span.beforePx - 30)
    ck lim.hi == float(span.afterPx - 50)

  test "a pane's 50 px holds down a column too":
    let root = column([pane(paneState, weight = 30.0),
                       pane(paneEventLog, weight = 70.0)])
    let frame = dockFrame(root, 800, 1004)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    ck not span.horizontal
    ck span.beforePx == 300 and span.afterPx == 700
    let lim = splitterLimits(root, span, DesktopDockDimensions)
    ck lim.lo == -250.0
    ck lim.hi == 650.0

  test "a column's default minimum is 0":
    var glDims = DesktopDockDimensions
    glDims.componentMinSize = 0
    let root = column([column([pane(paneState), pane(paneCalltrace)], weight = 30.0),
                       pane(paneEventLog, weight = 70.0)])
    let frame = dockFrame(root, 800, 1004)
    let span = splitterSpan(frame, splittersOf(frame)[^1])
    let lim = splitterLimits(root, span, glDims)
    ck lim.lo == -float(span.beforePx)
    ck lim.hi == float(span.afterPx)

  test "a side under its minimum pushes the splitter away (unordered limits)":
    # Three tabs need 150 px and have 100: the lower limit is +50, and
    # GoldenLayout applies it before the upper one.
    let s = stack([pane(paneState), pane(paneCalltrace), pane(paneScratchpad)],
                  weight = 10.0)
    let root = column([s, pane(paneEventLog, weight = 90.0)])
    let frame = dockFrame(root, 800, 1004)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    ck span.beforePx == 100 and span.afterPx == 900
    let lim = splitterLimits(root, span, DesktopDockDimensions)
    ck lim.lo == 50.0
    ck lim.hi == 850.0
    ck clampSplitter(-50.0, lim) == 50.0

  test "a release shares the two sides' size at the release point":
    let a = stack([pane(paneState)], weight = 40.0)
    let b = pane(paneEventLog, weight = 60.0)
    let root = row([a, b])
    let frame = dockFrame(root, 1004, 600)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    releaseSplitter(root, span, 100.0, DesktopDockDimensions)
    ck abs(a.weight - 50.0) < 1e-9
    ck abs(b.weight - 50.0) < 1e-9
    ck extentsOf(dockFrame(root, 1004, 600), deRow) == @[500, 500]

  test "a side let go at 0 px stays at 0 px, not unsized":
    # A row of two stacks above a pane, in a column: the row's minimum is 0
    # (a column's default per child), so the splitter goes to the top and
    # GoldenLayout holds the row at 0%.
    let r = row([stack([pane(paneState)]), stack([pane(paneCalltrace)])],
                weight = 58.0)
    let b = stack([pane(paneEventLog)], weight = 42.0)
    let root = column([r, b])
    let frame = dockFrame(root, 1000, 968)
    let span = splitterSpan(frame, splittersOf(frame)[^1])
    let lim = splitterLimits(root, span, DesktopDockDimensions)
    ck lim.lo == -float(span.beforePx)
    releaseSplitter(root, span, lim.lo, DesktopDockDimensions)
    ck r.weight > 0.0
    ck extentsOf(dockFrame(root, 1000, 968), deColumn) == @[0, 964]

  test "a release leaves the other children their sizes":
    let a = pane(paneState, weight = 20.0)
    let b = pane(paneEventLog, weight = 30.0)
    let c = pane(paneCalltrace, weight = 50.0)
    let root = row([a, b, c])
    let frame = dockFrame(root, 1008, 600)
    let span = splitterSpan(frame, splittersOf(frame)[1])
    ck span.beforePx == 300 and span.afterPx == 500
    releaseSplitter(root, span, -100.0, DesktopDockDimensions)
    ck abs(a.weight - 20.0) < 1e-9
    ck abs(b.weight - 20.0) < 1e-9
    ck abs(c.weight - 60.0) < 1e-9

  test "unsized children are released as the percentages they resolve to":
    let a = pane(paneState)
    let b = pane(paneEventLog)
    let root = row([a, b])
    let frame = dockFrame(root, 1004, 600)
    let span = splitterSpan(frame, splittersOf(frame)[0])
    releaseSplitter(root, span, -250.0, DesktopDockDimensions)
    ck abs(a.weight - 25.0) < 1e-9
    ck abs(b.weight - 75.0) < 1e-9

  test "the sizes held are GoldenLayout's, after respectMinItemSize":
    # 5 px of 1000 is under the 10 px minimum: GoldenLayout lifts it to 10
    # and keeps 1% as that child's size, taking the room from the others.
    let a = pane(paneState, weight = 0.5)
    let b = pane(paneEventLog, weight = 49.5)
    let c = pane(paneCalltrace, weight = 50.0)
    let root = row([a, b, c])
    let frame = dockFrame(root, 1008, 600)
    let span = splitterSpan(frame, splittersOf(frame)[1])
    releaseSplitter(root, span, 0.0, DesktopDockDimensions)
    ck abs(a.weight - 1.0) < 1e-9
    ck abs(a.weight + b.weight + c.weight - 100.0) < 1e-9

echo "CHECKS: ", CHECKS
