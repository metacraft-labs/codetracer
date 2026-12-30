## test_editor_caret_and_edit_toolbar.nim — Tier 1: the Edit-mode editor's
## caret, its overwrite mode, and Edit mode's own toolbar.
##
## Two defects, both measured on the shipped binary in Edit mode
## (`codetracer-tui --edit <folder>`):
##
## 1. **No caret.** The terminal's cursor stayed hidden and parked at the
##    bottom-right cell, and nothing was drawn at the insertion point. The
##    editor pane computed where its caret was (`EditPaneScreen.caretRow` /
##    `caretCol`, documented as "the host has to park the real terminal
##    cursor there") and nothing read it.
## 2. **The replay debugger's controls in Edit mode.** The top bar drew the
##    stepping controls (`↶ ↷ ⇣ ↓ ⇡ ↑ ⏴ ⏵ ⏮ ■`) whatever the product mode,
##    where the desktop's Edit mode carries the project's Build and Run
##    instead (Edit-Mode-Toolbar.md §7.3, `edit_mode_toolbar.editModeToolbar`).
##
## What this suite asserts, in process, on the runtime the binary runs:
##
## * the frame REPORTS the caret (`ShellScreen.editCaret`) at the cell that
##   holds the character after the insertion point, and it follows typing and
##   movement;
## * it is a bar while typing inserts and a block in overwrite mode, which
##   `Insert` toggles, and overwrite typing replaces characters (but never
##   joins lines);
## * another pane with the focus, or the omnibar open, takes the caret away;
## * the bytes the host writes for it — DECSCUSR's blinking bar and block, the
##   1-based CUP, DECTCEM — and the shape restore (DECSCUSR 0);
## * Edit mode's bar has the project's buttons and no debugger control, the
##   Debug mode bar the controls and no Edit button, a Ctrl+F5 switches
##   between them, and a press on Build runs the project's build command.
##
## The bytes on a real terminal — the cursor libvterm shows, its shape and
## blink, the restore on exit and on a stop — are
## `real_terminal/test_real_editor_caret_and_toolbar.nim`'s.
##
## ## The one stand-in, and why it is not a mock
##
## `EditServices.startTask` is a CAPTURING SEAM: the closure records the
## command line, folder and task name a Build press hands the host and
## answers that it started. Nothing the assertion reads is invented by it —
## the command line under test is the shared toolbar model's (`cargo build`
## for a `Cargo.toml`), composed by the host module the binary installs
## (`host/edit_toolbar_host.composeEditCommands`). Running cargo would test
## cargo.

import std/[strutils, unicode, unittest]
import ../../../common/assertion_tally

import codetracer_embed

import ../app/edit_binding
import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/views/shell
import ../app/views/top_bar
import ../app/input/modal_state
import ../host/edit_toolbar_host

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 74

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 140
  Rows = 40
  Project = "demo"
  MainFile = "src/main.rs"
  MainText = "fn main() {\n    println!(\"hi\");\n}\n"
  CtrlF5 = "\x1b[15;5~"
  F1 = "\eOP"
  F6 = "\x1b[17~"
  InsertKey = "\x1b[2~"
  RightKey = "\x1b[C"
  EndKey = "\x1b[F"
  Listing = @["Cargo.toml", MainFile]

proc caps(): TerminalCapabilities =
  ## A FIXED environment, never `getEnv`.
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc editingRuntime(listing = Listing): TuiRuntime =
  ## A runtime in EDIT mode with `src/main.rs` open and focused, the Files
  ## pane listing `listing`, and the host's toolbar composer installed — as
  ## `main.editInteractive` installs it.
  let app = newTuiApp()
  app.projectRoot = Project
  app.modes = initModeRegister(pmEdit)
  app.editSession = newEditSession()
  app.editToolbarComposer = composeEditCommands
  discard app.editSession.openFile(MainFile, MainText)
  app.fileTree.files = listing
  result = newTuiRuntime(app, caps(), Cols, Rows)
  discard result.focus.focusPaneKind(paneEditor)

proc cellAt(screen: ShellScreen; row, col: int): string =
  ## The character a cell shows (every glyph of these frames is one cell).
  if row < 0 or row >= screen.rows.len:
    return ""
  let r = screen.rows[row].toRunes
  if col < 0 or col >= r.len: "" else: $r[col]

