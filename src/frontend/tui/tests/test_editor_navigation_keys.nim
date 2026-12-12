## test_editor_navigation_keys.nim — Tier 1: the Edit-mode editor's
## navigation keys, from the terminal's bytes to the caret, the selection and
## the view.
##
## Measured on the shipped binary in Edit mode (`codetracer-tui --edit
## <folder>` in tmux), against the desktop editor (Monaco, whose CUA keymap
## the terminal's base is, CUA-Keymap.md §3.1):
##
## * **PageUp / PageDown paged by a stale height and left the view behind.**
##   A page was the height the document was OPENED with (20 rows in the
##   runtime's default, the pane's height at that moment in the binary, and
##   neither follows a resize), and the view only followed the caret
##   minimally, so the caret ran to the pane's bottom or top row instead of
##   keeping its place on the screen while the page scrolled under it.
## * **The document's edges.** `Up` on the first line and `Down` on the last
##   did nothing, and a page past either end kept its column; the desktop
##   editor goes to the line's start / end (`allowMoveOnEdgeLine`).
## * **A plain move with a selection** moved from the selection's head; the
##   desktop editor collapses `Left` / `Right` to the selection's start / end
##   and starts `Up` / `Down` from its start / end.
## * **Ctrl+Left / Ctrl+Right** stopped at every run of spaces (`group-left`
##   / `group-right` are runs of one character category); the desktop's
##   `cursorWordLeft` / `cursorWordEndRight` go to a word's start / end.
##   `test_plat70g_word_oracle.nim` compares the moves with the real Monaco
##   at every caret of its corpus; this suite asserts the keys reach them.
## * **Ctrl+Up / Ctrl+Down and Alt+PageUp / Alt+PageDown scrolled nothing.**
##   The desktop's `scrollLineUp` / `scrollLineDown` / `scrollPageUp` /
##   `scrollPageDown` move the view and leave the caret where it is. In Edit
##   mode the terminal answered the line scrolls only for the Debug-mode
##   source window, so the key did nothing, and it had no action for the page
##   scrolls at all: `CSI 6;3~` arrived and the status line said the
##   operation "is not available in the terminal", in both modes.
## * **Under soft wrap the scroll keys counted lines, and a scroll up came
##   back.** Reproduced in process here: a page (and half a page) moved the
##   view by as many LINES as the pane has rows, so it jumped over the rows
##   of every wrapped line below the window; and with the caret on the
##   pane's last row, `Ctrl+Up` moved the view up a line that the next
##   frame's wrap plan, which keeps the caret's row on screen, moved straight
##   back. The keys now move over the rows the pane draws, and a scrolled
##   view stays until the caret moves. The page keys reach the focused call
##   trace and Terminal Output too, which page their own rows.
##
## Every key is given to the runtime as the BYTES an xterm-compatible terminal
## (and tmux) sends for it, `CSI 5;2~` for Shift+PageUp, `CSI 1;2H` for
## Shift+Home, …, and the first case feeds the whole set through the binary's
## own key framer (`host/terminal_driver.InputFramer`) to show each arrives
## as one token that `key_names.keyName` names.
##
## The bytes a real terminal carries, and what the user sees of the caret,
## the selection and the scrolled page, are
## `real_terminal/test_real_editor_navigation_and_tabs.nim`'s.
##
## ## No mocks
##
## The runtime the binary runs, over a document in memory (in Debug mode read
## through the host's reader, which answers with the same document); the
## framer and the key decoder the binary links. Nothing is substituted.

import std/[strutils, unicode, unittest]
import ../../../common/assertion_tally

import codetracer_embed

import ../app/edit_binding
import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/views/shell
import ../app/views/source_pane
import ../app/views/wrap_rows
import ../app/views/call_trace
import ../app/views/terminal_output_pane
import ../app/input/modal_state
import ../host/terminal_driver
import ../../../common/key_names

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 227

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 120
  Rows = 40
  LineCount = 200

  # The xterm bytes for every key under test, with the name `keyName` gives
  # them — facts about terminals, not about this decoder.
  Keys = [
    ("\e[A", "Up"), ("\e[B", "Down"), ("\e[C", "Right"), ("\e[D", "Left"),
    ("\e[H", "Home"), ("\e[F", "End"), ("\eOH", "Home"), ("\eOF", "End"),
    ("\e[1~", "Home"), ("\e[4~", "End"),
    ("\e[5~", "PageUp"), ("\e[6~", "PageDown"),
    ("\e[1;2A", "Shift+Up"), ("\e[1;2B", "Shift+Down"),
    ("\e[1;2C", "Shift+Right"), ("\e[1;2D", "Shift+Left"),
    ("\e[1;2H", "Shift+Home"), ("\e[1;2F", "Shift+End"),
    ("\e[5;2~", "Shift+PageUp"), ("\e[6;2~", "Shift+PageDown"),
    ("\e[1;5C", "Ctrl+Right"), ("\e[1;5D", "Ctrl+Left"),
    ("\e[1;5H", "Ctrl+Home"), ("\e[1;5F", "Ctrl+End"),
    ("\e[1;6C", "Ctrl+Shift+Right"), ("\e[1;6D", "Ctrl+Shift+Left"),
    ("\e[1;6H", "Ctrl+Shift+Home"), ("\e[1;6F", "Ctrl+Shift+End"),
    ("\e[1;5A", "Ctrl+Up"), ("\e[1;5B", "Ctrl+Down"),
    ("\e[5;3~", "Alt+PageUp"), ("\e[6;3~", "Alt+PageDown")]

