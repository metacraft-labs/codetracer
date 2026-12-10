## test_clipboard_osc52_pty.nim — Tier 2: the clipboard of the shipped
## `codetracer-tui` on a REAL pty, as CodeTracer-TUI-Terminal-Adaptation.md
## §8 ("Clipboard, OSC 52") and §5.3 (`clipboard-osc52`) define it.
##
##   * A PASTE TAKES THE IN-APP REGISTER AND ASKS THE TERMINAL NOTHING. §8
##     rules the OSC 52 read (`ESC ] 52 ; c ; ?`) out — terminals prompt for
##     it or refuse it, and a read left unanswered would hold the paste — so
##     a paste writes no read to any terminal. Under the captured xterm and
##     foot personas, `Ctrl+V` in a writable buffer
##     writes no read and inserts what this session copied — AT ONCE: a key
##     typed right after `Ctrl+V` lands after the pasted text. (A paste held
##     for the terminal's answer let that key land before it; in a kitty or
##     Ghostty that asks the user, the key went to the permission prompt.)
##   * `clipboard-osc52` (`auto` / `on` / `off`, §5.3) GOVERNS WRITES ONLY.
##     foot is a terminal §3.2 lists as taking an OSC 52 write, so under
##     `auto` a copy writes `ESC ] 52 ; c ; <base64>`; with `off` in a
##     `[terminal "foot"]` section of the remembered file the same `Ctrl+C`
##     writes no OSC 52 at all, says the copy stayed inside CodeTracer, and
##     the paste still takes the register. `:set clipboard-osc52 on|off`
##     takes effect at once and is remembered.
##
## The project is opened with `--edit <project>` (what `ct edit --ui=tui`
## hands off to): a writable buffer with no recording and no engine, so the
## only conversation on the pty is the binary's and the terminal's.
##
## ## The one stand-in, and why it is not a mock
##
## The pty's other end is the PERSONA PEER (`persona_peer.nim`, §13.2): it
## answers the binary's start-up round with the bytes xterm 403 and foot
## 1.25.0 wrote back to it, captured inside those emulators, so the binary
## identifies the terminal as it does in the real one (foot as an OSC 52
## writer, xterm as not). The subject — the binary, its resolver, its paste,
## its frame epilogue — is real and untouched; `nim-libvterm` parses the
## screen and answers nothing, which is also what the peer does after the
## round: no clipboard answer is ever written to the binary.
##
## ## No skips
##
## A missing `build/bin/codetracer-tui` fails the first case by name;
## `just test-tui-real-terminal` builds it first.
##
## Helpers raise rather than `check` (`lifecycle_support.nim`'s rule): a
## `check` inside a proc does not fail its test.

import std/[base64, monotimes, os, strutils, times, unittest]
import ../../../../common/assertion_tally

import term_assert

import ./lifecycle_support
import ./persona_peer

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 29

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 170
  Rows = 40
    ## The Standard profile's band, as `test_real_edit_mode.nim` opens Edit
    ## mode: the file tree beside the editor, the status line on the last row.
  FrameTimeoutMs = 20000

  ProjectFile = "clipboard.txt"
  Register = "ZQXJ-from-the-register"
    ## Line 1, which each case selects and copies: what the in-app register
    ## holds once `Ctrl+C` has run.
  Target = "tail:"
    ## Line 2, shorter than line 1, so `Down` then `End` put the caret at its
    ## end.
  ProjectText = Register & "\n" & Target & "\n"
  Typed = "!"
    ## The key sent right after `Ctrl+V`.
  Pasted = Target & Register & Typed
    ## Line 2 after `Ctrl+V` then `!`: the register at the caret, the key
    ## typed after the paste behind it.

  ShiftEnd = "\e[1;2F"
    ## Shift+End, xterm's spelling: select to the line's end.
  Down = "\e[B"
  End = "\e[F"
  CtrlC = "\x03"
  CtrlV = "\x16"
  CtrlQ = "\x11"
    ## Ctrl+Q, the CUA base's quit (`q` is text in a buffer).
  F1 = "\eOP"
    ## F1 (`SS3 P`): the CUA base's command palette.
  Osc52 = "\e]52;"
    ## Every OSC 52 begins so: xterm's "Manipulate Selection Data",
    ## https://invisible-island.net/xterm/ctlseqs/ctlseqs.html#h3-Operating-System-Commands

