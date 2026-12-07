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
import ct_docking_layout/layout_model
import headless_app/codetracer_panes
import keymap/operation_catalogue
import keymap/layer_stack

const ExpectedAssertions = 17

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

proc key(l: Layout): string = $saveLayout(l)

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

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
