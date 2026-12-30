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

suite "the editor settings value":

  test "the default is what the front ends already ran at":
    let s = defaultEditorSettings()
    check s.tabSize == DefaultColumnPolicy.tabSize
    check s.columnPolicyOf == DefaultColumnPolicy
    check s.indentUnitOf == DefaultIndentUnit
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
    s.insertSpaces = false
    s.wordSeparators = "."
    s.undoGroupDelayMs = 900
    var st = initEditorState("x")
    s.applyTo(st)
    check st.indentUnit == "\t"
    check st.wordSeparators == "."
    check st.history.groupDelayOf == 900
