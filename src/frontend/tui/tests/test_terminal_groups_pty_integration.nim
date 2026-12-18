## test_terminal_groups_pty_integration.nim — Real PTY + `ct shell` + headless
## `TerminalGroupsVM` + IsoNim DOM integration test.
##
## Zero mocks on the process boundary: spawns real OS shells on real POSIX PTYs
## via `common/shell_session.nim` / `native_shell_host.nim`, executes the real
## `ct shell` command recording a child command's `SessionEvent`s, verifies the
## live PTY PID survives drag-reparenting across groups unchanged, and checks
## MockDOM rendering of `isonim_terminal_groups_view.nim`.
##
## THE MILESTONE'S SUITE. CTFEAT-M1's verification names
## `test_terminal_groups_vm_profiles_reparent_and_ct_shell`; it is this suite
## (real PTYs, reparenting, `ct shell`) together with
## `viewmodel/tests/unit/test_terminal_groups_vm.nim` (the ViewModel, every
## backend), `test_terminal_tabs_tui.nim` (the terminal's tabs, pressed) and
## `src/frontend/tests/shell_terminal_tabs_dom_test.nim` (the Desktop's Shell
## pane closed and reopened).

import std/[os, sequtils, strutils, tables, times, unittest]
when defined(posix):
  import std/posix

import isonim/core/[owner, signals]
import isonim/testing/mock_dom

import ../../../common/assertion_tally
import ../../../common/shell_session
import ../../../ct/shell_command
import ../../viewmodel/viewmodels/shell_vm
import ../../viewmodel/viewmodels/terminal_groups_vm
import ../../viewmodel/host/native_terminal_groups_host
import ../../viewmodel/views/isonim_terminal_groups_view
import ../../headless_app/pane_clicks

const ExpectedAssertions = 70
  ## Written from a run.

var asserted = 0

proc processAlive(pid: int): bool =
  ## Whether `pid` still runs (a zombie has exited and counts as gone).
  if pid <= 0: return false
  let stat = "/proc/" & $pid & "/stat"
  if fileExists(stat):
    try:
      let fields = readFile(stat).rsplit(')', maxsplit = 1)
      return not (fields.len == 2 and fields[1].strip.startsWith("Z"))
    except IOError:
      return false
  when defined(posix):
    posix.kill(Pid(pid), 0) == 0
  else:
    true

template ck(condition: untyped) =
  inc asserted
  check condition

proc waitUntil(shells: seq[NativeShell]; pred: proc(): bool;
               timeoutMs = 5000): bool =
  let deadline = epochTime() + float(timeoutMs) / 1000.0
  while epochTime() < deadline:
    for n in shells:
      discard n.pumpShell(20)
    if pred():
      return true
    sleep(15)
  for n in shells:
    discard n.pumpShell(20)
  pred()

proc screenContains(vm: ShellVM; needle: string): bool =
  for row in vm.shellRows(vm.lineCount):
    if needle in row.text:
      return true
  false

