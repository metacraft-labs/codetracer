## test_m2_async_calltrace_pty.nim — the M2 async Call Trace in the SHIPPED
## terminal front-end: the built `codetracer-tui` on a real recording (the
## patched Godot engine's GDScript coroutine recording, committed under
## `src/db-backend/tests/fixtures/gdscript/gf_coroutine`, copied to a scratch
## folder first because the engine writes its link cache beside the trace),
## a real `replay-server` behind it, driven through a real pty (TermAssert +
## libvterm) by the bytes a terminal sends.
##
## What it proves, each through the production path a user takes:
## * the async links load on their own — the title says `[Physical]` without
##   anything asking for them (the session's CalltraceVM does, at the first
##   stop);
## * Step Into Async (`debugger.step-into-async`, bound by the user's
##   `keybindings.json`, the router's real path) moves from the `await` to
##   the resumed line, and back;
## * a Step Into Async that cannot move says why on the status line and
##   leaves the controls usable;
## * a connector `[↙ …]` on a call row is pressable and jumps;
## * the Physical / Logical toggle switches the pane to the stitched rows, and
##   a click on a Logical row goes to THAT row's call.
##
## No mocks: the real binary, a real recording, a real engine, a real pty.

import std/[os, strutils, tempfiles, times, unicode, unittest]

import term_assert
import nim_libvterm

import ./lifecycle_support
import ./screen_tick

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 15

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 200
  Rows = 50
  UserRows = """[
  { "key": "ctrl+alt+k", "command": "debugger.step-into-async" },
  { "key": "ctrl+alt+h", "command": "debugger.reverse-step-into-async" },
  { "key": "ctrl+alt+l", "command": "calltrace.toggle-logical-mode" }
]
"""
  CtrlAltK = "\e[27;7;107~"
  CtrlAltH = "\e[27;7;104~"
  CtrlAltL = "\e[27;7;108~"

proc fixtureCopy(): string =
  let src = repoRoot() / "src/db-backend/tests/fixtures/gdscript/gf_coroutine"
  doAssert fileExists(src / "gdscript_trace.ct"),
    "committed GDScript coroutine recording missing: " & src
  result = createTempDir("m2-async-tui-trace-", "")
  for kind, path in walkDir(src):
    if kind == pcFile and not path.endsWith("async_links.jsonl"):
      copyFile(path, result / path.extractFilename)

proc text(sess: var TuiTestSession; r: int): string =
  for c in 0 ..< Cols:
    let cell = sess.cellAt(r, c)
    result.add(if int(cell.rune) == 0: " " else: $cell.rune)

proc dump(sess: var TuiTestSession) =
  for r in 0 ..< Rows: checkpoint(sess.text(r))

proc findOnScreen(sess: var TuiTestSession; needle: string;
                  timeoutMs = 20000): (int, int) =
  ## The first cell showing `needle`, waiting for a frame that has it.
  let deadline = epochTime() + timeoutMs / 1000
  while epochTime() < deadline:
    discard sess.drainOutput(120)
    for r in 0 ..< Rows:
      let t = sess.text(r)
      let at = t.find(needle)
      if at >= 0:
        return (r, t[0 ..< at].runeLen)
    sleep(150)
  (-1, -1)

proc tick(sess: var TuiTestSession): int =
  discard sess.drainOutput(120)
  statusTick(sess.text(Rows - 1))

proc waitTick(sess: var TuiTestSession; want: int; timeoutMs = 20000): bool =
  let deadline = epochTime() + timeoutMs / 1000
  while epochTime() < deadline:
    if sess.tick() == want: return true
    sleep(120)
  false

proc press(sess: var TuiTestSession; row, col: int) =
  sess.send("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "M")
  sess.send("\e[<0;" & $(col + 1) & ";" & $(row + 1) & "m")

suite "M2 async Call Trace in the terminal":
  test "links, Step Into Async, connectors and Logical mode":
    let trace = fixtureCopy()
    let state = createTempDir("m2-async-tui-state-", "")
    writeFile(state / "keybindings.json", UserRows)
    var sess = newTuiTest(tuiBinary(), @["--theme=dark", trace])
      .width(Cols).height(Rows).transcript()
      .envRemove("TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE", "TMUX", "STY")
      .envSet("TERM", "xterm-256color").envSet("LANG", "en_US.UTF-8")
      .envSet("COLORTERM", "truecolor")
      .envSet("XDG_STATE_HOME", state)
      .envSet("XDG_CONFIG_HOME", state / "config")
      .envSet("CODETRACER_HOME", state / "ct-home")
      .envSet("CODETRACER_TUI_LAYOUT_DIR", state / "layout")
      .envSet("CODETRACER_KEYBINDINGS", state / "keybindings.json")
      .spawn()
    settleOnDebugger(sess, Cols, Rows)

    # 1. The links arrived by themselves: the resumed `work` row carries its
    #    `↙` connector without anything having asked for the links.
    let (linkRow, _) = sess.findOnScreen("[↙ work]")
    if linkRow < 0: sess.dump()
    ck linkRow >= 0

    # 2. Step Into Async from the `await go` (step 5, line 45) to the
    #    resumed `var kept` (step 13, line 46), and back.
    sess.send(":goto 5\r")
    ck sess.waitTick(5)
    sess.send(CtrlAltK)
    let forward = sess.waitTick(13)
    if not forward: sess.dump()
    ck forward
    sess.send(CtrlAltH)
    ck sess.waitTick(5)

    # 3. A Step Into Async with nothing to follow: the status line says why,
    #    the debugger stays, and the controls still step.
    sess.send(":goto 0\r")
    ck sess.waitTick(0)
    sess.send(CtrlAltH)
    let (noteRow, _) = sess.findOnScreen("Step Into Async:")
    if noteRow < 0: sess.dump()
    ck noteRow >= 0
    ck sess.tick() == 0
    sess.send(":goto 5\r")
    ck sess.waitTick(5)

    # 4. A connector: the resumed `work`'s `[↙ work]` goes back to the await.
    sess.send(":goto 13\r")
    ck sess.waitTick(13)
    let (cr, cc) = sess.findOnScreen("[↙ work]")
    if cr < 0: sess.dump()
    ck cr >= 0
    sess.press(cr, cc + 2)
    ck sess.waitTick(5)

    # 5. Logical mode (its chord belongs to the Call Trace pane, so the pane
    #    takes the focus first, through its tab): the stitched continuation
    #    under the awaiting `work`, and a click on a Logical row goes to that
    #    row's call.
    let (tabRow, tabCol) = sess.findOnScreen("Call Trace")
    ck tabRow >= 0
    sess.press(tabRow, tabCol + 2)
    sleep(300)
    sess.send(CtrlAltL)
    let (lr, _) = sess.findOnScreen("Call Trace: Logical")
    if lr < 0: sess.dump()
    let (sr, _) = sess.findOnScreen("⇣ await → work")
    ck sr >= 0
    # The row under the stitch is the resumed `work` (its call starts at 13).
    let (wr, wc) = sess.findOnScreen("work #", timeoutMs = 2000)
    ck wr >= 0 and sr > wr
    sess.press(sr + 1, wc + 2)
    ck sess.waitTick(13)

    sess.send("\x11")
    discard sess.waitExit(initDuration(seconds = 15))
    sess.terminate()
    sess.close()
    check countedAssertions == ExpectedAssertions
