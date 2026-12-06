## ui/native_dock.nim — **the desktop's docking layout drawn by the shared
## docking core instead of GoldenLayout** (the `layoutRenderer: native`
## setting, `ui/layout_renderer_flag`).
##
## ## What it does today
##
## The renderer skeleton. It reads the layout the desktop would hand
## GoldenLayout into the core's tree (`desktop_panes.goldenConfigToLayoutNode`,
## the same reduction the desktop's default is checked against), projects that
## tree into GoldenLayout's own element structure, `lm_*` classes and inline
## sizes (`view_vocabulary/dock_dom_frame`), writes it into the session
## container, and mounts each pane into its `lm_content` element through the
## SAME mount GoldenLayout's registrations use (the `NativeDockMount` the
## caller passes, `layout.mountNativePane`). Panes opened later — the editor's
## files above all — are placed where GoldenLayout's API would put them
## (`utils.openLayoutTab` → `openPane`).
##
## Static for now: tabs do not switch on a click, splitters do not drag,
## nothing is docked to an edge, nothing pops out. Those are later slices of
## the plan, each measured against GoldenLayout. GoldenLayout is the default
## and is untouched.
##
## ## The writer
##
## `render` projects the tree at the container's current size. When the
## projection has the same shape as the one on screen — the same elements for
## the same panes, which is every resize — the elements are updated in place:
## only the sizes, classes and visibility that changed are written, so nothing
## is detached and every pane keeps its scroll position and focus. When the
## shape changed (a pane was added), the elements are built again around the
## panes' `lm_content` hosts, which are made once per pane and never
## re-created, so a pane's own DOM and state survive every rearrangement.

import std/[json, jsffi, strutils]
import kdom except Location
import ../types
import ct_docking_layout/layout_model
import ../headless_app/codetracer_panes
from ../headless_app/desktop_panes import PaneContent, goldenConfigToLayoutNode,
  DesktopEditorIndex
import ../view_vocabulary/dock_dom_frame

type
  NativeDockMount* = proc (host: kdom.Element; state: GoldenItemState)
    ## Mount the pane `state` names into `host` (its `lm_content` element).
  NativeDockTab* = proc (tab: kdom.Element; state: GoldenItemState)
    ## Give a freshly made `lm_tab` what GoldenLayout's registration gives
    ## the tab of that pane: its title, and CodeTracer's own tab decorations.

  DockPane* = ref object
    node*: LayoutNode
      ## The pane's leaf in the dock's tree (identity, not value).
    state*: GoldenItemState
    host: kdom.Element
      ## Its `lm_content`, made once.
    mounted: bool

  NativeDock* = ref object of RootObj
    root*: kdom.Element
      ## The session container the layout is drawn into.
    tree*: LayoutNode
      ## The arrangement: the core's tree, the only arrangement state the
      ## renderer holds.
    dims*: DockDimensions
    panes*: seq[DockPane]
    editorStack*: LayoutNode
      ## The stack the editor's files open in, once the first one has.
    mount: NativeDockMount
    decorateTab: NativeDockTab
    drawn: kdom.Element
      ## The `lm_goldenlayout` element on screen.
    lastFrame: DockElem
    elements: seq[kdom.Element]
      ## The element of each node of `lastFrame`, in pre-order (nil for one
      ## that was not drawn).
    leafPanes: seq[DockPane]
      ## `lastFrame`'s leaf ordinals to panes.
    lastWidth, lastHeight: int

