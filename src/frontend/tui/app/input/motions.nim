## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it.
##
## app/input/motions.nim — CTUI-9. The Vim motions of CodeTracer-TUI.md §4.2:
## `h`/`j`/`k`/`l`, `Ctrl+u`/`Ctrl+d`, `g``g`/`G`, `Tab`/`Shift+Tab`, `Ctrl+w`
## directional focus and `z` maximize.
##
## ## FOCUS IS ISONIM-TUI's, NOT A SECOND ONE
##
## CTUI-9: "reusing `isonim-tui`'s focus manager rather than building one." So
## `PaneFocus` builds a tree of `TerminalNode`s — one per VISIBLE pane, in
## projection order, each carrying the `data-focusable="true"` attribute
## `isonim_tui/focus/manager.isFocusable` looks for — and then does nothing
## itself: `focusNextPane` is `FocusManager.focusNext`, `focusPrevPane` is
## `focusPrev`, and the cycle order, the wrap and the `focus`/`blur` events are
## all that library's.
##
## A TREE IS NEEDED BECAUSE THE SHELL DOES NOT HAVE ONE. `app/views/shell.nim`
## composes the screen row by row (see its header on why isonim-tui's compositor
## forces that), so the component tree it renders has one `div` per SCREEN ROW
## and no node that stands for a pane. The projection — `app/layout/project.nim`
## — is where panes exist as objects, so that is what this module lifts into a
## focus chain. The chain is therefore a statement about the LAYOUT, which is
## what §4.2's "cycle active focus forward or backward through visible panes"
## asks for.
##
## ## WHAT THIS MODULE OWNS AND WHAT IT REFUSES TO
##
## It answers WHERE focus goes, HOW FAR a scroll goes, and WHICH pane a
## maximize covers. It never scrolls anything and never repaints: every entry
## point returns a value. That is what lets `app/tests/test_pane_focus_cycle.nim`
## assert the whole cycle in all three layout profiles without a renderer, a
## session or a terminal.
##
## ## DIRECTIONAL FOCUS IS GEOMETRY, AND THE RULE IS WRITTEN DOWN
##
## `FocusManager` has no idea where a node is on screen — it is a tree order —
## so `Ctrl+w h/j/k/l` cannot come from it. The rule here is:
##
##   1. Only panes STRICTLY on the named side are candidates: for `h`, panes
##      whose right edge is at or left of the current pane's left edge.
##   2. Among those, the NEAREST one wins (largest right edge for `h`).
##   3. Ties are broken by the smallest distance between the two panes' centres
##      on the other axis, so `Ctrl+w h` from a right-hand column lands on the
##      pane beside it rather than on the one above it.
##   4. Remaining ties are broken by projection order, so the answer is total.
##
## It does NOT wrap. §4.2 says "Focus the pane to the left"; a wrap would make
## `Ctrl+w h` from the leftmost pane jump to the rightmost, which is the same
## keystroke meaning two opposite things depending on where the user was.

import std/[algorithm, options, strutils, tables]

import isonim_tui

import codetracer_embed   # PLAT-68: the scope path's element vocabulary
import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../layout/profile
import ../layout/project
import ./keymap

export keymap

