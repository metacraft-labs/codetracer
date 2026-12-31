## test_editor_settings_options.nim — the approved editor options in the
## shared settings value: the `editor:` keys, `:set`, a document's
## indentation, the menu items, and the configuration text edit.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_settings_options.nim
##
## Pure values and the real editing core; no stand-in, and no clock: none of
## these is timed. Defaults are asserted against the desktop's Monaco
## defaults, which every front end matches.

import std/[strutils, unittest]

import ../../viewmodels/[editor_settings, editor_menu, menu_vm, product_menu]
import ../../editor/[indent_detect, selection]
import ../../editing_core
import ../../../test_support/editor_settings_hooks

suite "the editor block's approved keys":
  test "defaults are Monaco's":
    let s = defaultEditorSettings()
    check s.tabSize == 4 and s.insertSpaces and s.detectIndentation
    check s.lineNumbers == lnOn
    check s.renderWhitespace == rwSelection
    check s.matchBrackets == mbAlways
    check s.occurrencesHighlight == ohSingleFile
    check s.scrollMargin == 0

  test "every key parses, and a bad value is named":
    let (s, problems) = editorSettingsOfConfigText("""
editor:
  tabSize: 2
  insertSpaces: false
  detectIndentation: off
  cursorSurroundingLines: 5
  lineNumbers: relative
  renderWhitespace: "boundary"
  matchBrackets: near
  occurrencesHighlight: off   # a comment
  wordWrap: on
""")
    check problems.len == 0
    check s.tabSize == 2 and not s.insertSpaces and not s.detectIndentation
    check s.scrollMargin == 5
    check s.lineNumbers == lnRelative
    check s.renderWhitespace == rwBoundary
    check s.matchBrackets == mbNear
    check s.occurrencesHighlight == ohOff
    let (_, bad) = editorSettingsOfConfigText("editor:\n  tabSize: 40\n  lineNumbers: sideways\n")
    check bad.len == 2
    check "tabSize" in bad[0] and "sideways" in bad[1]

  test "YAML's on/off read as booleans for line numbers":
    check editorSettingsOfConfigText("editor:\n  lineNumbers: off\n").settings.lineNumbers == lnOff

suite ":set, with the approved Vim spellings":
  test "tabstop, expandtab, scrolloff":
    var s = defaultEditorSettings()
    check s.applySetWord("ts", "8").ok and s.tabSize == 8
    check s.applySetWord("noexpandtab").ok and not s.insertSpaces
    let o = s.applySetWord("scrolloff", "3")
    check o.ok and s.scrollMargin == 3 and o.key == CursorSurroundingLinesKey
    check not s.applySetWord("ts", "zero").ok

  test "number and relativenumber combine as Vim's do":
    var s = defaultEditorSettings()
    discard s.applySetWord("rnu")
    check s.lineNumbers == lnRelative
    discard s.applySetWord("nonumber")       # relativenumber still on
    check s.lineNumbers == lnRelative
    discard s.applySetWord("norelativenumber") # and number is off: none
    check s.lineNumbers == lnOff
    discard s.applySetWord("number")
    check s.lineNumbers == lnOn
    discard s.applySetWord("rnu")             # number on, then relative
    discard s.applySetWord("nornu")           # number is still on
    check s.lineNumbers == lnOn
    discard s.applySetWord("nonu")
    check s.lineNumbers == lnOff

  test "a word that is not an editor setting is left to the caller":
    var s = defaultEditorSettings()
    check not s.applySetWord("focus-highlight", "on").handled

