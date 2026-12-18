## test_terminal_groups_vm.nim — Headless unit suite for `TerminalGroupsVM`
##.
##
## LANE: `vm-unit`, `vm-unit-js`, and `vm-unit-wasm` (directory glob).
##
## Justified stand-in: `ShellHost` closures record `start`/`input`/`resize`/
## `stop` invocations and `TerminalProfileProbe.exeExists` provides deterministic
## per-OS executable tables so Linux, macOS, and Windows profile discovery can
## all be verified on any host OS. Real PTY PID survival across reparenting and
## real `ct shell` child-command recording are exercised separately in the
## native integration test (`test_terminal_groups_pty_integration.nim`).

import std/[json, sequtils, strutils, tables, unittest]
import ../../../../common/assertion_tally

import isonim/core/[owner, signals]

import ../../viewmodels/shell_vm
import ../../viewmodels/terminal_groups_vm

const
  ExpectedAssertions = 102
    ## Written from a run (C backend).
  JsOnlyAssertions = 4
    ## The Node discovery case's checks (JavaScript backend only).

var asserted = 0

template ck(condition: untyped) =
  inc asserted
  check condition

type
  HostTracker = ref object
    starts: Table[int, int]
    stops: Table[int, int]
    launchCommands: Table[int, string]
    launchArgs: Table[int, seq[string]]

proc makeHostFactory(tracker: HostTracker): proc(tab: TerminalTab): ShellHost =
  result = proc(tab: TerminalTab): ShellHost =
    let tid = tab.tabId
    let cmd = tab.launchSpec.command
    let args = tab.launchSpec.args
    ShellHost(
      start: proc(cols, rows: int): string =
        tracker.starts[tid] = tracker.starts.getOrDefault(tid) + 1
        tracker.launchCommands[tid] = cmd
        tracker.launchArgs[tid] = args
        "",
      input: proc(data: string) = discard,
      resize: proc(cols, rows: int) = discard,
      stop: proc() =
        tracker.stops[tid] = tracker.stops.getOrDefault(tid) + 1,
    )

proc mockProbe(osKind: TerminalOsKind; defaultShell: string;
               installed: openArray[(string, string)];
               ctPath = "/usr/local/bin/ct"): TerminalProfileProbe =
  var table = initTable[string, string]()
  for (k, v) in installed:
    table[k] = v
  TerminalProfileProbe(
    osKind: osKind,
    defaultShellEnv: defaultShell,
    ctExePath: ctPath,
    exeExists: proc(nameOrPath: string): string =
      table.getOrDefault(nameOrPath, ""),
  )

