## test_move_cancel_key.nim — the key that stops a debugger move in flight in
## the terminal is a keymap row (`debugger.cancel-move`, `Ctrl+C` under every
## base), so a user's `keybindings.json` can move it.
##
## While a step or a continue is running, the terminal holds the keys typed
## after it and acts on one at once: the one that stops the move (pressed
## again with nothing left to drop, it quits). `tui/main.nim` asks
## `input/move_keys.moveKeyOperation` which key that is.
##
## No mocks: the shipped runtime over its real router, base keymaps and
## user-keymap parser.

import std/unittest

import codetracer_embed

import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/input/move_keys

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), 120, 40)
  discard result.enableLayoutBinding()

suite "the key that stops a move in flight":
  test "by default it is Ctrl+c, under every base":
    let rt = newRuntime()
    for base in ["cua", "emacs", "vim", "kakoune"]:
      rt.chooseKeymap(base)
      checkpoint base
      check moveKeyOperation(rt, "Ctrl+c") == CancelMoveOperation
      check moveKeyOperation(rt, "Ctrl+g") == ""
      check moveKeyOperation(rt, "q") == ""

  test "asking leaves no layer behind":
    let rt = newRuntime()
    let before = rt.probeKey("Ctrl+c")
    discard moveKeyOperation(rt, "Ctrl+c")
    let after = rt.probeKey("Ctrl+c")
    check after.kind == before.kind
    check after.operation == before.operation
    check after.operation != CancelMoveOperation

  test "a user's keybindings move it to another key":
    let rt = newRuntime()
    rt.router.applyUserKeymap(parseUserKeymap("""[
      { "key": "ctrl+g", "command": "debugger.cancel-move" },
      { "key": "ctrl+c", "command": "-debugger.cancel-move" }
    ]"""))
    check moveKeyOperation(rt, "Ctrl+g") == CancelMoveOperation
    check moveKeyOperation(rt, "Ctrl+c") == ""
