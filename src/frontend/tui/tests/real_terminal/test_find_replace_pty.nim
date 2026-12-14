## test_find_replace_pty.nim — the terminal's find-and-replace in the shipped
## `codetracer-tui` on a REAL pseudo-terminal (TermAssert: a real pty, the
## screen read back through libvterm), in Edit mode over a real file, under
## CUA:
##
##   * the status line's one field switches between the query and `Replace: `
##     with Ctrl+H and Ctrl+F;
##   * Enter in the replace field replaces the current match and moves on,
##     Ctrl+Alt+Enter replaces every match;
##   * Alt+P toggles Preserve Case, shown as `[AB]` beside the count, and a
##     lower-case match then takes a lower-case replacement.
##
## EVERY WAIT IS ON THE SCREEN'S STATE, never on a clock. No mocks: the binary
## is the shipped one and the project is a real directory with a real file.

import std/[monotimes, os, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import term_assert
import nim_libvterm

import ./lifecycle_support

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 6

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 160
  Rows = 40
  StatusRow = Rows - 1
  CtrlF = "\e[102;5u"
  CtrlH = "\e[104;5u"
  AltP = "\e[112;3u"
  CtrlAltEnter = "\e[13;7u"
  Enter = "\r"
  CtrlQ = "\e[113;5u"
  Escape = "\e"
  WaitMs = 60_000
    ## The deadline a state wait gives up at — it only names what never
    ## happened; a wait that succeeds returns as soon as the state holds.

let projectText = "alpha = 1\nbeta = 2\nperimeter = 3\nperimeter_two = 4\n"

type Snapshot = seq[seq[Cell]]

proc snap(sess: var TuiTestSession): Snapshot =
  discard sess.drainOutput(80)
  for r in 0 ..< Rows:
    var row: seq[Cell] = @[]
    for c in 0 ..< Cols:
      row.add sess.cellAt(r, c)
    result.add row

proc text(s: Snapshot; r: int): string =
  for c in s[r]:
    result.add(if int(c.rune) == 0: " " else: $c.rune)

proc status(s: Snapshot): string = s.text(StatusRow).strip()

proc findRow(s: Snapshot; needle: string): (int, int) =
  for r in 0 ..< Rows - 1:
    let line = s.text(r)
    let at = line.find(needle)
    if at >= 0: return (r, line[0 ..< at].runeLen)
  (-1, -1)

proc onScreen(s: Snapshot; needle: string): bool = s.findRow(needle)[0] >= 0

proc press(sess: var TuiTestSession; row, col: int) =
  sess.send("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "M")
  sess.send("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "m")

proc waitUntil(sess: var TuiTestSession; what: string;
               cond: proc(s: Snapshot): bool): Snapshot =
  let deadline = getMonoTime() + initDuration(milliseconds = WaitMs)
  while getMonoTime() < deadline:
    result = sess.snap()
    if cond(result): return
  var dump = ""
  for r in 0 ..< Rows: dump.add result.text(r) & "\n"
  raise newException(AssertionFailedError, "never: " & what & "\n" & dump)

proc openEdit(): TuiTestSession =
  let state = getTempDir() / ("find-replace-pty-" & $getCurrentProcessId())
  removeDir(state)
  createDir(state)
  let project = state / "project"
  createDir(project)
  writeFile(project / "shapes.py", projectText)
  result = newTuiTest(tuiBinary(), @["--theme=dark", "--keymap=cua",
                                     "--edit", project])
    .width(Cols).height(Rows).transcript()
    .envRemove("TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE", "TMUX", "STY",
               "NERD_FONT", "NERDFONT", "COLORFGBG")
    .envSet("TERM", "xterm-256color").envSet("LANG", "en_US.UTF-8")
    .envSet("COLORTERM", "truecolor")
    .envSet("XDG_STATE_HOME", state)
    .envSet("XDG_CONFIG_HOME", state / "config")
    .envSet("CODETRACER_HOME", state / "ct-home")
    .envSet("CODETRACER_TUI_LAYOUT_DIR", state / "layout")
    .envSet("CT_TUI_PROBE_TIMEOUT_MS", "4000").spawn()
  var sess = result
  let deadline = getMonoTime() + initDuration(milliseconds = WaitMs)
  while getMonoTime() < deadline:
    discard sess.drainOutput(20)
    if sess.transcriptBytes().contains("\e[?u"): break
  # The kitty keyboard protocol, so Ctrl+H, Alt+P and Ctrl+Alt+Enter reach the
  # binary as themselves rather than as Backspace, Escape-p and Escape-Enter.
  sess.send("\e[?1u\e[?62;22c")
  discard sess.waitUntil("the editor", proc(s: Snapshot): bool =
    s.onScreen("beta = 2"))
  result = sess

proc quit(sess: var TuiTestSession) =
  sess.send(CtrlQ)
  discard sess.waitExit(initDuration(seconds = 30))
  sess.terminate()
  sess.close()

proc typeInto(sess: var TuiTestSession; text, want: string) =
  ## Characters typed one at a time, each waited for in the status line.
  var typed = ""
  for ch in text:
    typed.add ch
    sess.send($ch)
    let now = want & typed
    discard sess.waitUntil("the field holds `" & now & "`",
      proc(s: Snapshot): bool = s.status.contains(now))

suite "the terminal's replace field (operator decision (a))":

  test "Ctrl+H and Ctrl+F switch the field; Enter, Ctrl+Alt+Enter and Alt+P replace":
    var sess = openEdit()
    let (r0, c0) = sess.snap().findRow("alpha = 1")
    sess.press(r0, c0)                               # the caret on `alpha`
    sess.send(CtrlH)
    discard sess.waitUntil("the find field seeded with `alpha`",
      proc(s: Snapshot): bool = s.status.contains("alpha"))
    # The seed is selected, so typing replaces it.
    sess.typeInto("perimeter", "")
    discard sess.waitUntil("two matches", proc(s: Snapshot): bool =
      s.status.contains("of 2"))
    sess.send(CtrlH)                                 # the replacement's turn
    var s = sess.waitUntil("the replace field", proc(s: Snapshot): bool =
      s.status.contains("Replace: "))
    ck not s.status.contains("perimeter")
    sess.typeInto("Shape", "Replace: ")
    sess.send(Enter)                                 # replace one, move on
    s = sess.waitUntil("the first match replaced", proc(s: Snapshot): bool =
      s.onScreen("Shape = 3"))
    ck s.onScreen("perimeter_two = 4")
    sess.send(CtrlF)                                 # back to the query
    s = sess.waitUntil("the find field again", proc(s: Snapshot): bool =
      not s.status.contains("Replace: ") and s.status.contains("perimeter"))
    ck s.status.contains("1 of 1")
    sess.send(CtrlH)
    discard sess.waitUntil("the replace field keeps `Shape`",
      proc(s: Snapshot): bool = s.status.contains("Replace: Shape"))
    sess.send(AltP)                                  # Preserve Case on
    s = sess.waitUntil("Preserve Case shown", proc(s: Snapshot): bool =
      s.status.contains("AB"))
    ck s.status.contains("[AB]")
    sess.send(CtrlAltEnter)                          # replace every match
    s = sess.waitUntil("the rest replaced", proc(s: Snapshot): bool =
      s.onScreen("shape_two = 4"))
    # Preserve Case: the lower-case match takes a lower-case replacement.
    ck not s.onScreen("perimeter")
    ck s.status.contains("replaced 1")
    sess.quit()

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
