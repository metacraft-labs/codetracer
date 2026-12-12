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
## Tabs behave as GoldenLayout's do: a click activates a tab and focuses its
## pane (`lm_focused` on the tab, its title and its header), the close button
## closes it, GoldenLayout's own rules decide what becomes active and how the
## emptied stacks and containers fold (`view_vocabulary/dock_tree_ops`), tabs
## that do not fit their strip go to its overflow list exactly as GoldenLayout's
## `TabsContainer.tryUpdateTabSizes` sends them there, and each pane has a
## GoldenLayout-shaped item (`itemOf`) for the code that calls GoldenLayout's
## API on a pane: its parent stack, `setActiveContentItem`, `remove`,
## `setTitle`, `toConfig`.
##
## Tabs drag as GoldenLayout's do (`startDrag`): onto a strip, beside a
## stack, onto a side of the layout, within GoldenLayout's own drop zones.
## Splitters drag as GoldenLayout's do (`wireSplitter`): only the splitter
## moves while the pointer is held, within GoldenLayout's limits, and the two
## children either side take their new sizes on release
## (`dock_tree_ops.releaseSplitter`).
##
## Panes pin to the auto-hide edge strips and come back through
## GoldenLayout's API as the auto-hide code calls it on this renderer's items
## (`removeChild`, `container.getElement`; `restorePane` for an unpin), and
## the layout is resized only where GoldenLayout's is (`updateSize`).
##
## A pane goes to another window and arrives from one as on GoldenLayout
## (PLAT-104 S7): its item's `toConfig()` carries its title, it leaves through
## `parent.removeChild`, and an arriving pane is placed by `addItem`'s rule
## (`restorePane` at the start; `layout`'s `panel-attach` handler).
##
## Not yet, a later slice measured against GoldenLayout: zoom. GoldenLayout is
## the default and is untouched.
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
import ct_docking_layout/golden_layout_hit
import ../view_vocabulary/[dock_dom_frame, dock_tree_ops]
import ../viewmodel/input/element_operations

type
  NativeDockMount* = proc (host: kdom.Element; state: GoldenItemState;
                           item: JsObject)
    ## Mount the pane `state` names into `host` (its `lm_content` element);
    ## `item` is the pane's GoldenLayout-shaped item (`itemOf`).
  NativeDockTab* = proc (tab: kdom.Element; state: GoldenItemState;
                         item: JsObject)
    ## Give a freshly made `lm_tab` what GoldenLayout's registration gives
    ## the tab of that pane: its title, and CodeTracer's own tab decorations.
  NativeDockPaneEvent* = proc (host: kdom.Element; state: GoldenItemState)
    ## A pane was closed (`host` is its `lm_content`, already out of the
    ## page), or became its stack's active tab.

  DockPane* = ref object
    node*: LayoutNode
      ## The pane's leaf in the dock's tree (identity, not value).
    state*: GoldenItemState
    host: kdom.Element
      ## Its `lm_content`, made once.
    mounted: bool
    title: cstring
      ## A title set through `setTitle` after the tab was decorated; "" for
      ## none.
    tab: kdom.Element
      ## Its `lm_tab` on screen.
    item: JsObject
      ## Its GoldenLayout-shaped item, made once (`itemOf`).
    componentTitle*: cstring
      ## GoldenLayout's component item title: the config's `title`, else its
      ## component type.
    component: kdom.Element
      ## Its component item's element (the `lm_content`'s parent) on screen.
    attachSeq: int
      ## When it was last put into its stack. GoldenLayout appends a
      ## component's element to the END of its stack's items whatever its
      ## tab index (`Stack.addChild`), so the items are in this order, not the
      ## tabs' order, once a tab has been dropped.

  NativeDock* = ref object of RootObj
    root*: kdom.Element
      ## The session container the layout is drawn into.
    tree*: LayoutNode
      ## The arrangement: the core's tree, the only arrangement state the
      ## renderer holds.
    dims*: DockDimensions
    tabOverlapAllowance: float
      ## `settings.tabOverlapAllowance` (GoldenLayout's default 0).
    constrainDrag: bool
      ## `settings.constrainDragToContainer`.
    proxyWidth, proxyHeight: int
      ## `dimensions.dragProxyWidth` / `dragProxyHeight`.
    indicator: kdom.Element
      ## GoldenLayout's `DropTargetIndicator` (`div.lm_dropTargetIndicator`),
      ## made with the layout and shown while a tab is dragged.
    placeholder: kdom.Element
      ## GoldenLayout's tab-drop placeholder (`div.lm_drop_tab_placeholder`).
    panes*: seq[DockPane]
    editorStack*: LayoutNode
      ## The stack the editor's files open in, once the first one has.
    focused: DockPane
      ## GoldenLayout's focused component, nil for none.
    mount: NativeDockMount
    decorateTab: NativeDockTab
    closed*: NativeDockPaneEvent
    activated*: NativeDockPaneEvent
    tabPressed*: NativeDockPaneEvent
      ## A press on a pane's tab activated it (`layout.activate-tab`): what
      ## the GoldenLayout registrations' tab `click` handlers do besides
      ## GoldenLayout's own activation (an editor's flow refreshed).
    drawn: kdom.Element
      ## The `lm_goldenlayout` element on screen.
    lastFrame: DockElem
    elements: seq[kdom.Element]
      ## The element of each node of `lastFrame`, in pre-order (nil for one
      ## that was not drawn).
    leafPanes: seq[DockPane]
      ## `lastFrame`'s leaf ordinals to panes.
    lastWidth, lastHeight: int
    nextSeq: int
      ## The next `attachSeq`.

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
  ## Every generic component in the config, in order, by its state's content.
  if item.isNil or item.kind != JObject: return
  if item{"type"}.getStr == "component" and
     item{"componentType"}.getStr == "genericUiComponent":
    let st = item{"componentState"}
    if not st.isNil and st.kind == JObject and st.hasKey("content"):
      byContent.add (st["content"].getInt, item)
  for c in item{"content"}.getElems:
    collectStates(c, byContent)

