## test_layout_arrange_terminal.nim — the arrange mode on a real terminal
## runtime (Layout-Gestures §5.3), typed as key tokens under the CUA base.
##
##   * `Ctrl+K A` opens the mode: its layer is pushed and the status line's
##     mode indicator names it;
##   * `r`, two grow steps and `Enter` leave ONE undo entry, which one undo
##     takes back;
##   * in the resize sub-mode `Escape` reverts the session;
##   * a gesture key applies its command (`Shift+Right` moves the pane);
##   * a key the mode does not bind ends it.

import std/[json, strutils, unittest]
import ../../../common/assertion_tally

import ../app/runtime
import ../app/views/shell
import ../app/layout/binding
import ../app/theme/capabilities
import ct_docking_layout/[layout_interaction, layout_model]
import viewmodels/layout_settings
import headless_app/codetracer_panes
import keymap/operation_catalogue
import keymap/layer_stack

const ExpectedAssertions = 33

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  CtrlK = "\x0b"
  Enter = "\r"
  Esc = "\x1b"
  Right = "\x1b[C"
  ShiftRight = "\x1b[1;2C"

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), 200, 70)
  discard result.enableLayoutBinding()
  result.refreshMenuForKeymap()

proc keys(rt: TuiRuntime; tokens: varargs[string]) =
  for t in tokens:
    discard rt.handleToken(t, 0)

proc sgr(code, row, col: int; release = false): string =
  "\x1b[<" & $code & ";" & $(col + 1) & ";" & $(row + 1) &
    (if release: "m" else: "M")

proc key(l: Layout): string = $saveLayout(l)

proc firstStack(node: LayoutNode): LayoutNode =
  ## The first stack of two or more panes.
  if node.isNil or node.kind == lnPane: return nil
  if node.kind == lnStack and node.children.len >= 2: return node
  for c in node.children:
    let found = firstStack(c)
    if not found.isNil: return found
  nil

proc typeLine(rt: TuiRuntime; line: string) =
  ## `:`, the characters, `Enter`, one token at a time.
  discard rt.handleToken(":", 0)
  for ch in line:
    discard rt.handleToken($ch, 0)
  discard rt.handleToken(Enter, 0)

proc open(rt: TuiRuntime): bool =
  rt.router.stack.indexOfLayer(ArrangeTable, "window") >= 0

