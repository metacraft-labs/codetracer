## test_terminal_tabs_tui.nim — CTFEAT-M1 (TP-AREQ1/TP-AREQ2, K79): the
## terminal's Shell pane hosts a terminal tab GROUP, reached the way a user
## reaches it — mouse reports through `rt.handleToken`, the shipped routing
## (`routePaneClick` → the operation tables → `TuiSession.shellAct`), over a
## real recording's session and real PTYs.
##
## What it holds:
## - `+` opens a new terminal (a new PTY) and shows it; the header then draws
##   the group's tabs, each with its `×`.
## - A press on a tab's label shows that tab: the session's shell (`shellVM`,
##   what the keys reach) is that tab's, and typing reaches its PTY.
## - A press on `×` closes the tab and its PTY: the OS process is gone.
## - A right press on `+` opens the profile picker (with `ct shell`, and
##   "Configure Profiles…" disabled until settings exist); choosing `ct shell`
##   starts `ct shell` in a new tab.
## - `terminal.close-tab` from a key closes the ACTIVE tab; closing the last
##   tab leaves a fresh, live terminal rather than a dead pane.
##
## No mocks: the recording is `calc` (the shared fixture), the shells are real
## processes on real PTYs, `ct` is the checkout's own (on PATH).
##
## COUNTED ASSERTIONS (Verification-Harness-Traps §4c).

import std/[os, osproc, sequtils, strutils, times, unittest]
when defined(posix):
  import std/posix
import ../../../common/assertion_tally

import codetracer_embed

import ../app/runtime
import ../app/tui_app
import ../app/theme/capabilities
import ../app/views/shell_session_pane
import ../host/tui_session
import ./fixtures/fixture_provider

const ExpectedAssertions = 35
  ## Written from a run (see the end of the file).

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  Cols = 140
  Rows = 60
  Enter = "\r"
  WaitMs = 60_000

proc newRuntime(): TuiRuntime =
  let caps = resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"), initCapabilityFlags())
  result = newTuiRuntime(newTuiApp(), caps, Cols, Rows)
  discard result.enableLayoutBinding()
  result.refreshMenuForKeymap()

proc send(s: TuiSession; rt: TuiRuntime; token: string) =
  s.applyOutcome(rt, rt.handleToken(token, 0))

proc typeText(s: TuiSession; rt: TuiRuntime; text: string) =
  for ch in text:
    s.send(rt, $ch)

proc command(s: TuiSession; rt: TuiRuntime; line: string) =
  s.send(rt, ":")
  s.typeText(rt, line)
  s.send(rt, Enter)

proc sgr(code, row, col: int; release = false): string =
  "\x1b[<" & $code & ";" & $(col + 1) & ";" & $(row + 1) &
    (if release: "m" else: "M")

proc click(s: TuiSession; rt: TuiRuntime; row, col: int; right = false) =
  let code = if right: 2 else: 0
  s.send(rt, sgr(code, row, col))
  s.send(rt, sgr(code, row, col, release = true))

proc shows(vm: ShellVM; text: string): bool =
  for line in vm.firstKeptLine .. vm.lastLine:
    if text in vm.lineText(line):
      return true

proc pumpUntil(s: TuiSession; rt: TuiRuntime; cond: proc(): bool;
               what: string; ms = WaitMs) =
  let started = epochTime()
  while not cond():
    if (epochTime() - started) * 1000.0 > float(ms):
      checkpoint("waited " & $ms & " ms for " & what & "; the pane shows:\n" &
                 rt.shellPanePainted().join("\n"))
      fail()
      return
    discard s.pumpShell(rt)
    s.refresh(rt)
    sleep(20)

proc processAlive(pid: int): bool =
  ## Whether `pid` still exists (a zombie counts as gone: it ran its exit).
  if pid <= 0: return false
  when defined(posix):
    let stat = "/proc/" & $pid & "/stat"
    if fileExists(stat):
      try:
        let fields = readFile(stat).rsplit(')', maxsplit = 1)
        if fields.len == 2 and fields[1].strip.startsWith("Z"):
          return false
      except IOError:
        return false
      return true
    posix.kill(Pid(pid), 0) == 0
  else:
    true