proc componentTitleOf(item: JsonNode): cstring =
  let t = item{"title"}
  if not t.isNil and t.kind == JString and t.getStr.len > 0: cstring(t.getStr)
  else: cstring(item{"componentType"}.getStr)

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
  let allowance = parsed{"settings", "tabOverlapAllowance"}
  if not allowance.isNil and allowance.kind in {JInt, JFloat}:
    result.tabOverlapAllowance = allowance.getFloat
  let constrain = parsed{"settings", "constrainDragToContainer"}
  result.constrainDrag = constrain.isNil or constrain.kind != JBool or
    constrain.getBool
  result.proxyWidth = 300
  result.proxyHeight = 200
  let d = parsed{"dimensions"}
  if not d.isNil and d.kind == JObject:
    if d.hasKey("dragProxyWidth"): result.proxyWidth = d["dragProxyWidth"].getInt
    if d.hasKey("dragProxyHeight"): result.proxyHeight = d["dragProxyHeight"].getInt
  # `LayoutManager.init` makes the indicator once, in the page's body, hidden.
  result.indicator = kdom.document.createElement(cstring"div")
  result.indicator.setAttribute(cstring"class", cstring"lm_dropTargetIndicator")
  let inner = kdom.document.createElement(cstring"div")
  inner.setAttribute(cstring"class", cstring"lm_inner")
  result.indicator.appendChild(inner)
  kdom.document.body.appendChild(result.indicator)
  result.placeholder = kdom.document.createElement(cstring"div")
  result.placeholder.setAttribute(cstring"class", cstring"lm_drop_tab_placeholder")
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
    let item = states[found][1]
    result.panes.add DockPane(node: leaf,
                              state: toItemState(item["componentState"]),
                              componentTitle: componentTitleOf(item),
                              attachSeq: result.nextSeq)
    inc result.nextSeq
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

proc focusPane*(dock: NativeDock; pane: DockPane)
proc closePane*(dock: NativeDock; pane: DockPane)
proc startDrag(dock: NativeDock; pane: DockPane; x, y: float)
proc wireSplitter(dock: NativeDock; splitter: kdom.Element)
proc itemOf*(dock: NativeDock; pane: DockPane): JsObject

proc setTabTitle(tab: kdom.Element; title: cstring) =
  ## `Tab.setTitle`: the text into `lm_title`, the whole title on the tab.
  {.emit: ["""
  var t = """, tab, """.querySelector('.lm_title');
  if (t) { t.innerText = """, title, """; }
  """, tab, """.title = """, title, """;"""].}

proc wireTab(dock: NativeDock; tab: kdom.Element; pane: DockPane) =
  ## What GoldenLayout's tab listeners do (`controls/tab.ts`), as operations
  ## the window's one pointer listener performs (Input-Routing-And-Keymaps.md
  ## §5.1; `viewmodel/input/dom_pointer`): the tab carries
  ## `layout.activate-tab` — a press on it or its title focuses the pane
  ## (`notifyFocus`) — and its close button `layout.close-pane`
  ## (`notifyClose`). No view listener answers the press, so a user's pointer
  ## row takes it as on any element.
  let d = dock
  let p = pane
  bindElementOperation(tab.toJs, "layout.activate-tab", proc (press: PressInfo) =
    d.focusPane(p)
    if not d.tabPressed.isNil: d.tabPressed(p.host, p.state))
  var close: kdom.Element
  {.emit: [close, " = ", tab, ".querySelector(':scope > .lm_close_tab');"].}
  if not close.isNil:
    bindElementOperation(close.toJs, "layout.close-pane", proc (press: PressInfo) =
      d.closePane(p))
  # `DragListener` on the tab and its title (`Tab.enableReorder`): a press
  # becomes a drag once the pointer moves more than 10 px either way, or
  # after 1800 ms held.
  let onStart = proc (x, y: float) = d.startDrag(p, x, y)
  {.emit: ["""
  (function (tab, start) {
    var title = tab.querySelector('.lm_title');
    tab.addEventListener('pointerdown', function (ev) {  // ir1-gate: gesture (a tab drag: `startDrag`'s machine owns the rest)
      if (!ev.isPrimary || (ev.target !== tab && ev.target !== title)) return;
      var ox = ev.pageX, oy = ev.pageY, started = false;
      function begin() {
        if (started) return;
        started = true;
        clearTimeout(timer);
        document.removeEventListener('pointermove', move);
        document.removeEventListener('pointerup', up);
        start(ox, oy);
      }
      function move(e) {
        e.preventDefault();
        if (Math.abs(e.pageX - ox) > 10 || Math.abs(e.pageY - oy) > 10) begin();
      }
      function up() {
        clearTimeout(timer);
        document.removeEventListener('pointermove', move);
        document.removeEventListener('pointerup', up);
      }
      var timer = setTimeout(begin, 1800);
      document.addEventListener('pointermove', move);
      document.addEventListener('pointerup', up, { passive: true });
    }, { passive: true });
  })(""", tab, ", ", onStart, ");"].}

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
  if e.kind == deComponent and not pane.isNil:
    pane.component = result
  for c in e.children:
    result.appendChild(dock.build(c, fresh))
  if e.kind == deSplitter:
    dock.wireSplitter(result)
  if e.kind == deTab and not pane.isNil:
    pane.tab = result
    if not dock.decorateTab.isNil:
      dock.decorateTab(result, pane.state, dock.itemOf(pane))
    if pane.title.len > 0: setTabTitle(result, pane.title)
    dock.wireTab(result, pane)

