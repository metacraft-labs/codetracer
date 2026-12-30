## test_dock_dom_frame.nim — **the native docking renderer's frame: the
## element tree GoldenLayout 2.6.0 builds for a layout, as a value.**
##
## Run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_dock_dom_frame.nim
##   (and under `nim js -d:nodejs` for the vm-unit-js lane)
##
## What it asserts, against the real projection (`view_vocabulary/dock_dom_frame`)
## on the real shared default (`codetracer_panes.sharedDefaultLayout`, the tree the
## desktop's `default_layout.json` is generated from) and on a stress layout of
## 60 panes in nested rows, columns and stacks:
##
##   1. **Totality and disjointness.** The boxes the window shows — every
##      stack's header and items, every splitter — cover the layout exactly:
##      no two overlap and their areas add up to the window's. Along every row
##      and column the children and splitters sit edge to edge from the
##      container's start to its end. Every pane gets exactly one content
##      element.
##   2. **GoldenLayout's sizes.** Every splitter is `borderWidth` thick with a
##      `borderGrabWidth` drag handle centred on it, as `Splitter` writes it.
##      A container divides its extent with `RowOrColumn`'s arithmetic:
##      percentages, floored, the lost pixels to the FIRST children — checked
##      against numbers worked by hand from GoldenLayout's source, where the
##      largest-remainder rounding the other front ends use gives different
##      ones.
##   3. **GoldenLayout's structure and classes.** The root, rows, columns,
##      stacks, headers, tab strips, tabs, splitters and contents carry the
##      `lm_*` classes, tags and nesting GoldenLayout 2.6.0 creates
##      (`node_modules/golden-layout/src/ts/...`), with the header's control
##      bar emptied as the desktop empties it, so the desktop
##      stylesheet and the page objects' selectors apply to the native path
##      unchanged.
##   4. **Stacks.** A stack's header is `headerHeight` tall and its items take
##      the rest; exactly the active tab carries `lm_active` and exactly its
##      component is shown; a bare pane is drawn as a stack of one.
##
## No mocks: every case is a pure function of values.

import std/[strutils, unittest]

import ct_docking_layout/layout_model
import ../../../headless_app/codetracer_panes
import ../../../view_vocabulary/dock_dom_frame

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

proc walk(e: DockElem; visit: proc (e: DockElem)) =
  visit(e)
  for c in e.children:
    walk(c, visit)

proc countKind(e: DockElem; k: DockElemKind): int =
  var n = 0
  walk(e, proc (x: DockElem) =
    if x.kind == k: inc n)
  n

type Box = tuple[x, y, w, h: int]

proc shownBoxes(e, parent: DockElem; into: var seq[Box]) =
  ## The boxes that tile the window: splitters (whose cross extent is their
  ## container's, which GoldenLayout leaves to the stylesheet), each stack's
  ## header, and each stack's items.
  if e.hidden: return
  case e.kind
  of deSplitter:
    if parent.kind == deRow: into.add (e.x, e.y, e.width, parent.height)
    else: into.add (e.x, e.y, parent.width, e.height)
  of deStack:
    let header = e.children[0]
    let items = e.children[1]
    into.add (header.x, header.y, e.width, header.height)
    into.add (items.x, items.y, items.width, items.height)
  else:
    for c in e.children: shownBoxes(c, e, into)

proc overlaps(a, b: Box): bool =
  a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h

proc tiles(frame: DockElem): bool =
  ## Total and disjoint over the window.
  var boxes: seq[Box] = @[]
  shownBoxes(frame, frame, boxes)
  var area = 0
  for i, a in boxes:
    if a.w < 0 or a.h < 0: return false
    if a.x < 0 or a.y < 0 or a.x + a.w > frame.width or
       a.y + a.h > frame.height: return false
    area += a.w * a.h
    for j in i + 1 ..< boxes.len:
      if a.w > 0 and a.h > 0 and boxes[j].w > 0 and boxes[j].h > 0 and
         overlaps(a, boxes[j]):
        return false
  area == frame.width * frame.height

proc edgeToEdge(e: DockElem): bool =
  ## Along every row and column, children and splitters abut from the
  ## container's start to its end and span its cross extent.
  result = true
  if e.kind in {deRow, deColumn}:
    let row = e.kind == deRow
    var at = if row: e.x else: e.y
    for c in e.children:
      if (if row: c.x else: c.y) != at: return false
      if (if row: c.y else: c.x) != (if row: e.y else: e.x): return false
      let along = if row: c.width else: c.height
      if c.kind != deSplitter:
        let cross = if row: c.height else: c.width
        if cross != (if row: e.height else: e.width): return false
      at += along
    if at != (if row: e.x + e.width else: e.y + e.height): return false
  for c in e.children:
    if not edgeToEdge(c): return false

