## test_word_wrap_motions.nim — Up and Down under soft wrap, through the
## editing core's key path (`editing_core.applyKey` and `applyResolved`),
## at the settings every front end hands a wrapping document
## (`word_wrap_setting.wrapSettingsFor`).
##
## VS Code's `cursorUp` / `cursorDown` and Emacs's `line-move-visual` move by
## the row that is drawn; Vim's `j` / `k` move by logical line and `gj` /
## `gk` by display row. Without wrap the two are the same motion.
##
## No mocks: the shipped bases, the shipped core. C and JavaScript.

import std/unittest

import ../../editing_core
import ../../viewmodels/word_wrap_setting
import ../../editor/selection
import ../../keymap/[base_keymaps, editing_keymap]

const
  Long = "alpha bravo charlie delta echo foxtrot golf hotel"
    ## At 12 columns: `alpha bravo ` | `charlie ` | `delta echo ` |
    ## `foxtrot golf ` ... broken after blanks.
  Text = Long & "\nnext\n"

proc docAt(model: BaseKeymap; columns: int): EditingDocument =
  result = initEditingDocument("/p/a.txt", Text, model)
  result.settings = wrapSettingsFor(columns, result.settings.policy)

proc head(d: EditingDocument): int = d.state.primaryHead

suite "Up and Down under soft wrap":
  test "CUA's Down moves to the next display row of the same line":
    var d = docAt(bkCua, 12)
    let rows = wrapRowsOf(Long, 12, d.settings.policy)
    check rows.len >= 4
    discard d.applyKey(editScopeOf(d), "Down", 1_000)
    check d.caretLine == 1                 # still the first logical line
    check d.head >= rows[1].startByte
    check d.head < rows[1].endByte + 1
    discard d.applyKey(editScopeOf(d), "Down", 2_000)
    check d.head >= rows[2].startByte
    discard d.applyKey(editScopeOf(d), "Up", 3_000)
    check d.head >= rows[1].startByte
    check d.head <= rows[1].endByte

  test "without wrap CUA's Down goes to the next line":
    var d = docAt(bkCua, 0)
    discard d.applyKey(editScopeOf(d), "Down", 1_000)
    check d.caretLine == 2

  test "Shift+Down extends by a display row":
    var d = docAt(bkCua, 12)
    let rows = wrapRowsOf(Long, 12, d.settings.policy)
    discard d.applyKey(editScopeOf(d), "Shift+Down", 1_000)
    check d.caretLine == 1
    check d.state.selection.ranges[0].anchor == 0
    check d.head >= rows[1].startByte

  test "Vim's j stays logical while gj moves by display row":
    var d = docAt(bkVim, 12)
    discard d.applyKey(editScopeOf(d), "j", 1_000)
    check d.caretLine == 2
    var e = docAt(bkVim, 12)
    discard e.applyKey(editScopeOf(e), "g", 1_000)
    discard e.applyKey(editScopeOf(e), "j", 1_100)
    check e.caretLine == 1
    check e.head >= wrapRowsOf(Long, 12, e.settings.policy)[1].startByte

  test "the display form of each vertical motion":
    check displayVerticalOf("move-line-up") == "move-display-line-up"
    check displayVerticalOf("extend-line-down") == "extend-display-line-down"
    check displayVerticalOf("select-line-up") == "select-display-line-up"
    check displayVerticalOf("move-line-start") == "move-line-start"