proc tabOverflow(tabsEl, dropdownEl: kdom.Element; tabs: seq[kdom.Element];
                 activeIndex: int; available, allowance: float) =
  ## GoldenLayout's `TabsContainer.updateTabSizes` /`tryUpdateTabSizes`, as
  ## written: the tabs that do not fit `available` pixels, after the overlap
  ## `allowance` is spent, go to the overflow list; the active tab always
  ## stays on the strip.
  {.emit: ["""
  (function (tabsEl, dropdown, tabs, activeIndex, available, allowance) {
    function px(v) { return parseFloat(v) || 0; }
    function attempt(dropdownActive) {
      var cumulative = 0, exceeded = false;
      var activeTab = tabs[activeIndex];
      for (var i = 0; i < tabs.length; i++) {
        var el = tabs[i];
        if (el.parentElement !== tabsEl) tabsEl.appendChild(el);
        var width = el.offsetWidth + px(getComputedStyle(activeTab).marginRight);
        cumulative += width;
        var visible = activeIndex <= i ? cumulative
          : cumulative + activeTab.offsetWidth + px(getComputedStyle(activeTab).marginRight);
        if (visible > available) {
          if (!exceeded) {
            var overlap = (activeIndex > 0 && activeIndex <= i)
              ? (visible - available) / (i - 1) : (visible - available) / i;
            if (overlap < allowance) {
              for (var j = 0; j <= i; j++) {
                tabs[j].style.zIndex = (i - j) + 'px';
                tabs[j].style.marginLeft = (j !== activeIndex && j !== 0) ? '-' + overlap + 'px' : '';
              }
              if (el.parentElement !== tabsEl) tabsEl.appendChild(el);
            } else {
              exceeded = true;
            }
          } else if (i === activeIndex) {
            el.style.zIndex = 'auto';
            el.style.marginLeft = '';
            if (el.parentElement !== tabsEl) tabsEl.appendChild(el);
          }
          if (exceeded && i !== activeIndex) {
            if (dropdownActive) {
              el.style.zIndex = 'auto';
              el.style.marginLeft = '';
              if (el.parentElement !== dropdown) dropdown.appendChild(el);
            } else {
              return false;
            }
          }
        } else {
          el.style.zIndex = 'auto';
          el.style.marginLeft = '';
          if (el.parentElement !== tabsEl) tabsEl.appendChild(el);
        }
      }
      return true;
    }
    if (tabs.length > 0 && !attempt(false)) attempt(true);
  })(""", tabsEl, ", ", dropdownEl, ", ", tabs, ", ", activeIndex, ", ",
  available, ", ", allowance, ");"].}

proc applyTabOverflow(dock: NativeDock) =
  ## Every stack's strip, after the frame is on screen (`Header
  ## .updateTabSizes`: the header's width less its control bar's, less a
  ## `tabControlOffset` the desktop sets to 0).
  var now: seq[DockElem] = @[]
  preorder(dock.lastFrame, now)
  var i = 0
  while i < now.len:
    if now[i].kind == deStack:
      let header = dock.elements[i + 1]
      var tabsEl, dropdownEl, controlsEl: kdom.Element
      var tabs: seq[kdom.Element] = @[]
      var active = 0
      var j = i + 1
      while j < now.len and (j == i + 1 or now[j].kind notin {deStack, deRow, deColumn, deSplitter}):
        case now[j].kind
        of deTabs: tabsEl = dock.elements[j]
        of deTabDropdown: dropdownEl = dock.elements[j]
        of deControls: controlsEl = dock.elements[j]
        of deTab:
          if "lm_active" in now[j].classes: active = tabs.len
          tabs.add dock.elements[j]
        else: discard
        inc j
      if not tabsEl.isNil and not dropdownEl.isNil and tabs.len > 0:
        let available = float(offsetWidthOf(header) -
          (if controlsEl.isNil: 0 else: offsetWidthOf(controlsEl)))
        tabOverflow(tabsEl, dropdownEl, tabs, active, available,
                    dock.tabOverlapAllowance)
      i = j
    else:
      inc i

proc orderItems(dock: NativeDock) =
  ## Each stack's component elements in the order GoldenLayout appended them
  ## (`attachSeq`), not the tabs' order.
  var stacks: seq[LayoutNode] = @[]
  proc collect(n: LayoutNode) =
    if n.isNil: return
    if n.kind == lnStack: stacks.add n
    elif n.kind in {lnRow, lnColumn}:
      for c in n.children: collect(c)
  collect(dock.tree)
  for s in stacks:
    var ps: seq[DockPane] = @[]
    for c in s.children:
      let p = dock.paneOf(c)
      if not p.isNil and not p.component.isNil: ps.add p
    if ps.len < 2: continue
    var sorted = ps
    for i in 1 ..< sorted.len:
      var j = i
      while j > 0 and sorted[j - 1].attachSeq > sorted[j].attachSeq:
        swap(sorted[j - 1], sorted[j])
        dec j
    let items = ps[0].component.parentNode
    if items.isNil: continue
    var inOrder = true
    var k = 0
    for child in items.children:
      if k < sorted.len and child != sorted[k].component: inOrder = false
      inc k
    if not inOrder:
      for p in sorted: items.appendChild(p.component)

proc focusedLeaf(dock: NativeDock): int =
  if dock.focused.isNil: return -1
  var leaves: seq[LayoutNode] = @[]
  leavesOf(dock.tree, leaves)
  leaves.find(dock.focused.node)