proc ctDir(): string =
  let bin = fixture_provider.findCtBinary()
  doAssert bin.len > 0, "`ct` is not built (just build-once)"
  bin.parentDir

let fixture = resolveFixture("calc")
if fixture.outcome != foRecorded:
  echo missingPrereqMessage(fixture.spec, fixture.detail)
  quit(1)

let scratch = getTempDir() / "terminal-tabs-" & $getCurrentProcessId()
createDir(scratch / "ct-home")
writeFile(scratch / "ct-home" / ".codetracer-test-home", "")
putEnv("CODETRACER_HOME", scratch / "ct-home")
writeFile(scratch / "shellrc", "PS1='$ '\n")
putEnv("CODETRACER_SHELL_COMMAND",
       "bash --noprofile --rcfile " & scratch / "shellrc" & " -i")
# The profiles' default shell is bash (the discovery reads $SHELL), so a new
# tab and `ct shell` run one known shell on every machine.
putEnv("SHELL", findExe("bash"))
putEnv("PATH", ctDir() & PathSep & getEnv("PATH"))

let rt = newRuntime()
let s = openTuiSession(fixture.tracePath, viewportHeight = Rows - 8)
s.header(rt)
s.learnExtent()
rt.app.recordingOpener = proc(path: string): string = ""
rt.app.shellAct = proc(act: ShellAct): ShellActResult =
  s.shellAct(rt, act)
s.wireShell(proc(path: string): string = "")
s.refresh(rt)

proc tg(): TerminalGroupsVM = s.terminalGroupsVM

proc header(): tuple[area: CellArea; geo: ShellPaneGeometry] =
  let area = rt.shellPaneArea()
  (area, shellPaneGeometry(area))