suite "a document's indentation":
  test "detection: tabs, two spaces, four spaces, nothing to go on":
    check detectIndentation(["a", "\tb", "\t\tc"], 4, true) ==
          DetectedIndentation(insertSpaces: false, size: 4, detected: true)
    check detectIndentation(["a:", "  b", "    c", "  d"], 4, true).size == 2
    check detectIndentation(["a:", "    b", "        c"], 2, true).size == 4
    check not detectIndentation(["a", "b"], 4, true).detected

  test "a two-space file draws its tabs two wide, as Monaco does":
    let s = defaultEditorSettings()
    let ind = s.documentIndentation(["f:", "  x", "    y"])
    check ind.detected and ind.policy.tabSize == 2 and ind.indentUnit == "  "
    var off = s
    off.detectIndentation = false
    off.insertSpaces = false
    let ind2 = off.documentIndentation(["f:", "  x"])
    check ind2.policy.tabSize == 4 and ind2.indentUnit == "\t"

  test "configureDocument puts it on the editing document":
    var d = initEditingDocument("t.py", "def f():\n  return 1\n")
    defaultEditorSettings().configureDocument(d)
    check d.viewPolicy.tabSize == 2
    check d.state.indentUnit == "  "

  test "configureDocument: no detection when detectIndentation is off":
    var d = initEditingDocument("t.py", "def f():\n  return 1\n")
    var s = defaultEditorSettings()
    s.detectIndentation = false
    s.configureDocument(d)
    check d.viewPolicy.tabSize == 4
    check d.state.indentUnit == "    "

  test "configureDocument reads at most MaxLinesScanned lines":
    # The COST, not only the answer: the sample detection reads is the head
    # of the text, whatever its length, and nothing with detection off.
    var text = ""
    for i in 0 ..< MaxLinesScanned: text.add "\tx\n"
    for i in 0 ..< 2 * MaxLinesScanned: text.add "  y\n"
    let s = defaultEditorSettings()
    let sample = s.indentationSampleOf(text)
    check sample.len == MaxLinesScanned
    check sample[^1] == "\tx"
    var off = s
    off.detectIndentation = false
    check off.indentationSampleOf(text).len == 0
    check s.indentationSampleOf("a\nb").len == 2
    # And the answer: tabs in the head, spaces after it; only the head decides.
    var d = initEditingDocument("t.py", text)
    s.configureDocument(d)
    check d.state.indentUnit == "\t"

  test "a new tab size re-measures the line widths":
    var d = initEditingDocument("t.py", "\tx\n")
    var s = defaultEditorSettings()
    s.detectIndentation = false
    s.configureDocument(d)
    check d.contentCols == 5
    s.tabSize = 8
    s.configureDocument(d)
    check d.contentCols == 9

proc childNamed(m: MenuItem; label: string): int =
  ## The index of `m`'s child labelled `label`, or -1.
  result = -1
  for i, c in m.children:
    if c.label == label: return i

proc actionIndex(m: MenuItem; action: string): int =
  result = -1
  for i, c in m.children:
    if c.kind == mikAction and c.action == action: return i

suite "the menu items":
  test "they sit where §8.2 puts them":
    let root = productMenuTree("p")
    let view = root.children[root.childNamed("View")]
    let extensions = view.actionIndex("aExtensions")
    let wrap = view.actionIndex("aToggleWordWrap")
    let ws = view.actionIndex($emaToggleRenderWhitespace)
    let numbers = view.childNamed("Line Numbers")
    let indentation = view.childNamed("Indentation")
    check extensions >= 0 and wrap == extensions + 1
    check ws == wrap + 1 and numbers == ws + 1 and indentation == numbers + 1
    check view.children[ws].checkable
    check view.children[indentation].separatorAfter
    let lineNumbers = view.children[numbers]
    check lineNumbers.children.len == 3
    check lineNumbers.children[0].action == $emaLineNumbersOn
    check lineNumbers.children[1].action == $emaLineNumbersRelative
    check lineNumbers.children[2].action == $emaLineNumbersOff
    let ind = view.children[indentation]
    check ind.children[0].action == $emaToggleInsertSpaces
    check ind.children[1].action == $emaToggleDetectIndentation
    check ind.children[2].label == "Tab Width"
    let file = root.children[root.childNamed("File")]
    let prefs = file.childNamed("Preferences")
    let exit = file.actionIndex("aExit")
    check prefs >= 0 and exit == prefs + 1
    let editor = file.children[prefs].children[
      file.children[prefs].childNamed("Editor")]
    check editor.children[0].label == "Cursor Surrounding Lines"
    check editor.children[1].action == $emaToggleMatchBrackets
    check editor.children[2].action == $emaToggleOccurrencesHighlight

  test "they tick from the settings":
    var root = productMenuTree("p")
    var s = defaultEditorSettings()
    root.syncEditorMenuChecks(s)
    var ticked: seq[string]
    for (_, it) in root.actionItems():
      if it.checkable and it.checked: ticked.add it.action
    check $emaToggleRenderWhitespace in ticked    # selection != none
    check $emaLineNumbersOn in ticked
    check $emaTabWidth4 in ticked
    check $emaLineNumbersOff notin ticked

  test "each action changes the setting and names the key to persist":
    var s = defaultEditorSettings()
    let o = s.applyEditorMenuAction(emaToggleRenderWhitespace)
    check o.key == RenderWhitespaceKey and o.value == "none"
    check s.renderWhitespace == rwNone
    check s.applyEditorMenuAction(emaToggleRenderWhitespace).value == "all"
    discard s.applyEditorMenuAction(emaLineNumbersRelative)
    check s.lineNumbers == lnRelative
    discard s.applyEditorMenuAction(emaTabWidth8)
    check s.tabSize == 8
    discard s.applyEditorMenuAction(emaToggleMatchBrackets)
    check s.matchBrackets == mbNever
    check parseEditorMenuAction("aTabWidth2").ok
    check not isEditorMenuAction("aToggleWordWrap")