proc render*(dock: NativeDock) =
  ## Project the tree at the container's current size and write it; mount
  ## every pane whose host was just made.
  let w = offsetWidthOf(dock.root)
  let h = offsetHeightOf(dock.root)
  dock.lastWidth = w
  dock.lastHeight = h
  let frame = dockFrame(dock.tree, w, h, dock.dims, dock.focusedLeaf())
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
    dock.orderItems()
    dock.applyTabOverflow()
    return
  dock.leafPanes = leafPanes
  dock.elements = @[]
  var fresh: seq[DockPane] = @[]
  let drawn = dock.build(frame, fresh)
  if dock.drawn.isNil: dock.root.appendChild(drawn)
  else: dock.root.replaceChild(drawn, dock.drawn)
  dock.drawn = drawn
  dock.lastFrame = frame
  dock.orderItems()
  dock.applyTabOverflow()
  for p in fresh:
    if not p.mounted and not dock.mount.isNil:
      p.mounted = true
      dock.mount(p.host, p.state, dock.itemOf(p))

proc updateSize*(dock: NativeDock) =
  ## `LayoutManager.updateSize`: re-project at the container's current size.
  ## Called where the desktop calls GoldenLayout's (`ui_js`'s window resize
  ## and start-up, a font change, the auto-hide docks' `deferredUpdateGLSize`)
  ## and nowhere else: GoldenLayout on the desktop does not follow its
  ## container by itself (`resizeWithContainerAutomatically` is false when it
  ## is given a container), so neither does this renderer — while a docked
  ## panel slides open the layout keeps its size until GoldenLayout's would
  ## change.
  if offsetWidthOf(dock.root) != dock.lastWidth or
     offsetHeightOf(dock.root) != dock.lastHeight:
    dock.render()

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

proc activeChanged(dock: NativeDock; s: LayoutNode) =
  ## `activeContentItemChanged`: the stack `s`'s active pane, to the caller.
  if s.isNil or dock.activated.isNil or s.children.len == 0: return
  let p = dock.paneOf(s.children[max(0, min(s.activeIndex, s.children.high))])
  if not p.isNil: dock.activated(p.host, p.state)

proc activatePane*(dock: NativeDock; pane: DockPane) =
  ## `Stack.setActiveContentItem(item, focus = false)`: `pane` becomes its
  ## stack's active tab; the focus moves with it only when its stack has it.
  let s = dock.stackOf(pane.node)
  let changed = activateLeaf(dock.tree, pane.node)
  if not dock.focused.isNil and not s.isNil and
     dock.stackOf(dock.focused.node) == s:
    dock.focused = pane
  if changed or not dock.focused.isNil:
    dock.render()
  if changed: dock.activeChanged(s)

proc focusPane*(dock: NativeDock; pane: DockPane) =
  ## A tab's click (`Stack.setActiveComponentItem(item, focus = true)`):
  ## `pane` becomes its stack's active tab and the focused component.
  let changed = activateLeaf(dock.tree, pane.node)
  if changed or dock.focused != pane:
    dock.focused = pane
    dock.render()
  if changed: dock.activeChanged(dock.stackOf(pane.node))

proc contains(n, target: LayoutNode): bool =
  if n.isNil: return false
  if n == target: return true
  for c in n.children:
    if c.contains(target): return true
  false

proc closePane*(dock: NativeDock; pane: DockPane) =
  ## A tab's close (`Header` → `Stack.removeChild`): the pane goes, GoldenLayout
  ## decides what becomes active and how emptied stacks and containers fold
  ## (`dock_tree_ops.closeLeaf`), and the caller hears of it as of
  ## GoldenLayout's `itemDestroyed`.
  let s = dock.stackOf(pane.node)
  let wasActive = not s.isNil and s.children.len > 0 and
    s.children[max(0, min(s.activeIndex, s.children.high))] == pane.node
  if dock.focused == pane: dock.focused = nil
  if not closeLeaf(dock.tree, pane.node): return
  let at = dock.panes.find(pane)
  if at >= 0: dock.panes.delete(at)
  if not dock.editorStack.isNil and not dock.tree.contains(dock.editorStack):
    dock.editorStack = nil
  dock.render()
  if wasActive and not s.isNil and dock.tree.contains(s): dock.activeChanged(s)
  if not dock.closed.isNil: dock.closed(pane.host, pane.state)

proc setTitle*(dock: NativeDock; pane: DockPane; title: cstring) =
  ## `ComponentItem.setTitle` → `Tab.setTitle`.
  pane.title = title
  if not pane.tab.isNil: setTabTitle(pane.tab, title)

proc defineGetter(o: JsObject; name: cstring; getter: proc (): JsObject)
  {.importjs: "Object.defineProperty(#, #, { get: function () { return (#)(); } })".}

proc stackItemOf(dock: NativeDock; s: LayoutNode): JsObject =
  ## The GoldenLayout-shaped stack around `s` (or around a bare pane, a stack
  ## of one): `isStack`, `contentItems`, `getActiveContentItem`,
  ## `setActiveContentItem`, `remove`. Read live, so a stack kept by a caller
  ## (`data.ui.activeEditorPanel`) follows its tabs as GoldenLayout's does.
  let d = dock
  let node = s
  proc panes(): seq[DockPane] =
    if node.isNil: return
    if node.kind == lnStack:
      for c in node.children:
        let p = d.paneOf(c)
        if not p.isNil: result.add p
    else:
      let p = d.paneOf(node)
      if not p.isNil: result.add p
  result = newJsObject()
  result.isStack = true
  result.isComponent = false
  result.defineGetter(cstring"contentItems", proc (): JsObject =
    var list: seq[JsObject] = @[]
    for p in panes(): list.add d.itemOf(p)
    list.toJs)
  result.getActiveContentItem = proc (): JsObject =
    let ps = panes()
    if ps.len == 0: return nil
    if node.kind != lnStack: return d.itemOf(ps[0])
    let p = d.paneOf(node.children[max(0, min(node.activeIndex, node.children.high))])
    if p.isNil: nil else: d.itemOf(p)
  result.setActiveContentItem = proc (item: JsObject) =
    for p in panes():
      if d.itemOf(p) == item:
        d.activatePane(p)
        return
  result.remove = proc () =
    for p in panes(): d.closePane(p)
  result.removeChild = proc (item: JsObject) =
    # `Stack.removeChild` without `keepChild`: the pane goes as a close takes
    # it (the auto-hide pin detaches a pane this way, `auto_hide.pinPanel`).
    for p in panes():
      if d.itemOf(p) == item:
        d.closePane(p)
        return

