## test_real_editor_caret_and_toolbar.nim — Tier 2: the Edit-mode editor's
## caret and Edit mode's toolbar, on the SHIPPED BINARY in a real pty.
##
## The defects, as a user met them (`codetracer-tui --edit <folder>` in
## tmux): the terminal's cursor was hidden and parked at the bottom-right
## cell, so the editor had no caret at all; and the top bar showed the replay
## debugger's controls in Edit mode, where the desktop shows the project's
## Build and Run.
##
## Only a real terminal can say what the user sees of a caret: whether the
## cursor is SHOWN, where it RESTS once a frame is written, and its SHAPE and
## BLINK as the terminal decoded the DECSCUSR the binary wrote. libvterm (via
## TermAssert) decodes all four from the binary's bytes. The user asked for
## vim's caret: a thin bar while inserting, a block in overwrite mode (the
## Insert key), and the terminal's own default shape given back on exit and
## on a stop (DECSCUSR 0), so the last two cases read the raw transcript.
##
## ## The barrier is the screen, then the cursor
##
## Edit mode now leaves the terminal's cursor ON THE CARET after every frame,
## so `waitForCompleteFrame`'s bottom-right barrier cannot be used here (the
## binary's edit loop never rested there in a way that told one frame from
## the next anyway — see `test_real_edit_mode.nim`'s header). Each step waits
## for the screen to say what it is about to assert, and then for the cursor
## to reach the cell it is asserted at, with a deadline — and fails naming
## what it saw.
##
## ## It does not skip
##
## A missing `build/bin/codetracer-tui` fails by name.
##
## ## No mocks
##
## A compiled binary, a real pty, a real terminal state machine, a real
## directory on disk.

import std/[monotimes, options, os, posix, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import term_assert

import ./lifecycle_support

const ExpectedAssertions = 47

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 160
  Rows = 40
  TimeoutMs = 20000
  FirstLine = "[package]"
  CargoText = "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n"
  MainText = "fn main() {\n    println!(\"hi\");\n}\n"
  QuitByte = "\x11"
  CtrlF5 = "\x1b[15;5~"
  F6 = "\x1b[17~"
  ShiftF6 = "\x1b[17;2~"
  InsertKey = "\x1b[2~"
  RightKey = "\x1b[C"
  BlinkingBar = "\x1b[5 q"
  BlinkingBlock = "\x1b[1 q"
  ShapeRestore = "\x1b[0 q"

proc projectDir(name: string; cargo = true): string =
  ## A REAL project folder, built here: a Cargo package (which the shared
  ## Edit-mode toolbar model recognises — Build is `cargo build`), or a folder
  ## of notes nothing recognises.
  result = lifecycle_support.repoRoot() / "test-logs" / name
  removeDir(result)
  createDir(result)
  if cargo:
    writeFile(result / "Cargo.toml", CargoText)
    createDir(result / "src")
    writeFile(result / "src" / "main.rs", MainText)
  else:
    writeFile(result / "notes.txt", "notes\n")

proc spawnEditor(dir: string): TuiTestSession =
  let state = lifecycle_support.repoRoot() / "test-logs" / "editor-caret-state"
  createDir(state)
  newTuiTest(tuiBinary(), @["--edit", dir])
    .width(Cols).height(Rows)
    .transcript()
    .envRemove("COLORTERM", "TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE",
               "TMUX")
    .envSet("TERM", "xterm-256color")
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
    $sess.cursorPosition() & " visible=" & $sess.cursorVisible() &
    " shape=" & $sess.cursorShape() & "; screen:\n" & sess.screenContents())

proc waitForText(sess: var TuiTestSession; needle: string) =
  sess.waitFor("'" & needle & "' on screen",
               proc(s: var TuiTestSession): bool =
                 s.screenContents().contains(needle))

proc cellOf(sess: var TuiTestSession; needle: string): (int, int) =
  ## The (row, col) of `needle`'s first cell on screen, or (-1, -1).
  let rows = sess.screenContents().splitLines()
  for r, line in rows:
    let at = line.find(needle)
    if at >= 0:
      return (r, line[0 ..< at].runeLen)
  (-1, -1)

proc rowText(sess: var TuiTestSession; row: int): string =
  let rows = sess.screenContents().splitLines()
  if row < rows.len: rows[row] else: ""