proc bytesOf(name: string): string =
  for (b, n) in Keys:
    if n == name: return b
  doAssert false, "no bytes for " & name

proc lineText(i: int): string =
  "line " & $i & ": the quick brown fox jumps over"

proc document(): string =
  for i in 1 .. LineCount:
    result.add lineText(i)
    if i < LineCount: result.add "\n"

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc editingRuntime(): TuiRuntime =
  ## Edit mode with the long file open and focused. The document is opened
  ## with the session's default height, as `:e` would open it before the
  ## layout settles — the page height must not be that number.
  let app = newTuiApp()
  app.projectRoot = "demo"
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  discard app.editSession.openFile("long.txt", document())
  app.fileTree.files = @["long.txt"]
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.focus.focusPaneKind(paneEditor)

proc debugRuntime(): TuiRuntime =
  ## Debug mode with the long file in the READ-ONLY source window and the
  ## editor focused. The window is the host's (`SourceVM`, moved by
  ## `tui_session.scrollSource`); with no host here, a key's effect is the
  ## window request the runtime hands it (`RuntimeOutcome.sourceScroll`).
  let app = newTuiApp()
  app.projectRoot = "demo"
  app.modes = initModeRegister(pmDebug)
  var held: seq[string] = @[]
  for i in 1 .. LineCount: held.add lineText(i)
  app.source = SourcePaneModel(path: "long.txt", firstHeldLine: 1,
                               heldLines: held, totalLineCount: LineCount,
                               viewportTop: 1, executionLine: 1)
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.focus.focusPaneKind(paneEditor)

var clock = 1000'i64

proc press(rt: TuiRuntime; name: string) =
  clock += 50
  discard rt.handleToken(bytesOf(name), clock)

proc pressEsc(rt: TuiRuntime) =
  clock += 50
  discard rt.handleToken("\e", clock)

proc buf(rt: TuiRuntime): EditBuffer = rt.app.editSession.activeBuffer()

proc caret(rt: TuiRuntime): (int, int) =
  ## (1-based line, 0-based column).
  (rt.buf.caretLine, rt.buf.caretColumn)

proc anchor(rt: TuiRuntime): (int, int) =
  ## The selection's anchor, as `caret` spells the head.
  let b = rt.buf
  let a = b.doc.state.selection.mainRange.anchor
  let before = b.doc.text[0 ..< a]
  let line = before.count('\n')
  (line + 1, a - (before.rfind('\n') + 1))

proc selected(rt: TuiRuntime): bool = rt.buf.doc.hasSelection

proc screenRow(rt: TuiRuntime): int =
  ## The screen row the caret is drawn on.
  rt.shellScreenOf().editCaret.row

proc top(rt: TuiRuntime): int = rt.buf.viewportTop

proc goTo(rt: TuiRuntime; line, col: int) =
  rt.press("Ctrl+Home")
  for _ in 1 ..< line: rt.press("Down")
  for _ in 0 ..< col: rt.press("Right")

proc requestOf(rt: TuiRuntime; name: string): SourceScroll =
  ## What the key asks the Debug-mode source window's host to do.
  clock += 50
  rt.handleToken(bytesOf(name), clock).sourceScroll

proc windowTopAfter(rt: TuiRuntime; s: SourceScroll): int =
  ## The window's first line once the host has done what `s` asks: `sskTo`
  ## names it; `sskBy` moves the current one by `SourceVM`'s own clamp. -1:
  ## the key asked for no scroll at all.
  case s.kind
  of sskTo: s.top
  of sskBy: clampTop(rt.app.source.viewportTop + s.delta, rt.sourcePaneRows(),
                     rt.app.source.totalLineCount)
  else: -1

proc notAvailable(rt: TuiRuntime): bool =
  ## The status line's "<operation> is not available in the terminal".
  "not available" in rt.app.notification

proc runOp(rt: TuiRuntime; operation: string): RuntimeOutcome =
  ## A catalogued operation by name, as the palette runs it.
  clock += 50
  rt.runNamedOperation(operation, "", clock)

# The wrapping file: WrapLineCount lines of none, forty or eighty short words
# after their number, so the pane draws them on one, two or several rows in
# turn and a window of rows is never a window of lines.
const WrapLineCount = 90

proc wrapLineText(i: int): string =
  result = "w" & $i & ":"
  for _ in 0 ..< (i mod 3) * 40: result.add " ab"