proc itemOf*(dock: NativeDock; pane: DockPane): JsObject =
  ## The pane's GoldenLayout-shaped component item, for the code that calls
  ## GoldenLayout's API on a pane (`component.layoutItem`): `isComponent`,
  ## `parent`, `config` / `toConfig()`, `setTitle`, `remove`, `tab`. One per
  ## pane, so items compare equal as GoldenLayout's do.
  if not pane.item.isNil: return pane.item
  let d = dock
  let p = pane
  let o = newJsObject()
  o.isComponent = true
  o.isStack = false
  let componentType =
    if p.state.isEditor and p.state.content == Content.EditorView:
      cstring"editorComponent"
    else: cstring"genericUiComponent"
  let config = newJsObject()
  config.`type` = cstring"component"
  config.componentType = componentType
  config.componentState = p.state.toJs
  config.title = p.componentTitle
  o.config = config
  o.toConfig = proc (): JsObject =
    # `ComponentItem.toConfig` carries the item's title: the config's, else
    # the component type, until `setTitle` changes it. A pane sent to another
    # window takes it along (`panel_transfer.serializePanelConfig`).
    config.title = if p.title.len > 0: p.title else: p.componentTitle
    config
  o.setTitle = proc (title: cstring) = d.setTitle(p, title)
  o.remove = proc () = d.closePane(p)
  o.defineGetter(cstring"parent", proc (): JsObject =
    let s = d.stackOf(p.node)
    d.stackItemOf(if s.isNil: p.node else: s))
  o.defineGetter(cstring"container", proc (): JsObject =
    # `ComponentContainer`: its element is the pane's `lm_content`.
    let c = newJsObject()
    let host = p.host
    c.getElement = proc (): JsObject = host.toJs
    c)
  o.defineGetter(cstring"tab", proc (): JsObject =
    let t = newJsObject()
    t.element = p.tab.toJs
    t.setTitle = proc (title: cstring) = d.setTitle(p, title)
    var titleEl: JsObject
    if not p.tab.isNil:
      titleEl = p.tab.toJs.querySelector(cstring".lm_title")
    t.titleElement = titleEl
    t.contentItem = o
    t)
  pane.item = o
  o

proc insertTopLevel(dock: NativeDock; node: LayoutNode; index: int): bool =
  ## `RowOrColumn.addChild` on the layout's top container: the new region
  ## gets `1/n` of it and every other one is scaled by `(100 - that) / 100`,
  ## the sizes first resolved to percentages as GoldenLayout holds them.
  ## False when there is no top container to add to (GoldenLayout refuses
  ## then too: `utils.openNewLayoutContainer`).
  addTopLevel(dock.tree, node, index)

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

# ---------------------------------------------------------------------------
# Dragging a tab (GoldenLayout's `DragProxy`), with the drop decided by the
# core's port of GoldenLayout's hit-testing (`ct_docking_layout/golden_layout_hit`,
# with GoldenLayout's own zones: no centre box) and applied by GoldenLayout's
# `onDrop` rules (`dock_tree_ops`).
# ---------------------------------------------------------------------------

proc stackNodes(n: LayoutNode; into: var seq[LayoutNode]) =
  ## The tree's stacks in the order the frame draws them (a bare pane is a
  ## stack of one), which is the page's order of `.lm_stack` elements.
  if n.isNil: return
  case n.kind
  of lnPane, lnStack: into.add n
  of lnRow, lnColumn:
    for c in n.children: stackNodes(c, into)

proc rectOf(el: JsObject): GlRect =
  var x1, y1, x2, y2: float
  {.emit: ["""
  var r = """, el, """.getBoundingClientRect();
  """, x1, """ = r.left + document.body.scrollLeft;
  """, y1, """ = r.top + document.body.scrollTop;
  """, x2, " = ", x1, """ + r.width;
  """, y2, " = ", y1, """ + r.height;"""].}
  GlRect(x1: x1, y1: y1, x2: x2, y2: y2)

proc measureGeometry(dock: NativeDock): GlGeometry =
  ## GoldenLayout's `calculateItemAreas` input, read off the page as it is
  ## drawn now (the dragged tab already taken out): the layout's box, every
  ## stack's box, header, content and tabs, and the tabs as the strip lays
  ## them out with the placeholder before each of them in turn.
  result.ground = rectOf(dock.drawn.toJs)
  result.rootIsStack = not dock.tree.isNil and dock.tree.kind in {lnPane, lnStack}
  result.placeholderPx = GlPlaceholderPx
  let stacks = dock.drawn.toJs.querySelectorAll(cstring".lm_stack")
  let n = stacks.length.to(int)
  for i in 0 ..< n:
    let el = stacks[i]
    let header = el.querySelector(cstring":scope > .lm_header")
    let items = el.querySelector(cstring":scope > .lm_items")
    let strip = header.querySelector(cstring":scope > .lm_tabs")
    var s = GlStack(element: rectOf(el), header: rectOf(header),
                    content: rectOf(items))
    var tabs: seq[JsObject] = @[]
    let kids = strip.children
    for k in 0 ..< kids.length.to(int):
      tabs.add kids[k]
    for t in tabs: s.tabs.add rectOf(t)
    for at in 0 .. tabs.len:
      if at < tabs.len:
        discard strip.insertBefore(dock.placeholder.toJs, tabs[at])
      else:
        discard strip.appendChild(dock.placeholder.toJs)
      var row: seq[GlRect] = @[]
      for t in tabs: row.add rectOf(t)
      s.tabsAt.add row
      dock.placeholder.toJs.remove()
    s.empty = tabs.len == 0
    result.stacks.add s