proc quit(sess: var TuiTestSession) =
  sess.send(QuitByte)
  discard sess.waitExit(initDuration(seconds = 10))

# ---------------------------------------------------------------------------

suite "the Edit-mode editor's caret, on a real terminal":

  test "the binary this lane tests exists":
    checkpoint("binary: " & tuiBinary())
    ck fileExists(tuiBinary())

  test "the caret is the terminal's cursor: a blinking bar at the insertion point":
    var sess = spawnEditor(projectDir("editor-caret-cargo"))
    try:
      sess.waitForText(FirstLine)
      let (row, col) = sess.cellOf(FirstLine)
      checkpoint("the first line at " & $(row, col))
      ck row > 0
      sess.waitFor("the cursor on the first character",
                   proc(s: var TuiTestSession): bool =
                     s.cursorVisible() and s.cursorPosition() == (row, col))
      ck sess.cursorVisible()
      ck sess.cursorPosition() == (row, col)
      ck sess.cursorShape() == csBar
      ck sess.cursorBlink()
      # It FOLLOWS TYPING: a character in, the cursor one cell on, after it.
      sess.send("Z")
      sess.waitForText("Z" & FirstLine)
      sess.waitFor("the cursor after the typed Z",
                   proc(s: var TuiTestSession): bool =
                     s.cursorPosition() == (row, col + 1))
      ck sess.cursorPosition() == (row, col + 1)
      # …AND MOVEMENT.
      sess.send(RightKey)
      sess.waitFor("the cursor one cell right",
                   proc(s: var TuiTestSession): bool =
                     s.cursorPosition() == (row, col + 2))
      ck sess.cursorPosition() == (row, col + 2)
      ck sess.cursorVisible()
    finally:
      sess.quit()
      sess.close()

  test "another pane with the focus hides it; back in the editor it returns":
    var sess = spawnEditor(projectDir("editor-caret-cargo"))
    try:
      sess.waitForText(FirstLine)
      let (row, col) = sess.cellOf(FirstLine)
      sess.waitFor("the cursor on the caret",
                   proc(s: var TuiTestSession): bool =
                     s.cursorVisible() and s.cursorPosition() == (row, col))
      ck sess.cursorVisible()
      sess.send(F6)
      sess.waitFor("the cursor hidden with the focus off the editor",
                   proc(s: var TuiTestSession): bool = not s.cursorVisible())
      ck not sess.cursorVisible()
      sess.send(ShiftF6)
      sess.waitFor("the cursor back on the caret",
                   proc(s: var TuiTestSession): bool =
                     s.cursorVisible() and s.cursorPosition() == (row, col))
      ck sess.cursorVisible()
      ck sess.cursorPosition() == (row, col)
    finally:
      sess.quit()
      sess.close()

  test "Insert: a blinking block, typing replaces, Insert again: the bar":
    let dir = projectDir("editor-caret-cargo")
    var sess = spawnEditor(dir)
    try:
      sess.waitForText(FirstLine)
      let (row, col) = sess.cellOf(FirstLine)
      sess.send(InsertKey)
      sess.waitFor("a block cursor",
                   proc(s: var TuiTestSession): bool =
                     s.cursorShape() == csBlock and s.cursorVisible())
      ck sess.cursorShape() == csBlock
      ck sess.cursorBlink()
      ck sess.cursorPosition() == (row, col)
      sess.send("XY")
      sess.waitForText("XYackage]")
      ck not sess.screenContents().contains("XY[package]")
      sess.waitFor("the block after XY",
                   proc(s: var TuiTestSession): bool =
                     s.cursorPosition() == (row, col + 2))
      ck sess.cursorPosition() == (row, col + 2)
      sess.send(InsertKey)
      sess.waitFor("the bar again",
                   proc(s: var TuiTestSession): bool = s.cursorShape() == csBar)
      ck sess.cursorShape() == csBar
      sess.send("W")
      sess.waitForText("XYWackage]")
      ck sess.screenContents().contains("XYWackage]")
      # The shapes, as the binary wrote them: vim's blinking bar and block.
      let bytes = sess.transcriptBytes()
      ck bytes.contains(BlinkingBar)
      ck bytes.contains(BlinkingBlock)
      # Nothing was written to disk.
      ck readFile(dir / "Cargo.toml") == CargoText
    finally:
      sess.quit()
      sess.close()

  test "the terminal's default cursor shape is given back on exit":
    var sess = spawnEditor(projectDir("editor-caret-cargo"))
    try:
      sess.waitForText(FirstLine)
      sess.waitFor("the caret shown", proc(s: var TuiTestSession): bool =
        s.cursorVisible() and s.cursorShape() == csBar)
      sess.send(QuitByte)
      let code = sess.waitExit(initDuration(seconds = 30))
      discard sess.drainOutput(40)
      ck code.isSome
      let bytes = sess.transcriptBytes()
      let lastShape = max(bytes.rfind(BlinkingBar), bytes.rfind(BlinkingBlock))
      checkpoint("last caret shape at " & $lastShape & ", last restore at " &
                 $bytes.rfind(ShapeRestore) & " of " & $bytes.len)
      ck lastShape >= 0
      ck bytes.rfind(ShapeRestore) > lastShape
    finally:
      sess.close()

  test "and on a stop (SIGTSTP); the caret comes back on SIGCONT":
    var sess = spawnEditor(projectDir("editor-caret-cargo"))
    try:
      sess.waitForText(FirstLine)
      sess.waitFor("the caret shown", proc(s: var TuiTestSession): bool =
        s.cursorVisible() and s.cursorShape() == csBar)
      let before = sess.transcriptBytes().len
      sess.sendSignal(SIGTSTP)
      sess.waitFor("the shape restore after the stop",
                   proc(s: var TuiTestSession): bool =
                     s.transcriptBytes().find(ShapeRestore, before) >= 0)
      ck sess.transcriptBytes().find(ShapeRestore, before) >= 0
      let stopped = sess.transcriptBytes().len
      sess.sendSignal(SIGCONT)
      sess.waitFor("the caret back after the continue",
                   proc(s: var TuiTestSession): bool =
                     s.transcriptBytes().find(BlinkingBar, stopped) >= 0 and
                     s.cursorVisible() and s.cursorShape() == csBar)
      ck sess.cursorVisible()
      ck sess.cursorShape() == csBar
    finally:
      sess.quit()
      sess.close()