proc wrapDocument(): string =
  for i in 1 .. WrapLineCount:
    result.add wrapLineText(i)
    if i < WrapLineCount: result.add "\n"

proc wrapOn(rt: TuiRuntime) =
  ## The shown file wraps (View > Word Wrap), then two frames: the first
  ## learns where the pane is painted, the next hands its width to the
  ## document.
  var outcome: RuntimeOutcome
  rt.toggleWordWrap(outcome)
  discard rt.shellScreenOf()
  discard rt.shellScreenOf()

proc wrappingEditRuntime(): TuiRuntime =
  ## Edit mode over the wrapping file, wrapping, laid out as the binary lays
  ## it out: with the layout binding, which is how the runtime knows where
  ## the editor is painted, and so how wide its rows are.
  let app = newTuiApp()
  app.projectRoot = "demo"
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  discard app.editSession.openFile("wrap.txt", wrapDocument())
  app.fileTree.files = @["wrap.txt"]
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.enableLayoutBinding()
  discard result.focus.focusPaneKind(paneEditor)
  discard result.shellScreenOf()
  result.wrapOn()

proc wrappingDebugRuntime(): TuiRuntime =
  ## Debug mode with the wrapping file in the READ-ONLY source window,
  ## wrapping, the editor focused (`debugRuntime`'s, laid out as above).
  let app = newTuiApp()
  app.projectRoot = "demo"
  app.modes = initModeRegister(pmDebug)
  var held: seq[string] = @[]
  for i in 1 .. WrapLineCount: held.add wrapLineText(i)
  app.source = SourcePaneModel(path: "wrap.txt", firstHeldLine: 1,
                               heldLines: held, totalLineCount: WrapLineCount,
                               viewportTop: 1, executionLine: 1)
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.enableLayoutBinding()
  discard result.focus.focusPaneKind(paneEditor)
  discard result.shellScreenOf()
  result.wrapOn()

proc editPlan(rt: TuiRuntime; caretFree = false): seq[PaneRow] =
  ## The rows the Edit pane draws, as the frame plans them (`editRowPlan`);
  ## `caretFree`, planned from the view's top as if there were no caret.
  var m = rt.wrappedEditPaneModel()
  if caretFree: m.caretLine = 0
  m.editRowPlan(rt.paintedAreaOf(paneEditor))

proc sourcePlan(rt: TuiRuntime): seq[PaneRow] =
  ## The rows the read-only source window draws from its top, with the caret
  ## the user placed (`sourceRowPlan`).
  var m = rt.app.sourceWithCaret()
  rt.wrapSourceModel(m)
  m.sourceRowPlan(rt.paintedAreaOf(paneEditor))

proc firstPaintedLine(rt: TuiRuntime): int =
  ## The line whose first row the editor pane PAINTS at the top of its body,
  ## read off the screen: each line of the wrapping file starts with its
  ## number (`wrapLineText`). 0 when that row starts no line.
  let area = rt.paintedAreaOf(paneEditor)
  let rows = rt.shellScreenOf().rows
  if area.height <= 1 or area.row + 1 >= rows.len:
    return 0
  let row = rows[area.row + 1].runeSubStr(area.col, area.width)
  var at = row.find('w')
  while at >= 0:
    var i = at + 1
    var n = 0
    while i < row.len and row[i] in {'0' .. '9'}:
      n = n * 10 + (ord(row[i]) - ord('0'))
      inc i
    if i > at + 1 and i < row.len and row[i] == ':':
      return n
    at = row.find('w', at + 1)

proc lastWhole(plan: openArray[PaneRow]): int =
  ## The last line `plan` shows every row of.
  for r in plan:
    if r.line > 0 and r.isLast: result = r.line

# ---------------------------------------------------------------------------

suite "the editor's navigation keys arrive as keys":

  test "the framer frames each key's bytes as one token, and keyName names it":
    var f = initInputFramer()
    var stream = ""
    for (b, _) in Keys: stream.add b
    var tokens: seq[string] = @[]
    for c in stream:
      let (done, token) = f.feed(c)
      if done: tokens.add token
    ck tokens.len == Keys.len
    var named = 0
    for i, (b, n) in Keys:
      if i < tokens.len and tokens[i] == b and keyName(tokens[i]) == n:
        inc named
      else:
        checkpoint("token " & $i & ": " &
                   (if i < tokens.len: tokens[i].escape else: "none") &
                   " named " & (if i < tokens.len: keyName(tokens[i]) else: "") &
                   ", wanted " & b.escape & " = " & n)
    ck named == Keys.len