suite "Layout-Gestures §5.3: the arrange mode in the terminal":

  test "Ctrl+K A opens it; the mode indicator names it":
    let rt = newRuntime()
    ck rt.focus.focusPaneKind(paneEditor)
    rt.keys(CtrlK, "a")
    ck rt.open
    ck rt.shellScreenOf().rows.join("\n").contains("ARRANGE")

  test "a resize session is one undo entry; Escape reverts it":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    discard rt.focus.focusPaneKind(paneEditor)
    let start = key(b.layout)
    rt.keys(CtrlK, "a", "r", Right, Right)
    ck key(b.layout) != start
    rt.keys(Enter)
    ck b.history.log.len == 1
    ck rt.open
    rt.keys("u")
    ck key(b.layout) == start
    rt.keys("r", Right, Esc)
    ck key(b.layout) == start
    ck not b.history.canRedo or b.history.log.len == 1

  test "a gesture key applies its command; an unbound key ends the mode":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    discard rt.focus.focusPaneKind(paneEditor)
    let start = key(b.layout)
    rt.keys(CtrlK, "a", ShiftRight)
    ck key(b.layout) != start
    ck rt.open
    rt.keys("q")
    ck not rt.open
    rt.keys(Esc)
    ck not rt.open

  test "the gesture verbs: :zoom, :zoom again, :swap, :arrange":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    discard rt.focus.focusPaneKind(paneEditor)
    rt.typeLine("zoom")
    ck b.layout.zoom.mode == zmRegion
    rt.typeLine("zoom")
    ck b.layout.zoom.mode == zmOff
    let before = key(b.layout)
    rt.typeLine("swap right")
    ck key(b.layout) != before
    rt.typeLine("arrange")
    ck rt.open

  test "a double-click on a divider equalizes its container":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    discard rt.focus.focusPaneKind(paneEditor)
    rt.keys(CtrlK, "a", "r", Right, Right, Enter, Esc)
    let grown = key(b.layout)
    var at = (-1, -1)
    for region in rt.paintedGeometry().projection.regions:
      if region.pane == paneEditor:
        at = (region.area.row + 1, region.area.col + region.area.width - 1)
    ck at[0] >= 0
    ck b.dividerAxisAt(rt.paintedGeometry(), at[0], at[1]) != daNone
    for _ in 0 .. 1:
      discard rt.handleToken(sgr(0, at[0], at[1]), 0)
      discard rt.handleToken(sgr(0, at[0], at[1], release = true), 0)
    ck key(b.layout) != grown
    # Equal already: a second equalize of the same container changes nothing.
    ck b.runLayoutCommand(rt.layoutGeometry(), ":equalize").status == lasNoOp

  test "modifier-drag and tab-strip-wheel act only when their setting is on":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    ck rt.resizeStepPercent == 5 and not rt.modifierDrag and not rt.tabStripWheel
    var body = (-1, -1)
    for region in rt.paintedGeometry().projection.regions:
      if region.pane == paneEditor:
        body = (region.area.row + 3, region.area.col + 3)
    ck body[0] >= 0
    # Off: Ctrl+Alt + press is an ordinary press.
    discard rt.handleToken(sgr(24, body[0], body[1]), 0)
    discard rt.handleToken(sgr(24, body[0], body[1], release = true), 0)
    ck b.interaction.kind != ikDraggingTab
    discard rt.applyLayoutSetting(lsModifierDrag, "on", remember = false)
    discard rt.handleToken(sgr(24, body[0], body[1]), 0)
    ck b.interaction.kind == ikDraggingTab
    discard rt.handleToken(Esc, 0)
    # The wheel over a stack's strip.
    let stack = firstStack(b.layout.tree)
    var strip, stripCol = -1
    for region in rt.paintedGeometry().projection.regions:
      if region.activeTab >= 0 and
         region.pane == paneKind(stack.children[stack.activeIndex].id).get:
        strip = region.area.row
        stripCol = region.area.col + 2
    ck strip >= 0
    let before = stack.activeIndex
    discard rt.handleToken(sgr(65, strip, stripCol), 0)
    ck firstStack(b.layout.tree).activeIndex == before
    discard rt.applyLayoutSetting(lsTabStripWheel, "on", remember = false)
    discard rt.handleToken(sgr(65, strip, stripCol), 0)
    ck firstStack(b.layout.tree).activeIndex != before
    discard rt.applyLayoutSetting(lsResizeStep, "20", remember = false)
    ck rt.resizeStepPercent == 20

  test "modifier-drag's right-drag resizes the divider nearest the pointer":
    let rt = newRuntime()
    let b = rt.app.layoutBinding
    var at = (-1, -1)
    for region in rt.paintedGeometry().projection.regions:
      if region.pane == paneEditor:
        # The right half of the body, so the divider on the right is held.
        at = (region.area.row + 3, region.area.col + region.area.width - 4)
    ck at[0] >= 0
    let start = key(b.layout)
    proc rightDrag(rt: TuiRuntime) =
      discard rt.handleToken(sgr(26, at[0], at[1]), 0)
      discard rt.handleToken(sgr(58, at[0], at[1] + 6), 0)
      discard rt.handleToken(sgr(26, at[0], at[1] + 6, release = true), 0)
    rt.rightDrag()
    discard rt.handleToken(Esc, 0)
    ck key(b.layout) == start
    discard rt.applyLayoutSetting(lsModifierDrag, "on", remember = false)
    rt.rightDrag()
    ck key(b.layout) != start
    ck not rt.modifierResizing

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
