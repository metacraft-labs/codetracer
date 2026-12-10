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

import std/[strutils, unittest]
import ../../../common/assertion_tally

import codetracer_embed

import ../app/edit_binding
import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/views/shell
import ../app/views/source_pane
import ../app/input/modal_state
import ../host/terminal_driver
import ../../../common/key_names

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 146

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