suite "TerminalGroupsVM real PTY reparenting, profile enumeration, and ct shell":
  test "live PTY PID survives drag-reparent to new group and merge into existing group":
    createRoot proc(dispose: proc()) =
      var shells: seq[NativeShell] = @[]
      var shellByTab = initTable[int, NativeShell]()
      defer:
        for n in shells:
          n.closeNativeShell()
        dispose()

      let bashPath = findExe("bash")
      ck bashPath.len > 0

      let profiles = discoverNativeTerminalProfiles()
      ck profiles.anyIt(it.id == CtShellProfileId and it.isCtShell)
      let vm = createTerminalGroupsVM(profiles = profiles)
      vm.hostFactory = proc(tab: TerminalTab): ShellHost =
        let n = wireNativeTerminalTab(tab, nil)
        shells.add n
        shellByTab[tab.tabId] = n
        tab.shellVM.host

      # Verify right-click profile menu enumerates built-in profiles + ct shell + Configure Profiles.
      let tab1 = vm.createTerminal(profileId = "bash")
      let g1 = tab1.groupId
      let menu = vm.profileMenuItems(g1)
      ck menu.anyIt(it.kind == tpmProfile and it.profileId == CtShellProfileId and it.isCtShell)
      ck menu.anyIt(it.kind == tpmConfigureProfiles and it.label == ConfigureProfilesLabel)

      let ctxMenu = terminalProfileContextMenu(menu, g1)
      ck ctxMenu.kind == cmkTerminalProfiles
      ck ctxMenu.entries.anyIt(it.action == caTerminalNewProfile and it.value == CtShellProfileId)
      ck ctxMenu.entries.anyIt(it.action == caTerminalConfigureProfiles)

      # Start live PTY in tab1 and verify echo + PID.
      tab1.shellVM.startShell(80, 24)
      let n1 = shellByTab[tab1.tabId]
      let pidBefore = n1.pid
      ck pidBefore > 0
      tab1.shellVM.sendInput("echo TERM_GROUP_LIVE_MARKER_1\n")
      ck waitUntil(shells, proc(): bool = tab1.shellVM.screenContains("TERM_GROUP_LIVE_MARKER_1"))

      # Launch second live terminal in the same group via default '+'.
      let tab2 = vm.createTerminal(groupId = g1)
      tab2.shellVM.startShell(80, 24)
      let n2 = shellByTab[tab2.tabId]
      let pid2Before = n2.pid
      ck pid2Before > 0
      ck pid2Before != pidBefore
      tab2.shellVM.sendInput("echo TERM_GROUP_TAB2_MARKER\n")
      ck waitUntil(shells, proc(): bool = tab2.shellVM.screenContains("TERM_GROUP_TAB2_MARKER"))

      # Drag-reparent tab1 into a brand-new group (drop onto non-terminal panel / split).
      let g2 = vm.reparentTabToNewGroup(tab1.tabId, layoutStackKey = "split-right")
      ck not g2.isNil and g2.groupId != g1
      ck vm.groupCount == 2
      # VACUITY GUARD: live PTY PID MUST survive drag-reparent unchanged!
      ck n1.pid == pidBefore
      ck tab1.shellVM.state.val == sssRunning
      ck tab1.shellVM.screenContains("TERM_GROUP_LIVE_MARKER_1")

      # Confirm the reparented PTY is still live and accepts new input.
      tab1.shellVM.sendInput("echo TERM_GROUP_AFTER_SPLIT\n")
      ck waitUntil(shells, proc(): bool = tab1.shellVM.screenContains("TERM_GROUP_AFTER_SPLIT"))
      ck n1.pid == pidBefore

      # Drag-reparent tab2 into g2 (merge into existing terminal group).
      ck vm.reparentTabToGroup(tab2.tabId, g2.groupId)
      ck vm.groupCount == 1
      ck n2.pid == pid2Before
      ck tab2.shellVM.state.val == sssRunning
      ck tab2.shellVM.screenContains("TERM_GROUP_TAB2_MARKER")

      # Explicit tab close tears down only the closed tab's PTY: its OS
      # process is gone (TP-AREQ4), tab1's is untouched.
      ck vm.closeTab(tab2.tabId)
      ck tab2.shellVM.state.val == sssExited
      ck n1.pid == pidBefore
      ck vm.tabCount == 1
      let gone = epochTime() + 10.0
      while processAlive(pid2Before) and epochTime() < gone:
        for n in shells: discard n.pumpShell(10)
        sleep(15)
      ck not processAlive(pid2Before)
      ck processAlive(pidBefore)

      # Closing the LAST tab leaves the group a fresh, idle tab 0 (never a
      # stopped shell for the session to show), and stops tab1's process.
      ck vm.closeTab(tab1.tabId)
      ck vm.tabCount == 1
      let fresh = vm.tabById(0)
      ck not fresh.isNil and fresh.shellVM != tab1.shellVM
      ck fresh.shellVM.state.val == sssIdle
      let gone1 = epochTime() + 10.0
      while processAlive(pidBefore) and epochTime() < gone1:
        for n in shells: discard n.pumpShell(10)
        sleep(15)
      ck not processAlive(pidBefore)

  test "ct shell -- <cmd>: its environment, no plain-command events, a private session dir":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let tmpDir = getTempDir() / ("ct-shell-test-" & $getCurrentProcessId())
      createDir(tmpDir)
      defer:
        try: removeDir(tmpDir)
        except CatchableError: discard
      let reportFile = tmpDir / "events.jsonl"
      let probe = tmpDir / "probe.txt"
      # An inherited socket must NOT reach the shell: `ct shell` listens on
      # none, and `ct record` would call it.
      putEnv("CODETRACER_SHELL_SOCKET", tmpDir / "inherited.sock")
      defer: delEnv("CODETRACER_SHELL_SOCKET")
      let rc = runCtShellCommand(@[
        "--report-file", reportFile, "--",
        "sh", "-c",
        "d=$(dirname \"$CODETRACER_SHELL_BASH_LOG_FILE\"); " &
        "printf '%s|%s|%s|%s\\n' \"$CODETRACER_SHELL_ACTIVE\" " &
        "\"${CODETRACER_SHELL_SOCKET:-none}\" \"$d\" " &
        "\"$(stat -c %a \"$d\")\" > " & quoteShell(probe)])
      ck rc == 0
      let fields = readFile(probe).strip.split('|')
      ck fields.len == 4
      ck fields[0] == "1"
      ck fields[1] == "none"
      # mkdtemp's private directory: mode 0700, named per session, and gone
      # once `ct shell` returned.
      ck fields[3] == "700"
      ck "codetracer-ct-shell-" in fields[2]
      ck not dirExists(fields[2])
      # A plain command is not a recording: nothing is reported for it.
      ck fileExists(reportFile)
      ck readFile(reportFile).strip.len == 0

      # Its exit status is `ct shell`'s.
      ck runCtShellCommand(@["--", "sh", "-c", "exit 7"]) == 7

  test "ct shell forwards SIGHUP to its child and still cleans up":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let tmpDir = getTempDir() / ("ct-shell-hup-" & $getCurrentProcessId())
      createDir(tmpDir)
      defer:
        try: removeDir(tmpDir)
        except CatchableError: discard
      let probe = tmpDir / "dir.txt"
      # The child sends `ct shell` (its parent: this process) the hangup a
      # closing terminal tab sends, then waits; `ct shell` must pass it on,
      # so the child ends now — not after 30 s — and the session directory
      # is removed on the way out.
      let started = epochTime()
      let rc = runCtShellCommand(@["--", "sh", "-c",
        "dirname \"$CODETRACER_SHELL_BASH_LOG_FILE\" > " & quoteShell(probe) &
        "; kill -HUP $PPID; sleep 30; echo NOT_REACHED"])
      let took = epochTime() - started
      checkpoint("rc " & $rc & " after " & $took & " s")
      ck took < 20.0
      ck rc != 0
      let dir = readFile(probe).strip
      ck dir.len > 0
      ck not dirExists(dir)

  test "ct shell trusts $XDG_RUNTIME_DIR only when it is private (SEC-895)":
    let tmpDir = getTempDir() / ("ct-shell-xdg-" & $getCurrentProcessId())
    createDir(tmpDir)
    defer:
      try: removeDir(tmpDir)
      except CatchableError: discard
    # Relative and empty: never used.
    ck not runtimeDirUsable("")
    ck not runtimeDirUsable("run/user/1000")
    # Wrong modes: group or other bits.
    let open755 = tmpDir / "open755"
    createDir(open755)
    setFilePermissions(open755, {fpUserRead, fpUserWrite, fpUserExec,
                                 fpGroupRead, fpGroupExec, fpOthersRead,
                                 fpOthersExec})
    ck not runtimeDirUsable(open755)
    let group710 = tmpDir / "group710"
    createDir(group710)
    setFilePermissions(group710, {fpUserRead, fpUserWrite, fpUserExec,
                                  fpGroupExec})
    ck not runtimeDirUsable(group710)
    # Private, owned, a real directory: used.
    let private700 = tmpDir / "private700"
    createDir(private700)
    setFilePermissions(private700, {fpUserRead, fpUserWrite, fpUserExec})
    ck runtimeDirUsable(private700)
    # A symlink to that private directory is not a directory under lstat.
    let link = tmpDir / "link"
    createSymlink(private700, link)
    ck not runtimeDirUsable(link)
    # A file is not a directory.
    writeFile(tmpDir / "file", "")
    setFilePermissions(tmpDir / "file", {fpUserRead, fpUserWrite})
    ck not runtimeDirUsable(tmpDir / "file")

    # End to end: with a rejected value the session directory is made under
    # the temp directory, never under the variable's directory.
    let saved = getEnv("XDG_RUNTIME_DIR")
    defer:
      if saved.len > 0: putEnv("XDG_RUNTIME_DIR", saved)
      else: delEnv("XDG_RUNTIME_DIR")
    for bad in ["run/user/relative", "", open755, link]:
      putEnv("XDG_RUNTIME_DIR", bad)
      ck sessionDirBase() == getTempDir()
    putEnv("XDG_RUNTIME_DIR", open755)
    # The session directory, as `ct shell` hands it to its command (the bash
    # line log lives in it unless the caller named one).
    let savedLog = getEnv("CODETRACER_SHELL_BASH_LOG_FILE")
    delEnv("CODETRACER_SHELL_BASH_LOG_FILE")
    defer:
      if savedLog.len > 0: putEnv("CODETRACER_SHELL_BASH_LOG_FILE", savedLog)
    let probe = tmpDir / "dir.txt"
    ck runCtShellCommand(@["--", "sh", "-c",
      "dirname \"$CODETRACER_SHELL_BASH_LOG_FILE\" > " & quoteShell(probe)]) == 0
    let made = readFile(probe).strip
    checkpoint("session directory: " & made)
    ck made.parentDir == getTempDir().normalizedPath
    ck not made.startsWith(open755)
    putEnv("XDG_RUNTIME_DIR", private700)
    ck sessionDirBase() == private700

  test "IsoNim shared DOM view renders terminal group tabs, '+' button, and profile menu":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = createTerminalGroupsVM(profiles = defaultProfilesForOs(tokLinux))
      let t1 = vm.createTerminal(profileId = "bash")
      let t2 = vm.createTerminal(groupId = t1.groupId, profileId = CtShellProfileId)
      ck t2.isCtShell

      let r = MockRenderer()
      let node = renderTerminalGroupPanel[MockRenderer, MockNode](
        r, vm, groupId = t1.groupId, showProfileMenu = true)
      proc dumpMock(n: MockNode): string =
        if n.isNil: return ""
        result.add "<" & n.tag
        for k, v in n.attributes:
          result.add " " & k & "=\"" & v & "\""
        result.add ">" & n.textContent
        for c in n.children:
          result.add dumpMock(c)
        result.add "</" & n.tag & ">"
      let html = dumpMock(node)
      ck "ct-terminal-group" in html
      ck "ct-terminal-add-btn" in html
      ck "data-ct-shell=\"true\"" in html
      ck "ct shell" in html
      ck ConfigureProfilesLabel in html

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: ", asserted
    check asserted == ExpectedAssertions