type
  DragSession = ref object
    pane: DockPane
    origin: LayoutNode
      ## The stack the tab was taken from.
    wasFocused: bool
    proxy: kdom.Element
    geometry: GlGeometry
    areas: seq[GlArea]
    state: GlDragState
    nodes: seq[LayoutNode]
      ## The stacks, in the geometry's order.
    decision: GlDecision

proc showIndicator(dock: NativeDock; r: GlRect; margin: float) =
  ## `DropTargetIndicator.highlightArea`.
  let el = dock.indicator
  el.setStyle(cstring"left", cstring($(r.x1 + margin) & "px"))
  el.setStyle(cstring"top", cstring($(r.y1 + margin) & "px"))
  el.setStyle(cstring"width", cstring($(r.x2 - r.x1 - margin) & "px"))
  el.setStyle(cstring"height", cstring($(r.y2 - r.y1 - margin) & "px"))
  el.setStyle(cstring"display", cstring"block")

proc setDropPosition(dock: NativeDock; d: DragSession; px, py: float) =
  ## `DragProxy.setDropPosition`: the proxy follows the pointer (kept inside
  ## the layout), and the drop target under it is highlighted.
  var x = px
  var y = py
  if dock.constrainDrag:
    (x, y) = glClamp(d.geometry, x, y)
  d.proxy.setStyle(cstring"left", cstring($x & "px"))
  d.proxy.setStyle(cstring"top", cstring($y & "px"))
  let at = glAreaAt(d.areas, x, y)
  d.decision = glPointerStep(d.geometry, d.areas, d.state, x, y)
  if at < 0: return
  let a = d.areas[at]
  case a.kind
  of gakSide:
    dock.placeholder.toJs.remove()
    dock.showIndicator(a.rect, 1.0)
  of gakStack, gakHeader:
    let s = d.geometry.stacks[a.stack]
    let seg = d.state.stacks[a.stack].segment
    if seg == segHeader:
      if d.state.placeholderStack == a.stack:
        # The placeholder goes where the index says; the indicator covers it.
        let stackEl = dock.drawn.toJs.querySelectorAll(cstring".lm_stack")[a.stack]
        let strip = stackEl.querySelector(cstring":scope > .lm_header > .lm_tabs")
        let kids = strip.children
        var tabs: seq[JsObject] = @[]
        for k in 0 ..< kids.length.to(int):
          if kids[k] != dock.placeholder.toJs: tabs.add kids[k]
        let idx = d.state.placeholderIndex
        if idx < tabs.len:
          discard strip.insertBefore(dock.placeholder.toJs, tabs[idx])
        else:
          discard strip.appendChild(dock.placeholder.toJs)
        let ph = rectOf(dock.placeholder.toJs)
        let tab = if tabs.len > 0: tabs[min(idx, tabs.high)] else: nil
        let h = if tab.isNil: 20.0 else: tab.clientHeight.to(float)
        let top = if tab.isNil: ph.y1 else: rectOf(tab).y1
        dock.showIndicator(GlRect(x1: ph.x1, y1: top, x2: ph.x2, y2: top + h), 0.0)
      elif s.tabs.len == 0:
        let hd = s.header
        dock.showIndicator(GlRect(x1: hd.x1, x2: hd.x1 + 100.0,
                                  y1: hd.y2 - 20.0, y2: hd.y2), 0.0)
    elif seg != segNone:
      dock.placeholder.toJs.remove()
      for sa in glStackAreas(s):
        if sa.segment == seg:
          dock.showIndicator(sa.highlight, 1.0)

proc proxyFor(dock: NativeDock; pane: DockPane; x, y: float): kdom.Element =
  ## `DragProxy.createDragProxyElements` + `setDimensions`: a header with the
  ## tab's title, and the pane itself, at GoldenLayout's proxy size.
  # The component item's title, which GoldenLayout writes on the proxy: the
  # desktop sets only its tabs' titles, so this is the config's `title`, or
  # the component type when the config has none.
  let title = pane.componentTitle
  let titleText = title
  result = kdom.document.createElement(cstring"div")
  result.setAttribute(cstring"class", cstring"lm_dragProxy lm_top")
  let header = kdom.document.createElement(cstring"div")
  header.setAttribute(cstring"class", cstring"lm_header")
  let tabs = kdom.document.createElement(cstring"div")
  tabs.setAttribute(cstring"class", cstring"lm_tabs")
  let tab = kdom.document.createElement(cstring"div")
  tab.setAttribute(cstring"class", cstring"lm_tab")
  tab.setAttribute(cstring"title", title)
  let span = kdom.document.createElement(cstring"span")
  span.setAttribute(cstring"class", cstring"lm_title")
  span.textContent = titleText
  tab.appendChild(span)
  tabs.appendChild(tab)
  header.appendChild(tabs)
  let container = kdom.document.createElement(cstring"div")
  container.setAttribute(cstring"class", cstring"lm_content")
  result.appendChild(header)
  result.appendChild(container)
  result.setStyle(cstring"left", cstring($x & "px"))
  result.setStyle(cstring"top", cstring($y & "px"))
  let w = dock.proxyWidth
  let h = dock.proxyHeight - dock.dims.headerHeight
  result.setStyle(cstring"width", px(dock.proxyWidth))
  result.setStyle(cstring"height", px(dock.proxyHeight))
  container.setStyle(cstring"width", px(w))
  container.setStyle(cstring"height", px(h))
  # The component's element, at the proxy's size (`enterDragMode`), with the
  # pane's own host in it.
  let component = kdom.document.createElement(cstring"div")
  component.setStyle(cstring"width", px(w))
  component.setStyle(cstring"height", px(h))
  if not pane.host.isNil:
    pane.host.setStyle(cstring"width", px(w))
    pane.host.setStyle(cstring"height", px(h))
    pane.host.setStyle(cstring"display", cstring"")
    component.appendChild(pane.host)
  container.appendChild(component)