proc editorLine(rt: TuiRuntime; line: int): string =
  rt.app.editSession.activeBuffer().lines[line - 1]

proc segmentsOf(screen: ShellScreen; part: TopBarPart): int =
  for s in screen.topBarLayout.segments:
    if s.part == part: inc result

proc row0(screen: ShellScreen): string = screen.rows[0]

# ---------------------------------------------------------------------------

suite "the focused editor's caret":

  test "the frame reports the caret where the next character goes, as a bar":
    let rt = editingRuntime()
    let screen = rt.shellScreenOf()
    let c = screen.editCaret
    ck c.shown
    ck not c.blockShape
    # THE CELL UNDER IT holds the character after the insertion point — the
    # file's first one, the caret opening at (1, 0).
    ck screen.cellAt(c.row, c.col) == "f"
    ck screen.cellAt(c.row, c.col + 1) == "n"
    # Not the frame barrier's corner, where the terminal's cursor used to rest.
    ck (c.row, c.col) != (Rows - 1, Cols - 1)

  test "the caret follows typing and movement":
    let rt = editingRuntime()
    let before = rt.shellScreenOf().editCaret
    discard rt.handleToken("Z", 0)
    let typed = rt.shellScreenOf()
    ck typed.editCaret.shown
    ck typed.editCaret.row == before.row
    ck typed.editCaret.col == before.col + 1
    ck typed.cellAt(typed.editCaret.row, typed.editCaret.col - 1) == "Z"
    ck typed.cellAt(typed.editCaret.row, typed.editCaret.col) == "f"
    discard rt.handleToken(RightKey, 0)
    let moved = rt.shellScreenOf()
    ck moved.editCaret.col == before.col + 2
    ck moved.cellAt(moved.editCaret.row, moved.editCaret.col) == "n"
    # Down a line: the row moves, the caret on the second line's text.
    discard rt.handleToken("\x1b[B", 0)
    let down = rt.shellScreenOf()
    ck down.editCaret.row == before.row + 1

  test "another pane with the focus, or the omnibar open, has no editor caret":
    let rt = editingRuntime()
    ck rt.shellScreenOf().editCaret.shown
    # F6, the CUA base's way off an editor whose Tab indents.
    discard rt.handleToken(F6, 0)
    let (_, focused) = rt.focus.focusedPane()
    ck focused != paneEditor
    ck not rt.shellScreenOf().editCaret.shown
    discard rt.focus.focusPaneKind(paneEditor)
    ck rt.shellScreenOf().editCaret.shown
    # The omnibar owns the caret while it is open.
    discard rt.handleToken(F1, 0)
    ck rt.app.omnibar.isOpen
    ck not rt.shellScreenOf().editCaret.shown
    rt.app.omnibar.close()
    ck rt.shellScreenOf().editCaret.shown

  test "Insert toggles overwrite: a block, and typing replaces characters":
    let rt = editingRuntime()
    ck not rt.app.editSession.overwrite
    discard rt.handleToken(InsertKey, 0)
    ck rt.app.editSession.overwrite
    let over = rt.shellScreenOf().editCaret
    ck over.shown
    ck over.blockShape
    # "fn" is replaced, not pushed right.
    discard rt.handleToken("X", 0)
    discard rt.handleToken("Y", 0)
    ck rt.editorLine(1) == "XY main() {"
    ck rt.shellScreenOf().editCaret.col == over.col + 2
    # A REPLACEMENT IS UNDONE AS ONE: the typing groups into one undo step,
    # and the undo gives back the characters it replaced.
    discard rt.handleToken("\x1a", 0)
    ck rt.editorLine(1) == "fn main() {"
    # At the end of a line overwrite inserts — it never joins lines.
    discard rt.handleToken(EndKey, 0)
    discard rt.handleToken("!", 0)
    ck rt.editorLine(1) == "fn main() {!"
    ck rt.editorLine(2) == "    println!(\"hi\");"
    # Insert again: a bar, and typing inserts.
    discard rt.handleToken(InsertKey, 0)
    ck not rt.app.editSession.overwrite
    ck not rt.shellScreenOf().editCaret.blockShape
    discard rt.handleToken("\x1b[H", 0)
    discard rt.handleToken("Q", 0)
    ck rt.editorLine(1) == "Qfn main() {!"

  test "the bytes: vim's blinking bar and block at the cell, and the restore":
    # CUP is 1-based; the shape comes first, the show last.
    ck editorCaretBytes(3, 7, blockShape = false, shapes = true) ==
       "\x1b[5 q\x1b[4;8H\x1b[?25h"
    ck editorCaretBytes(0, 0, blockShape = true, shapes = true) ==
       "\x1b[1 q\x1b[1;1H\x1b[?25h"
    # A terminal not known to shape its cursor: hidden, the caret drawn.
    ck editorCaretBytes(3, 7, blockShape = false, shapes = false) ==
       HideCursorBytes
    ck CursorShapeRestoreBytes == "\x1b[0 q"

  test "where the cursor is not shaped, the caret is drawn into its cell":
    let rt = editingRuntime()
    rt.app.caretDrawn = true
    let screen = rt.shellScreenOf()
    let c = screen.editCaret
    ck c.shown
    var underlined = false
    var col = 0
    for span in screen.styledRows[c.row]:
      let w = span.text.toRunes.len
      if c.col >= col and c.col < col + w:
        underlined = span.style.underline
      col += w
    ck underlined

