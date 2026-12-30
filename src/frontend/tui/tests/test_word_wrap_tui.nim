## test_word_wrap_tui.nim — soft word wrap in the terminal
## (codetracer-pm GUI/Editor-Word-Wrap.md §4): both editor panes draw a long
## line on the rows `word_wrap_setting.wrapRowsOf` breaks it into, with the
## number on the first row only, the caret and the selection on the rows
## that hold them and a press on a continuation row landing in its text; the
## toggle reaches the shown file from the menu, the palette and `Alt+Z`;
## the default is the configuration file's; a persistent session remembers
## a toggle across a restart and an ephemeral one forgets it.
##
## No mocks: the shipped panes, the shipped runtime over its real
## ViewModels and router, the shipped host loader (`word_wrap_host`) over a
## real configuration file and a real state directory of this test's own.
## A "restart" is what one is to the runtime: a second runtime, loaded by
## the same host call over the same state root.

import std/[os, strutils, tempfiles, unittest]

import codetracer_embed

import ../app/runtime
import ../app/tui_app
import ../app/edit_binding
import ../app/theme/capabilities
import ../app/views/[edit_pane, source_pane, styled_row, wrap_rows]
import ../host/word_wrap_host
import ../../viewmodel/host/native_state

const
  Cols = 120
  Rows = 40
  FileA = "src/long.py"
  LongLine = "s = \"alpha bravo charlie delta echo foxtrot golf hotel india " &
             "juliet kilo lima mike november oscar papa quebec romeo sierra tango\""
  TextA = "x = 1\n" & LongLine & "\ny = 2\n"

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

# ---------------------------------------------------------------------------
# The panes, as values
# ---------------------------------------------------------------------------

proc editModel(mode = wwmColumn; column = 40): EditPaneModel =
  result = initEditPaneModel(path = FileA, lines = TextA.splitLines()[0 .. 2],
                             viewportTop = 1, caretLine = 2, caretColumn = 0)
  result.wrapMode = mode
  result.wrapColumn = column
  result.wrapPolicy = DefaultColumnPolicy

proc rowsText(rows: seq[StyledRow]): seq[string] =
  for r in rows: result.add rowText(r)

proc gridText(g: StyledGrid; area: CellArea): seq[string] =
  for r in area.row ..< area.row + area.height:
    result.add rowText(g.rowSpansIn(r, area.col, area.width))