proc drop(dock: NativeDock; d: DragSession) =
  ## `DragProxy.onDrop`: the drop target's `onDrop`, or, when there never
  ## was one, back into the stack the tab came from.
  dock.indicator.setStyle(cstring"display", cstring"none")
  dock.placeholder.toJs.remove()
  let leaf = d.pane.node
  if d.decision.found:
    let a = d.decision.area
    case a.kind
    of gakSide:
      dropOnSide(dock.tree, leaf, a.side)
    of gakStack, gakHeader:
      let target = d.nodes[a.stack]
      if d.decision.segment == segHeader:
        dropOnHeader(dock.tree, target, leaf, max(0, d.decision.headerIndex))
      else:
        dropOnSegment(dock.tree, target, leaf, d.decision.segment)
  elif not d.origin.isNil and dock.tree.contains(d.origin):
    dropOnHeader(dock.tree, d.origin, leaf, d.origin.children.len)
  else:
    dropOnSide(dock.tree, leaf, gsRight)
  d.pane.attachSeq = dock.nextSeq
  inc dock.nextSeq
  d.proxy.toJs.remove()
  kdom.document.body.classList.remove(cstring"lm_dragging")
  dock.lastFrame = nil
  dock.render()
  let s = dock.stackOf(leaf)
  if not s.isNil: dock.activeChanged(s)
  if d.wasFocused: dock.focusPane(d.pane)

proc startDrag(dock: NativeDock; pane: DockPane; x, y: float) =
  ## `DragListener` → `Stack` → `LayoutManager.startComponentDrag`: the tab
  ## is taken out of the layout (which reflows), its pane follows the
  ## pointer in a proxy, and a release drops it.
  if not dock.tree.contains(pane.node): return
  let d = DragSession(pane: pane, wasFocused: dock.focused == pane)
  d.origin = dock.stackOf(pane.node)
  if d.origin.isNil: d.origin = pane.node
  kdom.document.body.classList.add(cstring"lm_dragging")
  if not pane.tab.isNil: pane.tab.classList.add(cstring"lm_dragging")
  if d.wasFocused: dock.focused = nil
  d.proxy = dock.proxyFor(pane, x, y)
  discard closeLeaf(dock.tree, pane.node)
  if not dock.editorStack.isNil and not dock.tree.contains(dock.editorStack):
    dock.editorStack = nil
  kdom.document.body.appendChild(d.proxy)
  dock.render()
  if not d.origin.isNil and not dock.tree.contains(d.origin): d.origin = nil
  d.geometry = dock.measureGeometry()
  stackNodes(dock.tree, d.nodes)
  d.areas = glItemAreas(d.geometry)
  d.state = glDragState(d.geometry)
  dock.setDropPosition(d, x, y)
  let session = d
  let onMove = proc (mx, my: float) = dock.setDropPosition(session, mx, my)
  let onUp = proc () = dock.drop(session)
  {.emit: ["""
  (function (move, up) {
    function m(e) { e.preventDefault(); move(e.pageX, e.pageY); }
    function u() {
      document.removeEventListener('pointermove', m);
      document.removeEventListener('pointerup', u);
      up();
    }
    document.addEventListener('pointermove', m);
    document.addEventListener('pointerup', u, { passive: true });
  })(""", onMove, ", ", onUp, ");"].}

type
  SplitterSession = ref object
    ## One splitter drag: what `onSplitterDragStart` fixed.
    container: LayoutNode
    span: SplitterSpan
    limits: tuple[lo, hi: float]
    position: float

proc splitterStart(dock: NativeDock; splitter: kdom.Element): SplitterSession =
  ## `RowOrColumn.onSplitterDragStart`: the splitter's container and the
  ## limits of its movement, from the sizes on screen.
  if dock.lastFrame.isNil: return nil
  let at = dock.elements.find(splitter)
  if at < 0: return nil
  var frame: seq[DockElem] = @[]
  preorder(dock.lastFrame, frame)
  let span = splitterSpan(dock.lastFrame, frame[at])
  if span.container < 0: return nil
  var containers: seq[LayoutNode] = @[]
  containersOf(dock.tree, containers)
  if span.container >= containers.len: return nil
  let c = containers[span.container]
  SplitterSession(container: c, span: span,
                  limits: splitterLimits(c, span, dock.dims))

