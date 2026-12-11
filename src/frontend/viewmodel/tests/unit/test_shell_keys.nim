## test_shell_keys.nim — a browser `KeyboardEvent` as the Shell pane's key
## (`views/shell_keys.shellKeyOfDom`, CodeTracer-Shell.md §7.5): the desktop's
## half of the one key the shell model takes from every front-end.
##
##   * a named key by the name the keymaps spell (`Up`, not `ArrowUp`;
##     `Space`, not " ") and with no text, as the terminal's and GPUI's
##     decoders give it (`shell_vm.shellKeyOfChord`);
##   * a character by itself, as its text;
##   * each modifier as it was held, so the shell is sent the bytes xterm
##     sends for that chord (`shell_vm.keyBytes`).
##
## No mocks: pure values. Runs on the C, JS and WebAssembly backends.

import std/unittest
import ../../../../common/assertion_tally

import ../../viewmodels/shell_vm
import ../../views/shell_keys

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 17

suite "the Shell pane's keys, from the DOM (§7.5)":

  test "a named key by the keymaps' name, with no text, as the chord decoders give it":
    ck shellKeyOfDom("ArrowUp", false, false, false) == shellKeyOfChord("Up")
    ck shellKeyOfDom("ArrowDown", false, false, false) == shellKeyOfChord("Down")
    ck shellKeyOfDom("ArrowLeft", false, false, false) == shellKeyOfChord("Left")
    ck shellKeyOfDom("ArrowRight", false, false, false) == shellKeyOfChord("Right")
    ck shellKeyOfDom(" ", false, false, false) == ShellKey(key: "Space")
    ck shellKeyOfDom(" ", false, false, false) == shellKeyOfChord("Space")
    ck shellKeyOfDom("Enter", false, false, false) == ShellKey(key: "Enter")
    ck shellKeyOfDom("F5", false, false, false) == shellKeyOfChord("F5")

  test "a character is its own text":
    ck shellKeyOfDom("a", false, false, false) == ShellKey(key: "a", text: "a")
    ck shellKeyOfDom("é", false, false, false) == ShellKey(key: "é", text: "é")

  test "each modifier as it was held; the shell is sent xterm's bytes":
    ck shellKeyOfDom("a", false, true, false) == shellKeyOfChord("Alt+a")
    ck shellKeyOfDom("Tab", false, false, true) == shellKeyOfChord("Shift+Tab")
    ck shellKeyOfDom("ArrowUp", true, false, true) == shellKeyOfChord("Ctrl+Shift+Up")
    ck keyBytes(shellKeyOfDom("f", false, true, false)) == "\ef"
    ck keyBytes(shellKeyOfDom("Tab", false, false, true)) == "\e[Z"
    ck keyBytes(shellKeyOfDom(" ", true, false, false)) == "\x00"
    ck keyBytes(shellKeyOfDom("ArrowUp", false, false, false)) == "\e[A"

whenEveryTestRan "the suite ran every assertion":
  check CHECKS == ExpectedAssertions