suite "CTFEAT-M1 terminal tabs in the terminal's Shell pane":
  test "`+` opens a second terminal; its label and `×` are on the header":
    s.command(rt, "shell")
    s.refresh(rt)
    s.pumpUntil(rt, proc(): bool = s.shellVM.shows("$"), "tab 0's prompt")
    let tab0 = tg().tabById(0)
    ck not tab0.isNil
    ck tg().tabCount == 1
    let (area, geo) = header()
    ck geo.addCol >= 0
    s.click(rt, geo.headerRow, geo.addCol + 1)
    s.refresh(rt)
    ck tg().tabCount == 2
    let tab1 = tg().activeTab()
    ck not tab1.isNil and tab1.tabId != 0
    ck s.shellVM == tab1.shellVM
    s.pumpUntil(rt, proc(): bool = tab1.shellVM.state.val == sssRunning,
                "the new tab's shell")
    let spans = rt.app.shellPane.shellTabSpans(area)
    ck spans.len == 2
    ck spans.anyIt(it.tabId == 0 and not it.active)
    ck spans.anyIt(it.tabId == tab1.tabId and it.active)
    let painted = rt.shellPanePainted()
    checkpoint(painted.join("\n"))

  test "a press on a tab's label shows it; typing reaches its PTY":
    let (area, _) = header()
    let spans = rt.app.shellPane.shellTabSpans(area)
    let first = spans.filterIt(it.tabId == 0)[0]
    s.click(rt, header().geo.headerRow, first.labelCol + 1)
    s.refresh(rt)
    ck tg().activeTabId.val == 0
    ck s.shellVM == tg().tabById(0).shellVM
    s.typeText(rt, "echo BACK_ON_TAB_ZERO")
    s.send(rt, Enter)
    s.pumpUntil(rt, proc(): bool = s.shellVM.shows("BACK_ON_TAB_ZERO"),
                "the echo in tab 0")
    ck tg().tabById(0).shellVM.shows("BACK_ON_TAB_ZERO")
    let other = tg().allTabs().filterIt(it.tabId != 0)[0]
    ck not other.shellVM.shows("BACK_ON_TAB_ZERO")

  test "a press on `×` closes the tab and its PTY":
    let other = tg().allTabs().filterIt(it.tabId != 0)[0]
    let pid = s.shellPidOf(other.shellVM)
    ck processAlive(pid)
    let (area, geo) = header()
    let span = rt.app.shellPane.shellTabSpans(area).filterIt(
      it.tabId == other.tabId)[0]
    s.click(rt, geo.headerRow, span.closeCol)
    s.refresh(rt)
    ck tg().tabCount == 1
    ck tg().tabById(other.tabId).isNil
    ck other.shellVM.state.val == sssExited
    let deadline = epochTime() + 10.0
    while processAlive(pid) and epochTime() < deadline:
      discard s.pumpShell(rt)
      sleep(20)
    ck not processAlive(pid)
    ck rt.app.shellPane.shellTabSpans(header().area).len == 0

  test "right press on `+`: the profile picker; `ct shell` starts in a new tab":
    let (_, geo) = header()
    s.click(rt, geo.headerRow, geo.addCol + 1, right = true)
    ck rt.app.contextMenu.open
    ck rt.app.contextMenu.menu.kind == cmkTerminalProfiles
    let entries = rt.app.contextMenu.menu.entries
    let ctAt = entries.mapIt(it.value).find(CtShellProfileId)
    ck ctAt >= 0
    let configure = entries.filterIt(it.action == caTerminalConfigureProfiles)
    ck configure.len == 1 and not configure[0].enabled
    # Choose `ct shell` from the keyboard (bounded: a menu that does not
    # move its selection fails here, it does not hang the suite).
    var steps = 0
    while rt.app.contextMenu.open and rt.app.contextMenu.selected != ctAt and
          steps < entries.len + 2:
      s.send(rt, "\x1b[B")
      inc steps
    checkpoint("menu selection " & $rt.app.contextMenu.selected & " of " &
               $entries.len & " after " & $steps & " Down")
    ck rt.app.contextMenu.selected == ctAt
    s.send(rt, Enter)
    s.refresh(rt)
    ck not rt.app.contextMenu.open
    ck tg().tabCount == 2
    let ctTab = tg().activeTab()
    ck ctTab.isCtShell
    s.pumpUntil(rt, proc(): bool = ctTab.shellVM.shows("CodeTracer Shell active"),
                "the ct shell banner")
    s.typeText(rt, "echo \"$CODETRACER_SHELL_ACTIVE:${CODETRACER_SHELL_SOCKET:-nosocket}\"")
    s.send(rt, Enter)
    s.pumpUntil(rt, proc(): bool = ctTab.shellVM.shows("1:nosocket"),
                "ct shell's environment")
    ck ctTab.shellVM.shows("1:nosocket")

  test "`terminal.close-tab` from a key closes the active tab; the last leaves a live one":
    let ctTab = tg().activeTab()
    let ctPid = s.shellPidOf(ctTab.shellVM)
    discard rt.runOperationByName("terminal.close-tab")
    s.refresh(rt)
    ck tg().tabById(ctTab.tabId).isNil
    ck tg().tabCount == 1
    let deadline = epochTime() + 10.0
    while processAlive(ctPid) and epochTime() < deadline:
      discard s.pumpShell(rt)
      sleep(20)
    ck not processAlive(ctPid)
    # Close tab 0, the last one: the session gets a fresh terminal at once,
    # which starts as the pane shows it — never a stopped shell taking keys.
    let tab0Vm = tg().tabById(0).shellVM
    discard rt.runOperationByName("terminal.close-tab")
    s.refresh(rt)
    ck tg().tabCount == 1
    let fresh = tg().tabById(0)
    ck not fresh.isNil and fresh.shellVM != tab0Vm
    ck s.shellVM == fresh.shellVM
    s.pumpUntil(rt, proc(): bool = fresh.shellVM.state.val == sssRunning,
                "the fresh terminal")
    s.typeText(rt, "echo FRESH_TERMINAL_ALIVE")
    s.send(rt, Enter)
    s.pumpUntil(rt, proc(): bool = fresh.shellVM.shows("FRESH_TERMINAL_ALIVE"),
                "the fresh terminal's echo")
    ck fresh.shellVM.shows("FRESH_TERMINAL_ALIVE")

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: ", countedAssertions
    check countedAssertions == ExpectedAssertions
