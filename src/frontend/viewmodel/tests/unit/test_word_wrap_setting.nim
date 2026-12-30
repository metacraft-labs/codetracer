## test_word_wrap_setting.nim — soft word wrap as one shared value
## (`viewmodels/word_wrap_setting`), and the word-boundary rows
## `editor/wrap.wrapLine` gives it.
##
## No mocks: the configuration text, the toggle state, the remembered
## document's text and the product menu are the shipped values. The native
## file round trip (a restart) is `tui/tests/test_word_wrap_preference.nim`.
##
## C and JavaScript backends.

import std/[strutils, tables, unittest]

import ../../viewmodels/word_wrap_setting
import ../../viewmodels/[product_menu, omnibar_sources]
import ../../keymap/[client_actions, cua_keymap, base_rows]
import ../../editor/wrap
import ../../editor/selection

proc texts(text: string; rows: seq[DisplayRow]): seq[string] =
  for r in rows: result.add text[r.startByte ..< r.endByte]

suite "the configuration":
  test "a file without the editor block is the default: off and ephemeral":
    let (s, problems) = wordWrapSettingOfConfigText("theme: dark\n")
    check s == DefaultWordWrapSetting
    check s.mode == wwmOff
    check s.persistence == wwpEphemeral
    check s.column == 80
    check problems.len == 0

  test "the editor block sets the mode, the column and the persistence":
    let text = "showMinimap: true\neditor:\n  wordWrap: bounded\n" &
               "  wordWrapColumn: 100   # wide\n" &
               "  wordWrapPersistence: persistent\nbuild:\n  autoReveal: true\n"
    let (s, problems) = wordWrapSettingOfConfigText(text)
    check s.mode == wwmBounded
    check s.column == 100
    check s.persistence == wwpPersistent
    check problems.len == 0

  test "YAML's booleans and quotes are the modes they spell":
    check wordWrapSettingOfConfigText("editor:\n  wordWrap: \"on\"\n").setting.mode == wwmOn
    check wordWrapSettingOfConfigText("editor:\n  wordWrap: true\n").setting.mode == wwmOn
    check wordWrapSettingOfConfigText("editor:\n  wordWrap: false\n").setting.mode == wwmOff
    check wordWrapSettingOfConfigText("editor:\n  wordWrap: wordWrapColumn\n").setting.mode == wwmColumn

  test "an entry outside the editor block is not the setting":
    let (s, _) = wordWrapSettingOfConfigText("wordWrap: on\nvcs:\n  wordWrap: on\n")
    check s.mode == wwmOff

  test "a bad value is reported by name and leaves the default":
    let (s, problems) = wordWrapSettingOfConfigText(
      "editor:\n  wordWrap: sometimes\n  wordWrapColumn: -3\n" &
      "  wordWrapPersistence: forever\n")
    check s == DefaultWordWrapSetting
    check problems.len == 3
    check "sometimes" in problems[0]
    check "-3" in problems[1]
    check "forever" in problems[2]

  test "the shipped default configuration says what the default is":
    const shipped = staticRead("../../../../config/default_config.yaml")
    let (s, problems) = wordWrapSettingOfConfigText(shipped)
    check problems.len == 0
    check s == DefaultWordWrapSetting

suite "the toggle":
  test "a file nobody toggled follows the configuration":
    let st = initWordWrapState(WordWrapSetting(mode: wwmOn, column: 80))
    check st.wrapsFor("a.nim")
    check st.modeFor("a.nim") == wwmOn

  test "a toggle flips the active file only":
    var st = initWordWrapState()
    check st.toggle("a.nim") == wwmOn
    check st.wrapsFor("a.nim")
    check not st.wrapsFor("b.nim")
    check st.toggle("a.nim") == wwmOff
    check not st.wrapsFor("a.nim")
    # Back at the configuration: forgotten, so a changed default reaches it.
    check st.toggled.len == 0

  test "a configured wrapping mode is what a toggle turns back on":
    var st = initWordWrapState(WordWrapSetting(mode: wwmBounded, column: 60))
    check st.toggle("a.nim") == wwmOff
    check st.toggled["a.nim"] == wwmOff
    check st.toggle("a.nim") == wwmBounded
    check "a.nim" notin st.toggled

  test "every change bumps the revision":
    var st = initWordWrapState()
    let r0 = st.revision
    discard st.toggle("a")
    check st.revision == r0 + 1
    st.setSetting(WordWrapSetting(mode: wwmOn, column: 80))
    check st.revision == r0 + 2
    # The toggle now equals the default and is dropped.
    check st.toggled.len == 0