suite "writing one key into the configuration text":
  test "an existing key is replaced in place, its comment kept":
    let t = "theme: x\neditor:\n  wordWrap: on\n  tabSize: 4   # mine\nflow:\n  enabled: true\n"
    check withEditorKey(t, "tabSize", "2") ==
          "theme: x\neditor:\n  wordWrap: on\n  tabSize: 2   # mine\nflow:\n  enabled: true\n"
  test "a missing key joins the block; words are quoted":
    let t = "editor:\n  wordWrap: on\nflow:\n  enabled: true\n"
    check withEditorKey(t, "lineNumbers", "off") ==
          "editor:\n  wordWrap: on\n  lineNumbers: \"off\"\nflow:\n  enabled: true\n"
  test "no block: one is added at the end":
    check withEditorKey("theme: x\n", "tabSize", "8") ==
          "theme: x\n\neditor:\n  tabSize: 8\n"
  test "a block that ends in a nested sub-block: the key goes after it":
    # An existing user's file: a copy of the shipped default before these
    # keys, whose `editor:` block ends in `lowLevel:` and its child.
    let t = "editor:\n  wordWrap: \"off\"\n  statusBar:\n    visible: true\n" &
            "  lowLevel:\n    demangleNimIdentifiers: true\n\n# bindings\nbindings:\n  a: b\n"
    check withEditorKey(t, "tabSize", "8") ==
          "editor:\n  wordWrap: \"off\"\n  statusBar:\n    visible: true\n" &
          "  lowLevel:\n    demangleNimIdentifiers: true\n  tabSize: 8\n\n# bindings\nbindings:\n  a: b\n"
    check editorSettingsOfConfigText(withEditorKey(t, "tabSize", "8")).settings.tabSize == 8
  test "a nested key of the same name is neither replaced nor read":
    let t = "editor:\n  lowLevel:\n    tabSize: 3\n  wordWrap: on\n"
    check withEditorKey(t, "tabSize", "2") ==
          "editor:\n  lowLevel:\n    tabSize: 3\n  wordWrap: on\n  tabSize: 2\n"
    check editorSettingsOfConfigText(t).settings.tabSize ==
          defaultEditorSettings().tabSize
  test "a header with a trailing comment is the block, as the reader reads it":
    let t = "editor:  # mine\n  wordWrap: on\nflow:\n  enabled: true\n"
    check withEditorKey(t, "tabSize", "8") ==
          "editor:  # mine\n  wordWrap: on\n  tabSize: 8\nflow:\n  enabled: true\n"
    check editorSettingsOfConfigText(withEditorKey(t, "tabSize", "8")).settings.tabSize == 8
  test "a one-line `editor:` value is refused, and the text left as it was":
    let t = "theme: x\neditor: {wordWrap: on}\n"
    let e = editorKeyEdit(t, "tabSize", "8")
    check not e.ok
    check e.text == t
    check "editor" in e.problem and "tabSize" in e.problem
    check withEditorKey(t, "tabSize", "8") == t
    check editorKeyEdit("editor:\n  wordWrap: on\n", "tabSize", "8").ok
  test "a CRLF file stays CRLF":
    let t = "theme: x\r\neditor:\r\n  wordWrap: on\r\n"
    check withEditorKey(t, "tabSize", "2") ==
          "theme: x\r\neditor:\r\n  wordWrap: on\r\n  tabSize: 2\r\n"
    check withEditorKey(t, "wordWrap", "off") ==
          "theme: x\r\neditor:\r\n  wordWrap: \"off\"\r\n"
  test "a value on the line below its key is replaced with it":
    let t = "editor:\n  lineNumbers:\n    on\n  wordWrap: on\n"
    check withEditorKey(t, "lineNumbers", "relative") ==
          "editor:\n  lineNumbers: \"relative\"\n  wordWrap: on\n"
  test "the edit reads back as the value it wrote":
    let t = withEditorKey("editor:\n  wordWrap: on\n", "renderWhitespace", "all")
    check editorSettingsOfConfigText(t).settings.renderWhitespace == rwAll

suite "a whole :set line":
  test "several items, Vim spellings and the settings' own names":
    var s = defaultEditorSettings()
    let r = s.runEditorSetLine(":set ts=8 noet rnu")
    check r.handled and r.outcomes.len == 3
    check s.tabSize == 8 and not s.insertSpaces and s.lineNumbers == lnRelative
    let r2 = s.runEditorSetLine("set render-whitespace all")
    check r2.handled and s.renderWhitespace == rwAll
    check describe(r2.outcomes) == "editor.renderWhitespace = all"
  test "a line for another table is not handled":
    var s = defaultEditorSettings()
    check not s.runEditorSetLine(":set focus-highlight off").handled
    check not s.runEditorSetLine(":write").handled