suite "PageUp and PageDown":

  test "a page is the pane's height; the column and the caret's screen row stay":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    checkpoint("pane rows " & $rows)
    ck rows > 20
    rt.press("Down")
    rt.press("Right")
    rt.press("Right")
    ck rt.caret == (2, 2)
    let row = rt.screenRow
    rt.press("PageDown")
    ck rt.caret == (2 + rows, 2)
    ck rt.top == 1 + rows
    ck rt.screenRow == row
    rt.press("PageDown")
    ck rt.caret == (2 + 2 * rows, 2)
    ck rt.top == 1 + 2 * rows
    ck rt.screenRow == row
    rt.press("PageUp")
    ck rt.caret == (2 + rows, 2)
    ck rt.top == 1 + rows
    ck rt.screenRow == row
    ck not rt.selected

  test "the page follows a resized terminal":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.resize(Cols, 30)
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    checkpoint("pane rows after the resize " & $rows)
    ck rows > 0 and rows < Rows - 3
    rt.press("PageDown")
    ck rt.caret == (1 + rows, 0)
    ck rt.top == 1 + rows

  test "the desired column survives a page through a short line":
    let app = newTuiApp()
    app.projectRoot = "demo"
    app.modes = initModeRegister(pmEdit)
    app.editSession = newEditSession()
    var text = document()
    # Line 40 is short: a page from line 1 lands on it, the next one leaves.
    var lines = text.split('\n')
    lines[39] = "x"
    discard app.editSession.openFile("long.txt", lines.join("\n"))
    let rt = newTuiRuntime(app, caps(), Cols, Rows)
    discard rt.focus.focusPaneKind(paneEditor)
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    for _ in 0 ..< 10: rt.press("Right")
    for _ in 1 ..< 40 - rows: rt.press("Down")
    ck rt.caret == (40 - rows, 10)
    rt.press("PageDown")
    ck rt.caret == (40, 1)
    rt.press("PageDown")
    ck rt.caret == (40 + rows, 10)

  test "near the end the view stops and the caret goes on, to the last line's end":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    rt.press("Ctrl+End")
    ck rt.caret == (LineCount, lineText(LineCount).len)
    let lastTop = rt.top
    ck lastTop == LineCount - rows + 1
    rt.press("Home")
    for _ in 0 ..< 3: rt.press("Right")
    for _ in 0 ..< 5: rt.press("Up")
    ck rt.caret == (LineCount - 5, 3)
    rt.press("PageDown")
    ck rt.caret == (LineCount, lineText(LineCount).len)
    ck rt.top == lastTop
    rt.press("PageUp")
    ck rt.caret == (LineCount - rows, 3)
    rt.press("Ctrl+Home")
    for _ in 0 ..< 3: rt.press("Right")
    rt.press("Down")
    rt.press("PageUp")
    ck rt.caret == (1, 0)
    ck rt.top == 1

suite "Shift extends the selection from its anchor; Esc and plain moves collapse it":

  test "Shift+PageDown / Shift+PageUp grow and shrink the selection":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    rt.goTo(3, 2)
    rt.press("Shift+PageDown")
    ck rt.selected
    ck rt.anchor == (3, 2)
    ck rt.caret == (3 + rows, 2)
    ck rt.top == 1 + rows
    rt.press("Shift+PageUp")
    ck rt.caret == (3, 2)
    ck not rt.selected
    rt.press("Shift+PageUp")
    ck rt.selected
    ck rt.anchor == (3, 2)
    ck rt.caret == (1, 0)
    rt.pressEsc()
    ck not rt.selected
    ck rt.caret == (1, 0)

  test "Shift+Home / Shift+End / Shift+Ctrl+Home / Shift+Ctrl+End":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(5, 6)
    rt.press("Shift+End")
    ck rt.anchor == (5, 6)
    ck rt.caret == (5, lineText(5).len)
    rt.press("Shift+Home")
    ck rt.anchor == (5, 6)
    ck rt.caret == (5, 0)
    rt.press("Ctrl+Shift+End")
    ck rt.anchor == (5, 6)
    ck rt.caret == (LineCount, lineText(LineCount).len)
    ck rt.top > 1
    rt.press("Ctrl+Shift+Home")
    ck rt.anchor == (5, 6)
    ck rt.caret == (1, 0)
    ck rt.top == 1
    rt.press("Shift+Down")
    rt.press("Shift+Right")
    ck rt.anchor == (5, 6)
    ck rt.caret == (2, 1)
    rt.pressEsc()
    ck not rt.selected
    ck rt.caret == (2, 1)

  test "Shift at the document's edges selects to the first line's start and the last line's end":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(1, 5)
    rt.press("Shift+Up")
    ck rt.anchor == (1, 5)
    ck rt.caret == (1, 0)
    rt.pressEsc()
    rt.press("Ctrl+End")
    rt.press("Home")
    for _ in 0 ..< 4: rt.press("Right")
    rt.press("Shift+Down")
    ck rt.anchor == (LineCount, 4)
    ck rt.caret == (LineCount, lineText(LineCount).len)

  test "a plain Left / Right collapses to the selection's start / end":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(4, 5)
    rt.press("Shift+Down")
    rt.press("Shift+Right")
    ck rt.anchor == (4, 5)
    ck rt.caret == (5, 6)
    rt.press("Left")
    ck not rt.selected
    ck rt.caret == (4, 5)
    rt.press("Shift+Up")
    ck rt.caret == (3, 5)
    rt.press("Right")
    ck not rt.selected
    ck rt.caret == (4, 5)

  test "a plain Up starts from the selection's start, Down from its end":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(10, 5)
    rt.press("Shift+Down")
    rt.press("Shift+Down")
    ck rt.caret == (12, 5)
    rt.press("Up")
    ck not rt.selected
    ck rt.caret == (9, 5)
    rt.goTo(10, 5)
    rt.press("Shift+Up")
    rt.press("Shift+Up")
    ck rt.caret == (8, 5)
    rt.press("Down")
    ck not rt.selected
    ck rt.caret == (11, 5)

