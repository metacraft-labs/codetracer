## view_vocabulary/dock_dom_frame.nim — **the desktop's docking layout as a
## value: the element tree GoldenLayout 2.6.0 builds for a `LayoutNode`, with
## every box in pixels.**
##
## ## Why a value first
##
## The desktop's native layout renderer (behind `layoutRenderer: native`,
## `ui/layout_renderer_flag`) draws the shared docking core's tree in the DOM.
## As with the shared editor (`editor_dom_frame`), the projection is a pure
## function and the DOM writer (`ui/native_dock`) only applies it: what the
## renderer draws can then be asserted headless, on the C and the JS backend,
## without a browser.
##
## ## Why GoldenLayout's elements and class names
##
## The frame reproduces the element structure, the `lm_*` classes and the
## inline sizes GoldenLayout 2.6.0 writes (`node_modules/golden-layout/src/ts`:
## `items/ground-item.ts`, `items/row-or-column.ts`, `items/stack.ts`,
## `items/component-item.ts`, `controls/header.ts`, `controls/header-button.ts`,
## `controls/tabs-container.ts`, `controls/tab.ts`, `controls/splitter.ts`).
## `styles/components/golden_layout.styl`, GoldenLayout's own stylesheet and
## the design tokens then style both renderers with the same rules, so the
## native path looks the way CodeTracer styles GoldenLayout today by
## construction, and the test selectors that name `lm_*` classes find the same
## elements on both. Nothing here draws anything GoldenLayout does not.
##
## ## The sizes are GoldenLayout's arithmetic, not the core's
##
## A row or a column divides its extent, less one `borderWidth` splitter
## between each pair of children, exactly as `RowOrColumn` does:
## `calculateRelativeSizes` turns the children's sizes into percentages (an
## item without a size shares what the sized ones leave),
## `calculateAbsoluteSizes` floors each share of the extent, and
## `setAbsoluteSizes` gives the pixels the flooring lost to the FIRST children,
## one each. This is deliberately not `extent_distribution.distributeExtent`
## (largest remainder), which the terminal and GPUI projections share: the
## native renderer's contract is to draw what GoldenLayout draws, pixel for
## pixel, and the two roundings disagree by a pixel on most layouts.
##
## A stack gives its header `headerHeight` and its items the rest. A pane that
## is not in a stack is drawn as a stack of one, because GoldenLayout 2 always
## wraps a component in a stack.
##
## Leaves are numbered in depth-first order (`DockElem.leaf`); the DOM writer
## maps that ordinal to the pane it mounts, so this module needs no pane
## identity of the desktop's.

import std/math

import ct_docking_layout/layout_model

type
  DockElemKind* = enum
    deRoot          ## div.lm_goldenlayout.lm_item.lm_root
    deRow           ## div.lm_item.lm_row
    deColumn        ## div.lm_item.lm_column
    deSplitter      ## div.lm_splitter.lm_horizontal|lm_vertical
    deDragHandle    ## div.lm_drag_handle
    deStack         ## div.lm_item.lm_stack
    deHeader        ## section.lm_header
    deTabs          ## section.lm_tabs
    deTab           ## div.lm_tab[.lm_active]
    deTitle         ## span.lm_title
    deCloseTab      ## div.lm_close_tab
    deControls      ## section.lm_controls (empty, see `stackElem`)
    deTabDropdown   ## section.lm_tabdropdown_list
    deItems         ## section.lm_items
    deComponent     ## div (a component item's element)
    deContent       ## div.lm_content (the pane's host)

  DockElem* = ref object
    kind*: DockElemKind
    tag*: string
      ## `div`, `section` or `span`, as GoldenLayout creates it.
    classes*: seq[string]
    x*, y*: int
      ## The box's top-left corner relative to the root, in pixels; `-1` for
      ## an element GoldenLayout leaves to the stylesheet's flow (the header's
      ## tabs, titles and buttons).
    width*, height*: int
      ## Inline size in pixels; `-1` where GoldenLayout writes none.
    hidden*: bool
      ## `display: none`: an inactive tab's component, the tab overflow list
      ## while it is closed, a header button GoldenLayout hides.
    style*: seq[(string, string)]
      ## Any other inline style GoldenLayout writes (a drag handle's offset and
      ## grab size).
    leaf*: int
      ## Depth-first ordinal of the pane this element belongs to (tabs, titles,
      ## components, contents); `-1` otherwise.
    title*: string
      ## A tab's or a title's text.
    container*: int
      ## A row's, a column's or a splitter's container: the depth-first
      ## ordinal of that row or column among the tree's rows and columns
      ## (`containersOf`); `-1` otherwise.
    splitIndex*: int
      ## A splitter's place in its container: it divides child `splitIndex`
      ## from child `splitIndex + 1`; `-1` otherwise.
    children*: seq[DockElem]

  DockDimensions* = object
    borderWidth*: int
      ## The splitter's thickness (`dimensions.borderWidth`).
    borderGrabWidth*: int
      ## The splitter's drag handle (`dimensions.borderGrabWidth`).
    headerHeight*: int
      ## A stack header's height (`dimensions.headerHeight`).
    minItemWidth*: int
      ## `dimensions.defaultMinItemWidth`: a row child is never narrower when
      ## the others can give the room (`RowOrColumn.respectMinItemSize`).
    minItemHeight*: int
      ## `dimensions.defaultMinItemHeight`, likewise for a column child.
    componentMinSize*: int
      ## The `minSize` every pane (GoldenLayout's component item) carries, in
      ## pixels; 0 for none, when a pane's minimum is its container's default
      ## like any other item's. It only bounds a splitter drag
      ## (`dock_tree_ops.splitterLimits`).

