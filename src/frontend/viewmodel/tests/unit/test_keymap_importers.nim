## test_keymap_importers.nim — the old configuration surfaces, translated once
## into `keybindings.json` rows (`keymap_importers`), as the module's header
## and each importer's doc comment state them:
##
##   * `.cttui-keys`: `NORMAL chord… = -` removes the row bound to that chord
##     in NORMAL from BOTH modal bases, the only bases whose navigation table
##     has it;
##   * the desktop's YAML `bindings:` block: an action the user changed
##     removes its shipped chords and binds the user's; an action left as
##     shipped is no row;
##   * the stepping preset: an `include` of its binding set, except
##     `codetracer`, which is CUA's own stepping and writes nothing;
##   * `summary`: a gap with no line (a preset's) names no line;
##   * `withImported` / `withSteppingPreset`: rows added to a file that
##     already exists keep it one valid array, after the user's own rows, and
##     choosing another preset replaces the include the file held.
##
## The rows are read back through the real loader (`parseUserKeymap`), so a
## file the importers write is one the product can read. No mocks.

import std/[algorithm, json, unittest]
import ../../../../common/assertion_tally

import ../../keymap/[keymap_importers, user_keymap]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's runtime assertion count.
const ExpectedAssertions = 17

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const UserRow = "[\n  { \"key\": \"f6\", \"command\": \"debugger.step-over\" }\n]\n"
  ## A `keybindings.json` that already exists: one row of the user's own.

suite "the terminal's .cttui-keys":

  test "a NORMAL removal removes the row from both modal bases":
    let imp = importCttuiKeys("NORMAL j = -\n")
    ck imp.translated == 1 and imp.total == 1 and imp.gaps.len == 0
    var bases: seq[string] = @[]
    for r in imp.rows:
      if r["key"].getStr == "j" and
         r["command"].getStr == "-editor.scroll-line-down":
        bases.add r["base"].getStr
    ck bases.sorted == @["kakoune", "vim"]

suite "the desktop's YAML bindings block":

  test "an edited action removes the shipped chord and binds the user's":
    let imp = importYamlBindings(
      "bindings:\n  forwardNext: \"F6\"\n  forwardStep: \"F11\"\n",
      "bindings:\n  forwardNext: \"F10\"\n  forwardStep: \"F11\"\n")
    # `forwardStep` is as shipped: the base already has it, so it is no row.
    ck imp.total == 1 and imp.translated == 1
    ck imp.rows.len == 2
    ck $imp.rows[0] == """{"key":"F10","command":"-debugger.step-over"}"""
    ck $imp.rows[1] == """{"key":"F6","command":"debugger.step-over"}"""

suite "the desktop's stepping preset":

  test "a preset is an include of its binding set, except CUA's own":
    let own = importStepPreset("codetracer")
    ck own.translated == 1 and own.gaps.len == 0
    ck own.rows.len == 0
    let vscode = importStepPreset("vscode")
    ck vscode.rows.len == 1
    ck $vscode.rows[0] == """{"include":"stepping:vscode"}"""

  test "a preset's gap names no line":
    ck importStepPreset("emacs").summary ==
       "stepping preset: 0 of 1 translated into keybindings.json; " &
       "first gap: 'emacs' is not a stepping preset"

suite "rows added to a keybindings.json that already exists":

  test "the file stays one valid array, the user's rows first":
    let uk = parseUserKeymap(withImported(UserRow, importStepPreset("none")))
    ck uk.errors.len == 0
    ck uk.total == 2
    ck uk.rows[0].origin.len == 0 and
       uk.rows[0].operation == "debugger.step-over"
    ck uk.rows[^1].origin == "stepping:none"

  test "choosing another preset replaces the include the file held":
    let withVscode = withSteppingPreset(UserRow, "vscode")
    let chorded = parseUserKeymap(withSteppingPreset(withVscode, "chorded"))
    ck chorded.errors.len == 0
    var origins: seq[string] = @[]
    for r in chorded.rows:
      if r.origin notin origins: origins.add r.origin
    ck origins == @["", "stepping:chorded"]

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