suite "the document's edges, Home and End":

  test "Up on the first line goes to its start, Down on the last to its end":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(1, 3)
    rt.press("Up")
    ck rt.caret == (1, 0)
    # The column the caret left is kept, as the desktop keeps it.
    rt.press("Down")
    ck rt.caret == (2, 3)
    rt.press("Ctrl+End")
    rt.press("Home")
    for _ in 0 ..< 3: rt.press("Right")
    rt.press("Down")
    ck rt.caret == (LineCount, lineText(LineCount).len)
    rt.press("Up")
    ck rt.caret == (LineCount - 1, 3)
    rt.press("Ctrl+Home")
    rt.press("Up")
    ck rt.caret == (1, 0)

  test "Home and End in every spelling a terminal sends":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(7, 5)
    for (bytes, want) in [("\e[F", lineText(7).len), ("\e[H", 0),
                          ("\eOF", lineText(7).len), ("\eOH", 0),
                          ("\e[4~", lineText(7).len), ("\e[1~", 0)]:
      clock += 50
      discard rt.handleToken(bytes, clock)
      checkpoint(bytes.escape)
      ck rt.caret == (7, want)

  test "Ctrl+Home and Ctrl+End scroll the view to the document's ends":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    rt.press("Ctrl+End")
    ck rt.caret == (LineCount, lineText(LineCount).len)
    ck rt.top == LineCount - rows + 1
    rt.press("Ctrl+Home")
    ck rt.caret == (1, 0)
    ck rt.top == 1