type
  FocusDirection* = enum
    ## `Ctrl+w` `h`/`j`/`k`/`l`.
    fdLeft = "left"
    fdDown = "down"
    fdUp = "up"
    fdRight = "right"

  PaneFocus* = ref object
    ## The focus chain for ONE projection, backed by `isonim-tui`'s manager.
    ##
    ## A `ref` because `FocusManager` is one and the two have the same
    ## lifetime; everything it answers is a value.
    manager*: FocusManager
    root*: TerminalNode
    regions*: seq[PaneRegion]
      ## In projection order, which is the order `projectLayout` places panes
      ## and therefore the order the focus chain visits them.
    nodeIds*: seq[int]
      ## `nodeIds[i]` is the focus-chain node for `regions[i]`.
    tab*: TerminalNode
      ## PLAT-68: the session tab's node — the window's child and every
      ## pane's parent, so the tree is Base-Keymaps §5.2's
      ## `window ─ session tab ─ pane ─ …`.
    inner*: seq[TerminalNode]
      ## PLAT-68: the nodes below a pane (the editor, an open find widget
      ## and its field) or below the window (the palette, the command line,
      ## a context menu) that `scopePathOf` hung for the current focus.
    heldPane*: int
      ## The region that held the focus when a window-owned overlay took it
      ## (`scopePathOf(atWindow = true)`), or -1: the focus goes back to it
      ## when the overlay's nodes come down, as a closed palette returns the
      ## keys to the pane it was opened from.


  SeekEdge* = enum
    ## `g``g` and `G`: §4.2's "Jump execution pointer to tick 0 (beginning) or
    ## final tick (end)".
    seStart = "start"
    seEnd = "end"

const
  ScrollLineRows* = 1
    ## `j` / `k` / `Down` / `Up`: "Scroll visible source code" one line.

proc halfPage*(bodyHeight: int): int =
  ## `Ctrl+u` / `Ctrl+d`: "Half Page Up / Down".
  ##
  ## At least one row, so the key is never a no-op on a two-row pane — a
  ## half-page that rounded to zero would look exactly like an unbound key.
  max(1, bodyHeight div 2)

proc fullPage*(bodyHeight: int): int =
  ## `Alt+PageUp` / `Alt+PageDown` (`editor.scroll-page-up` / `-down`): the
  ## whole window. That is the page the editor's own PageUp / PageDown move
  ## by (`editor/operations.pageMove`, a viewport of rows) and the step the
  ## shared editor's facade scrolls these two operations by (its full
  ## height, `ui/shared_editor_facade.nim`). Monaco's `scrollPageUp` /
  ## `scrollPageDown`, which the desktop's Monaco editor runs for them
  ## (`ui/monaco_operations.nim`), step two lines less: its `pageSize` is
  ## `max(1, floor(height / lineHeight) - 2)`
  ## (https://github.com/microsoft/vscode/blob/main/src/vs/editor/common/cursorCommon.ts).
  ## At least one row, for the reason `halfPage` gives.
  max(1, bodyHeight)

proc scrollDelta*(action: KeyAction; bodyHeight: int): (bool, int) =
  ## How many rows an action scrolls, signed, and whether it scrolls at all.
  ##
  ## Positive is DOWN — towards later lines — which is the direction
  ## `call_stack.clampScrollTop` and `source_pane` already count in, so a caller
  ## adds this to a `scrollTop` without negating anything.
  case action
  of kaScrollLineDown: (true, ScrollLineRows)
  of kaScrollLineUp: (true, -ScrollLineRows)
  of kaHalfPageDown: (true, halfPage(bodyHeight))
  of kaHalfPageUp: (true, -halfPage(bodyHeight))
  of kaScrollPageDown: (true, fullPage(bodyHeight))
  of kaScrollPageUp: (true, -fullPage(bodyHeight))
  else: (false, 0)

proc seekEdgeFor*(action: KeyAction): (bool, SeekEdge) =
  ## `g``g` -> the beginning, `G` -> the end.
  case action
  of kaJumpToStart: (true, seStart)
  of kaJumpToEnd: (true, seEnd)
  else: (false, seStart)

proc edgeTick*(edge: SeekEdge; minTick, maxTick: uint64): uint64 =
  ## The tick an edge seeks to, clamped so an inverted or empty range answers
  ## `minTick` rather than a tick that is not in the recording.
  case edge
  of seStart: minTick
  of seEnd: (if maxTick < minTick: minTick else: maxTick)

# ---------------------------------------------------------------------------
# Direct pane selection — §4.2's `1` / `2` / `3` / `4`
# ---------------------------------------------------------------------------

