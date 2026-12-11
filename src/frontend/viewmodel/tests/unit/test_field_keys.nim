## test_field_keys.nim — what a key means on a focused field or on a roving
## element that owns its keys (`views/field_keys`), the one decoder the views'
## fields, their small composites and the older `keyCode` readers share
## (Input-Routing-And-Keymaps.md §6):
##
##   * `fieldKeyOf`: `Enter` commits, and with Ctrl or Cmd (Meta) it is the
##     modified commit; `Escape` cancels; the arrows move; `Tab` completes;
##     the context-menu key opens the menu, and `F10` does only with Shift;
##     the older engines' short names (`Esc`, `Up`, ...) read the same;
##   * `fieldKeyOfCode`: the legacy `keyCode`s the older views still read,
##     with their modifiers;
##   * `isModifierOnly`: the keys that are no key of their own (the
##     modifiers, the locks, a dead key, an unidentified one);
##   * `isActivationKey`: `Enter` and `Space` (`Spacebar` in older engines)
##     on a focused element that is not a field.
##
## No mocks: pure values. Runs on the C, JS and WebAssembly backends.

import std/unittest
import ../../../../common/assertion_tally

import ../../views/field_keys

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 44

suite "a field's keys (fieldKeyOf)":

  test "Enter commits; with Ctrl or Cmd it is the modified commit":
    ck fieldKeyOf("Enter") == fkCommit
    ck fieldKeyOf("Enter", ctrl = true) == fkCommitModified
    ck fieldKeyOf("Enter", meta = true) == fkCommitModified
    ck fieldKeyOf("Enter", shift = true) == fkCommit

  test "Escape cancels, the arrows move, Tab completes":
    ck fieldKeyOf("Escape") == fkCancel
    ck fieldKeyOf("Esc") == fkCancel
    ck fieldKeyOf("ArrowDown") == fkNext
    ck fieldKeyOf("Up") == fkPrevious
    ck fieldKeyOf("ArrowLeft") == fkLeft
    ck fieldKeyOf("Right") == fkRight
    ck fieldKeyOf("Tab") == fkComplete
    ck fieldKeyOf("a") == fkNone

  test "the context-menu key opens the menu, and F10 only with Shift":
    ck fieldKeyOf("ContextMenu") == fkContextMenu
    ck fieldKeyOf("F10", shift = true) == fkContextMenu
    ck fieldKeyOf("F10") == fkNone

suite "the legacy keyCodes (fieldKeyOfCode)":

  test "each code reads as its key, with the modifiers held":
    ck fieldKeyOfCode(13) == fkCommit
    ck fieldKeyOfCode(13, ctrl = true) == fkCommitModified
    ck fieldKeyOfCode(13, meta = true) == fkCommitModified
    ck fieldKeyOfCode(27) == fkCancel
    ck fieldKeyOfCode(9) == fkComplete
    ck fieldKeyOfCode(37) == fkLeft
    ck fieldKeyOfCode(38) == fkPrevious
    ck fieldKeyOfCode(39) == fkRight
    ck fieldKeyOfCode(40) == fkNext
    ck fieldKeyOfCode(65) == fkNone

suite "keys that are no key of their own (isModifierOnly)":

  test "the modifiers, the locks, a dead key and an unidentified one":
    for key in ["Shift", "Control", "Alt", "Meta", "CapsLock", "AltGraph",
                "Dead", "Unidentified", ""]:
      ck isModifierOnly(key)
    for key in ["a", "Enter", " ", "F10", "ContextMenu"]:
      ck not isModifierOnly(key)

suite "activation on an element that is not a field (isActivationKey)":

  test "Enter and Space, and the Spacebar older engines report":
    ck isActivationKey("Enter")
    ck isActivationKey(" ")
    ck isActivationKey("Spacebar")
    ck not isActivationKey("Tab")
    ck not isActivationKey("a")

whenEveryTestRan "the suite ran every assertion":
  check CHECKS == ExpectedAssertions