suite "Ctrl+Up / Ctrl+Down and Alt+PageUp / Alt+PageDown scroll the view; the caret stays":

  test "Edit mode: Ctrl+Down / Ctrl+Up scroll a line, down to the first line":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(10, 3)
    ck rt.top == 1
    rt.press("Ctrl+Down")
    checkpoint("after Ctrl+Down: top " & $rt.top & "; " & rt.app.notification)
    ck rt.top == 2
    ck rt.caret == (10, 3)
    rt.press("Ctrl+Down")
    rt.press("Ctrl+Down")
    ck rt.top == 4
    rt.press("Ctrl+Up")
    ck rt.top == 3
    ck rt.caret == (10, 3)
    ck not rt.selected
    ck not rt.buf.isDirty
    for _ in 0 ..< 5: rt.press("Ctrl+Up")
    ck rt.top == 1
    ck rt.caret == (10, 3)

  test "Edit mode: Alt+PageDown / Alt+PageUp scroll a page, bounded by both ends":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    rt.goTo(5, 2)
    rt.press("Alt+PageDown")
    checkpoint("after Alt+PageDown: top " & $rt.top & "; " & rt.app.notification)
    ck not rt.notAvailable
    ck rt.top == 1 + rows
    ck rt.caret == (5, 2)
    rt.press("Alt+PageDown")
    ck rt.top == 1 + 2 * rows
    rt.press("Alt+PageUp")
    ck rt.top == 1 + rows
    ck rt.caret == (5, 2)
    # The window never leaves rows empty below the last line, as a page
    # MOTION's view does not, and never starts above the first.
    for _ in 0 ..< LineCount div rows + 2: rt.press("Alt+PageDown")
    ck rt.top == LineCount - rows + 1
    for _ in 0 ..< LineCount div rows + 2: rt.press("Alt+PageUp")
    ck rt.top == 1
    ck rt.caret == (5, 2)
    ck not rt.selected

  test "Edit mode: the next caret move brings the scrolled view back to the caret":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    rt.goTo(3, 0)
    rt.press("Alt+PageDown")
    rt.press("Alt+PageDown")
    ck rt.top == 1 + 2 * rows
    rt.press("Right")
    ck rt.caret == (3, 1)
    checkpoint("after Right: top " & $rt.top)
    ck rt.top <= 3 and 3 <= rt.top + rows - 1

  test "Debug mode: the read-only source window scrolls by a line and by a page":
    let rt = debugRuntime()
    discard rt.shellScreenOf()
    ck rt.focus.focusedPane() == (true, paneEditor)
    let rows = rt.sourcePaneRows()
    ck rows > 2
    var s = rt.requestOf("Alt+PageDown")
    checkpoint("Alt+PageDown asked " & $s.kind & " top " & $s.top & " delta " &
               $s.delta & "; " & rt.app.notification)
    ck not rt.notAvailable
    ck rt.windowTopAfter(s) == 1 + rows
    s = rt.requestOf("Ctrl+Down")
    ck rt.windowTopAfter(s) == 2
    s = rt.requestOf("Ctrl+Up")
    ck rt.windowTopAfter(s) == 1
    s = rt.requestOf("Alt+PageUp")
    ck not rt.notAvailable
    ck rt.windowTopAfter(s) == 1
    # The window at the file's end, where the host left it: neither key
    # takes it further.
    rt.app.source.viewportTop = LineCount - rows + 1
    s = rt.requestOf("Alt+PageDown")
    ck rt.windowTopAfter(s) == LineCount - rows + 1
    s = rt.requestOf("Ctrl+Down")
    ck rt.windowTopAfter(s) == LineCount - rows + 1
    s = rt.requestOf("Alt+PageUp")
    ck rt.windowTopAfter(s) == LineCount - 2 * rows + 1
    ck rt.app.source.executionLine == 1

  test "Debug mode, the document made writable: its own view scrolls":
    # `editor.toggle-read-only` (`Ctrl+E`) hands the pane to the document's
    # edit view, so the keys move that view, as in Edit mode, and ask the
    # read-only window for nothing. The recording's file is the same document
    # in memory, read through the host's reader.
    let rt = debugRuntime()
    rt.editServices.readSource = proc(path: string): EditReadResult =
      EditReadResult(ok: true, text: document())
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    discard rt.runNamedOperation("editor.toggle-read-only", "", clock)
    discard rt.shellScreenOf()
    let at = rt.app.editSession.indexOfPath("long.txt")
    ck at >= 0
    let doc = rt.app.editSession.buffers[max(0, at)]
    ck not doc.doc.isReadOnly
    let caret0 = (doc.caretLine, doc.caretColumn)
    let top0 = doc.viewportTop
    var s = rt.requestOf("Ctrl+Down")
    ck s.kind == sskNone
    ck doc.viewportTop == top0 + 1
    s = rt.requestOf("Alt+PageDown")
    checkpoint("after Alt+PageDown: top " & $doc.viewportTop & "; " &
               rt.app.notification)
    ck s.kind == sskNone
    ck not rt.notAvailable
    ck doc.viewportTop == top0 + 1 + rows
    s = rt.requestOf("Ctrl+Up")
    ck doc.viewportTop == top0 + rows
    ck (doc.caretLine, doc.caretColumn) == caret0

  test "Edit mode: half a page scrolls half the pane, and the caret stays":
    # `editor.scroll-half-page-down` / `-up`: the palette's operations, and
    # what Vim's `Ctrl+d` / `Ctrl+u` run; the same path as the keys above.
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    let rows = rt.sourcePaneRows()
    rt.goTo(5, 2)
    discard rt.runOp("editor.scroll-half-page-down")
    checkpoint("after half a page: top " & $rt.top & "; " & rt.app.notification)
    ck not rt.notAvailable
    ck rt.top == 1 + rows div 2
    ck rt.caret == (5, 2)
    discard rt.runOp("editor.scroll-half-page-down")
    ck rt.top == 1 + 2 * (rows div 2)
    discard rt.runOp("editor.scroll-half-page-up")
    ck rt.top == 1 + rows div 2
    ck rt.caret == (5, 2)
    ck not rt.selected

  # CUA's `Alt+PageUp` / `Alt+PageDown` are the editor's keys
  # (`editorTextFocus`, as on the desktop); the page operations they run
  # (the palette's, or another base's keys) page the list or the output the
  # focus is on, as the line and half-page scrolls do.
  test "Debug mode: the page operations page the focused call trace":
    let app = newTuiApp()
    app.modes = initModeRegister(pmDebug)
    var calls: seq[CallTraceRow] = @[]
    for i in 0 ..< 300:
      let callee = "call_" & $i
      calls.add CallTraceRow(index: i.int64, name: callee, depth: 0,
                             rrTicks: uint64(i),
                             call: CallRow(index: i.int64, depth: 0,
                                           callee: callee))
    app.callTrace = initCallTraceModel(calls, total = calls.len,
                                       follow = false)
    let rt = newTuiRuntime(app, caps(), Cols, Rows)
    discard rt.shellScreenOf()
    ck rt.focus.focusPaneKind(paneCalltrace)
    let body = rt.paneBodyRows(paneCalltrace)
    ck body > 2
    var o = rt.runOp("editor.scroll-page-down")
    checkpoint("after a page down: top " & $rt.app.callTrace.scrollTop &
               " of a " & $body & "-row pane; " & rt.app.notification)
    ck not rt.notAvailable
    ck o.pagesCallTrace
    ck rt.app.callTrace.scrollTop == body
    o = rt.runOp("editor.scroll-page-down")
    ck rt.app.callTrace.scrollTop == 2 * body
    o = rt.runOp("editor.scroll-page-up")
    ck o.pagesCallTrace
    ck rt.app.callTrace.scrollTop == body

  test "Debug mode: the page operations page the focused Terminal Output's lines":
    let app = newTuiApp()
    app.modes = initModeRegister(pmDebug)
    var output = TerminalOutputPaneModel(loaded: true, follow: false,
                                         currentLine: -1, shownWrite: -1)
    for i in 0 ..< 300:
      output.lines.add TerminalLine(fragments: @[TerminalEventFragment(
        text: "output line " & $i, eventIndex: i)])
    app.terminalOutput = output
    let rt = newTuiRuntime(app, caps(), Cols, Rows)
    discard rt.enableLayoutBinding()
    discard rt.shellScreenOf()
    # View > Terminal Output: the tab beside the Event Log's, shown and
    # focused.
    var shown: RuntimeOutcome
    rt.runMenuAction("aTerminal", shown)
    discard rt.shellScreenOf()
    ck rt.focus.focusedPane() == (true, paneTerminalOutput)
    let rows = rt.terminalOutputRows()
    ck rows > 2
    discard rt.runOp("editor.scroll-page-down")
    checkpoint("after a page down: top " & $rt.app.terminalOutput.scrollTop &
               " of " & $rows & " rows; " & rt.app.notification)
    ck not rt.notAvailable
    ck rt.app.terminalOutput.scrollTop == rows
    ck not rt.app.terminalOutput.follow
    discard rt.runOp("editor.scroll-page-down")
    ck rt.app.terminalOutput.scrollTop == 2 * rows
    discard rt.runOp("editor.scroll-page-up")
    ck rt.app.terminalOutput.scrollTop == rows

