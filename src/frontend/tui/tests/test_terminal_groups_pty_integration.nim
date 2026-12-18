## test_terminal_groups_pty_integration.nim — Real PTY + `ct shell` + headless
## `TerminalGroupsVM` + IsoNim DOM integration test.
##
## Zero mocks on the process boundary: spawns real OS shells on real POSIX PTYs
## via `common/shell_session.nim` / `native_shell_host.nim`, executes the real
## `ct shell` command recording a child command's `SessionEvent`s, verifies the
## live PTY PID survives drag-reparenting across groups unchanged, and checks
## MockDOM rendering of `isonim_terminal_groups_view.nim`.

import std/[json, os, sequtils, strutils, tables, times, unittest]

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

var asserted = 0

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

      # Explicit tab close tears down only the closed tab's PTY.
      ck vm.closeTab(tab2.tabId)
      ck n1.pid == pidBefore
      ck vm.tabCount == 1

  test "ct shell one-off execution records child command SessionEvents and feeds ShellVM":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let tmpDir = getTempDir() / ("ct-shell-test-" & $getCurrentProcessId())
      createDir(tmpDir)
      defer:
        try: removeDir(tmpDir)
        except CatchableError: discard

      let reportFile = tmpDir / "events.jsonl"
      let rc = runCtShellCommand(@[
        "--report-file", reportFile,
        "--",
        "sh", "-c", "echo CT_SHELL_CHILD_OK",
      ])
      ck rc == 0
      ck fileExists(reportFile)

      let lines = readFile(reportFile).splitLines().filterIt(it.strip().len > 0)
      # VACUITY GUARD: ct shell must record working + ok SessionEvents for the child command.
      ck lines.len >= 2

      let vm = createShellVM()
      vm.receiveOutput("CT_SHELL_CHILD_OK\r\n")
      for line in lines:
        vm.receiveEvent(parseJson(line))

      ck vm.actions.len == 1
      ck vm.actions[0].kind == sakRecord
      ck vm.actions[0].status == sasOk
      ck "CT_SHELL_CHILD_OK" in vm.actions[0].command

      # Verify non-zero exit code is propagated and recorded as ErrorStatus.
      let errReport = tmpDir / "events-err.jsonl"
      let errRc = runCtShellCommand(@[
        "--report-file", errReport,
        "--",
        "sh", "-c", "exit 7",
      ])
      ck errRc == 7
      let errLines = readFile(errReport).splitLines().filterIt(it.strip().len > 0)
      ck errLines.len >= 2
      let lastEv = parseJson(errLines[^1])
      ck lastEv["status"].getStr == "ErrorStatus"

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
    check asserted >= 28
    echo "CHECKS: ", asserted
