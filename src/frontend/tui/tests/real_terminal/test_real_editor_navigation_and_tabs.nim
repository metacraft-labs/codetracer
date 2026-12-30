## test_real_editor_navigation_and_tabs.nim — Tier 2: the Edit-mode editor's
## navigation keys and the focused pane's tab strip, on the SHIPPED BINARY in
## a real pty.
##
## The defects, as a user met them (`codetracer-tui --edit <folder>` in
## tmux): PageUp / PageDown paged by a height that was not the pane's and
## left the page behind, so the caret ran to the pane's edge instead of
## keeping its place while the page scrolled; `Up` / `Down` did nothing at the
## document's first and last line; a plain move with a selection did not
## collapse it the way the desktop editor does; `Ctrl+Left` / `Ctrl+Right`
## stopped at every run of spaces; and the focused pane's tab strip was the
## unfocused strips' colours inverted — its selected tab darker than its
## other tabs where every other strip's is lighter. Since 2026-11-30 (the
## user: "not modifying the background of the tab strip when a panel is
## selected, but rather only the background of the active tab") the focused
## strip is an unfocused strip's colours but for its active tab, a tint of
## the unfocused active tab.
##
## Only a real terminal can say what the user sees: the binary reads the
## bytes an xterm (and tmux) sends — `CSI 6~`, `CSI 5;2~` for Shift+PageUp,
## `CSI 1;5C` for Ctrl+Right, … — through its own key framer, and libvterm
## (via TermAssert) decodes where the cursor rests, which lines the page shows
## and the colour of every cell. The in-process cases are
## `test_editor_navigation_keys.nim` and `test_tab_strip_tints.nim`.
##
## ## The barrier is the screen, then the cursor
##
## As in `test_real_editor_caret_and_toolbar.nim`: Edit mode leaves the
## terminal's cursor on the caret, so each step waits for the screen and the
## cursor to say what it asserts, with a deadline, and fails naming what it
## saw.
##
## ## It does not skip
##
## A missing `build/bin/codetracer-tui` fails by name.
##
## ## No mocks
##
## A compiled binary, a real pty, a real terminal state machine, a real
## directory on disk.