suite "cross-OS built-in profile discovery":
  test "Linux discovers $SHELL default, bash, zsh, fish, and ct shell":
    let probe = mockProbe(
      tokLinux,
      "/usr/bin/zsh",
      [
        ("/usr/bin/zsh", "/usr/bin/zsh"),
        ("bash", "/bin/bash"),
        ("zsh", "/usr/bin/zsh"),
        ("fish", "/usr/bin/fish"),
      ],
    )
    let profiles = discoverTerminalProfiles(probe)
    let ids = profiles.mapIt(it.id)
    ck ids == @["zsh", "bash", "fish", CtShellProfileId]
    ck profiles[0].isDefault
    ck profiles[0].label == "Zsh (Default)"
    ck profiles[^1].isCtShell
    ck profiles[^1].args == @["shell"]
    ck profiles[^1].command == "/usr/local/bin/ct"

  test "Linux custom $SHELL outside bash/zsh/fish is prepended as default":
    let probe = mockProbe(
      tokLinux,
      "/usr/local/bin/nu",
      [
        ("/usr/local/bin/nu", "/usr/local/bin/nu"),
        ("bash", "/bin/bash"),
      ],
    )
    let profiles = discoverTerminalProfiles(probe)
    let ids = profiles.mapIt(it.id)
    ck ids == @["default", "bash", CtShellProfileId]
    ck profiles[0].isDefault
    ck profiles[0].command == "/usr/local/bin/nu"
    ck "nu" in profiles[0].label

  test "macOS discovers default $SHELL, zsh, bash, fish, and ct shell":
    let probe = mockProbe(
      tokMacOS,
      "/bin/zsh",
      [
        ("/bin/zsh", "/bin/zsh"),
        ("zsh", "/bin/zsh"),
        ("bash", "/bin/bash"),
        ("fish", "/opt/homebrew/bin/fish"),
      ],
    )
    let profiles = discoverTerminalProfiles(probe)
    let ids = profiles.mapIt(it.id)
    ck ids == @["zsh", "bash", "fish", CtShellProfileId]
    ck profiles[0].isDefault
    ck profiles[^1].isCtShell

  test "Windows discovers pwsh, powershell, cmd, git-bash, wsl, and ct shell":
    let probe = mockProbe(
      tokWindows,
      "",
      [
        ("pwsh.exe", "C:\\Program Files\\PowerShell\\7\\pwsh.exe"),
        ("powershell.exe", "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"),
        ("cmd.exe", "C:\\Windows\\System32\\cmd.exe"),
        ("C:\\Program Files\\Git\\bin\\bash.exe", "C:\\Program Files\\Git\\bin\\bash.exe"),
        ("wsl.exe", "C:\\Windows\\System32\\wsl.exe"),
      ],
      ctPath = "C:\\CodeTracer\\ct.exe",
    )
    let profiles = discoverTerminalProfiles(probe)
    let ids = profiles.mapIt(it.id)
    ck ids == @["pwsh", "powershell", "cmd", "git-bash", "wsl", CtShellProfileId]
    ck profiles[0].isDefault
    ck profiles[0].label == "PowerShell 7 (Default)"
    ck profiles[^1].isCtShell
    ck profiles[^1].command == "C:\\CodeTracer\\ct.exe"
    ck profiles[^1].args == @["shell"]

  test "setProfiles always retains built-in ct shell profile":
    createRoot proc(dispose: proc()) =
      let vm = createTerminalGroupsVM(profiles = @[
        TerminalProfile(id: "bash", label: "Bash", command: "/bin/bash",
                        args: @["-i"], isDefault: true, available: true),
      ])
      vm.setProfiles(@[
        TerminalProfile(id: "zsh", label: "Zsh", command: "/bin/zsh",
                        args: @["-i"], isDefault: true, available: true),
      ])
      ck vm.profiles.val.anyIt(it.id == CtShellProfileId and it.isCtShell)
      ck vm.defaultProfileId.val == "zsh"
      dispose()

suite "launching tabs, right-click profile menu, and ct shell":
  test "adopts initial ShellVM, spawns default via '+', and launches ct shell profile":
    createRoot proc(dispose: proc()) =
      let tracker = HostTracker()
      let initialShell = createShellVM()
      let profiles = @[
        TerminalProfile(id: "bash", label: "Bash (Default)", command: "/bin/bash",
                        args: @["-i"], isDefault: true, available: true),
        TerminalProfile(id: "zsh", label: "Zsh", command: "/bin/zsh",
                        args: @["-i"], available: true),
        ctShellProfile("/opt/ct/bin/ct"),
      ]
      let vm = createTerminalGroupsVM(initialShellVM = initialShell,
                                      profiles = profiles)
      var activeAlias = initialShell
      vm.onActiveShellChanged = proc(s: ShellVM) =
        activeAlias = s
      vm.hostFactory = makeHostFactory(tracker)

      ck vm.groupCount == 1
      ck vm.tabCount == 1
      ck vm.tabById(0).shellVM == initialShell
      ck vm.tabById(0).paneId == PrimaryShellPaneId

      # Left-click '+' in group 1 spawns default profile and focuses it.
      let gid = vm.groups.val[0].groupId
      let tab1 = vm.createTerminal(groupId = gid)
      ck tab1.tabId == 1
      ck tab1.groupId == gid
      ck tab1.profileId == "bash"
      ck tab1.paneId == "shell:1"
      ck vm.activeTabId.val == 1
      ck activeAlias == tab1.shellVM
      tab1.shellVM.startShell(80, 24)
      ck tracker.starts.getOrDefault(1) == 1
      ck tracker.launchCommands.getOrDefault(1) == "/bin/bash"

      # Right-click '+' menu enumerates every available profile + Configure Profiles.
      let menu = vm.profileMenuItems(gid)
      ck menu.len == 5 # bash, zsh, ct shell, separator, Configure Profiles…
      ck menu[0].kind == tpmProfile and menu[0].profileId == "bash" and menu[0].isDefault
      ck menu[1].kind == tpmProfile and menu[1].profileId == "zsh"
      ck menu[2].kind == tpmProfile and menu[2].profileId == CtShellProfileId and menu[2].isCtShell
      ck menu[3].kind == tpmSeparator
      ck menu[4].kind == tpmConfigureProfiles and menu[4].label == ConfigureProfilesLabel
      # Nowhere to go yet (no Settings page): disabled, and says so.
      ck menu[4].disabled
      ck vm.triggerConfigureProfiles() == ConfigureProfilesUnavailable

      var configured = false
      vm.onConfigureProfiles = proc() = configured = true
      ck not vm.profileMenuItems(gid)[4].disabled
      ck vm.triggerConfigureProfiles() == ""
      ck configured and vm.configureProfilesTriggered == 2

      # Picking 'ct shell' profile launches with `ct shell` and receives session events.
      let ctTab = vm.createTerminal(groupId = gid, profileId = CtShellProfileId)
      ck ctTab.isCtShell
      ck ctTab.launchSpec.command == "/opt/ct/bin/ct"
      ck ctTab.launchSpec.args == @["shell"]
      ctTab.shellVM.startShell(80, 24)
      ck tracker.launchCommands.getOrDefault(ctTab.tabId) == "/opt/ct/bin/ct"
      ck tracker.launchArgs.getOrDefault(ctTab.tabId) == @["shell"]
      ctTab.shellVM.receiveOutput("(ct shell) $ ./app\r\nhello\r\n")
      ctTab.shellVM.receiveEvent(%*{
        "kind": "RecordingCommand",
        "status": "OkStatus",
        "actionId": 99,
        "command": "./app",
        "trace": {"recordingId": "rec-ct-001", "outputFolder": "/tmp/rec-ct-001"},
      })
      ck ctTab.shellVM.actions.len == 1
      ck ctTab.shellVM.recordedActions.len == 1
      dispose()