suite "the remembered document":
  test "encode and decode are inverse, sorted by path":
    var st = initWordWrapState()
    discard st.toggle("/src/z.nim")
    discard st.toggle("/src/a b.nim")
    let text = encodeWordWrapState(st)
    check text == "on\t/src/a b.nim\non\t/src/z.nim\n"
    let d = decodeWordWrapState(text)
    check d.ok
    check d.toggled == st.toggled

  test "a line that is not <mode><TAB><path> refuses the document by name":
    let d = decodeWordWrapState("on\t/a\nmaybe\t/b\n")
    check not d.ok
    check "line 2" in d.message
    check d.toggled.len == 0
    check not decodeWordWrapState("on /a\n").ok

  test "restore lays the remembered toggles over the configuration":
    var st = initWordWrapState(WordWrapSetting(mode: wwmOn, column: 80))
    var t = initTable[string, WordWrapMode]()
    t["/a"] = wwmOff
    t["/b"] = wwmOn       # the default already: not kept
    st.restore(t)
    check not st.wrapsFor("/a")
    check st.wrapsFor("/b")
    check "/b" notin st.toggled

  test "only a persistent session remembers":
    check not initWordWrapState().remembers
    check initWordWrapState(WordWrapSetting(mode: wwmOff, column: 80,
                                            persistence: wwpPersistent)).remembers

suite "the columns a row holds":
  test "each mode at a 120-column view and a column of 80":
    check wrapColumnsFor(wwmOff, 120, 80) == 0
    check wrapColumnsFor(wwmOn, 120, 80) == 120
    check wrapColumnsFor(wwmColumn, 120, 80) == 80
    check wrapColumnsFor(wwmColumn, 40, 80) == 80
    check wrapColumnsFor(wwmBounded, 120, 80) == 80
    check wrapColumnsFor(wwmBounded, 40, 80) == 40

suite "the rows of a line, at word boundaries":
  const policy = ColumnPolicy(tabSize: 1, ambiguous: awNarrow)

  test "a line is broken after the last blank that fits":
    let line = "the quick brown fox jumps"
    let rows = wrapRowsOf(line, 10, policy)
    check texts(line, rows) == @["the quick ", "brown fox ", "jumps"]
    check rows[1].startColumn == 10
    check rows[2].startColumn == 20

  test "a word longer than the row is cut at its last fitting cluster":
    let line = "abcdefghijklmnop qr"
    check texts(line, wrapRowsOf(line, 6, policy)) ==
      @["abcdef", "ghijkl", "mnop ", "qr"]

  test "the greedy cluster wrap is unchanged without breakAtWords":
    let line = "the quick brown fox jumps"
    let rows = wrapLine(lineMetrics(line, policy), 0, 10)
    check texts(line, rows) == @["the quick ", "brown fox ", "jumps"]
    let rows2 = wrapLine(lineMetrics("ab cdefgh", policy), 0, 4)
    check texts("ab cdefgh", rows2) == @["ab c", "defg", "h"]
    let rows3 = wrapLine(lineMetrics("ab cdefgh", policy), 0, 4,
                         breakAtWords = true)
    check texts("ab cdefgh", rows3) == @["ab ", "cdef", "gh"]

  test "the rows partition the line and their widths add up":
    let line = "  let total = alpha + beta * gamma - delta / epsilon"
    for w in [1, 3, 7, 12, 30, 200]:
      let rows = wrapRowsOf(line, w, policy)
      check rows[0].startByte == 0
      check rows[^1].endByte == line.len
      var cells = 0
      for i, r in rows:
        if i > 0: check r.startByte == rows[i - 1].endByte
        cells += r.width
      check cells == line.len

  test "no wrap is one row":
    check wrapRowsOf("x".repeat(500), 0, policy).len == 1

  test "a position belongs to the row it starts":
    let line = "the quick brown fox jumps"
    let rows = wrapRowsOf(line, 10, policy)
    check rowOfByte(rows, 0) == 0
    check rowOfByte(rows, 9) == 0
    check rowOfByte(rows, 10) == 1
    check rowOfByte(rows, line.len) == 2

suite "the controls every front end shows":
  test "View > Word Wrap is a toggle item that runs the toggle":
    var root = productMenuTree("prog")
    var found = false
    for (_, it) in root.actionItems():
      if it.action == ToggleWordWrapAction:
        found = true
        check it.label == WordWrapMenuLabel
        check it.checkable
        check not it.checked
    check found
    root.setChecked(ToggleWordWrapAction, true)
    let vm = newMenuVM(root)
    check vm.isChecked(ToggleWordWrapAction)
    vm.setChecked(ToggleWordWrapAction, false)
    check not vm.isChecked(ToggleWordWrapAction)

  test "the menu's action is the toggle operation":
    check operationOfClientAction(ToggleWordWrapAction) == ToggleWordWrapOperation
    check clientActionOf(ToggleWordWrapOperation) == ToggleWordWrapAction

  test "the palette carries View: Toggle Word Wrap":
    var found = false
    for e in wordWrapCommands():
      if e.label == ToggleWordWrapLabel:
        found = true
        check parseOperationCommand(e.target) == (true, ToggleWordWrapOperation)
    check found

  test "Alt+Z is the CUA chord, in the editor":
    var bound = false
    for row in CuaRows:
      if row.operation == ToggleWordWrapOperation:
        bound = true
        check row.chords == "Alt+Z"
    check bound