suite "the Edit pane wraps a long line":
  let area = CellArea(col: 0, row: 0, width: 70, height: 10)

  test "four rows of at most 40 columns, the number on the first only":
    var g = newStyledGrid(area.width, area.height)
    let m = editModel()
    let screen = paintEditPane(g, area, m)
    let text = gridText(g, area)
    checkpoint(text.join("\n"))
    let gw = screen.gutterWidth
    # Rows 1 .. 6: line 1, line 2 on four rows, line 3.
    check text[1][0 ..< gw].contains("1")
    check text[2][0 ..< gw].contains("2")
    for r in 3 .. 5:
      check text[r][0 ..< gw].strip.len == 0
    check text[6][0 ..< gw].contains("3")
    check text[2][gw .. ^1].strip == "s = \"alpha bravo charlie delta echo"
    check text[3][gw .. ^1].strip == "foxtrot golf hotel india juliet kilo"
    check text[5][gw .. ^1].strip == "romeo sierra tango\""
    check screen.barRow == -1
    check screen.renderedLines == 3

  test "unwrapped, every row is a line and the line is cut at the edge":
    var g = newStyledGrid(area.width, area.height)
    let screen = paintEditPane(g, area, editModel(wwmOff))
    let text = gridText(g, area)
    check text[3][0 ..< screen.gutterWidth].contains("3")
    check screen.renderedLines == 3

  test "the caret is drawn on the row that holds it":
    var m = editModel()
    # Column 45 of line 2 is on its second row (the row starts at 37).
    m.caretViewColumn = 45
    var g = newStyledGrid(area.width, area.height)
    let screen = paintEditPane(g, area, m)
    let plan = m.editRowPlan(area)
    let second = plan[2]
    check second.line == 2 and second.k == 1
    check screen.caretRow == 3
    check screen.caretCol == area.col + screen.gutterWidth + 45 - second.viewStart

  test "a selection across a break is drawn on both rows":
    var m = editModel()
    let plan = m.editRowPlan(area)
    let breakAt = plan[2].viewStart       # line 2's second row
    m.selected = @[(line: 2, fromColumn: breakAt - 2, toColumn: breakAt + 3)]
    var g = newStyledGrid(area.width, area.height)
    let screen = paintEditPane(g, area, m)
    let codeCol = area.col + screen.gutterWidth
    proc selectedAt(row, col: int): bool =
      g.styleAt(row, col).surface == srSurfaceSelection
    # The end of line 2's first row, and the start of its second.
    check selectedAt(2, codeCol + breakAt - 3)
    # [breakAt - 2, breakAt + 3) in 1-based cells: the first row's last
    # three cells' last two and the second row's first two.
    check selectedAt(2, codeCol + breakAt - 2)
    check selectedAt(3, codeCol + 0)
    check selectedAt(3, codeCol + 1)
    check not selectedAt(3, codeCol + 2)
    check not selectedAt(4, codeCol + 0)

  test "a press on a continuation row lands in that row's text":
    let m = editModel()
    let plan = m.editRowPlan(area)
    let gw = paneGutterWidth(m)
    let hit = m.editPaneHitAt(area, 3, area.col + gw + 2)
    check hit.line == 2
    check hit.column == plan[2].viewStart + 3
    # On the continuation row's gutter: still line 2.
    check m.editPaneHitAt(area, 4, area.col + 1).line == 2
    # Past a continued row's text: its last character, not the next row's.
    let far = m.editPaneHitAt(area, 2, area.col + area.width - 1)
    check far.line == 2
    check far.column == plan[1].viewEnd

  test "the caret's row stays on screen in a short pane":
    var m = editModel()
    m.caretLine = 2
    m.caretViewColumn = LongLine.len - 1     # the last row of line 2
    let small = CellArea(col: 0, row: 0, width: 70, height: 4)   # 3 body rows
    let plan = m.editRowPlan(small)
    check plan.len == 3
    check plan.rowIndexOf(2, m.caretViewColumn) == 2
    # A line taller than the pane: the plan starts inside it, with the
    # caret's row last (line 1 and line 2's first row scrolled off).
    check plan[0].line == 2 and plan[0].k == 1
    check plan[2].isLast

  test "a caret scrolled away by the wheel leaves the window where it is":
    var m = editModel()
    m.lines = @[]
    for i in 1 .. 60: m.lines.add (if i == 2: LongLine else: "line " & $i)
    m.caretLine = 50
    m.caretViewColumn = 0
    let plan = m.editRowPlan(area)
    check plan[0].line == 1

suite "the Debug-mode source pane wraps a long line":
  proc sourceModel(): SourcePaneModel =
    result = initSourcePaneModel(path = "/rec/long.py",
                                 heldLines = TextA.splitLines()[0 .. 2],
                                 totalLineCount = 3, executionLine = 2)
    result.wrapMode = wwmColumn
    result.wrapColumn = 40

  test "the rows, the number and the execution band":
    let m = sourceModel()
    let text = sourcePaneText(m, 70, 10)
    checkpoint(text.join("\n"))
    let gw = m.paneGutterWidth()
    check text[1][0 ..< gw].contains("1")
    check text[2][0 ..< gw].contains("2")
    check text[3][0 ..< gw].strip.len == 0
    check text[3][gw .. ^1].strip == "foxtrot golf hotel india juliet kilo"
    check text[6][0 ..< gw].contains("3")

  test "a press on a continuation row lands in that row's text":
    let m = sourceModel()
    let area = CellArea(col: 0, row: 0, width: 70, height: 10)
    let plan = m.sourceRowPlan(area)
    let gw = m.sourcePaneLayout(area).gutterWidth
    let t = m.sourceClickTargetAt(area, 4, area.col + gw + 1)
    check t.line == 2
    check t.column == plan[3].viewStart + 2

  test "the caret is drawn reversed on its own row":
    var m = sourceModel()
    m.caretLine = 2
    m.caretColumn = 50       # 1-based: on line 2's second row
    let area = CellArea(col: 0, row: 0, width: 70, height: 10)
    var g = newStyledGrid(70, 10)
    discard paintSourcePane(g, area, m)
    let plan = m.sourceRowPlan(area)
    let gw = m.sourcePaneLayout(area).gutterWidth
    let k = plan.rowIndexOf(2, 49)
    check k == 2
    check g.styleAt(area.row + 1 + k, gw + 49 - plan[k].viewStart).reverse
    check not g.styleAt(area.row + 2, gw + 49).reverse

# ---------------------------------------------------------------------------
# The runtime: the toggle, the default, the restart
# ---------------------------------------------------------------------------

