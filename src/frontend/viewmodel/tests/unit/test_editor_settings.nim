## test_editor_settings.nim — `viewmodels/editor_settings`: the editor's
## settings as one value, and the core parameters derived from it.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_settings.nim
##
## Pure values and the real editing core; no stand-in. The default value is
## asserted to be what every front end ran at before the value existed, so
## routing a front end through it changes nothing until a setting does.

import std/[strutils, unittest]

import ../../viewmodels/editor_settings
import ../../viewmodels/word_wrap_setting
import ../../viewmodels/layout_settings
import ../../editor/[editor_state, history, selection, word_classifier, wrap]
import ../../keymap/vim_import

suite "the editor settings value":

  test "the default is what the front ends already ran at":
    let s = defaultEditorSettings()
    check s.tabSize == DefaultColumnPolicy.tabSize
    check s.columnPolicyOf == DefaultColumnPolicy
    check s.indentUnit == DefaultIndentUnit
    check s.wordSeparators == UsualWordSeparators
    check s.scrollMarginOf == 0
    check s.wrapIndent == wiNone
    check s.undoGroupDelayMs == NewGroupDelayMs
    check s.wordWrap == DefaultWordWrapSetting

  test "the configuration's editor block sets word wrap, and reports a bad value":
    let (s, problems) = editorSettingsOfConfigText(
      "theme: x\neditor:\n  wordWrap: bounded\n  wordWrapColumn: 72\n")
    check problems.len == 0
    check s.wordWrap.mode == wwmBounded
    check s.wordWrap.column == 72
    check s.tabSize == DefaultTabSize
    let (_, bad) = editorSettingsOfConfigText("editor:\n  wordWrap: sideways\n")
    check bad.len == 1
    check "sideways" in bad[0]

  test "the layout preferences carry the word separators":
    var layout = defaultLayoutSettings()
    layout.wordSeparators = "-"
    check defaultEditorSettings().withLayoutSettings(layout).wordSeparators == "-"
    layout.wordSeparators = ""
    check defaultEditorSettings().withLayoutSettings(layout).wordSeparators ==
          UsualWordSeparators

  test "wrap settings: word breaks, the policy, the continuation indent":
    var s = defaultEditorSettings()
    s.wrapIndent = wiSame
    s.tabSize = 8
    let w = s.wrapSettingsOf(60)
    check w.wrapColumn == 60
    check w.breakAtWords
    check w.policy.tabSize == 8
    check w.wrapIndent == wiSame
    check s.wrapSettingsOf(0).wrapColumn == 0

  test "applyTo puts the state's settings on a document":
    var s = defaultEditorSettings()
    s.indentUnit = "\t"
    s.wordSeparators = "."
    s.undoGroupDelayMs = 900
    var st = initEditorState("x")
    s.applyTo(st)
    check st.indentUnit == "\t"
    check st.wordSeparators == "."
    check st.history.groupDelayOf == 900

  test "word separators from any source: a value replaces, an empty one keeps":
    let s = defaultEditorSettings()
    check s.withWordSeparators("-.").wordSeparators == "-."
    check s.withWordSeparators("").wordSeparators == UsualWordSeparators
    # `withLayoutSettings` is the same resolution, not a second spelling.
    var layout = defaultLayoutSettings()
    layout.wordSeparators = "-."
    check s.withLayoutSettings(layout) == s.withWordSeparators("-.")

suite "a Vim configuration's options":

  proc optionsOf(text: string): array[VimOptionId, VimOptionValue] =
    importVimConfig(text).options

  test "the options with a setting are the scroll margin and the indent unit":
    check VimOptionsWithSetting == {voShiftwidth, voExpandtab, voScrolloff}

  test "scrolloff is the scroll margin; a negative one is none":
    let s = defaultEditorSettings()
    check s.withVimOptions(optionsOf("set scrolloff=5\n")).scrollMarginOf == 5
    check s.withVimOptions(optionsOf("set so=999\n")).scrollMargin == 999
    check s.withVimOptions(optionsOf("set scrolloff=-1\n")).scrollMarginOf == 0

  test "shiftwidth and expandtab make the indent unit":
    let s = defaultEditorSettings()
    check s.withVimOptions(optionsOf("set sw=2 et\n")).indentUnit == "  "
    check s.withVimOptions(optionsOf("set shiftwidth=8\nset expandtab\n")).
      indentUnit == spaces(8)
    check s.withVimOptions(optionsOf("set noexpandtab\n")).indentUnit == "\t"
    check s.withVimOptions(optionsOf("set sw=2\nset noet\n")).indentUnit == "\t"
    # `expandtab` alone keeps the unit's width; `shiftwidth` alone its kind.
    check s.withVimOptions(optionsOf("set expandtab\n")).indentUnit ==
          DefaultIndentUnit
    check s.withVimOptions(optionsOf("set sw=3\n")).indentUnit == "   "
    var tabbed = s
    tabbed.indentUnit = "\t"
    check tabbed.withVimOptions(optionsOf("set sw=3\n")).indentUnit == "\t"
    check tabbed.withVimOptions(optionsOf("set et\n")).indentUnit ==
          spaces(s.tabSize)

  test "shiftwidth=0 is one tab stop, and a huge one is bounded":
    var s = defaultEditorSettings()
    s.tabSize = 6
    check s.withVimOptions(optionsOf("set sw=0 et\n")).indentUnit == spaces(6)
    check s.withVimOptions(optionsOf("set sw=100000000 et\n")).indentUnit ==
          spaces(MaxIndentUnitColumns)

  test "an option the configuration does not set leaves its setting alone":
    var s = defaultEditorSettings()
    s.scrollMargin = 3
    s.indentUnit = "\t"
    let after = s.withVimOptions(optionsOf("set number\nset tabstop=8\n"))
    check after == s

  test "the applied options reach a document through applyTo":
    let s = defaultEditorSettings().withVimOptions(optionsOf("set sw=2 et\n"))
    var st = initEditorState("x")
    s.applyTo(st)
    check st.indentUnit == "  "
