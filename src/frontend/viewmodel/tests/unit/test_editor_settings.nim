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

suite "CTFEAT-M6: the editor settings the Settings page writes are consumed":

  test "config.toml's tabSize, insertSpaces and cursorSurroundingLines":
    let (s, problems) = editorSettingsOfConfigText(
      "[editor]\ntabSize = 2\ninsertSpaces = false\ncursorSurroundingLines = 5\n")
    check problems.len == 0
    check s.tabSize == 2
    check s.columnPolicyOf.tabSize == 2
    check s.wrapSettingsOf(60).policy.tabSize == 2
    check s.indentUnit == "\t"
    check s.scrollMarginOf == 5
    let (spaces, _) = editorSettingsOfConfigText("[editor]\ntabSize = 3\n")
    check spaces.indentUnit == "   "
    # Out of range or mistyped: reported, the base kept.
    let (bad, badProblems) = editorSettingsOfConfigText(
      "[editor]\ntabSize = 99\ninsertSpaces = \"yes\"\n")
    check badProblems.len == 2
    check bad.tabSize == DefaultTabSize
    check bad.insertSpaces

  test "detectIndentation takes a consistent document's indent unit":
    var st = initEditorState("")
    var s = defaultEditorSettings()
    let twoSpace = "a:\n  b\n  c:\n    d\n  e\n"
    s.applyTo(st, twoSpace)
    check st.indentUnit == "  "
    s.applyTo(st, "x\n\ty\n\tz\n\t\tw\n")
    check st.indentUnit == "\t"
    # Off: the configured unit, whatever the document.
    s.detectIndentation = false
    s.applyTo(st, twoSpace)
    check st.indentUnit == DefaultIndentUnit
    # Inconclusive document: the configured unit.
    s.detectIndentation = true
    s.applyTo(st, "a\nb\n")
    check st.indentUnit == DefaultIndentUnit