# ---------------------------------------------------------------------------
# The bytes: what OSC 52 did the binary write?
# ---------------------------------------------------------------------------

type Osc52Seen = object
  ## One `ESC ] 52 ; <selection> ; <data>` from the transcript.
  selection: string
  data: string
    ## The base64 of a write, `?` for a read.

proc osc52Sequences(bytes: string): seq[Osc52Seen] =
  ## Every OSC 52 in `bytes`, ended by BEL or ST (or the end of the bytes).
  var at = bytes.find(Osc52)
  while at >= 0:
    var i = at + Osc52.len
    var body = ""
    while i < bytes.len and bytes[i] != '\a' and
          not (bytes[i] == '\e' and i + 1 < bytes.len and bytes[i + 1] == '\\'):
      body.add bytes[i]
      inc i
    let semi = body.find(';')
    result.add(if semi < 0: Osc52Seen(selection: body)
               else: Osc52Seen(selection: body[0 ..< semi],
                               data: body[semi + 1 .. ^1]))
    at = bytes.find(Osc52, i)

proc readsIn(bytes: string): int =
  ## How many OSC 52 READS (`data` = `?`, any selection) `bytes` holds.
  for s in osc52Sequences(bytes):
    if s.data == "?": inc result

proc writesIn(bytes: string): seq[string] =
  ## The payloads of the OSC 52 WRITES in `bytes`.
  for s in osc52Sequences(bytes):
    if s.data != "?": result.add s.data

# ---------------------------------------------------------------------------
# The session
# ---------------------------------------------------------------------------

var spawned = 0

proc scratch(tag: string): string =
  ## A directory of this case's own: the project, and every state root the
  ## binary could write (the remembered settings among them).
  inc spawned
  result = getTempDir() / ("clipboard-osc52-pty-" & $getCurrentProcessId() &
                           "-" & $spawned & "-" & tag)
  removeDir(result)
  createDir(result / "project")
  createDir(result / "layout")
  writeFile(result / "project" / ProjectFile, ProjectText)

proc preferencesPath(dir: string): string =
  ## The remembered settings (`tui-preferences`, beside the remembered layout:
  ## `CODETRACER_TUI_LAYOUT_DIR` below).
  dir / "layout" / "tui-preferences"

proc waitForScreen(sess: var TuiTestSession; what: string;
                   cond: proc(screen: string): bool;
                   timeoutMs = FrameTimeoutMs): string =
  ## Drain until the screen satisfies `cond`; raise naming what it held.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var last = ""
  while getMonoTime() < deadline:
    discard sess.drainOutput(40)
    last = sess.screenContents()
    if cond(last):
      return last
    if not sess.isAlive:
      raise newException(AssertionFailedError,
        "the binary exited before " & what & "; screen:\n" & last)
  raise newException(AssertionFailedError,
    "never: " & what & " within " & $timeoutMs & " ms; screen:\n" & last)

proc statusOf(screen: string): string =
  ## The status line: the screen's last row (`Screen.contents` joins all
  ## `Rows` rows with `\n`).
  let rows = screen.splitLines()
  if rows.len == 0: "" else: rows[^1].strip(leading = false)

proc waitForStatus(sess: var TuiTestSession; needle: string): string =
  ## The status line once it holds `needle`.
  statusOf(sess.waitForScreen("'" & needle & "' on the status line",
    proc(screen: string): bool = needle in statusOf(screen)))