proc directSelectPane*(action: KeyAction): (bool, PaneKind) =
  ## §4.2: "Focus Call Stack (1), Source (2), Variables (3), Event Log (4)"
  ## (`4` was the Timeline until the panel's removal, 2026-10-05).
  ##
  ## A pane the current layout does not show cannot be focused, and
  ## `focusPaneKind` below reports that rather than silently focusing something
  ## else.
  case action
  of kaSelectCallStack: (true, paneCalltrace)
  of kaSelectSource: (true, paneEditor)
  of kaSelectVariables: (true, paneState)
  of kaSelectEventLog: (true, paneEventLog)
  else: (false, paneEditor)

# ---------------------------------------------------------------------------
# The focus chain
# ---------------------------------------------------------------------------

proc scopeNode(r: TerminalRenderer; kind: ElementKind; id: string): TerminalNode =
  result = r.createElement("div")
  r.setAttribute(result, ScopeKindAttribute, $kind)
  r.setAttribute(result, ScopeIdAttribute, id)

proc newPaneFocus*(projection: Projection; tabId = "tab:1";
                   docked: seq[PaneRegion] = @[]): PaneFocus =
  ## Lift a projection's visible panes into an `isonim-tui` focus chain.
  ##
  ## One node per region, appended in projection order, each marked focusable.
  ## `FocusManager.focusChain` is a DFS pre-order walk, and a flat list's DFS
  ## order IS its insertion order — so the chain this returns is the order the
  ## panes are laid out in, which is what makes `Tab`'s order stable across
  ## repaints rather than dependent on which pane was painted last.
  ##
  ## PLAT-68: the panes hang below a window node and a session-tab node, so
  ## `focusPath` over this tree is the scope path's frame.
  var r: TerminalRenderer
  let root = scopeNode(r, ekWindow, "window")
  let tab = scopeNode(r, ekTab, tabId)
  r.appendChild(root, tab)
  result = PaneFocus(manager: newFocusManager(), root: root, regions: @[],
                     nodeIds: @[], tab: tab, inner: @[], heldPane: -1)
  # PLAT-58: a DOCKED pane shown open (`cmdOpenDocked`) takes the focus too,
  # after the arrangement's panes: it is on screen, a press on it focuses it,
  # and its keys are its own (the Requests pane's `list.*`, Enter). Until
  # then the ring held only the tree's regions, so a press on a docked-open
  # pane left the keys with whatever had the focus before.
  for region in projection.regions & docked:
    let node = scopeNode(r, ekPane, $region.pane)
    r.setAttribute(node, "data-focusable", "true")
    r.setAttribute(node, "data-pane", $region.pane)
    r.appendChild(tab, node)
    result.regions.add region
    result.nodeIds.add node.id
  if result.nodeIds.len > 0:
    discard result.manager.setFocus(root, result.nodeIds[0])

proc indexOfNode(pf: PaneFocus; id: int): int =
  for i, n in pf.nodeIds:
    if n == id:
      return i
  -1

proc focusedIndex*(pf: PaneFocus): int =
  ## Which region has focus, or -1 — the pane on the focus path, whether the
  ## pane itself or something inside it (the editor, a find field) holds the
  ## focus; while a window overlay holds it, the pane it was taken from (the
  ## window's focused pane is still that one, as the desktop's selected
  ## panel stays selected under its palette).
  if pf.isNil: return -1
  for id in pf.manager.focusPath(pf.root):
    let i = pf.indexOfNode(id)
    if i >= 0: return i
  if pf.heldPane >= 0 and pf.heldPane < pf.nodeIds.len and pf.inner.len > 0:
    return pf.heldPane
  -1

proc dropInner*(pf: PaneFocus) =
  ## Take down the inner nodes `scopePathOf` hung, and put the focus back on
  ## the pane that holds it (or the pane a window overlay took it from, or
  ## the first pane), without moving it between panes. A producer calls it
  ## before reading which pane is focused, so a closed overlay's nodes are
  ## not mistaken for the focus.
  var r: TerminalRenderer
  let pane = pf.focusedIndex()
  for n in pf.inner:
    if not n.parent.isNil: r.removeChild(n.parent, n)
  pf.inner = @[]
  let target = if pane >= 0: pf.nodeIds[pane]
               elif pf.heldPane >= 0 and pf.heldPane < pf.nodeIds.len:
                 pf.nodeIds[pf.heldPane]
               elif pf.nodeIds.len > 0: pf.nodeIds[0]
               else: 0
  if pf.manager.focusedId != target:
    discard pf.manager.setFocus(pf.root, target)