suite "Edit mode's toolbar":

  test "Edit mode carries the project's Build and Run, and no debugger control":
    let rt = editingRuntime()
    let screen = rt.shellScreenOf()
    ck screen.topBar.editSurface
    var ids: seq[string] = @[]
    for c in screen.topBar.editCommands: ids.add c.id
    ck ids == @["build-image", "run-image"]
    ck screen.segmentsOf(tpEditCommand) == 2
    ck screen.segmentsOf(tpControl) == 0
    ck screen.segmentsOf(tpStop) == 0
    let mode = screen.topBarLayout.effectiveIcons
    let build = screen.topBar.editCommands[0]
    ck screen.row0.contains(" " & editCommandGlyph(build, mode) & " ")
    # The debugger's faces are not on the row (Continue's is Run's, so it is
    # not one of the faces checked).
    for c in TransportControls:
      if c.id != "continue":
        ck not screen.row0.contains(" " & c.glyphFor(mode) & " ")
    # Build runs the project's conventional command.
    ck build.enabled
    ck build.commandLine == "cargo build"

  test "Ctrl+F5 switches the bar with the mode, both ways":
    let rt = editingRuntime()
    discard rt.handleToken(CtrlF5, 0)
    ck rt.app.modes.product == pmDebug
    let debug = rt.shellScreenOf()
    ck not debug.topBar.editSurface
    ck debug.segmentsOf(tpEditCommand) == 0
    ck debug.segmentsOf(tpControl) > 0
    let mode = debug.topBarLayout.effectiveIcons
    ck debug.row0.contains(" " & TransportControls[0].glyphFor(mode) & " ")
    # And no editor caret on the read-only Debug source.
    ck not debug.editCaret.shown
    discard rt.handleToken(CtrlF5, 0)
    ck rt.app.modes.product == pmEdit
    let back = rt.shellScreenOf()
    ck back.topBar.editSurface
    ck back.segmentsOf(tpEditCommand) == 2
    ck back.segmentsOf(tpControl) == 0
    ck not back.row0.contains(" " & TransportControls[0].glyphFor(mode) & " ")

  test "a folder nothing recognises has no buttons at all":
    let rt = editingRuntime(@["notes.txt"])
    let screen = rt.shellScreenOf()
    ck screen.topBar.editSurface
    ck screen.topBar.editCommands.len == 0
    ck screen.segmentsOf(tpEditCommand) == 0
    ck screen.segmentsOf(tpControl) == 0

  test "a press on Build runs the command line in the project folder":
    let rt = editingRuntime()
    var started: seq[(string, string, string)] = @[]
    rt.editServices.startTask = proc(command, dir, task,
                                     matcher: string): BuildStartResult =
      started.add (command, dir, task)
      BuildStartResult(ok: true)
    rt.editServices.projectDir = proc(): string = Project
    let screen = rt.shellScreenOf()
    var at = -1
    for s in screen.topBarLayout.segments:
      if s.part == tpEditCommand and s.index == 0: at = s.col
    ck at >= 0
    discard rt.handleToken("\x1b[<0;" & $(at + 2) & ";1M", 0)
    discard rt.handleToken("\x1b[<0;" & $(at + 2) & ";1m", 0)
    ck started.len == 1
    if started.len == 1:
      ck started[0][0] == "cargo build"
      ck started[0][1] == Project
      ck started[0][2] == "Build"

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