proc rowWith(screen, needle: string): string =
  ## The first screen row holding `needle`, or "".
  for row in screen.splitLines():
    if needle in row:
      return row
  ""

proc openEditor(dir: string; p: Persona; term: string): TuiTestSession =
  ## `codetracer-tui --edit <project>` on a real pty whose other end answers
  ## the start-up round as `p`, once the project's file is on the screen.
  ##
  ## Blocked or set, never both (`lifecycle_support.tuiSession`'s rule).
  result = newTuiTest(tuiBinary(), @["--edit", dir / "project"])
    .width(Cols).height(Rows).transcript()
    .envRemove("COLORTERM", "TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE",
               "TMUX", "STY", "ZELLIJ", "KITTY_WINDOW_ID", "VTE_VERSION",
               "GHOSTTY_RESOURCES_DIR", "WEZTERM_EXECUTABLE",
               "SSH_CONNECTION", "SSH_TTY", "ACCESSIBLE",
               "CODETRACER_TUI_GLYPHS", "CODETRACER_TUI_MODERN_UNICODE",
               "CODETRACER_TUI_PROBE", "CODETRACER_TUI_AMBIGUOUS_WIDTH",
               "CODETRACER_TUI_COLORS", "CODETRACER_TUI_SCREEN_READER")
    .envSet("TERM", term).envSet("LANG", "en_US.UTF-8")
    .envSet("CT_TUI_PROBE_TIMEOUT_MS", "1500")
    .envSet("XDG_STATE_HOME", dir / "state")
    .envSet("XDG_CONFIG_HOME", dir / "config")
    .envSet("CODETRACER_HOME", dir / "ct-home")
    .envSet("CODETRACER_TUI_LAYOUT_DIR", dir / "layout")
    .carryRunMark()
    .spawn()
  discard result.serve(p)
  discard result.waitForScreen("the project's file",
    proc(screen: string): bool = Register in screen and Target in screen)

proc copyLineOne(sess: var TuiTestSession): string =
  ## Select line 1 (the caret opens at its start) and copy it. Answers the
  ## status line that says so.
  sess.send(ShiftEnd)
  sess.send(CtrlC)
  sess.waitForStatus("copied")

proc pasteAndType(sess: var TuiTestSession): string =
  ## Onto line 2's end, `Ctrl+V` and, in the same breath, `!`. Answers line
  ## 2's screen row once the register's text is in it.
  sess.send(Down)
  sess.send(End)
  sess.send(CtrlV)
  sess.send(Typed)
  let screen = sess.waitForScreen("the register pasted into line 2",
    proc(screen: string): bool = Register in rowWith(screen, Target))
  rowWith(screen, Target)

proc setFromPalette(sess: var TuiTestSession; line: string): string =
  ## `line` (`:set …`) run from the command palette (F1); answers the status
  ## line once it names the setting.
  sess.send(F1)
  discard sess.drainOutput(300)
  sess.send(line)
  discard sess.drainOutput(300)
  sess.send("\r")
  sess.waitForStatus("clipboard-osc52")

proc quit(sess: var TuiTestSession) =
  sess.send(CtrlQ)
  discard sess.waitExit(initDuration(seconds = 15))
  sess.terminate()
  sess.close()

# ---------------------------------------------------------------------------

suite "Terminal-Adaptation §8 on a real terminal: a paste asks the terminal nothing":

  test "the binary this suite tests exists":
    checkpoint("binary: " & tuiBinary())
    ck fileExists(tuiBinary())

  for (persona, term) in [(xterm(), "xterm-256color"), (foot(), "foot")]:
    test "Ctrl+V pastes the in-app register at once, with no OSC 52 read: " &
         persona.name:
      checkpoint(persona.provenance)
      var sess = openEditor(scratch(term), persona, term)
      try:
        discard sess.copyLineOne()
        # The copy WROTE to the terminal (§8's write, `auto`): the bytes the
        # binary sends are seen, so the read's absence below is not a blind
        # spot of the transcript.
        ck base64.encode(Register) in writesIn(sess.transcriptBytes())
        let row = sess.pasteAndType()
        checkpoint("line 2: " & row.strip)
        # The register, at the caret, before the key typed after `Ctrl+V`.
        ck Pasted in row
        # No read, in any selection, anywhere in the session.
        let bytes = sess.transcriptBytes()
        ck sess.transcriptDroppedBytes() == 0
        ck readsIn(bytes) == 0
        ck "\e]52;c;?" notin bytes
      finally:
        sess.quit()

