## test_layout_zoom_terminal.nim — the terminal's zoom is the docking core's.
##
## Layout-Gestures §6 and §7.2: the terminal keeps no zoom state of its own.
## `layout.zoom` sets the core's `Layout.zoom` (with a layout binding) or the
## runtime's `LayoutZoom` (without one), and the frame draws the REGION
## holding the zoomed pane — its stack with the tab strip — so switching tabs
## inside a zoomed stack keeps the zoom. Real runtime, real frames: every
## check reads the screen the runtime paints or the binding's committed
## layout.

import std/[options, sequtils, strutils, unicode, unittest]
import ../../../common/assertion_tally

import ../app/runtime
import ../app/views/shell
import ../app/layout/binding
import ../app/layout/cells
import ../app/layout/project
import ../app/theme/capabilities
import ct_docking_layout/[layout_interaction, layout_model]
import headless_app/codetracer_panes

const ExpectedAssertions = 30

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 200
  Rows = 70

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(bound = true): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
  if bound:
    discard result.enableLayoutBinding()
  result.refreshMenuForKeymap()

proc sgr(code, row, col: int; release = false): string =
  "\x1b[<" & $code & ";" & $(col + 1) & ";" & $(row + 1) &
    (if release: "m" else: "M")

proc firstStack(node: LayoutNode): LayoutNode =
  ## The first stack of `node` holding two or more built-in panes.
  if node.isNil: return nil
  if node.kind == lnStack and node.children.len >= 2:
    var builtins = 0
    for c in node.children:
      if c.kind == lnPane and c.id.isBuiltin: inc builtins
    if builtins >= 2: return node
  for c in node.children:
    let s = firstStack(c)
    if not s.isNil: return s
  nil

proc tabNames(stack: LayoutNode): seq[string] =
  for c in stack.children:
    if c.kind == lnPane and c.id.isBuiltin:
      result.add terminalPaneName(paneKind(c.id).get)

proc screenText(rt: TuiRuntime): string =
  rt.shellScreenOf().rows.join("\n")

suite "Layout-Gestures §6: the terminal's zoom is the core's":

  test "zoom draws the stack with its strip; the tree and the undo log do not move":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    let stack = firstStack(b.layout.tree)
    doAssert not stack.isNil, "the shared default has a stack of two panes"
    let active = paneKind(stack.children[stack.activeIndex].id).get
    ck rt.focus.focusPaneKind(active)
    let treeBefore = $b.layout.tree
    let screenBefore = rt.screenText()
    discard rt.toggleLayoutZoom(active, zmRegion)
    ck b.layout.zoom.mode == zmRegion
    ck rt.shownZoom.zoomedPane == active
    # The zoomed region is one region filling the body…
    let g = rt.paintedGeometry()
    ck g.projection.regions.len == 1
    ck g.projection.regions[0].area.width == g.inner.width
    # …and it is the STACK: every tab of it is on the strip.
    let shown = rt.screenText()
    ck tabNames(stack).allIt(shown.contains(it))
    # Projection state only: the tree is byte-identical, nothing to undo.
    ck $b.layout.tree == treeBefore
    ck b.undoLayout().status == lasNoOp
    # Leaving is exact.
    discard rt.toggleLayoutZoom(active, zmRegion)
    ck b.layout.zoom.mode == zmOff
    ck rt.screenText() == screenBefore

  test "switching tabs inside the zoomed stack keeps the zoom":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    let stack = firstStack(b.layout.tree)
    let active = paneKind(stack.children[stack.activeIndex].id).get
    let other = paneKind(
      stack.children[(stack.activeIndex + 1) mod stack.children.len].id).get
    discard rt.focus.focusPaneKind(active)
    discard rt.toggleLayoutZoom(active, zmRegion)
    ck b.dispatch(cmdActivateTab(toPaneId(other))).status == lasApplied
    ck b.layout.zoom.mode == zmRegion
    ck rt.paintedGeometry().projection.regions[0].pane == other
    # …and by mouse: a press on the strip's other tab shows it, zoomed.
    let strip = rt.paintedGeometry().projection.regions[0].area.row
    let line = rt.shellScreenOf().rows[strip]
    let i = line.find(terminalPaneName(active))
    ck i >= 0
    let at = (strip, line[0 ..< max(i, 0)].runeLen + 1)
    discard rt.handleToken(sgr(0, at[0], at[1]), 0)
    discard rt.handleToken(sgr(0, at[0], at[1], release = true), 0)
    ck rt.paintedGeometry().projection.regions[0].pane == active
    ck b.layout.zoom.mode == zmRegion

  test "a drag from the zoomed strip's tab leaves the zoom and drags the tab":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    let stack = firstStack(b.layout.tree)
    let active = paneKind(stack.children[stack.activeIndex].id).get
    discard rt.focus.focusPaneKind(active)
    discard rt.toggleLayoutZoom(active, zmRegion)
    let strip = rt.paintedGeometry().projection.regions[0].area.row
    let line = rt.shellScreenOf().rows[strip]
    let i = line.find(terminalPaneName(active))
    ck i >= 0
    let col = line[0 ..< max(i, 0)].runeLen + 1
    discard rt.handleToken(sgr(0, strip, col), 0)
    discard rt.handleToken(sgr(32, strip + 10, col + 20), 0)
    ck b.layout.zoom.mode == zmOff
    ck b.interaction.kind == ikDraggingTab

  test "zoom follows focus; directional focus reads the unzoomed tree":
    let rt = newRuntime()
    ck rt.focus.focusPaneKind(paneEditor)
    discard rt.toggleLayoutZoom(paneEditor, zmRegion)
    ck rt.shownZoom.zoomedPane == paneEditor
    ck rt.focus.focusPaneKind(paneState)
    ck rt.shownZoom.zoomedPane == paneState
    ck rt.paintedGeometry().projection.regions[0].pane == paneState

  test "zoom-window hides the dock strips; zoom-region keeps them":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    ck b.dispatch(cmdDock(toPaneId(paneEventLog), leLeft)).status == lasApplied
    discard rt.focus.focusPaneKind(paneEditor)
    discard rt.toggleLayoutZoom(paneEditor, zmRegion)
    ck rt.paintedGeometry().strips.len > 0
    discard rt.toggleLayoutZoom(paneEditor, zmWindow)
    ck b.layout.zoom.mode == zmWindow
    ck rt.paintedGeometry().strips.len == 0

  test "without a binding the runtime holds the same core value":
    let rt = newRuntime(bound = false)
    ck rt.focus.focusPaneKind(paneEditor)
    discard rt.toggleLayoutZoom(paneEditor, zmRegion)
    ck rt.zoom.mode == zmRegion and rt.zoom.pane == toPaneId(paneEditor)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
