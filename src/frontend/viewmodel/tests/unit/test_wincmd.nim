## test_wincmd.nim — the Vim base's `:wincmd {key}` (Layout-Gestures §5.4):
## Vim's own spelling of its `Ctrl+W` commands, for the web, where the
## browser keeps `Ctrl+W`.
##
##   * every `Ctrl+W {key}` row of the Vim base answers `:wincmd {key}` with
##     the same operation and argument;
##   * a lowercase key is the plain chord, an uppercase one its `Shift+`;
##   * a key with no row, and a line that is not `wincmd {key}`, are refused.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../keymap/[base_rows, editing_keymap, navigation_keymap, wincmd]

const ExpectedAssertions = 8

var countedAssertions = 0
var rowChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

func vimKeyOf(chord: string): string =
  ## `Ctrl+W Shift+H` -> `H`, `Ctrl+W H` -> `h`, `Ctrl+W =` -> `=`.
  let key = chord["Ctrl+W ".len .. ^1]
  if key.startsWith("Shift+"): key["Shift+".len .. ^1]
  elif key.len == 1 and key[0] in {'A'..'Z'}: key.toLowerAscii
  else: key

suite "Layout-Gestures §5.4: :wincmd {key} is the Vim base's Ctrl+W {key}":

  test "every Ctrl+W row answers its :wincmd":
    var agree = true
    for row in NavigationRows:
      if not row.chords.startsWith("Ctrl+W ") or row.table != GlobalTable or
         nmNormal notin row.navModes:
        continue
      inc rowChecks
      let answer = wincmdOperation("wincmd " & vimKeyOf(row.chords))
      let spelled = if answer.argument.len > 0:
                      answer.operation & "(" & answer.argument & ")"
                    else: answer.operation
      if not answer.ok or spelled != row.operation: agree = false
    ck rowChecks >= 20
    ck agree

  test "lowercase is the chord, uppercase its Shift+":
    ck wincmdOperation("wincmd h").operation == "layout.focus-left"
    ck wincmdOperation("wincmd H").operation == "layout.move-to-edge-left"
    let grow = wincmdOperation("  wincmd +  ")
    ck grow.operation == "layout.grow-down" and grow.argument == "edge"

  test "no row, or not a wincmd line, is refused":
    ck not wincmdOperation("wincmd q").ok
    ck not wincmdOperation("wincmd").ok
    ck not isWincmdLine("wincmdx h") and isWincmdLine("wincmd h")

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", rowChecks, " rows)"
  check countedAssertions == ExpectedAssertions