proc scopePathOf*(pf: PaneFocus; inner: openArray[ScopeElement];
                  atWindow = false): ScopePath =
  ## **THE TERMINAL'S SCOPE PATH** (Base-Keymaps §6.2): hang `inner` — the
  ## focused pane's editor and its open find widget, or (`atWindow`) a
  ## window-owned overlay — as nodes below the focused pane or the window,
  ## focus the deepest, and read `FocusManager.focusPath` back as elements.
  ## The path comes from the tree, so a node per pane and per overlay is
  ## what the resolver sees — not a second description of the screen.
  var r: TerminalRenderer
  pf.dropInner()
  pf.heldPane = if atWindow: pf.focusedIndex() else: -1
  var parent =
    if atWindow or pf.focusedIndex() < 0: pf.root
    else:
      var node: TerminalNode = nil
      for c in pf.tab.children:
        if c.id == pf.nodeIds[pf.focusedIndex()]: node = c
      node
  for e in inner:
    let node = scopeNode(r, e.kind, e.id)
    r.appendChild(parent, node)
    pf.inner.add node
    parent = node
  if pf.inner.len > 0:
    discard pf.manager.setFocus(pf.root, pf.inner[^1].id)
  result = @[]
  var byId = initTable[int, TerminalNode]()
  var stack = @[pf.root]
  while stack.len > 0:
    let n = stack.pop()
    byId[n.id] = n
    for c in n.children: stack.add c
  for id in pf.manager.focusPath(pf.root):
    let n = byId[id]
    result.add elementOfAttributes(
      n.attributes.getOrDefault(ScopeKindAttribute),
      n.attributes.getOrDefault(ScopeIdAttribute))

proc focusedPane*(pf: PaneFocus): (bool, PaneKind) =
  let idx = pf.focusedIndex()
  if idx < 0: (false, paneEditor) else: (true, pf.regions[idx].pane)

proc focusOrder*(pf: PaneFocus): seq[PaneKind] =
  ## The panes `Tab` visits, in order — read out of `FocusManager.focusChain`
  ## rather than out of `regions`, so the sequence this reports is the one the
  ## library will actually walk.
  result = @[]
  for id in pf.manager.focusChain(pf.root):
    let idx = pf.indexOfNode(id)
    if idx >= 0:
      result.add pf.regions[idx].pane

proc focusNextPane*(pf: PaneFocus): (bool, PaneKind) =
  ## `Tab`. Wraps, which is what "cycle" means and what `FocusManager` does.
  if pf.nodeIds.len == 0:
    return (false, paneEditor)
  pf.dropInner()
  discard pf.manager.focusNext(pf.root)
  pf.focusedPane()

proc focusPrevPane*(pf: PaneFocus): (bool, PaneKind) =
  ## `Shift+Tab`.
  if pf.nodeIds.len == 0:
    return (false, paneEditor)
  pf.dropInner()
  discard pf.manager.focusPrev(pf.root)
  pf.focusedPane()

proc focusPaneKind*(pf: PaneFocus; kind: PaneKind): bool =
  ## Focus a pane by kind — §4.2's `1` / `2` / `3` / `4`. False when this
  ## profile does not show it.
  for i, region in pf.regions:
    if region.pane == kind:
      pf.dropInner()
      discard pf.manager.setFocus(pf.root, pf.nodeIds[i])
      return true
  false

# ---------------------------------------------------------------------------
# `Ctrl+w` h/j/k/l
# ---------------------------------------------------------------------------