suite "drag-and-drop reparenting without PTY teardown":
  test "reparent to new group and merge into existing group preserves live ShellVM and scrollback":
    createRoot proc(dispose: proc()) =
      let tracker = HostTracker()
      let vm = createTerminalGroupsVM(profiles = defaultProfilesForOs(tokLinux))
      vm.hostFactory = makeHostFactory(tracker)

      let tabA = vm.createTerminal(profileId = "bash")
      let tabB = vm.createTerminal(groupId = tabA.groupId, profileId = CtShellProfileId)
      tabA.shellVM.startShell(80, 24)
      tabB.shellVM.startShell(80, 24)
      tabB.shellVM.receiveOutput("line-before-drag\r\nstill-alive\r\n")

      let g1 = tabA.groupId
      let liveShellRef = tabB.shellVM

      # Drag tabB onto a non-terminal panel / split -> creates a new group!
      let g2 = vm.reparentTabToNewGroup(tabB.tabId, layoutStackKey = "stack-2")
      ck not g2.isNil
      ck g2.groupId != g1
      ck vm.groupCount == 2
      ck vm.groupById(g1).tabIds == @[tabA.tabId]
      ck g2.tabIds == @[tabB.tabId]
      ck tabB.groupId == g2.groupId
      # Live PTY was NOT stopped or restarted and scrollback survived intact.
      ck tracker.stops.getOrDefault(tabB.tabId) == 0
      ck tracker.starts.getOrDefault(tabB.tabId) == 1
      ck tabB.shellVM == liveShellRef
      ck tabB.shellVM.state.val == sssRunning
      ck tabB.shellVM.lineText(0) == "line-before-drag"

      # Launching '+' in the new group adds a tab to g2, not g1.
      let tabC = vm.createTerminal(groupId = g2.groupId, profileId = "zsh")
      ck tabC.groupId == g2.groupId
      ck vm.groupById(g2.groupId).tabIds == @[tabB.tabId, tabC.tabId]

      # Drag tabA into g2 -> merges into g2 and prunes empty g1 without stopping tabA.
      ck vm.reparentTabToGroup(tabA.tabId, g2.groupId, insertIndex = 0)
      ck vm.groupCount == 1
      ck vm.groupById(g1).isNil
      ck vm.groupById(g2.groupId).tabIds == @[tabA.tabId, tabB.tabId, tabC.tabId]
      ck tracker.stops.getOrDefault(tabA.tabId) == 0
      ck tabA.shellVM.state.val == sssRunning

      # Reconciling GoldenLayout split stacks splits without teardown.
      vm.reconcileLayoutStacks(@[
        TerminalLayoutStackSnapshot(stackKey: "gl-left", tabIds: @[tabA.tabId],
                                    activeTabId: tabA.tabId),
        TerminalLayoutStackSnapshot(stackKey: "gl-right", tabIds: @[tabB.tabId, tabC.tabId],
                                    activeTabId: tabC.tabId),
      ])
      ck vm.groupCount == 2
      ck tracker.stops.getOrDefault(tabA.tabId) == 0
      ck tracker.stops.getOrDefault(tabB.tabId) == 0
      ck vm.groupByStackKey("gl-left").tabIds == @[tabA.tabId]
      ck vm.groupByStackKey("gl-right").tabIds == @[tabB.tabId, tabC.tabId]

      # Explicit close DOES tear down the PTY and prune empty groups.
      ck vm.closeTab(tabA.tabId)
      ck tracker.stops.getOrDefault(tabA.tabId) == 1
      ck vm.groupCount == 1
      ck vm.tabById(tabA.tabId).isNil
      dispose()