proc editingRuntime(): TuiRuntime =
  let app = newTuiApp()
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  discard app.editSession.openFile(FileA, TextA)
  result = newTuiRuntime(app, caps(), Cols, Rows)
  # As the shipped binary starts (`tui/main.nim`): the arrangement is the
  # binding's, so the runtime knows where the editor is painted.
  discard result.enableLayoutBinding()
  discard result.focus.focusPaneKind(paneEditor)

proc writeConfig(dir, body: string): string =
  result = dir / ".config.yaml"
  writeFile(result, body)

proc screenRows(rt: TuiRuntime): seq[string] = rt.shellScreenOf().rows

proc rowsOfLine2(rt: TuiRuntime): int =
  ## How many screen rows the long line takes: the rows from the one that
  ## starts with its text to the one before line 3's.
  let rows = rt.screenRows()
  var first, third = -1
  for i, r in rows:
    if first < 0 and r.contains("s = \"alpha"): first = i
    if first >= 0 and third < 0 and r.contains("y = 2"): third = i
  if first < 0 or third < 0: -1 else: third - first

proc withState(body: proc(dir: string)) =
  let dir = createTempDir("ct-word-wrap-tui-", "")
  let before = getEnv(NativeStateDirEnvVar)
  putEnv(NativeStateDirEnvVar, dir / "state")
  try:
    body(dir)
  finally:
    if before.len > 0: putEnv(NativeStateDirEnvVar, before)
    else: delEnv(NativeStateDirEnvVar)
    removeDir(dir)

suite "the toggle reaches the shown file":
  test "from the menu, with the checkmark following":
    let rt = editingRuntime()
    check rt.rowsOfLine2() == 1
    rt.refreshMenuAvailability()
    check not rt.app.menu.isChecked(ToggleWordWrapAction)
    var outcome = RuntimeOutcome(action: kaNone)
    rt.runMenuAction(ToggleWordWrapAction, outcome)
    check rt.wordWrap.wrapsFor(rt.wrapKey(FileA))
    check rt.app.menu.isChecked(ToggleWordWrapAction)
    check rt.rowsOfLine2() > 1
    rt.runMenuAction(ToggleWordWrapAction, outcome)
    check not rt.wordWrap.wrapsFor(rt.wrapKey(FileA))
    check not rt.app.menu.isChecked(ToggleWordWrapAction)
    check rt.rowsOfLine2() == 1

  test "the menu draws the checkmark before Word Wrap":
    let rt = editingRuntime()
    discard rt.runNamedOperation(ToggleWordWrapOperation, "", 0)
    discard rt.runNamedOperation("menu.open", "", 0)
    let view = rt.app.menu.folderIndexOf("View")
    check view >= 0
    rt.app.menu.openFolder(view)
    let text = rt.screenRows().join("\n")
    checkpoint(text)
    check text.contains("✓ Word Wrap")

  test "from the palette's View: Toggle Word Wrap":
    let rt = editingRuntime()
    var found = ""
    for e in wordWrapCommands():
      if e.label == ToggleWordWrapLabel: found = e.target
    check found.len > 0
    var outcome = RuntimeOutcome(action: kaNone)
    rt.runMenuAction(found, outcome)
    check rt.wordWrap.wrapsFor(rt.wrapKey(FileA))
    check rt.rowsOfLine2() > 1

  test "from Alt+Z, through the router":
    let rt = editingRuntime()
    discard rt.handleToken("\x1bz", 0)
    check rt.wordWrap.wrapsFor(rt.wrapKey(FileA))
    check rt.rowsOfLine2() > 1
    check rt.app.editSession.activeBuffer().text == TextA
    discard rt.handleToken("\x1bz", 1)
    check not rt.wordWrap.wrapsFor(rt.wrapKey(FileA))

  test "the document's display motions take the pane's rows":
    let rt = editingRuntime()
    discard rt.handleToken("\x1bz", 0)
    # The first frame learns where the pane is painted; the next one hands
    # its width to the document.
    discard rt.shellScreenOf()
    discard rt.shellScreenOf()
    let buf = rt.app.editSession.activeBuffer()
    checkpoint("area " & $rt.paintedAreaOf(paneEditor) & " mode " &
               $rt.wordWrap.modeFor(rt.wrapKey(buf.path)) & " product " &
               $rt.app.modes.product)
    check buf.doc.settings.wrapColumn > 0
    check buf.doc.settings.breakAtWords
    discard rt.handleToken("\x1bz", 1)
    discard rt.shellScreenOf()
    discard rt.shellScreenOf()
    check buf.doc.settings.wrapColumn == 0

