## test_keymap_user_file_rows.nim — how one `keybindings.json` row loads
## (`user_keymap`), the binding sets an `include` names (`binding_sets`) and
## the palette's base-keymap command (`keymap_selection`), at the edges their
## headers promise:
##
##   * the file is JSONC, as VS Code's is: a trailing comma before `}` is
##     accepted, and a string is untouched even when it holds an escaped
##     quote followed by `//`;
##   * `args` may be a number, the argument of an operation that takes one;
##   * a row with a `base` applies over that base only;
##   * the `none` and `chorded` stepping sets remove CUA's `Shift+F5` stop
##     with its other stepping chords;
##   * `baseKeymap:<name>` is the palette's command; a target without that
##     prefix is not this command.
##
## No mocks: the loader and the shipped sets.

import std/unittest
import ../../../../common/assertion_tally

import ../../keymap/[binding_sets, keymap_selection, user_keymap]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 12

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc rowOf(text: string): UserKeymap = parseUserKeymap("[" & text & "]")

suite "the file is JSONC":

  test "a trailing comma before } is taken out, and the row loads":
    # Nim's own JSON reader tolerates the comma on the C backend; V8's
    # `JSON.parse`, which it defers to on JS, does not. So the stripped text
    # is checked as well as the row.
    ck stripJsonc("{\"a\": 1,\n}") == "{\"a\": 1\n}"
    let uk = rowOf("""{"key": "f6", "command": "debugger.step-over",}""")
    ck uk.errors.len == 0 and uk.rows.len == 1

  test "a string holding an escaped quote and // is untouched":
    let text = "[\"a\\\" // b\"]"
    ck stripJsonc(text) == text

suite "one row":

  test "a numeric args is the operation's argument":
    let uk = rowOf("""{"key": "ctrl+3", "command": "layout.focus-pane-by-index", "args": 3}""")
    ck uk.errors.len == 0
    ck uk.rows.len == 1 and uk.rows[0].argument == "3"

  test "a row with a base applies over that base only":
    let uk = rowOf("""{"key": "f6", "command": "debugger.step-over", "base": "vim"},
                      {"key": "f7", "command": "debugger.step-over"}""")
    ck uk.errors.len == 0 and uk.rows.len == 2
    ck uk.rows[0].appliesTo(bkVim) and not uk.rows[0].appliesTo(bkCua)
    ck uk.rows[1].appliesTo(bkVim) and uk.rows[1].appliesTo(bkCua)

suite "the stepping sets":

  test "none and chorded remove CUA's Shift+F5 stop too":
    for name in ["stepping:none", "stepping:chorded"]:
      let uk = rowOf("{\"include\": \"" & name & "\"}")
      var removesStop = false
      for r in uk.rows:
        if r.removal and r.operation == "debugger.stop" and
           r.chords == @["Shift+F5"]:
          removesStop = true
      ck removesStop

suite "the palette's base-keymap command":

  test "a target without the baseKeymap: prefix is not this command":
    ck not parseBaseKeymapCommand("vim").ok
    ck parseBaseKeymapCommand(baseKeymapCommandTarget(bkVim)) == (true, bkVim)

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