# TWICE the geometric centre, kept in integers: two panes of different heights
# then compare exactly, rather than through a `div 2` that can make them tie by
# rounding and hand the tie-break to projection order for the wrong reason.
proc centreRow(a: CellArea): int = a.row * 2 + a.height
proc centreCol(a: CellArea): int = a.col * 2 + a.width

proc isBeyond(dir: FocusDirection; cur, other: CellArea): bool =
  ## Whether `other` lies STRICTLY on `dir`'s side of `cur`.
  case dir
  of fdLeft: other.col + other.width <= cur.col
  of fdRight: other.col >= cur.col + cur.width
  of fdUp: other.row + other.height <= cur.row
  of fdDown: other.row >= cur.row + cur.height

proc nearness(dir: FocusDirection; other: CellArea): int =
  ## How close `other`'s facing edge is, larger being nearer.
  case dir
  of fdLeft: other.col + other.width
  of fdRight: -other.col
  of fdUp: other.row + other.height
  of fdDown: -other.row

proc crossDistance(dir: FocusDirection; cur, other: CellArea): int =
  case dir
  of fdLeft, fdRight: abs(centreRow(cur) - centreRow(other))
  of fdUp, fdDown: abs(centreCol(cur) - centreCol(other))

proc directionFor*(action: KeyAction): (bool, FocusDirection) =
  case action
  of kaFocusLeft: (true, fdLeft)
  of kaFocusDown: (true, fdDown)
  of kaFocusUp: (true, fdUp)
  of kaFocusRight: (true, fdRight)
  else: (false, fdLeft)

proc areaInDirection*(areas: seq[CellArea]; fromIndex: int;
                      dir: FocusDirection): int =
  ## The index of the area one step `dir` of `areas[fromIndex]`, by geometry
  ## alone, or -1. The rule `paneInDirection` applies, over bare rectangles —
  ## so a caller holding regions of BOTH pane namespaces (the layout binding,
  ## with an extension's panes beside the built-in ones) asks the same four
  ## comparisons rather than a copy of them.
  if fromIndex < 0 or fromIndex >= areas.len:
    return -1
  let cur = areas[fromIndex]
  var best = -1
  for i, area in areas:
    if i == fromIndex or not isBeyond(dir, cur, area):
      continue
    if best < 0:
      best = i
      continue
    let a = areas[best]
    let na = nearness(dir, a)
    let nb = nearness(dir, area)
    if nb > na:
      best = i
    elif nb == na and
         crossDistance(dir, cur, area) < crossDistance(dir, cur, a):
      best = i
    # A remaining tie keeps `best`, which is the earlier projection index — the
    # fourth rule in this module's header, and what makes the answer total.
  best

proc paneInDirection*(regions: seq[PaneRegion]; fromIndex: int;
                      dir: FocusDirection): (bool, PaneKind) =
  ## Which pane lies one step `dir` of `regions[fromIndex]`, by geometry alone.
  ##
  ## PLAT-6 EXTRACTED THIS FROM the `PaneFocus` overload below, unchanged line
  ## for line, and the extraction is the point rather than tidiness: the
  ## terminal layout binding has to answer "which pane is to the left of the
  ## focused one" to turn `:move-pane left` into an `lcSplit`, and it holds a
  ## projection rather than an `isonim-tui` `FocusManager`. A second copy of
  ## these four comparisons would have been a second directional-navigation
  ## rule, and the day they disagreed `Ctrl+w h` and `:move-pane left` would
  ## have named different panes on the same screen.
  var areas: seq[CellArea] = @[]
  for r in regions:
    areas.add r.area
  let best = areaInDirection(areas, fromIndex, dir)
  if best < 0:
    return (false, paneEditor)
  (true, regions[best].pane)

proc paneInDirection*(pf: PaneFocus; dir: FocusDirection): (bool, PaneKind) =
  ## Which pane `Ctrl+w <dir>` would land on, without moving focus.
  ##
  ## Exposed separately from `focusDirection` so a test can assert the CHOICE
  ## at every geometry without also asserting that focus moved — two facts, and
  ## a helper that folded them would let a broken chooser hide behind a focus
  ## call that happened to succeed.
  paneInDirection(pf.regions, pf.focusedIndex(), dir)

