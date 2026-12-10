## test_editor_examples_scrolling.nim — what the view-scrolling chords MEAN
## at the editing core.
##
## VS Code's `scrollLineUp` / `scrollLineDown` (`Ctrl+Up` / `Ctrl+Down`) and
## `scrollPageUp` / `scrollPageDown` (`Alt+PageUp` / `Alt+PageDown` on Linux)
## move the VIEW and never a cursor (`coreCommands.ts`: `revealCursor:
## false`). The view is the front end's, so the core's whole answer is to
## hand the product operation back — `editor.scroll-line-up`,
## `editor.scroll-line-down`, `editor.scroll-page-up`,
## `editor.scroll-page-down` — and to leave the text and every range exactly
## as they were. `PageUp` / `PageDown` are the contrast: VS Code's
## `cursorPageUp` / `cursorPageDown`, which DO move the cursor.
##
## How far a front end scrolls is the front end's (a line, or a page of its
## own height) and is not pinned here.

import std/[unittest]

import ../../../../common/assertion_tally
import ./editing_examples_support

const ExpectedAssertions = 28

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc longDoc(): EditingDocument =
  var lines: seq[string] = @[]
  for i in 1 .. 60: lines.add "line " & $i
  docOf(bkCua, lines, viewportRows = 10)

suite "scrolling — the view moves, no cursor does":
  for (chord, operation) in [("Ctrl+Up", "editor.scroll-line-up"),
                             ("Ctrl+Down", "editor.scroll-line-down"),
                             ("Alt+PageUp", "editor.scroll-page-up"),
                             ("Alt+PageDown", "editor.scroll-page-down")]:
    test chord & " hands back " & operation & " and leaves every range":
      var d = longDoc()
      d.place([(20, 2, 20, 5), (30, 3, 30, 3)], primary = 1)
      let before = d.text
      let a = d.press(chord)
      ck a.productOperation == operation
      ck a.operations.len == 0
      ck a.outcome == eoIgnored
      ck d.text == before
      ck d.sels == @[(20, 2, 20, 5), (30, 3, 30, 3)]
      ck d.primarySel == (30, 3, 30, 3)

suite "scrolling — the contrast, PageUp / PageDown move the cursor":
  test "PageDown moves the caret down a page, PageUp back":
    var d = longDoc()
    d.placeCaret(20, 3)
    ck d.press("PageDown").operations == @["move-page-down"]
    ck d.primarySel.hLine > 20
    ck d.press("PageUp").operations == @["move-page-up"]
    ck d.primarySel.hLine == 20

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