proc wireSplitter(dock: NativeDock; splitter: kdom.Element) =
  ## GoldenLayout's `Splitter`: a `DragListener` on the splitter and its
  ## drag handle (a press on either becomes a drag once the pointer moves
  ## more than 10 px either way, or after 1800 ms held; while it drags,
  ## `lm_dragging` is on the body and the splitter and an iframe takes no
  ## pointer events). While dragged the splitter alone moves (its `left` in a
  ## row, `top` in a column), held within its limits; on release it goes
  ## back to 0 and, on the next animation frame, the two children either
  ## side take their new sizes (`onSplitterDrag`, `onSplitterDragStop`).
  let d = dock
  var session: SplitterSession
  let onStart = proc () =
    session = d.splitterStart(splitter)
  let onDrag = proc (dx, dy: float) =
    if session.isNil: return
    let offset = clampSplitter(
      if session.span.horizontal: dx else: dy, session.limits)
    session.position = offset
    let v = cstring($offset & "px")
    if session.span.horizontal: splitter.setStyle(cstring"left", v)
    else: splitter.setStyle(cstring"top", v)
  let onStop = proc () =
    let s = session
    session = nil
    if s.isNil: return
    releaseSplitter(s.container, s.span, s.position, d.dims)
    splitter.setStyle(cstring"top", cstring"0px")
    splitter.setStyle(cstring"left", cstring"0px")
    let redraw = proc () = d.render()
    {.emit: ["requestAnimationFrame(function () { ", redraw, "(); });"].}
  {.emit: ["""
  (function (el, start, drag, stop) {
    var handle = el.querySelector(':scope > .lm_drag_handle');
    el.addEventListener('pointerdown', function (ev) {  // ir1-gate: gesture (a splitter drag: `wireSplitter`'s session owns the rest)
      if ((ev.target !== el && ev.target !== handle) || !ev.isPrimary) return;
      var ox = ev.pageX, oy = ev.pageY, dragging = false;
      function begin() {
        clearTimeout(timer);
        dragging = true;
        document.body.classList.add('lm_dragging');
        el.classList.add('lm_dragging');
        var f = document.querySelector('iframe');
        if (f) f.style.setProperty('pointer-events', 'none');
        start();
      }
      function move(e) {
        var x = e.pageX - ox, y = e.pageY - oy;
        if (!dragging && (Math.abs(x) > 10 || Math.abs(y) > 10)) begin();
        if (dragging) drag(x, y);
        e.preventDefault();
      }
      function up() {
        clearTimeout(timer);
        document.removeEventListener('pointermove', move);
        document.removeEventListener('pointerup', up);
        if (dragging) {
          document.body.classList.remove('lm_dragging');
          el.classList.remove('lm_dragging');
          var f = document.querySelector('iframe');
          if (f) f.style.setProperty('pointer-events', '');
          dragging = false;
          stop();
        }
      }
      var timer = setTimeout(begin, 1800);
      document.addEventListener('pointermove', move);
      document.addEventListener('pointerup', up, { passive: true });
    }, { passive: true });
  })(""", splitter, ", ", onStart, ", ", onDrag, ", ", onStop, ");"].}

proc openPane*(dock: NativeDock; state: GoldenItemState; kind: PaneKind;
               inEditorArea: bool; editorAreaPercent: float): DockPane =
  ## Place a pane opened at run time where GoldenLayout's API puts it
  ## (`utils.openLayoutTab`): an editor-area pane in the editor's stack,
  ## created at index 1 of the top row the first time; any other pane in a
  ## new stack at the end of the top row. The new pane is its stack's active
  ## tab. Renders and mounts it. Nil when the layout has no top container to
  ## place it in.
  let leaf = pane(kind)
  if inEditorArea and not dock.editorStack.isNil:
    dock.editorStack.children.add leaf
    dock.editorStack.activeIndex = dock.editorStack.children.high
  else:
    let s = stack([leaf])
    let at = if inEditorArea: DesktopEditorIndex
             elif dock.tree.isNil: 0
             else: dock.tree.children.len
    if not dock.insertTopLevel(s, at):
      return nil
    if inEditorArea:
      dock.editorStack = s
      dock.applyRegionPercent(s, editorAreaPercent)
  result = DockPane(node: leaf, state: state,
    componentTitle:
      if state.isEditor and state.content == Content.EditorView: cstring"editorComponent"
      else: cstring"genericUiComponent",
    attachSeq: dock.nextSeq)
  inc dock.nextSeq
  dock.panes.add result
  dock.render()
  dock.activeChanged(dock.stackOf(leaf))

proc restorePane*(dock: NativeDock; state: GoldenItemState; kind: PaneKind;
                  atStart: bool; title: cstring = cstring""): DockPane =
  ## GoldenLayout's `addItem(config, index)` on the layout's top item, at
  ## index 0 (`atStart`) or at the end (`dock_tree_ops.addItemToTop`): what
  ## `auto_hide`'s unpin does (`layout`'s `unpinPanelTarget`; at the start for
  ## a pane pinned to the left) and what a pane arriving from another window
  ## gets (`layout`'s `panel-attach` handler, at the start, as
  ## `panel_transfer.handlePanelAttach`). Renders and mounts it; for an unpin
  ## the mount moves the pinned pane's live content in
  ## (`layout.mountNativePane`).
  let leaf = pane(kind)
  ## `title` is the config's title, which GoldenLayout's new item keeps
  ## (else its component type, as for a loaded pane, `componentTitleOf`).
  addItemToTop(dock.tree, leaf, atStart)
  result = DockPane(node: leaf, state: state,
    componentTitle:
      if title.len > 0: title
      elif state.isEditor and state.content == Content.EditorView: cstring"editorComponent"
      else: cstring"genericUiComponent",
    attachSeq: dock.nextSeq)
  inc dock.nextSeq
  dock.panes.add result
  dock.render()
  dock.activeChanged(dock.stackOf(leaf))

proc nativeDockOf*(data: Data): NativeDock =
  ## The active session's native renderer, or nil under GoldenLayout.
  if data.isNil or data.ui.isNil or data.ui.nativeDock.isNil: nil
  else: cast[NativeDock](data.ui.nativeDock)