import std/[monotimes, os, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import term_assert
import nim_libvterm

import ./lifecycle_support
import ../../app/theme/colour_math
import ../../app/theme/roles
import ../../../styles/contrast_floors

const ExpectedAssertions = 39

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 140
  Rows = 40
  TimeoutMs = 20000
  LineCount = 200
  QuitByte = "\x11"
  Esc = "\e"
  F6 = "\x1b[17~"
  Up = "\e[A"
  Down = "\e[B"
  Right = "\e[C"
  Home = "\e[H"
  PageUp = "\e[5~"
  PageDown = "\e[6~"
  ShiftEnd = "\e[1;2F"
  ShiftPageUp = "\e[5;2~"
  ShiftPageDown = "\e[6;2~"
  CtrlHome = "\e[1;5H"
  CtrlEnd = "\e[1;5F"
  CtrlLeft = "\e[1;5D"
  CtrlRight = "\e[1;5C"
  CtrlShiftRight = "\e[1;6C"
  FileName = "long.txt"

proc lineText(i: int): string =
  "line " & $i & ": the quick brown fox jumps over"

proc projectDir(): string =
  ## A REAL folder with one long file in it, which nothing recognises as a
  ## project, so the editor opens it and the toolbar stays empty.
  result = lifecycle_support.repoRoot() / "test-logs" / "editor-navigation"
  removeDir(result)
  createDir(result)
  var text = ""
  for i in 1 .. LineCount:
    text.add lineText(i)
    if i < LineCount: text.add "\n"
  writeFile(result / FileName, text)

proc spawnEditor(dir: string): TuiTestSession =
  let state = lifecycle_support.repoRoot() / "test-logs" / "editor-navigation-state"
  createDir(state)
  newTuiTest(tuiBinary(), @["--theme=dark", "--edit", dir])
    .width(Cols).height(Rows)
    .transcript()
    .envRemove("TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE", "TMUX")
    .envSet("TERM", "xterm-256color")
    .envSet("COLORTERM", "truecolor")
    .envSet("LANG", "en_US.UTF-8")
    .envSet("XDG_STATE_HOME", state / "state")
    .envSet("XDG_DATA_HOME", state / "data")
    .envSet("XDG_CONFIG_HOME", state / "config")
    .envSet("CODETRACER_HOME", state / "home")
    .spawn()

proc waitFor(sess: var TuiTestSession; what: string;
             cond: proc(sess: var TuiTestSession): bool;
             timeoutMs = TimeoutMs) =
  ## Drain until `cond` holds of the terminal, and raise naming the screen,
  ## the cursor and `what` was awaited when it never does.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    discard sess.drainOutput(40)
    if cond(sess):
      return
    if not sess.isAlive:
      raise newException(AssertionFailedError,
        "the binary exited while waiting for " & what & "; screen:\n" &
        sess.screenContents())
  raise newException(AssertionFailedError,
    what & " never held within " & $timeoutMs & " ms; cursor " &
    $sess.cursorPosition() & "; screen:\n" & sess.screenContents())

proc rowText(sess: var TuiTestSession; row: int): string =
  let rows = sess.screenContents().splitLines()
  if row < rows.len: rows[row] else: ""

proc lineAt(sess: var TuiTestSession; row: int): int =
  ## The document line a screen row shows, 0 for none.
  let t = sess.rowText(row)
  let at = t.find("line ")
  if at < 0: return 0
  var n = 0
  var i = at + 5
  while i < t.len and t[i] in Digits:
    n = n * 10 + (ord(t[i]) - ord('0'))
    inc i
  if i < t.len and t[i] == ':': n else: 0

proc cellOf(sess: var TuiTestSession; needle: string): (int, int) =
  let rows = sess.screenContents().splitLines()
  for r, line in rows:
    let at = line.find(needle)
    if at >= 0:
      return (r, line[0 ..< at].runeLen)
  (-1, -1)

proc bgHex(c: Cell): string =
  if c.bg.kind == ckRgb: hexOf((c.bg.r.int, c.bg.g.int, c.bg.b.int)) else: ""

proc quit(sess: var TuiTestSession) =
  sess.send(QuitByte)
  discard sess.waitExit(initDuration(seconds = 10))

type Page = object
  top, col0, rows: int
    ## The screen row of the editor's first text row, the screen column of a
    ## line's first character, and how many text rows the pane shows.

proc settle(sess: var TuiTestSession): Page =
  ## Open the editor and read its geometry off the screen.
  sess.waitFor("the long file in the editor",
               proc(s: var TuiTestSession): bool =
                 s.screenContents().contains(lineText(1)))
  let (row, col) = sess.cellOf(lineText(1))
  result = Page(top: row, col0: col)
  var r = row
  while r < Rows and sess.lineAt(r) == r - row + 1:
    inc r
  result.rows = r - row
  let p = result
  sess.waitFor("the cursor on the first character",
               proc(s: var TuiTestSession): bool =
                 s.cursorPosition() == (p.top, p.col0))

proc expect(sess: var TuiTestSession; p: Page; what: string;
            firstLine, row, col: int) =
  ## Wait until the pane's first row shows `firstLine` and the cursor rests
  ## at text row `row`, column `col` of the pane.
  sess.waitFor(what & ": line " & $firstLine & " on top, the cursor at " &
               $(row, col),
               proc(s: var TuiTestSession): bool =
                 s.lineAt(p.top) == firstLine and
                 s.cursorPosition() == (p.top + row, p.col0 + col))

let selectionHex = tokenHex(RoleSpecs[srSurfaceSelection].bg, dmDark)

proc selectedAt(sess: var TuiTestSession; p: Page; row, col: int): bool =
  sess.cellAt(p.top + row, p.col0 + col).bgHex == selectionHex

proc anySelected(sess: var TuiTestSession; p: Page): bool =
  for r in 0 ..< p.rows:
    for c in 0 ..< lineText(LineCount).len:
      if sess.selectedAt(p, r, c): return true

# ---------------------------------------------------------------------------

suite "the Edit-mode editor's navigation keys, on a real terminal":

  test "the binary this lane tests exists":
    checkpoint("binary: " & tuiBinary())
    ck fileExists(tuiBinary())

  test "PageDown and PageUp scroll a pane's height and keep the caret's row and column":
    var sess = spawnEditor(projectDir())
    try:
      let p = sess.settle()
      checkpoint("editor text from row " & $p.top & ", col " & $p.col0 &
                 ", " & $p.rows & " rows")
      ck p.rows > 20
      sess.send(Down & Right & Right)
      sess.expect(p, "Down Right Right", 1, 1, 2)
      sess.send(PageDown)
      sess.expect(p, "PageDown", 1 + p.rows, 1, 2)
      ck sess.lineAt(p.top + 1) == 2 + p.rows
      sess.send(PageDown)
      sess.expect(p, "PageDown again", 1 + 2 * p.rows, 1, 2)
      sess.send(PageUp)
      sess.expect(p, "PageUp", 1 + p.rows, 1, 2)
      ck not sess.anySelected(p)
      # Near the end the page stops; the caret goes on to the last line's end.
      sess.send(CtrlEnd)
      let last = LineCount - p.rows + 1
      sess.expect(p, "Ctrl+End", last, p.rows - 1, lineText(LineCount).len)
      sess.send(Home & Up & Up)
      sess.expect(p, "Home Up Up", last, p.rows - 3, 0)
      sess.send(PageDown)
      sess.expect(p, "PageDown at the end", last, p.rows - 1,
                  lineText(LineCount).len)
    finally:
      sess.quit()
      sess.close()

  test "Shift+PageDown / Shift+PageUp grow and shrink the selection; Esc collapses it":
    var sess = spawnEditor(projectDir())
    try:
      let p = sess.settle()
      sess.send(Right & Right)
      sess.expect(p, "Right Right", 1, 0, 2)
      sess.send(ShiftPageDown)
      sess.expect(p, "Shift+PageDown", 1 + p.rows, 0, 2)
      # The head's line is selected up to the caret, and no further.
      sess.waitFor("the selection painted",
                   proc(s: var TuiTestSession): bool = s.selectedAt(p, 0, 0))
      ck sess.selectedAt(p, 0, 0)
      ck sess.selectedAt(p, 0, 1)
      ck not sess.selectedAt(p, 0, 2)
      sess.send(ShiftPageUp)
      sess.expect(p, "Shift+PageUp back to the anchor", 1, 0, 2)
      sess.waitFor("the selection gone at its anchor",
                   proc(s: var TuiTestSession): bool = not s.anySelected(p))
      ck not sess.anySelected(p)
      # Past the top: to the first line's start, the anchor kept.
      sess.send(ShiftPageUp)
      sess.expect(p, "Shift+PageUp past the top", 1, 0, 0)
      sess.waitFor("the start of the line selected",
                   proc(s: var TuiTestSession): bool = s.selectedAt(p, 0, 1))
      ck sess.selectedAt(p, 0, 0)
      ck sess.selectedAt(p, 0, 1)
      ck not sess.selectedAt(p, 0, 2)
      sess.send(Esc)
      sess.waitFor("Esc collapses the selection",
                   proc(s: var TuiTestSession): bool = not s.anySelected(p))
      ck not sess.anySelected(p)
      ck sess.cursorPosition() == (p.top, p.col0)
    finally:
      sess.quit()
      sess.close()

  test "the document's edges, Shift+End, and a plain move collapsing a selection":
    var sess = spawnEditor(projectDir())
    try:
      let p = sess.settle()
      sess.send(Right & Right & Right)
      sess.expect(p, "Right x3", 1, 0, 3)
      sess.send(Up)
      sess.expect(p, "Up on the first line", 1, 0, 0)
      sess.send(Down)
      sess.expect(p, "Down keeps the column the caret left", 1, 1, 3)
      sess.send(ShiftEnd)
      sess.expect(p, "Shift+End", 1, 1, lineText(2).len)
      sess.waitFor("the rest of the line selected",
                   proc(s: var TuiTestSession): bool = s.selectedAt(p, 1, 3))
      ck sess.selectedAt(p, 1, 3)
      ck sess.selectedAt(p, 1, lineText(2).len - 1)
      ck not sess.selectedAt(p, 1, 2)
      # A plain Left collapses to the selection's start, without moving on.
      sess.send("\e[D")
      sess.expect(p, "Left collapses to the start", 1, 1, 3)
      sess.waitFor("no selection",
                   proc(s: var TuiTestSession): bool = not s.anySelected(p))
      ck not sess.anySelected(p)
      sess.send(CtrlEnd & Home & Right & Right)
      let last = LineCount - p.rows + 1
      sess.expect(p, "Ctrl+End Home Right Right", last, p.rows - 1, 2)
      sess.send(Down)
      sess.expect(p, "Down on the last line", last, p.rows - 1,
                  lineText(LineCount).len)
      sess.send(CtrlHome)
      sess.expect(p, "Ctrl+Home", 1, 0, 0)
      ck sess.cursorPosition() == (p.top, p.col0)
    finally:
      sess.quit()
      sess.close()

  test "Ctrl+Right / Ctrl+Left move by words; Ctrl+Shift+Right selects one":
    var sess = spawnEditor(projectDir())
    try:
      let p = sess.settle()
      # "line 1: the quick brown fox jumps over"
      for want in [4, 6, 7, 11]:
        sess.send(CtrlRight)
        sess.expect(p, "Ctrl+Right", 1, 0, want)
        ck sess.cursorPosition() == (p.top, p.col0 + want)
      for want in [8, 5, 0]:
        sess.send(CtrlLeft)
        sess.expect(p, "Ctrl+Left", 1, 0, want)
        ck sess.cursorPosition() == (p.top, p.col0 + want)
      sess.send(CtrlShiftRight)
      sess.expect(p, "Ctrl+Shift+Right", 1, 0, 4)
      sess.waitFor("the word selected",
                   proc(s: var TuiTestSession): bool = s.selectedAt(p, 0, 3))
      ck sess.selectedAt(p, 0, 0)
      ck sess.selectedAt(p, 0, 3)
      ck not sess.selectedAt(p, 0, 4)
    finally:
      sess.quit()
      sess.close()

suite "the focused pane's tab strip, on a real terminal":

  test "only the active tab changes with the focus; F6 moves its tint":
    var sess = spawnEditor(projectDir())
    try:
      discard sess.settle()
      let bar = tokenHex(RoleSpecs[srTabBar].bg, dmDark)
      let active = tokenHex(RoleSpecs[srTabActive].bg, dmDark)
      let activeF = tokenHex(RoleSpecs[srTabActiveFocused].bg, dmDark)
      let (tabRow, tabCol) = sess.cellOf(" " & FileName & " ")
      let (filesRow, filesCol) = sess.cellOf(" Files ")
      checkpoint("editor tab at " & $(tabRow, tabCol) & ", Files tab at " &
                 $(filesRow, filesCol))
      ck tabRow >= 0 and filesRow >= 0
      # The editor has the focus: its selected tab on the focused selected
      # ground, the strip right of it on the ordinary strip ground.
      sess.waitFor("the editor's tab focused",
                   proc(s: var TuiTestSession): bool =
                     s.cellAt(tabRow, tabCol + 1).bgHex == activeF)
      let tabBg = sess.cellAt(tabRow, tabCol + 1).bgHex
      let stripBg = sess.cellAt(tabRow, tabCol + FileName.len + 4).bgHex
      let filesBg = sess.cellAt(filesRow, filesCol + 1).bgHex
      let filesStripBg = sess.cellAt(filesRow, filesCol + " Files ".len + 1).bgHex
      checkpoint("focused: selected " & tabBg & " strip " & stripBg &
                 " | unfocused: selected " & filesBg & " strip " & filesStripBg)
      ck tabBg == activeF
      ck filesBg == active
      ck filesStripBg == bar
      # NEGATIVE: the focused strip's ground IS the unfocused strip's, and
      # the focused selected tab is NOT the unfocused selected tab.
      ck stripBg == filesStripBg
      ck tabBg != filesBg
      # What the eye compares: in Dark each selected tab is LIGHTER than the
      # strip, the focused one most of all — a tint, never an inverse.
      let lum = proc (h: string): float = relativeLuminance(parseHexColour(h))
      ck lum(filesBg) > lum(filesStripBg)
      ck lum(tabBg) > lum(filesBg)
      ck contrastRatio(parseHexColour(tabBg), parseHexColour(stripBg)) >=
         TabGroundContrastFloor
      # F6: the focus leaves the editor; its selected tab takes the unfocused
      # colour and its strip stays where it was.
      sess.send(F6)
      sess.waitFor("the editor's tab unfocused",
                   proc(s: var TuiTestSession): bool =
                     s.cellAt(tabRow, tabCol + 1).bgHex == active)
      ck sess.cellAt(tabRow, tabCol + 1).bgHex == active
      ck sess.cellAt(tabRow, tabCol + FileName.len + 4).bgHex == stripBg
    finally:
      sess.quit()
      sess.close()

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