suite "Edit mode's toolbar, on a real terminal":

  test "Edit mode shows Build and Run, Debug mode the debugger controls":
    var sess = spawnEditor(projectDir("editor-toolbar-cargo"))
    try:
      sess.waitForText(FirstLine)
      let edit = sess.rowText(0)
      checkpoint("edit row 0: " & edit)
      # The faces, whichever the icon mode is (glyphs, or the labels).
      ck edit.contains(" ⚒ ") or edit.contains(" Build ")
      ck edit.contains(" ⏵ ") or edit.contains(" Run ")
      for face in ["↶", "↷", "⇣", "⇡", "⏴", "⏮", "■",
                   "Rev next", "Rev cont", "Continue", "Entry"]:
        ck not edit.contains(" " & face & " ")
      sess.send(CtrlF5)
      sess.waitForText("[DEBUG]")
      sess.waitFor("the debugger controls on row 0",
                   proc(s: var TuiTestSession): bool =
                     let r = s.rowText(0)
                     r.contains(" ↶ ") or r.contains(" Rev next "))
      let debug = sess.rowText(0)
      checkpoint("debug row 0: " & debug)
      ck debug.contains(" ↶ ") or debug.contains(" Rev next ")
      ck not (debug.contains(" ⚒ ") or debug.contains(" Build "))
      sess.send(CtrlF5)
      sess.waitForText("[EDIT]")
      sess.waitFor("Build back on row 0",
                   proc(s: var TuiTestSession): bool =
                     let r = s.rowText(0)
                     r.contains(" ⚒ ") or r.contains(" Build "))
      let back = sess.rowText(0)
      ck not (back.contains(" ↶ ") or back.contains(" Rev next "))
    finally:
      sess.quit()
      sess.close()

  test "a folder nothing recognises: no buttons, and no debugger controls":
    var sess = spawnEditor(projectDir("editor-toolbar-notes", cargo = false))
    try:
      sess.waitForText("notes")
      sess.waitForText("[EDIT]")
      let edit = sess.rowText(0)
      checkpoint("row 0: " & edit)
      ck not (edit.contains(" ⚒ ") or edit.contains(" Build "))
      ck not (edit.contains(" ↶ ") or edit.contains(" Rev next "))
    finally:
      sess.quit()
      sess.close()

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