suite "closing tabs never leaves a dead shell (CTFEAT-M1 review finding 2)":
  test "the closed tab's shell is exited at once; the last close leaves a fresh tab 0":
    createRoot proc(dispose: proc()) =
      let tracker = HostTracker()
      let initial = createShellVM()
      let vm = createTerminalGroupsVM(profiles = defaultProfilesForOs(tokLinux),
                                      initialShellVM = initial)
      vm.hostFactory = makeHostFactory(tracker)
      var active: ShellVM = initial
      vm.onActiveShellChanged = proc(v: ShellVM) = active = v
      let tab0 = vm.tabById(0)
      ck tab0.shellVM == initial
      tab0.shellVM.host = makeHostFactory(tracker)(tab0)
      tab0.shellVM.startShell(80, 24)
      ck initial.state.val == sssRunning
      ck vm.closeTab(0)
      # The host's exit message may never come (its pane is gone): exited now.
      ck initial.state.val == sssExited
      ck initial.exitCode == ClosedTabExitCode
      let fresh = vm.tabById(0)
      ck not fresh.isNil
      ck fresh.shellVM != initial
      ck fresh.shellVM.state.val == sssIdle
      ck active == fresh.shellVM
      ck vm.tabCount == 1
      dispose()

  test "tab 0 closed while others live: a reopened Shell pane never shares a tab's shell":
    createRoot proc(dispose: proc()) =
      let tracker = HostTracker()
      let initial = createShellVM()
      let vm = createTerminalGroupsVM(profiles = defaultProfilesForOs(tokLinux),
                                      initialShellVM = initial)
      vm.hostFactory = makeHostFactory(tracker)
      var active: ShellVM = initial
      vm.onActiveShellChanged = proc(v: ShellVM) = active = v
      let other = vm.createTerminal(profileId = "zsh")
      ck vm.closeTab(0)
      ck vm.tabById(0).isNil
      ck active == other.shellVM           # the session's alias moved on
      # The desktop reopens View › Shell (component id 0) with the session's
      # current alias: another tab's shell must not be adopted.
      let reopened = vm.adoptInitialTab(active)
      ck reopened.tabId == 0
      ck reopened.shellVM != other.shellVM
      ck vm.tabCount == 2
      # An exited shell is never adopted either.
      ck vm.closeTab(0)
      ck vm.adoptInitialTab(initial).shellVM != initial
      dispose()

  test "ids another pane holds are skipped; a restored layout pane gets its own tab":
    createRoot proc(dispose: proc()) =
      let vm = createTerminalGroupsVM(profiles = defaultProfilesForOs(tokLinux))
      vm.tabIdTaken = proc(id: int): bool = id in [1, 2]
      let t = vm.createTerminal()
      ck t.tabId == 3
      let restored = vm.restoreTab(7)
      ck restored.tabId == 7
      ck restored.shellVM != t.shellVM
      ck vm.restoreTab(7) == restored
      let next = vm.createTerminal()
      ck next.tabId == 8
      dispose()

when defined(js):
  suite "profile discovery where Node runs (the Desktop's renderer)":
    test "the host's own shells, not a fixed Linux table":
      let probe = nativeProfileProbe()
      ck probe.hasLiveProbe
      let profiles = discoverNativeTerminalProfiles()
      ck profiles.anyIt(it.isCtShell)
      # bash is installed on the hosts the suite runs on: found by PATH, so
      # its command is the resolved file.
      let bash = profiles.filterIt(it.id == "bash")
      ck bash.len == 1 and bash[0].command.startsWith("/")
      # A shell that is not installed is not offered.
      ck probe.exeExists("definitely-not-a-shell-xyz") == ""

suite "the suite's own count":
  whenEveryTestRan "every assertion ran":
    echo "CHECKS: ", asserted
    when defined(js):
      check asserted == ExpectedAssertions + JsOnlyAssertions
    else:
      check asserted == ExpectedAssertions