const DesktopDockDimensions* = DockDimensions(
  borderWidth: 4, borderGrabWidth: 8, headerHeight: 32,
  minItemWidth: 10, minItemHeight: 0, componentMinSize: 200)
  ## The dimensions the desktop's GoldenLayout runs with:
  ## `src/config/default_layout.json`'s `borderWidth`, the grab width and
  ## header height `layout.initLayout` sets before loading a layout (8, and
  ## twice the font size: 32 at 16 px), and GoldenLayout's defaults for the
  ## minimum sizes (`ResolvedLayoutConfig.Dimensions.defaults`). The native
  ## renderer reads the ones the window's layout config actually carries.
  ##
  ## `componentMinSize` is CodeTracer's, not GoldenLayout's: on every
  ## `stateChanged` the desktop sets each component item's `minSize` to
  ## 200 px (`layout.enforceMinStackWidth`). Its 50 px for a column is never
  ## taken — it tests `isColumn` on the GoldenLayout instance, which has no
  ## such field — so a pane's minimum is 200 px across a row and down a
  ## column alike.

proc elem(kind: DockElemKind; tag: string; classes: openArray[string];
          width = -1; height = -1; leaf = -1; x = -1; y = -1): DockElem =
  DockElem(kind: kind, tag: tag, classes: @classes, x: x, y: y,
           width: width, height: height, leaf: leaf, container: -1,
           splitIndex: -1)

proc goldenLayoutPercents*(weights: openArray[float]): seq[float] =
  ## `RowOrColumn.calculateRelativeSizes`: the children's sizes as
  ## percentages of the container. A weight > 0 is a percentage
  ## (`size: "N%"`); a weight of 0 is an item without a size, GoldenLayout's
  ## `1fr`, which shares what the sized ones leave. When nothing is left the
  ## unsized items get 50 between them, and everything is scaled to 100.
  var total = 0.0
  var fractional = 0
  for w in weights:
    if w > 0.0: total += w
    else: inc fractional
  result = newSeq[float](weights.len)
  for i, w in weights:
    result[i] = if w > 0.0: w else: 1.0
  if round(total) == 100.0:
    return
  if round(total) < 100.0 and fractional > 0:
    let left = 100.0 - total
    for i, w in weights:
      if w <= 0.0:
        result[i] = left * (1.0 / float(fractional))
    return
  if round(total) > 100.0 and fractional > 0:
    for i, w in weights:
      if w <= 0.0:
        result[i] = 50.0 * (1.0 / float(fractional))
    total += 50.0
  for i in 0 ..< result.len:
    result[i] = (result[i] / total) * 100.0

proc absoluteSizes(total: int; percents: openArray[float]): (seq[int], int) =
  ## `RowOrColumn.calculateAbsoluteSizes`: each share of `total` floored, and
  ## the pixels the flooring lost.
  var assigned = 0
  var items: seq[int] = @[]
  for s in percents:
    let px = int(floor(float(total) * (s / 100.0)))
    assigned += px
    items.add px
  (items, total - assigned)