suite "paging over a wrapping file":
  test "PageDown moves by the pane's rows, and the caret stays on screen":
    # Sixty long lines, each numbered so the screen shows which one the
    # caret is on. PageDown pages by DISPLAY rows once the file wraps
    # (`editing_core.pagedViewportTop` over the document's wrap settings),
    # so a page covers fewer lines than the pane has rows, and the window
    # the pane draws keeps the caret's row in it.
    let app = newTuiApp()
    app.modes = initModeRegister(pmEdit)
    app.editSession = newEditSession()
    var text = ""
    for i in 1 .. 60:
      text.add "line" & $i & " = \"" & LongLine[5 .. ^2] & "\"\n"
    discard app.editSession.openFile(FileA, text)
    let rt = newTuiRuntime(app, caps(), Cols, Rows)
    discard rt.enableLayoutBinding()
    discard rt.focus.focusPaneKind(paneEditor)
    let buf = rt.app.editSession.activeBuffer()
    # Unwrapped first: one page is about a pane of lines.
    discard rt.shellScreenOf()
    discard rt.shellScreenOf()
    discard rt.handleToken("\x1b[6~", 0)
    let unwrappedPage = buf.caretLine - 1
    check unwrappedPage > 1
    discard rt.handleToken("\x1b[5~", 1)
    check buf.caretLine == 1
    discard rt.handleToken("\x1bz", 2)
    discard rt.shellScreenOf()
    discard rt.shellScreenOf()
    check buf.doc.settings.wrapColumn > 0
    var t = 3'i64
    var last = buf.caretLine
    # Three pages stay inside the sixty numbered lines (line 61 is the
    # file's trailing empty line).
    for page in 1 .. 3:
      discard rt.handleToken("\x1b[6~", t)
      inc t
      let screen = rt.screenRows().join("\n")
      checkpoint("page " & $page & " caret " & $buf.caretLine & "\n" & screen)
      check buf.caretLine > last
      # A wrapped page covers fewer lines than an unwrapped one.
      check buf.caretLine - last < unwrappedPage
      check screen.contains("line" & $buf.caretLine & " = ")
      last = buf.caretLine
    discard rt.handleToken("\x1b[5~", t)
    check buf.caretLine < last
    check rt.screenRows().join("\n").contains("line" & $buf.caretLine & " = ")

suite "the default is the configuration's, and a restart":
  test "editor.wordWrap from the configuration file wraps at the column":
    withState(proc(dir: string) =
      let rt = editingRuntime()
      rt.wireWordWrap(writeConfig(dir,
        "editor:\n  wordWrap: wordWrapColumn\n  wordWrapColumn: 40\n"))
      check rt.wordWrap.wrapsFor(rt.wrapKey(FileA))
      check rt.rowsOfLine2() == 4)

  test "ephemeral (the default): a toggle is forgotten at a restart":
    withState(proc(dir: string) =
      let config = writeConfig(dir, "editor:\n  wordWrap: \"off\"\n")
      let first = editingRuntime()
      first.wireWordWrap(config)
      discard first.runNamedOperation(ToggleWordWrapOperation, "", 0)
      check first.wordWrap.wrapsFor(first.wrapKey(FileA))
      check not fileExists(dir / "state" / WordWrapStateFileName)
      let second = editingRuntime()
      second.wireWordWrap(config)
      check not second.wordWrap.wrapsFor(second.wrapKey(FileA))
      check second.rowsOfLine2() == 1)

  test "persistent: a toggle survives a restart, and so does toggling back":
    withState(proc(dir: string) =
      let config = writeConfig(dir,
        "editor:\n  wordWrap: \"off\"\n  wordWrapPersistence: persistent\n")
      let first = editingRuntime()
      first.wireWordWrap(config)
      discard first.runNamedOperation(ToggleWordWrapOperation, "", 0)
      # Kept under the file's absolute path (`runtime.wrapKey`), the name the
      # desktop and GPUI keep it under too.
      check first.wrapKey(FileA).isAbsolute
      check readFile(dir / "state" / WordWrapStateFileName) ==
        "on\t" & first.wrapKey(FileA) & "\n"
      let second = editingRuntime()
      second.wireWordWrap(config)
      check second.wordWrap.wrapsFor(second.wrapKey(FileA))
      check second.rowsOfLine2() > 1
      discard second.runNamedOperation(ToggleWordWrapOperation, "", 0)
      let third = editingRuntime()
      third.wireWordWrap(config)
      check not third.wordWrap.wrapsFor(third.wrapKey(FileA))
      check third.rowsOfLine2() == 1)