proc jsStringify(value: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc setStyle(e: kdom.Element; prop, value: cstring) {.importjs: "#.style[#] = #".}
proc offsetWidthOf(e: kdom.Element): int {.importjs: "#.offsetWidth".}
proc offsetHeightOf(e: kdom.Element): int {.importjs: "#.offsetHeight".}

proc declaredPercent(item: JsonNode): float =
  ## A GoldenLayout item's `size` in percent, 0 when it has none.
  if item.isNil or item.kind != JObject or not item.hasKey("size"): return 0.0
  let raw = item["size"]
  case raw.kind
  of JString:
    let s = raw.getStr
    if s.len > 1 and s[^1] == '%':
      try: return parseFloat(s[0 ..^ 2])
      except ValueError: return 0.0
    0.0
  of JInt, JFloat: raw.getFloat
  else: 0.0

proc leavesOf(n: LayoutNode; into: var seq[LayoutNode]) =
  ## Leaves in `dock_dom_frame`'s depth-first order.
  case n.kind
  of lnPane: into.add n
  of lnStack:
    for c in n.children: into.add c
  of lnRow, lnColumn:
    for c in n.children: leavesOf(c, into)

proc collectStates(item: JsonNode; byContent: var seq[(int, JsonNode)]) =
  ## Every generic component's `componentState` in the config, in order.
  if item.isNil or item.kind != JObject: return
  if item{"type"}.getStr == "component" and
     item{"componentType"}.getStr == "genericUiComponent":
    let st = item{"componentState"}
    if not st.isNil and st.kind == JObject and st.hasKey("content"):
      byContent.add (st["content"].getInt, st)
  for c in item{"content"}.getElems:
    collectStates(c, byContent)

proc toItemState(st: JsonNode): GoldenItemState =
  GoldenItemState(id: st{"id"}.getInt, label: cstring(st{"label"}.getStr),
                  content: Content(st{"content"}.getInt),
                  name: cstring(st{"name"}.getStr),
                  fullPath: cstring(st{"fullPath"}.getStr))

proc dimensionsOf(config: JsonNode): DockDimensions =
  ## The `dimensions` GoldenLayout is given (`layout.initLayout` sets the
  ## grab width and the header height before either renderer reads them),
  ## over GoldenLayout's defaults.
  result = DesktopDockDimensions
  let d = config{"dimensions"}
  if d.isNil or d.kind != JObject: return
  if d.hasKey("borderWidth"): result.borderWidth = d["borderWidth"].getInt
  if d.hasKey("borderGrabWidth"):
    result.borderGrabWidth = d["borderGrabWidth"].getInt
  if d.hasKey("headerHeight"): result.headerHeight = d["headerHeight"].getInt

proc newNativeDock*(root: kdom.Element; config: JsObject;
                    mount: NativeDockMount;
                    decorateTab: NativeDockTab): NativeDock =
  ## The renderer for `config` (a GoldenLayout resolved config), or nil when
  ## it cannot draw it — the caller then keeps GoldenLayout, so a layout the
  ## native path cannot draw is never a blank or a different window.
  ##
  ## The editor's stack is not drawn until a file opens, as under GoldenLayout
  ## (`utils.openNewLayoutContainer` adds it then); the core's reading of the
  ## config includes it, so it is taken out here and the other top-level
  ## regions get back the sizes the config declares.
  let parsed =
    try: parseJson($jsStringify(config))
    except CatchableError: nil
  if parsed.isNil: return nil
  let tree =
    try: goldenConfigToLayoutNode(parsed)
    except CatchableError: nil
  if tree.isNil or tree.kind != lnRow or
     tree.children.len <= DesktopEditorIndex: return nil
  let editor = tree.children[DesktopEditorIndex]
  if editor.kind != lnPane or editor.pane != paneEditor: return nil
  tree.children.delete(DesktopEditorIndex)
  let rootItem = if parsed.hasKey("root"): parsed["root"] else: parsed
  let regions = rootItem{"content"}.getElems
  if regions.len != tree.children.len: return nil
  for i, r in regions:
    # The core reads a top-level column of one child as that child; the
    # desktop's config wraps every top-level region in a column, and
    # GoldenLayout draws that column. So does this.
    let kind = r{"type"}.getStr
    let region = tree.children[i]
    if kind == "column" and region.kind != lnColumn:
      tree.children[i] = column([region])
    elif kind == "row" and region.kind != lnRow:
      tree.children[i] = row([region])
    tree.children[i].weight = declaredPercent(r)
  var states: seq[(int, JsonNode)] = @[]
  collectStates(rootItem, states)
  result = NativeDock(root: root, tree: tree, dims: dimensionsOf(parsed),
                      mount: mount, decorateTab: decorateTab)
  var leaves: seq[LayoutNode] = @[]
  leavesOf(tree, leaves)
  for leaf in leaves:
    # A leaf the desktop has no generic component for (a plugin's pane): this
    # slice cannot mount it, so GoldenLayout draws this layout.
    if leaf.contributedPane.len > 0: return nil
    let content = ord(PaneContent[leaf.pane].content)
    var found = -1
    for i, (c, _) in states:
      if c == content:
        found = i
        break
    if found < 0: return nil
    result.panes.add DockPane(node: leaf, state: toItemState(states[found][1]))
    states.delete(found)

proc paneOf(dock: NativeDock; node: LayoutNode): DockPane =
  for p in dock.panes:
    if p.node == node: return p
  nil

proc preorder(e: DockElem; into: var seq[DockElem]) =
  into.add e
  for c in e.children: preorder(c, into)

proc sameShape(a, b: DockElem): bool =
  ## The same elements in the same nesting (sizes, active tab and visibility
  ## may differ).
  if a.kind != b.kind or a.tag != b.tag or a.leaf != b.leaf or
     a.children.len != b.children.len: return false
  for i in 0 ..< a.children.len:
    if not sameShape(a.children[i], b.children[i]): return false
  true

proc classText(e: DockElem): cstring =
  var s = ""
  for i, c in e.classes:
    if i > 0: s.add ' '
    s.add c
  cstring(s)

proc px(n: int): cstring = cstring($n & "px")

proc writeAttributes(dock: NativeDock; el: kdom.Element; e, was: DockElem) =
  ## Write `e`'s classes, sizes, visibility and inline styles on `el`; only
  ## what differs from `was` when there was one.
  if was.isNil or was.classes != e.classes:
    if e.classes.len > 0 or not was.isNil:
      el.setAttribute(cstring"class", classText(e))
  if was.isNil or was.width != e.width:
    if e.width >= 0: el.setStyle(cstring"width", px(e.width))
  if was.isNil or was.height != e.height:
    if e.height >= 0: el.setStyle(cstring"height", px(e.height))
  if was.isNil or was.hidden != e.hidden:
    if e.hidden: el.setStyle(cstring"display", cstring"none")
    elif not was.isNil: el.setStyle(cstring"display", cstring"")
  if was.isNil or was.style != e.style:
    for (k, v) in e.style: el.setStyle(cstring(k), cstring(v))

proc build(dock: NativeDock; e: DockElem; fresh: var seq[DockPane]): kdom.Element =
  let pane =
    if e.leaf >= 0 and e.leaf < dock.leafPanes.len: dock.leafPanes[e.leaf]
    else: nil
  if e.kind == deContent and not pane.isNil and not pane.host.isNil:
    result = pane.host
    dock.elements.add result
    dock.writeAttributes(result, e, nil)
    return
  result = kdom.document.createElement(cstring(e.tag))
  dock.elements.add result
  dock.writeAttributes(result, e, nil)
  if e.kind == deContent and not pane.isNil:
    pane.host = result
    fresh.add pane
  for c in e.children:
    result.appendChild(dock.build(c, fresh))
  if e.kind == deTab and not pane.isNil and not dock.decorateTab.isNil:
    dock.decorateTab(result, pane.state)

proc render*(dock: NativeDock) =
  ## Project the tree at the container's current size and write it; mount
  ## every pane whose host was just made.
  let w = offsetWidthOf(dock.root)
  let h = offsetHeightOf(dock.root)
  dock.lastWidth = w
  dock.lastHeight = h
  let frame = dockFrame(dock.tree, w, h, dock.dims)
  var leaves: seq[LayoutNode] = @[]
  leavesOf(dock.tree, leaves)
  var leafPanes: seq[DockPane] = @[]
  for leaf in leaves: leafPanes.add dock.paneOf(leaf)
  if not dock.lastFrame.isNil and leafPanes == dock.leafPanes and
     sameShape(dock.lastFrame, frame):
    var now, was: seq[DockElem] = @[]
    preorder(frame, now)
    preorder(dock.lastFrame, was)
    for i in 0 ..< now.len:
      let el = dock.elements[i]
      if not el.isNil: dock.writeAttributes(el, now[i], was[i])
    dock.lastFrame = frame
    return
  dock.leafPanes = leafPanes
  dock.elements = @[]
  var fresh: seq[DockPane] = @[]
  let drawn = dock.build(frame, fresh)
  if dock.drawn.isNil: dock.root.appendChild(drawn)
  else: dock.root.replaceChild(drawn, dock.drawn)
  dock.drawn = drawn
  dock.lastFrame = frame
  for p in fresh:
    if not p.mounted and not dock.mount.isNil:
      p.mounted = true
      dock.mount(p.host, p.state)

proc watchResize*(dock: NativeDock) =
  ## Re-project whenever the container changes size.
  let onResize = proc () =
    if offsetWidthOf(dock.root) != dock.lastWidth or
       offsetHeightOf(dock.root) != dock.lastHeight:
      dock.render()
  {.emit: ["""
  if (typeof ResizeObserver !== 'undefined') {
    new ResizeObserver(function() { """, onResize, """(); }).observe(""", dock.root, """);
  } else {
    window.addEventListener('resize', function() { """, onResize, """(); });
  }
  """].}

proc findPane*(dock: NativeDock; content: Content; id: int): DockPane =
  ## The pane placed for component `id` of `content`, or nil.
  for p in dock.panes:
    if p.state.content == content and p.state.id == id: return p
  nil

proc findPaneByLabel*(dock: NativeDock; content: Content;
                      label: cstring): DockPane =
  for p in dock.panes:
    if p.state.content == content and p.state.label == label: return p
  nil

proc stackOf(dock: NativeDock; node: LayoutNode): LayoutNode =
  proc search(n: LayoutNode): LayoutNode =
    if n.kind == lnStack:
      for c in n.children:
        if c == node: return n
    if n.kind in {lnRow, lnColumn}:
      for c in n.children:
        let s = search(c)
        if not s.isNil: return s
    nil
  search(dock.tree)

proc activatePane*(dock: NativeDock; pane: DockPane) =
  ## Make `pane` its stack's active tab, as `setActiveContentItem` does.
  let s = dock.stackOf(pane.node)
  if s.isNil: return
  let i = s.children.find(pane.node)
  if i >= 0 and s.activeIndex != i:
    s.activeIndex = i
    dock.render()

proc insertTopLevel(dock: NativeDock; node: LayoutNode; index: int) =
  ## `RowOrColumn.addChild` on the root row: the new region gets `1/n` of the
  ## row and every other one is scaled by `(100 - that) / 100`, the sizes
  ## first resolved to percentages as GoldenLayout holds them.
  var weights: seq[float] = @[]
  for c in dock.tree.children: weights.add c.weight
  let percents = goldenLayoutPercents(weights)
  let n = dock.tree.children.len + 1
  let share = (1.0 / float(n)) * 100.0
  for i, c in dock.tree.children:
    c.weight = percents[i] * ((100.0 - share) / 100.0)
  node.weight = share
  dock.tree.children.insert(node, max(0, min(index, dock.tree.children.len)))

proc applyRegionPercent(dock: NativeDock; node: LayoutNode; wanted: float) =
  ## `utils.openNewLayoutContainer`'s width for the editor: `wanted` percent
  ## for it, the others scaled into the rest, keeping their proportions.
  if wanted <= 0.0 or wanted >= 100.0: return
  var others = 0.0
  for c in dock.tree.children:
    if c != node: others += c.weight
  if others <= 0.0: return
  let scale = (100.0 - wanted) / others
  for c in dock.tree.children:
    c.weight = if c == node: wanted else: c.weight * scale

proc openPane*(dock: NativeDock; state: GoldenItemState; kind: PaneKind;
               inEditorArea: bool; editorAreaPercent: float): DockPane =
  ## Place a pane opened at run time where GoldenLayout's API puts it
  ## (`utils.openLayoutTab`): an editor-area pane in the editor's stack,
  ## created at index 1 of the root row the first time; any other pane in a
  ## new stack at the end of the root row. The new pane is its stack's active
  ## tab. Renders and mounts it.
  let leaf = pane(kind)
  if inEditorArea:
    if dock.editorStack.isNil:
      dock.editorStack = stack([leaf])
      dock.insertTopLevel(dock.editorStack, DesktopEditorIndex)
      dock.applyRegionPercent(dock.editorStack, editorAreaPercent)
    else:
      dock.editorStack.children.add leaf
      dock.editorStack.activeIndex = dock.editorStack.children.high
  else:
    dock.insertTopLevel(stack([leaf]), dock.tree.children.len)
  result = DockPane(node: leaf, state: state)
  dock.panes.add result
  dock.render()

proc nativeDockOf*(data: Data): NativeDock =
  ## The active session's native renderer, or nil under GoldenLayout.
  if data.isNil or data.ui.isNil or data.ui.nativeDock.isNil: nil
  else: cast[NativeDock](data.ui.nativeDock)