proc respectMinItemPercents*(total: int; percents: openArray[float];
                             minItem: int): seq[float] =
  ## `RowOrColumn.respectMinItemSize`, which GoldenLayout runs after every
  ## `calculateRelativeSizes` and whose result it keeps as the children's
  ## sizes: every child under `minItem` pixels of `total` is lifted to it,
  ## the room taken evenly from the children over it and the rest from the
  ## last one. Unchanged when nothing is under, or when there is not enough
  ## over to make up for it.
  result = @percents
  if minItem <= 0 or percents.len <= 1:
    return
  let (items, _) = absoluteSizes(total, percents)
  var underMin, overMin = 0
  var entries = newSeq[int](items.len)
  var over: seq[int] = @[]
  for i, px in items:
    if px < minItem:
      underMin += minItem - px
      entries[i] = minItem
    else:
      overMin += px - minItem
      entries[i] = px
      over.add i
  if underMin == 0 or underMin > overMin:
    return
  let reduce = float(underMin) / float(overMin)
  var remaining = underMin
  for i in over:
    let cut = int(round(float(entries[i] - minItem) * reduce))
    remaining -= cut
    entries[i] -= cut
  if remaining != 0:
    entries[^1] -= remaining
  for i in 0 ..< result.len:
    result[i] = (float(entries[i]) / float(total)) * 100.0

proc goldenLayoutExtents*(total: int; percents: openArray[float];
                          minItem = 0): seq[int] =
  ## `RowOrColumn.calculateAbsoluteSizes` + `setAbsoluteSizes` (after
  ## `respectMinItemSize`): each child's share of `total` pixels, floored,
  ## and the pixels the flooring lost given one each to the first children.
  let (items, additional) =
    absoluteSizes(total, respectMinItemPercents(total, percents, minItem))
  result = items
  for i in 0 ..< result.len:
    if additional - i > 0:
      inc result[i]

proc containersOf*(tree: LayoutNode; into: var seq[LayoutNode]) =
  ## The tree's rows and columns in depth-first order: what
  ## `DockElem.container` numbers.
  if tree.isNil: return
  if tree.kind in {lnRow, lnColumn}:
    into.add tree
    for c in tree.children: containersOf(c, into)

proc paneTitle(n: LayoutNode): string =
  if n.title.len > 0: n.title
  else: $n.id

proc stackElem(panes: seq[LayoutNode]; active, x, y, width, height: int;
               dims: DockDimensions; focusedLeaf: int;
               nextLeaf: var int): DockElem =
  result = elem(deStack, "div", ["lm_item", "lm_stack"], width, height,
                x = x, y = y)
  let bodyHeight = max(0, height - dims.headerHeight)
  let header = elem(deHeader, "section", ["lm_header"], -1, dims.headerHeight,
                    x = x, y = y)
  let tabs = elem(deTabs, "section", ["lm_tabs"])
  let items = elem(deItems, "section", ["lm_items"], width, bodyHeight,
                   x = x, y = y + dims.headerHeight)
  for i, p in panes:
    let leaf = nextLeaf
    inc nextLeaf
    let focused = leaf == focusedLeaf
    var tabClasses = @["lm_tab"]
    if i == active: tabClasses.add "lm_active"
    # GoldenLayout's focus (`LayoutManager.setFocusedComponentItem`): the
    # focused component's tab and title, and its stack's header.
    if focused:
      tabClasses.add "lm_focused"
      header.classes.add "lm_focused"
    let tab = elem(deTab, "div", tabClasses, leaf = leaf)
    tab.title = paneTitle(p)
    let title = elem(deTitle, "span",
                     (if focused: @["lm_title", "lm_focused"] else: @["lm_title"]),
                     leaf = leaf)
    title.title = tab.title
    tab.children = @[title, elem(deCloseTab, "div", ["lm_close_tab"], leaf = leaf)]
    tabs.children.add tab
    let comp = elem(deComponent, "div", [], width, bodyHeight, leaf,
                    x = x, y = y + dims.headerHeight)
    comp.hidden = i != active
    let content = elem(deContent, "div", ["lm_content"], width, bodyHeight,
                       leaf, x = x, y = y + dims.headerHeight)
    comp.children = @[content]
    items.children.add comp
  # Empty: the desktop removes GoldenLayout's header buttons (tab overflow,
  # popout, maximise, close) as each stack is created (`layout.initLayout`'s
  # `stackCreated` handler), so its control bar is an empty section.
  let controls = elem(deControls, "section", ["lm_controls"])
  let dropdown = elem(deTabDropdown, "section", ["lm_tabdropdown_list"])
  dropdown.hidden = true
  header.children = @[tabs, controls, dropdown]
  result.children = @[header, items]

