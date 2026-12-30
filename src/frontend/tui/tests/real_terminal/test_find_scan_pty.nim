## test_find_scan_pty.nim — the in-document find's bounded scan
## (Find-And-Incremental-Search.md §3.11) in the shipped `codetracer-tui` on a
## REAL pseudo-terminal (TermAssert: a real pty, the screen read back through
## libvterm), under CUA in Edit mode over a project file larger than a
## keystroke's scan budget:
##
##   * the status line's count becomes exact, `k of N` with N the query's
##     occurrences in the file, with no further key: the loop carries the scan
##     on a frame at a time after the keystroke stopped at its budget.
##
## The keystroke itself stops inside the file (about 1.5 MB, three budgets),
## so without the loop's frames the count stays `i of n+` until the next key.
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
const ExpectedAssertions = 3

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
  WaitMs = 60_000
    ## The deadline a state wait gives up at — it only names what never
    ## happened; a wait that succeeds returns as soon as the state holds.
  Lines = 80_000
  Every = 800
  Query = "zebra"

proc bigText(): string =
  for i in 1 .. Lines:
    if i mod Every == 0: result.add "zebra_" & $i & " = " & $i & "\n"
    else: result.add "value_" & $i & " = " & $i & "\n"

let projectText = bigText()
let occurrences = projectText.count(Query)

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
  let state = getTempDir() / ("find-scan-pty-" & $getCurrentProcessId())
  removeDir(state)
  createDir(state)
  let project = state / "project"
  createDir(project)
  writeFile(project / "big.py", projectText)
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
    s.onScreen("value_1 = 1"))
  result = sess

proc quit(sess: var TuiTestSession) =
  sess.send(CtrlQ)
  discard sess.waitExit(initDuration(seconds = 30))
  sess.terminate()
  sess.close()

suite "the bounded scan on a real terminal (§3.11)":

  test "the count becomes exact with no further key":
    ck occurrences == Lines div Every
    var sess = openEdit()
    let (r0, c0) = sess.snap().findRow("value_1 = 1")
    sess.press(r0, c0)
    sess.send(CtrlF)
    discard sess.waitUntil("the find field", proc(s: Snapshot): bool =
      s.status.contains("value_1"))
    # The seed (the word at the caret) is selected, so typing replaces it.
    for ch in Query: sess.send($ch)
    let want = " of " & $occurrences
    let s = sess.waitUntil("the exact count `k of " & $occurrences & "`",
      proc(s: Snapshot): bool =
        let st = s.status
        st.contains(Query) and st.contains(want) and
          not st.contains(want & "+"))
    let st = s.status
    checkpoint st
    ck st.contains(want)
    ck not st.contains(want & "+")
    sess.quit()

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
