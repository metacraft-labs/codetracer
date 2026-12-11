## test_keymap_menu_and_commands.nim — how the menus, the palette's command
## line and the desktop's actions reach the keymap's operations, at the edges
## the modules' own headers promise and no other suite on this backend holds:
##
##   * `alt_tap`: the window losing the focus (`reset`) forgets the held
##     modifiers too, because the release of a held `Alt` may never be
##     reported. Back in the window, `Alt` pressed and released alone is a
##     tap again.
##   * `wincmd`: `:wincmd` takes exactly one key. A line with more words is
##     refused with the usage line; it never runs the first key's command.
##   * `menu_accelerators`: a base row reaches the menu in the data's own
##     spelling (`chordFor` answers `b.spelling`), and the modal bases write a
##     letter under `Ctrl` in lower case (`Ctrl+o`). Electron's accelerator
##     spells the letter in upper case either way.
##   * `client_actions`: the desktop's older action names (`LegacyAliases`)
##     still reach the operation of the action they spell again, the
##     operation keeps naming the original action, and an action two
##     operations reach reads as the first one listed.
##
## No mocks: the shipped tables and the modules' public functions.

import std/unittest
import ../../../../common/assertion_tally

import ../../keymap/[alt_tap, client_actions, context_keys,
                     menu_accelerators, wincmd]
import ../../../../common/key_names

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 16

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "Alt pressed and released alone, across a loss of focus":

  test "after reset, Alt pressed and released alone is a tap again":
    var t: AltTap
    discard t.modifiersChanged({kmodAlt}) # Alt is held when…
    t.reset() # …the window loses the focus.
    # Its release happens in another window and is never reported. Back
    # here, Alt goes down alone and comes up with nothing in between.
    ck not t.modifiersChanged({kmodAlt})
    ck t.modifiersChanged({})

suite ":wincmd takes exactly one key":

  test "a second key is refused with the usage, not run":
    ck isWincmdLine("wincmd h l")
    let answer = wincmdOperation("wincmd h l")
    ck not answer.ok
    ck answer.operation.len == 0
    ck answer.message == "usage: :wincmd {key}"

suite "a base row's own spelling, as a menu accelerator":

  test "a letter the data writes in lower case is upper case in Electron's":
    ck electronAccelerator("Ctrl+o", pkMac) == "Ctrl+O"
    ck electronAccelerator("Ctrl+Alt+n", pkLinux) == "Ctrl+Alt+N"
    ck electronAccelerator("Meta+k", pkMac) == "Cmd+K"

suite "the desktop's older action names":

  test "a legacy alias reaches the operation of the action it spells again":
    ck operationOfClientAction("aBuild") == "build.run"
    ck operationOfClientAction("aBuild") == operationOfClientAction("build")
    ck operationOfClientAction("aProgramCallTrace") ==
       "layout.focus-pane(call-trace)"
    ck operationOfClientAction("aMenu") == "menu.toggle"

  test "the operation keeps naming the original action":
    ck clientActionOf("build.run") == "build"

  test "an action two operations reach reads as the first one listed":
    ck operationOfClientAction("findOrFilter") == "find.open"

  test "a name that is no action reaches no operation":
    ck operationOfClientAction("noSuchAction").len == 0

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