proc stressLayout(): LayoutNode =
  ## 60 panes: a row of four columns, each of three rows of stacks of five,
  ## weights mixed between declared and unsized.
  const kinds = [paneState, paneEventLog, paneCalltrace, paneScratchpad,
                 paneFileTree]
  var cols: seq[LayoutNode] = @[]
  for c in 0 ..< 4:
    var rowsOf: seq[LayoutNode] = @[]
    for r in 0 ..< 3:
      var panes: seq[LayoutNode] = @[]
      for p in 0 ..< 5:
        panes.add pane(kinds[(c + r + p) mod kinds.len],
                       title = "p" & $(c * 15 + r * 5 + p))
      rowsOf.add stack(panes, activeIndex = (c + r) mod 5,
                       weight = (if r == 1: 0.0 else: 30.0))
    cols.add column(rowsOf, weight = float(10 + 5 * c))
  row(cols)

suite "dock_dom_frame":
  let shared = sharedDefaultLayout()
  let tree = foldLayout(shared, 1000)
  let stress = stressLayout()

  test "every pane gets exactly one content element, in depth-first order":
    for t in [tree, stress]:
      let frame = dockFrame(t, 1920, 1080)
      ck countKind(frame, deContent) == allPanes(t).len
      var leaves: seq[int] = @[]
      walk(frame, proc (x: DockElem) =
        if x.kind == deContent: leaves.add x.leaf)
      for i, l in leaves:
        ck l == i
    ck countKind(dockFrame(stress, 1920, 1080), deContent) == 60

  test "the frame is total and disjoint over the window at several sizes":
    for t in [tree, stress]:
      for (w, h) in [(1920, 1080), (1280, 720), (2560, 1440), (801, 599),
                     (1400, 900)]:
        let frame = dockFrame(t, w, h)
        ck frame.width == w and frame.height == h
        ck tiles(frame)
        ck edgeToEdge(frame)

  test "the tiling check can fail: an overlapping frame is told apart":
    let frame = dockFrame(row([pane(paneState), pane(paneEventLog)]), 600, 400)
    ck tiles(frame)
    frame.children[0].children[2].x -= 1   # the second stack slides left
    frame.children[0].children[2].children[0].x -= 1
    frame.children[0].children[2].children[1].x -= 1
    ck not tiles(frame)

  test "every splitter is GoldenLayout's: borderWidth thick, a centred borderGrabWidth handle":
    for t in [tree, stress]:
      walk(dockFrame(t, 1920, 1080), proc (x: DockElem) =
        if x.kind == deSplitter:
          ck x.tag == "div"
          ck x.children.len == 1
          let h = x.children[0]
          ck h.classes == @["lm_drag_handle"]
          if "lm_horizontal" in x.classes:
            ck x.width == 4 and x.height == -1
            ck h.style == @[("left", "-2px"), ("width", "8px")]
          else:
            ck x.classes == @["lm_splitter", "lm_vertical"]
            ck x.height == 4 and x.width == -1
            ck h.style == @[("top", "-2px"), ("height", "8px")])
    # GoldenLayout's own default grab width, 5 over a 4 px splitter: the
    # handle is offset by half a pixel, as `numberToPixels(-0.5)` writes it.
    var dims = DesktopDockDimensions
    dims.borderGrabWidth = 5
    let r = dockFrame(row([pane(paneState), pane(paneEventLog)]), 600, 400,
                      dims).children[0]
    ck r.children[1].children[0].style == @[("left", "-0.5px"), ("width", "5px")]

  test "a row's splitters are lm_horizontal and a column's lm_vertical":
    let t = row([pane(paneFileTree), column([pane(paneState), pane(paneEventLog)]),
                 pane(paneCalltrace)])
    let r = dockFrame(t, 1000, 600).children[0]
    ck r.kind == deRow
    ck r.children.len == 5
    ck r.children[1].classes == @["lm_splitter", "lm_horizontal"]
    ck r.children[3].classes == @["lm_splitter", "lm_horizontal"]
    let col = r.children[2]
    ck col.kind == deColumn
    ck col.children[1].classes == @["lm_splitter", "lm_vertical"]
    ck countKind(r, deSplitter) == 3

  test "GoldenLayout's rounding: floored percentages, the lost pixels to the first children":
    # 20/55/25 of 1920 less two splitters (1912): GoldenLayout floors to
    # 382 + 1051 + 478 = 1911 and gives the one lost pixel to the FIRST
    # child (383, 1051, 478). Largest remainder would give it to the second
    # (382, 1052, 478).
    let r = dockFrame(row([pane(paneFileTree, weight = 20.0),
                           pane(paneState, weight = 55.0),
                           pane(paneEventLog, weight = 25.0)]), 1920, 600).children[0]
    ck r.children[0].width == 383
    ck r.children[2].width == 1051
    ck r.children[4].width == 478
    # Three unsized children of 1000 (992 after splitters): 33.33..% each,
    # floored to 330 three times, the two lost pixels to the first two.
    let e = dockFrame(row([pane(paneFileTree), pane(paneState),
                           pane(paneEventLog)]), 1000, 600).children[0]
    ck e.children[0].width == 331
    ck e.children[2].width == 331
    ck e.children[4].width == 330

  test "calculateRelativeSizes: unsized children share what the sized ones leave":
    ck goldenLayoutPercents([50.0, 0.0, 0.0]) == @[50.0, 25.0, 25.0]
    ck goldenLayoutPercents([20.0, 55.0, 25.0]) == @[20.0, 55.0, 25.0]
    # Sized children over 100 with an unsized one: it gets 50, then all of
    # them are scaled to 100 (GoldenLayout's own rule).
    let over = goldenLayoutPercents([80.0, 70.0, 0.0])
    ck abs(over[0] - 40.0) < 1e-9 and abs(over[1] - 35.0) < 1e-9 and
       abs(over[2] - 25.0) < 1e-9
    # Sized children under 100 and nothing unsized: scaled up to 100.
    let under = goldenLayoutPercents([30.0, 30.0])
    ck abs(under[0] - 50.0) < 1e-9 and abs(under[1] - 50.0) < 1e-9

  test "respectMinItemSize: a child under the minimum width is lifted to it":
    # 1% of 500 is 5 px, under the 10 px minimum: the 5 px come from the
    # other child, so 10 + 490.
    let px = goldenLayoutExtents(500, [1.0, 99.0], minItem = 10)
    ck px == @[10, 490]
    ck goldenLayoutExtents(500, [1.0, 99.0]) == @[5, 495]

  test "the root and the containers carry GoldenLayout's classes and tags":
    let frame = dockFrame(tree, 1920, 1080)
    ck frame.classes == @["lm_goldenlayout", "lm_item", "lm_root"]
    ck frame.tag == "div"
    walk(frame, proc (x: DockElem) =
      case x.kind
      of deRow: ck x.classes == @["lm_item", "lm_row"]
      of deColumn: ck x.classes == @["lm_item", "lm_column"]
      of deStack:
        ck x.classes == @["lm_item", "lm_stack"]
        ck x.children.len == 2
        ck x.children[0].kind == deHeader
        ck x.children[1].kind == deItems
        ck x.children[1].tag == "section"
        ck x.children[1].classes == @["lm_items"]
      of deHeader:
        ck x.tag == "section"
        ck x.classes == @["lm_header"]
        ck x.children.len == 3
        ck x.children[0].classes == @["lm_tabs"]
        ck x.children[0].tag == "section"
        ck x.children[1].classes == @["lm_controls"]
        ck x.children[1].tag == "section"
        ck x.children[2].classes == @["lm_tabdropdown_list"]
        ck x.children[2].hidden
      of deControls:
        # `layout.initLayout`'s `stackCreated` handler removes GoldenLayout's
        # header buttons from every stack.
        ck x.children.len == 0
      of deTab:
        ck x.tag == "div"
        ck x.children.len == 2
        ck x.children[0].classes == @["lm_title"]
        ck x.children[0].tag == "span"
        ck x.children[1].classes == @["lm_close_tab"]
      of deComponent:
        ck x.classes.len == 0
        ck x.children.len == 1
        ck x.children[0].kind == deContent
      of deContent: ck x.classes == @["lm_content"]
      else: discard)

  test "a stack's header takes headerHeight and only the active tab's component shows":
    let t = stack([pane(paneState), pane(paneScratchpad), pane(paneEventLog)],
                  activeIndex = 1)
    let s = dockFrame(t, 500, 400).children[0]
    ck s.kind == deStack
    ck s.children[0].height == 32
    ck s.children[1].height == 368
    ck s.children[1].y == 32
    let tabs = s.children[0].children[0].children
    ck tabs.len == 3
    for i, tab in tabs:
      ck (("lm_active" in tab.classes) == (i == 1))
    for i, comp in s.children[1].children:
      ck comp.kind == deComponent
      ck comp.hidden == (i != 1)
      ck comp.width == 500 and comp.height == 368
      ck comp.children[0].width == 500 and comp.children[0].height == 368

  test "a bare pane is a stack of one":
    let frame = dockFrame(pane(paneEventLog), 300, 200)
    ck frame.children[0].kind == deStack
    ck countKind(frame, deTab) == 1

  test "the planted twin: a wrong active index is seen":
    let a = dockFrame(stack([pane(paneState), pane(paneEventLog)], activeIndex = 0), 300, 200)
    let b = dockFrame(stack([pane(paneState), pane(paneEventLog)], activeIndex = 1), 300, 200)
    ck "lm_active" in a.children[0].children[0].children[0].children[0].classes
    ck "lm_active" notin b.children[0].children[0].children[0].children[0].classes

echo "CHECKS: ", CHECKS