suite "under soft wrap the scroll keys move over the rows the pane draws":

  test "Edit mode: a page goes on from the row after the last one shown":
    let rt = wrappingEditRuntime()
    let rows = rt.sourcePaneRows()
    var plan = rt.editPlan()
    checkpoint("rows " & $rows & ", planned " & $plan.len & ", wrap column " &
               $rt.buf.doc.settings.wrapColumn)
    ck rt.buf.doc.settings.wrapColumn > 0
    # A page is the rows the pane draws, and the file wraps: they hold
    # fewer lines than that.
    ck plan.len == rows
    ck plan[0].line == 1
    ck lastWhole(plan) < rows
    for page in 1 .. 3:
      let shown = lastWhole(plan)
      rt.press("Alt+PageDown")
      discard rt.shellScreenOf()
      plan = rt.editPlan()
      checkpoint("page " & $page & ": top " & $rt.top & ", last line shown " &
                 "whole before " & $shown)
      ck not rt.notAvailable
      ck rt.top == shown + 1
      ck plan[0].line == shown + 1
    ck rt.caret == (1, 0)

  test "Edit mode: a page up meets the old top, and stops at the first line":
    let rt = wrappingEditRuntime()
    for _ in 1 .. 3: rt.press("Alt+PageDown")
    discard rt.shellScreenOf()
    let old = rt.top
    ck old > 1
    rt.press("Alt+PageUp")
    discard rt.shellScreenOf()
    checkpoint("Alt+PageUp from " & $old & " to " & $rt.top)
    ck rt.top < old
    # No row between the new window and the old one is jumped over: the
    # line just above the old top is shown whole.
    ck lastWhole(rt.editPlan()) >= old - 1
    for _ in 1 .. 4: rt.press("Alt+PageUp")
    ck rt.top == 1
    ck rt.caret == (1, 0)

  test "Edit mode: half a page is half the rows the pane draws":
    let rt = wrappingEditRuntime()
    let rows = rt.sourcePaneRows()
    let plan = rt.editPlan()
    ck plan.len == rows
    discard rt.runOp("editor.scroll-half-page-down")
    checkpoint("half a page: top " & $rt.top & ", row " & $(rows div 2) &
               " was line " & $plan[rows div 2].line)
    # The line holding the row half a pane down is the new top.
    ck rt.top == plan[rows div 2].line
    discard rt.shellScreenOf()
    ck rt.editPlan()[0].line == plan[rows div 2].line
    discard rt.runOp("editor.scroll-half-page-up")
    ck rt.top == 1
    ck rt.caret == (1, 0)

  test "Edit mode: Ctrl+Up with the caret on the last row moves the view, and the next frame keeps it":
    let rt = wrappingEditRuntime()
    # A view whose last row is the first row of a line: the caret goes on
    # that line's start, the pane's last row.
    var top, caretLine = 0
    for t in 3 .. WrapLineCount:
      rt.buf.viewportTop = t
      let plan = rt.editPlan(caretFree = true)
      if plan.len > 0 and plan[^1].line > 0 and plan[^1].k == 0:
        top = t
        caretLine = plan[^1].line
        break
    checkpoint("top " & $top & ", caret on line " & $caretLine)
    ck top > 2
    rt.buf.viewportTop = top
    rt.buf.moveCaretTo(caretLine - 1, 0)
    discard rt.shellScreenOf()
    ck rt.top == top
    ck rt.editPlan()[^1].line == caretLine
    rt.press("Ctrl+Up")
    ck rt.top == top - 1
    # The next frame does not move the view back to the caret's row, which
    # is now below the pane, as an unwrapped pane would not.
    discard rt.shellScreenOf()
    checkpoint("after Ctrl+Up and a frame: top " & $rt.top)
    ck rt.top == top - 1
    ck rt.editPlan()[0].line == top - 1
    ck rt.firstPaintedLine() == top - 1
    rt.press("Ctrl+Up")
    discard rt.shellScreenOf()
    ck rt.top == top - 2
    ck rt.caret == (caretLine, 0)
    # The caret's next move brings its row back on screen.
    rt.press("Right")
    discard rt.shellScreenOf()
    ck rt.caret == (caretLine, 1)
    ck rt.top == top
    ck rt.editPlan()[^1].line == caretLine

  test "Debug mode: the read-only window's page and half page go on from the rows shown":
    let rt = wrappingDebugRuntime()
    let rows = rt.sourcePaneRows()
    var plan = rt.sourcePlan()
    checkpoint("rows " & $rows & ", planned " & $plan.len)
    ck plan.len == rows
    ck plan[0].line == 1
    ck lastWhole(plan) < rows
    for page in 1 .. 2:
      let s = rt.requestOf("Alt+PageDown")
      checkpoint("page " & $page & ": asked " & $s.kind & " top " & $s.top &
                 ", last line shown whole " & $lastWhole(plan))
      ck s.kind == sskTo
      ck s.top == lastWhole(plan) + 1
      # The host moves the window where it was asked.
      rt.app.source.viewportTop = s.top
      discard rt.shellScreenOf()
      plan = rt.sourcePlan()
      ck plan[0].line == s.top
    let half = rt.runOp("editor.scroll-half-page-down").sourceScroll
    ck half.kind == sskTo
    ck half.top == plan[rows div 2].line
    ck rt.app.source.executionLine == 1

  test "Debug mode: Ctrl+Up with the caret on the window's last row, and the next frame":
    # The read-only window is the host's (`SourceVM`), so a frame does not
    # move it; what would move is the row plan the pane draws it with, which
    # keeps the caret's row on screen. The document behind the window, where
    # the caret is, is the recording's file read through the host's reader.
    let rt = wrappingDebugRuntime()
    rt.editServices.readSource = proc(path: string): EditReadResult =
      EditReadResult(ok: true, text: wrapDocument())
    var top, caretLine = 0
    for t in 3 .. WrapLineCount:
      rt.app.source.viewportTop = t
      let plan = rt.sourcePlan()
      if plan.len > 0 and plan[^1].line > 0 and plan[^1].k == 0:
        top = t
        caretLine = plan[^1].line
        break
    checkpoint("top " & $top & ", caret on line " & $caretLine)
    ck top > 2
    rt.app.source.viewportTop = top
    let doc = rt.debugBuffer()
    ck not doc.isNil
    doc.moveCaretTo(caretLine - 1, 0)
    rt.app.caret = (path: "wrap.txt", line: caretLine, column: 1)
    ck rt.sourcePlan()[0].line == top
    ck rt.sourcePlan()[^1].line == caretLine
    ck rt.firstPaintedLine() == top
    let s = rt.requestOf("Ctrl+Up")
    ck s.kind == sskTo
    ck s.top == top - 1
    rt.app.source.viewportTop = s.top
    # The pane paints the window from where the key put it, though the
    # caret's row is now below it.
    checkpoint("after Ctrl+Up: the pane paints from line " &
               $rt.firstPaintedLine())
    ck rt.firstPaintedLine() == top - 1
    ck (doc.caretLine, doc.caretColumn) == (caretLine, 0)
    # The caret's next move brings its row back on screen.
    rt.press("Right")
    ck (doc.caretLine, doc.caretColumn) == (caretLine, 1)
    ck rt.firstPaintedLine() == top

suite "Ctrl+Left and Ctrl+Right move by words, as the desktop editor does":

  test "a word's end going right, a word's start going left, Shift extending":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(1, 0)
    # "line 1: the quick brown fox jumps over"
    for want in [4, 6, 7, 11, 17]:
      rt.press("Ctrl+Right")
      ck rt.caret == (1, want)
    for want in [12, 8, 5, 0]:
      rt.press("Ctrl+Left")
      ck rt.caret == (1, want)
    rt.goTo(1, 8)
    rt.press("Ctrl+Shift+Right")
    ck rt.anchor == (1, 8)
    ck rt.caret == (1, 11)
    rt.press("Ctrl+Shift+Right")
    ck rt.caret == (1, 17)
    rt.press("Ctrl+Shift+Left")
    ck rt.anchor == (1, 8)
    ck rt.caret == (1, 12)
    rt.pressEsc()
    ck not rt.selected

  test "across a line break":
    let rt = editingRuntime()
    discard rt.shellScreenOf()
    rt.goTo(2, 0)
    rt.press("Ctrl+Left")
    ck rt.caret == (1, lineText(1).len - "over".len)
    rt.press("End")
    rt.press("Ctrl+Right")
    ck rt.caret == (2, "line".len)

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