suite "Terminal-Adaptation §5.3 on a real terminal: clipboard-osc52 governs the writes":

  test "foot under auto: Ctrl+C writes OSC 52":
    # The positive twin of the next case: the same persona, the same keys,
    # nothing remembered.
    var sess = openEditor(scratch("foot-auto"), foot(), "foot")
    try:
      let said = sess.copyLineOne()
      checkpoint("status: " & said)
      ck "inside CodeTracer only" notin said
      ck writesIn(sess.transcriptBytes()) == @[base64.encode(Register)]
    finally:
      sess.quit()

  test "[terminal \"foot\"] clipboard-osc52=off: Ctrl+C writes no OSC 52; the paste takes the register":
    let dir = scratch("foot-off")
    writeFile(preferencesPath(dir),
              "[terminal \"foot\"]\nclipboard-osc52=off\n")
    var sess = openEditor(dir, foot(), "foot")
    try:
      let said = sess.copyLineOne()
      checkpoint("status: " & said)
      ck "inside CodeTracer only" in said
      let row = sess.pasteAndType()
      checkpoint("line 2: " & row.strip)
      ck Pasted in row
      let bytes = sess.transcriptBytes()
      ck sess.transcriptDroppedBytes() == 0
      ck writesIn(bytes).len == 0
      ck readsIn(bytes) == 0
      ck Osc52 notin bytes
    finally:
      sess.quit()

  test ":set clipboard-osc52 on and off take effect at once and are remembered":
    # xterm 403 is not an OSC 52 writer by identity (§3.2: it refuses the
    # write by default), so under `auto` a copy says it stayed inside
    # CodeTracer; `on` says the terminal has it, `off` writes nothing.
    let dir = scratch("xterm-set")
    var sess = openEditor(dir, xterm(), "xterm-256color")
    try:
      let auto = sess.copyLineOne()
      checkpoint("auto: " & auto)
      ck "inside CodeTracer only" in auto

      let setOn = sess.setFromPalette(":set clipboard-osc52 on")
      checkpoint("set on: " & setOn)
      ck "clipboard-osc52 on" in setOn
      var mark = sess.transcriptBytes().len
      let copiedOn = sess.copyLineOne()
      checkpoint("on: " & copiedOn)
      ck "inside CodeTracer only" notin copiedOn
      ck writesIn(sess.transcriptBytes()[mark .. ^1]) ==
         @[base64.encode(Register)]

      let setOff = sess.setFromPalette(":set clipboard-osc52 off")
      checkpoint("set off: " & setOff)
      ck "clipboard-osc52 off" in setOff
      mark = sess.transcriptBytes().len
      let copiedOff = sess.copyLineOne()
      checkpoint("off: " & copiedOff)
      ck "inside CodeTracer only" in copiedOff
      let after = sess.transcriptBytes()[mark .. ^1]
      ck sess.transcriptDroppedBytes() == 0
      ck writesIn(after).len == 0
      ck readsIn(sess.transcriptBytes()) == 0
      # Remembered: the global line of the remembered file.
      let prefs = (if fileExists(preferencesPath(dir)):
                     readFile(preferencesPath(dir)) else: "")
      checkpoint("tui-preferences: " & prefs.replace("\n", " | "))
      ck "clipboard-osc52=off" in prefs
    finally:
      sess.quit()

whenEveryTestRan "the declared count was reached":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