proc focusDirection*(pf: PaneFocus; dir: FocusDirection): (bool, PaneKind) =
  ## Move focus one pane in `dir`. False, and focus UNCHANGED, when there is no
  ## pane that way — see the header on why this does not wrap.
  let (found, kind) = pf.paneInDirection(dir)
  if not found:
    return (false, paneEditor)
  if not pf.focusPaneKind(kind):
    return (false, paneEditor)
  (true, kind)

# ---------------------------------------------------------------------------
# `z` — zoom on the focused pane's region, and leave it
#
# The state is the docking-layout core's `LayoutZoom` (Layout-Gestures §6):
# the terminal keeps no zoom type of its own. What is drawn while zoomed is
# the REGION holding the pane — its stack with the tab strip, or the bare
# pane — so switching tabs inside a zoomed stack keeps the zoom.
# ---------------------------------------------------------------------------

func initZoomState*(): LayoutZoom =
  LayoutZoom(mode: zmOff)

func active*(z: LayoutZoom): bool =
  ## Whether something is zoomed.
  z.mode != zmOff

func zoomedPane*(z: LayoutZoom): PaneKind =
  ## The built-in pane the zoom names (`paneEditor` when it names none).
  paneKind(z.pane).get(paneEditor)

proc toggleZoom*(z: var LayoutZoom; focused: PaneKind;
                 mode = zmRegion): bool =
  ## `layout.zoom` (`zmRegion`) / `layout.zoom-window` (`zmWindow`) on the
  ## focused pane. Returns whether something is zoomed AFTER the toggle.
  ##
  ## The same key on the zoomed pane in the same mode leaves zoom; on another
  ## pane, or in the other mode, it zooms that pane in that mode — leaving
  ## first would cost a keystroke to say "actually, this one".
  let id = toPaneId(focused)
  if z.mode == mode and z.pane == id:
    z = LayoutZoom(mode: zmOff)
    return false
  z = LayoutZoom(mode: mode, pane: id)
  true

proc maximizedLayout*(pane: PaneKind; title = ""): LayoutNode =
  ## One pane alone, with no strip: what the pane server hosts
  ## (`runtime.hostedPaneRows`), and what a zoom shows when the tree does not
  ## place its pane. THE SAME `LayoutNode` TYPE the profiles build, so
  ## `projectLayout`'s totality checks (`coverageProblems`) apply unchanged.
  codetracer_panes.pane(pane, title)

proc zoomedTree*(z: LayoutZoom; base: LayoutNode): LayoutNode =
  ## The tree to project for `base` under zoom `z`: `base` itself when
  ## nothing is zoomed; otherwise the region of `base` holding the zoomed
  ## pane (the core's `zoomedRegion`), or the pane alone when `base` does not
  ## place it (a profile that has no room for it).
  if not z.active or base.isNil:
    return base
  let region = zoomedRegion(Layout(tree: base, zoom: z))
  if region.isNil: maximizedLayout(z.zoomedPane) else: region

proc layoutFor*(z: LayoutZoom; profile: LayoutProfile): LayoutNode =
  ## The tree to project for a profile: the zoomed region while zoomed, the
  ## profile's own otherwise.
  zoomedTree(z, profileLayout(profile))

# ---------------------------------------------------------------------------
# Reporting
# ---------------------------------------------------------------------------

proc describeFocusOrder*(pf: PaneFocus): string =
  ## The cycle as one line, for a failure message that has to say what the
  ## order WAS.
  var parts: seq[string] = @[]
  for kind in pf.focusOrder():
    parts.add $kind
  parts.join(" -> ")

proc sortedPaneNames*(panes: seq[PaneKind]): seq[string] =
  ## Pane names in a stable order, so a set comparison in a test reports a
  ## readable difference rather than two shuffled lists.
  result = @[]
  for p in panes:
    result.add $p
  result.sort()
