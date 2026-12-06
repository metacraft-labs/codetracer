## test_find_cua_pty.nim — CUA's find follows VS Code (Find-And-Incremental-
## Search.md OQ-F8, read off microsoft/vscode 856141378e) in the shipped
## `codetracer-tui` on a REAL pseudo-terminal (TermAssert: a real pty, the
## screen read back through libvterm), in Edit mode over a real file:
##
##   * a query that stops matching leaves the selection on the last match it
##     had (VS Code's `_moveToNextMatch` moves nothing when there is no
##     match), and `Escape` keeps it: reopened, `Ctrl+F` seeds the field from
##     that selection, not from the word at the caret where the search began.
##
## EVERY WAIT IS ON THE SCREEN'S STATE, never on a clock: the status line is
## polled until it holds (or a generous deadline names what never happened).
##
## No mocks: the binary is the shipped one and the project is a real directory
## with a real file the binary reads.

import std/[monotimes, os, strutils, times, unicode, unittest]
import ../../../../common/assertion_tally

import term_assert
import nim_libvterm

import ./lifecycle_support

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 2

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 160
  Rows = 40
  StatusRow = Rows - 1
  CtrlF = "\x06"
  CtrlQ = "\x11"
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
  let state = getTempDir() / ("find-cua-pty-" & $getCurrentProcessId())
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
  sess.send("\e[?62;22c")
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

suite "CUA's find follows VS Code on a real terminal (OQ-F8)":

  test "a query that stops matching keeps the last match, and Escape keeps it":
    var sess = openEdit()
    let (r0, c0) = sess.snap().findRow("beta = 2")
    sess.press(r0, c0)                               # the caret on `beta`
    sess.send(CtrlF)
    discard sess.waitUntil("the find field seeded with `beta`",
      proc(s: Snapshot): bool = s.status.contains("beta"))
    # The seed is selected, so typing replaces it.
    sess.typeInto("perimeter", "")
    sess.typeInto("zz", "perimeter")
    discard sess.waitUntil("no matches", proc(s: Snapshot): bool =
      s.status.contains("no matches"))
    sess.send(Escape)
    discard sess.waitUntil("the field closed", proc(s: Snapshot): bool =
      not s.status.contains("perimeterzz"))
    sess.send(CtrlF)
    let s = sess.waitUntil("the reopened field's seed", proc(s: Snapshot): bool =
      s.status.contains("perimeter") or s.status.contains("beta"))
    checkpoint s.status
    ck s.status.contains("perimeter")
    ck not s.status.contains("beta")
    sess.quit()

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