proc splitterElem(horizontal: bool; x, y: int; dims: DockDimensions;
                  container, index: int): DockElem =
  ## `Splitter`: `lm_horizontal` in a row (it is sized by its width),
  ## `lm_vertical` in a column; GoldenLayout names a splitter by the axis it
  ## divides, not by the line it draws. The drag handle is `borderGrabWidth`
  ## wide, centred on the splitter.
  let grab = max(dims.borderGrabWidth, dims.borderWidth)
  let excess = grab - dims.borderWidth
  # `numberToPixels(-excess / 2)`: "-2px" for the desktop's 8 over 4,
  # "-0.5px" for GoldenLayout's default 5.
  let offsetPx =
    (if excess == 0: "0"
     elif excess mod 2 == 0: "-" & $(excess div 2)
     else: "-" & $(excess div 2) & ".5") & "px"
  let handle = elem(deDragHandle, "div", ["lm_drag_handle"])
  if horizontal:
    result = elem(deSplitter, "div", ["lm_splitter", "lm_horizontal"],
                  dims.borderWidth, -1, x = x, y = y)
    handle.style = @[("left", offsetPx), ("width", $grab & "px")]
  else:
    result = elem(deSplitter, "div", ["lm_splitter", "lm_vertical"],
                  -1, dims.borderWidth, x = x, y = y)
    handle.style = @[("top", offsetPx), ("height", $grab & "px")]
  result.container = container
  result.splitIndex = index
  result.children = @[handle]

proc project(n: LayoutNode; x, y, width, height: int; dims: DockDimensions;
             focusedLeaf: int; nextLeaf, nextContainer: var int): DockElem =
  case n.kind
  of lnPane:
    result = stackElem(@[n], 0, x, y, width, height, dims, focusedLeaf,
                       nextLeaf)
  of lnStack:
    let active = max(0, min(n.activeIndex, n.children.high))
    result = stackElem(n.children, active, x, y, width, height, dims,
                       focusedLeaf, nextLeaf)
  of lnRow, lnColumn:
    let horizontal = n.kind == lnRow
    result =
      if horizontal:
        elem(deRow, "div", ["lm_item", "lm_row"], width, height, x = x, y = y)
      else:
        elem(deColumn, "div", ["lm_item", "lm_column"], width, height,
             x = x, y = y)
    result.container = nextContainer
    inc nextContainer
    let count = n.children.len
    if count == 0:
      return
    let along = if horizontal: width else: height
    var weights: seq[float] = @[]
    for c in n.children: weights.add c.weight
    let extents = goldenLayoutExtents(
      along - dims.borderWidth * (count - 1), goldenLayoutPercents(weights),
      if horizontal: dims.minItemWidth else: dims.minItemHeight)
    var at = if horizontal: x else: y
    for i, c in n.children:
      if i > 0:
        result.children.add(
          if horizontal: splitterElem(true, at, y, dims, result.container, i - 1)
          else: splitterElem(false, x, at, dims, result.container, i - 1))
        at += dims.borderWidth
      let e = max(0, extents[i])
      let child =
        if horizontal:
          project(c, at, y, e, height, dims, focusedLeaf, nextLeaf, nextContainer)
        else:
          project(c, x, at, width, e, dims, focusedLeaf, nextLeaf, nextContainer)
      result.children.add child
      at += e

proc dockFrame*(tree: LayoutNode; width, height: int;
                dims = DesktopDockDimensions; focusedLeaf = -1): DockElem =
  ## The element tree for `tree` in a `width` x `height` layout container.
  ## `focusedLeaf` is the depth-first ordinal of the focused pane, -1 for
  ## none.
  result = elem(deRoot, "div", ["lm_goldenlayout", "lm_item", "lm_root"],
                width, height, x = 0, y = 0)
  if tree.isNil:
    return
  var nextLeaf = 0
  var nextContainer = 0
  result.children = @[project(tree, 0, 0, width, height, dims, focusedLeaf,
                              nextLeaf, nextContainer)]
