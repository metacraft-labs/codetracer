## viewmodels/terminal_groups_vm.nim — Front-end-agnostic headless ViewModel
## for interactive terminal panels, terminal tab groups, OS profile discovery,
## `ct shell` launch plumbing, and drag-and-drop reparenting.
##
## Composes over multiple PLAT-61 `ShellVM` instances (`viewmodels/shell_vm.nim`)
## without duplicating `TermScreen`, action marks, or key routing. Every
## front-end (Desktop/Web, GPUI, TUI) projects its terminal tab groups, `+`
## buttons, right-click profile menus, and reparenting operations through this
## single reactive model.
##
## Pure apart from its signals and the optional native executable probe: compiles
## cleanly on C, JavaScript, and WebAssembly backends.

import std/[strutils, tables]

when not defined(js) and not defined(wasm32) and not defined(emscripten):
  import std/os

import isonim/core/[signals, owner]
import isonim/viewmodel

import ../store/replay_data_store
import ./shell_vm

export shell_vm

const
  ClosedTabExitCode* = 129
    ## The exit a closed tab's shell is marked with: a hangup (128 + SIGHUP),
    ## which is how its terminal ended it.
  CtShellProfileId* = "ct-shell"
  CtShellProfileLabel* = "ct shell"
  ConfigureProfilesLabel* = "Configure Profiles…"
  PrimaryShellPaneId* = "shell"

type
  TerminalOsKind* = enum
    tokLinux = "linux"
    tokMacOS = "macos"
    tokWindows = "windows"

  TerminalProfile* = object
    ## A launchable terminal profile (built-in per-OS shell, `ct shell`, or
    ## user-configured profile).
    id*: string
    label*: string
    command*: string
    args*: seq[string]
    extraEnv*: seq[(string, string)]
    isCtShell*: bool
    isDefault*: bool
    available*: bool

  TerminalProfileProbe* = object
    ## Injectable environment probe for deterministic cross-OS profile discovery.
    osKind*: TerminalOsKind
    defaultShellEnv*: string
    ctExePath*: string
    exeExists*: proc(nameOrPath: string): string {.closure.}

  TerminalLaunchSpec* = object
    ## Resolved process launch specification bound to a `TerminalTab`.
    profileId*: string
    command*: string
    args*: seq[string]
    cwd*: string
    extraEnv*: seq[(string, string)]
    isCtShell*: bool

  TerminalTab* = ref object
    ## One live interactive terminal tab backed by a PLAT-61 `ShellVM`.
    tabId*: int
    groupId*: int
    profileId*: string
    title*: string
    shellVM*: ShellVM
    launchSpec*: TerminalLaunchSpec
    paneId*: string
      ## Unique pane id for docking layouts (`"shell"` for the initial tab,
      ## `"shell:<tabId>"` for additional tabs so `ct-docking-layout` never
      ## encounters duplicate `PaneId`s).
    isCtShell*: bool

  TerminalGroup* = ref object
    ## One terminal tab group owning an ordered sequence of terminal tabs and
    ## one `+` launch control.
    groupId*: int
    tabIds*: seq[int]
    activeTabId*: int
    layoutStackKey*: string
      ## Optional front-end layout stack correlation key (e.g., GoldenLayout
      ## stack id or docking-tree stack path).

  TerminalProfileMenuItemKind* = enum
    tpmProfile
    tpmSeparator
    tpmConfigureProfiles

  TerminalProfileMenuItem* = object
    ## Descriptor for one row in the `+` button right-click context menu.
    kind*: TerminalProfileMenuItemKind
    profileId*: string
    label*: string
    isDefault*: bool
    isCtShell*: bool
    disabled*: bool

  TerminalLayoutStackSnapshot* = object
    ## Front-end layout snapshot of one stack containing terminal tabs, used to
    ## reconcile drag-and-drop gestures into `TerminalGroupsVM` without tearing
    ## down live PTYs.
    stackKey*: string
    tabIds*: seq[int]
    activeTabId*: int

  TerminalGroupsVM* = ref object of ViewModel
    ## Reactive state for interactive terminal groups across all front-ends.
    store*: ReplayDataStore
    groups*: Signal[seq[TerminalGroup]]
    activeGroupId*: Signal[int]
    activeTabId*: Signal[int]
    profiles*: Signal[seq[TerminalProfile]]
    defaultProfileId*: Signal[string]
    revision*: Signal[int]

    tabs*: Table[int, TerminalTab]
    nextGroupId: int
    nextTabId: int
    ctExePath*: string

    hostFactory*: proc(tab: TerminalTab): ShellHost {.closure.}
      ## Front-end hook that supplies the PTY `ShellHost` for a newly created
      ## `TerminalTab`, reading `tab.launchSpec`.
    openRecording*: proc(action: ShellAction): string {.closure.}
      ## Front-end hook propagated onto every tab's `ShellVM.openRecording`.
    onActiveShellChanged*: proc(vm: ShellVM) {.closure.}
      ## Notified whenever the active terminal tab changes so `session.shellVM`
      ## stays aliased to the active terminal.
    onConfigureProfiles*: proc() {.closure.}
    tabIdTaken*: proc(id: int): bool {.closure.}
      ## A front-end whose terminal tabs share an id space with other panes
      ## (the Desktop's `componentMapping[Content.Shell]`, which the agents'
      ## embedded terminals also use) answers which ids are taken; a new tab
      ## never gets one.
      ## Invoked when the user selects "Configure Profiles…" from the profile
      ## picker menu (opens Settings page).
    configureProfilesTriggered*: int

# ---------------------------------------------------------------------------
# Cross-OS Built-In Profile Discovery
# ---------------------------------------------------------------------------

proc currentHostOsKind*(): TerminalOsKind =
  when defined(windows):
    tokWindows
  elif defined(macosx):
    tokMacOS
  else:
    tokLinux

proc baseNameOfPath(path: string): string =
  ## Cross-platform basename extraction that handles both `/` and `\`.
  var s = path.strip()
  while s.len > 0 and (s[^1] == '/' or s[^1] == '\\'):
    s.setLen(s.len - 1)
  let slash = max(s.rfind('/'), s.rfind('\\'))
  result = if slash >= 0: s[slash + 1 .. ^1] else: s

proc stripExeSuffix(name: string): string =
  let lower = name.toLowerAscii()
  if lower.endsWith(".exe"):
    name[0 ..< name.len - 4]
  else:
    name

proc probeExe(probe: TerminalProfileProbe; candidate: string): string =
  if candidate.len == 0:
    return ""
  if probe.exeExists.isNil:
    return ""
  probe.exeExists(candidate)

proc ctShellProfile*(ctExePath = ""): TerminalProfile =
  let cmd = if ctExePath.len > 0: ctExePath else: "ct"
  TerminalProfile(
    id: CtShellProfileId,
    label: CtShellProfileLabel,
    command: cmd,
    args: @["shell"],
    extraEnv: @[("CODETRACER_SHELL_PROFILE", CtShellProfileId)],
    isCtShell: true,
    isDefault: false,
    available: true,
  )

proc discoverPosixProfiles(probe: TerminalProfileProbe;
                           order: openArray[(string, string)]): seq[TerminalProfile] =
  var found: seq[TerminalProfile] = @[]
  var defaultBase = ""
  var defaultResolved = ""

  if probe.defaultShellEnv.len > 0:
    defaultResolved = probeExe(probe, probe.defaultShellEnv)
    if defaultResolved.len == 0 and probe.defaultShellEnv.startsWith("/"):
      # If the probe didn't map the full path, try its basename.
      defaultResolved = probeExe(probe, baseNameOfPath(probe.defaultShellEnv))
    if defaultResolved.len > 0:
      defaultBase = stripExeSuffix(baseNameOfPath(defaultResolved)).toLowerAscii()
    else:
      defaultBase = stripExeSuffix(baseNameOfPath(probe.defaultShellEnv)).toLowerAscii()

  var matchedKnownDefault = false
  for (id, display) in order:
    let resolved = probeExe(probe, id)
    if resolved.len > 0:
      let isDef = (defaultBase.len > 0 and defaultBase == id)
      if isDef:
        matchedKnownDefault = true
      found.add TerminalProfile(
        id: id,
        label: (if isDef: display & " (Default)" else: display),
        command: (if isDef and defaultResolved.len > 0: defaultResolved else: resolved),
        args: @["-i"],
        isCtShell: false,
        isDefault: isDef,
        available: true,
      )

  # If `$SHELL` points to a shell outside {bash, zsh, fish} (e.g. nu, elvish,
  # tcsh, sh), prepend it as the user's default shell.
  if probe.defaultShellEnv.len > 0 and not matchedKnownDefault:
    let cmd = if defaultResolved.len > 0: defaultResolved else: probe.defaultShellEnv
    let shortName = if defaultBase.len > 0: defaultBase else: "shell"
    found.insert(TerminalProfile(
      id: "default",
      label: "Default Shell (" & shortName & ")",
      command: cmd,
      args: @["-i"],
      isCtShell: false,
      isDefault: true,
      available: true,
    ), 0)

  # Reorder so the default shell sits first if it was one of the known shells.
  var defaultIdx = -1
  for i, p in found:
    if p.isDefault:
      defaultIdx = i
      break
  if defaultIdx > 0:
    let defProf = found[defaultIdx]
    found.delete(defaultIdx)
    found.insert(defProf, 0)
  elif defaultIdx < 0:
    if found.len > 0:
      found[0].isDefault = true
      if not found[0].label.endsWith("(Default)"):
        found[0].label = found[0].label & " (Default)"
    else:
      let shPath = probeExe(probe, "sh")
      found.add TerminalProfile(
        id: "sh",
        label: "sh (Default)",
        command: (if shPath.len > 0: shPath else: "sh"),
        args: @["-i"],
        isCtShell: false,
        isDefault: true,
        available: true,
      )

  let ctResolved =
    if probe.ctExePath.len > 0: probe.ctExePath
    else:
      let foundCt = probeExe(probe, "ct")
      if foundCt.len > 0: foundCt else: "ct"
  found.add ctShellProfile(ctResolved)
  found

proc discoverWindowsProfiles(probe: TerminalProfileProbe): seq[TerminalProfile] =
  var found: seq[TerminalProfile] = @[]

  proc tryAny(candidates: openArray[string]): string =
    for c in candidates:
      let r = probeExe(probe, c)
      if r.len > 0:
        return r
    ""

  let pwsh = tryAny(["pwsh.exe", "pwsh"])
  if pwsh.len > 0:
    found.add TerminalProfile(
      id: "pwsh",
      label: "PowerShell 7",
      command: pwsh,
      args: @[],
      available: true,
    )

  let powershell = tryAny(["powershell.exe", "powershell"])
  if powershell.len > 0:
    found.add TerminalProfile(
      id: "powershell",
      label: "Windows PowerShell",
      command: powershell,
      args: @[],
      available: true,
    )

  let cmdExe = tryAny(["cmd.exe", "cmd"])
  if cmdExe.len > 0:
    found.add TerminalProfile(
      id: "cmd",
      label: "Command Prompt",
      command: cmdExe,
      args: @[],
      available: true,
    )

  let gitBash = tryAny([
    "C:\\Program Files\\Git\\bin\\bash.exe",
    "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
    "git-bash.exe",
    "bash.exe",
  ])
  if gitBash.len > 0:
    found.add TerminalProfile(
      id: "git-bash",
      label: "Git Bash",
      command: gitBash,
      args: @["--login", "-i"],
      available: true,
    )

  let wsl = tryAny(["wsl.exe", "wsl"])
  if wsl.len > 0:
    found.add TerminalProfile(
      id: "wsl",
      label: "WSL",
      command: wsl,
      args: @[],
      available: true,
    )

  if found.len > 0:
    found[0].isDefault = true
    found[0].label = found[0].label & " (Default)"
  else:
    found.add TerminalProfile(
      id: "cmd",
      label: "Command Prompt (Default)",
      command: "cmd.exe",
      args: @[],
      isDefault: true,
      available: true,
    )

  let ctResolved =
    if probe.ctExePath.len > 0: probe.ctExePath
    else:
      let foundCt = tryAny(["ct.exe", "ct"])
      if foundCt.len > 0: foundCt else: "ct"
  found.add ctShellProfile(ctResolved)
  found

proc discoverTerminalProfiles*(probe: TerminalProfileProbe): seq[TerminalProfile] =
  ## Discover installed OS-appropriate terminal profiles plus the built-in
  ## `ct shell` profile.
  case probe.osKind
  of tokLinux:
    discoverPosixProfiles(probe, [("bash", "Bash"), ("zsh", "Zsh"), ("fish", "Fish")])
  of tokMacOS:
    discoverPosixProfiles(probe, [("zsh", "Zsh"), ("bash", "Bash"), ("fish", "Fish")])
  of tokWindows:
    discoverWindowsProfiles(probe)

proc defaultProfilesForOs*(osKind: TerminalOsKind;
                           ctExePath = ""): seq[TerminalProfile] =
  ## Fallback profile set for non-native runtimes (JS/WASM) before a host
  ## supplies live OS discovery results.
  case osKind
  of tokLinux:
    @[
      TerminalProfile(id: "bash", label: "Bash (Default)", command: "bash",
                      args: @["-i"], isDefault: true, available: true),
      TerminalProfile(id: "zsh", label: "Zsh", command: "zsh",
                      args: @["-i"], available: true),
      TerminalProfile(id: "fish", label: "Fish", command: "fish",
                      args: @["-i"], available: true),
      ctShellProfile(ctExePath),
    ]
  of tokMacOS:
    @[
      TerminalProfile(id: "zsh", label: "Zsh (Default)", command: "zsh",
                      args: @["-i"], isDefault: true, available: true),
      TerminalProfile(id: "bash", label: "Bash", command: "bash",
                      args: @["-i"], available: true),
      TerminalProfile(id: "fish", label: "Fish", command: "fish",
                      args: @["-i"], available: true),
      ctShellProfile(ctExePath),
    ]
  of tokWindows:
    @[
      TerminalProfile(id: "pwsh", label: "PowerShell 7 (Default)", command: "pwsh",
                      args: @[], isDefault: true, available: true),
      TerminalProfile(id: "powershell", label: "Windows PowerShell",
                      command: "powershell.exe", args: @[], available: true),
      TerminalProfile(id: "cmd", label: "Command Prompt", command: "cmd.exe",
                      args: @[], available: true),
      TerminalProfile(id: "git-bash", label: "Git Bash", command: "bash.exe",
                      args: @["--login", "-i"], available: true),
      TerminalProfile(id: "wsl", label: "WSL", command: "wsl.exe",
                      args: @[], available: true),
      ctShellProfile(ctExePath),
    ]

when defined(js):
  proc jsHasNode(): bool {.importjs: """(typeof process !== 'undefined' &&
      !!(process.versions && process.versions.node) &&
      typeof require === 'function')@""".}
  proc jsPlatform(): cstring {.importjs: "String(process.platform)@".}
  proc jsEnv(name: cstring): cstring {.importjs: """((n) => {
      const v = process.env[n]; return v == null ? '' : String(v); })(#)""".}
  # The PATH search findExe does, with Node's fs: a path is taken as given
  # when it is a file; Windows tries PATHEXT's suffixes.
  proc jsFindExe(name: cstring): cstring {.importjs: """((name) => {
      try {
        const fs = require('fs'), path = require('path');
        const isFile = (p) => { try { return fs.statSync(p).isFile(); } catch (_) { return false; } };
        if (name.indexOf('/') >= 0 || name.indexOf('\\') >= 0)
          return isFile(name) ? name : '';
        const win = process.platform === 'win32';
        const exts = win ? (process.env.PATHEXT || '.EXE;.CMD;.BAT').split(';') : [''];
        for (const dir of (process.env.PATH || '').split(path.delimiter)) {
          if (!dir) continue;
          const hasExt = name.lastIndexOf('.') > 0;
          for (const ext of (win && !hasExt ? exts : [''])) {
            const p = path.join(dir, name + ext);
            if (isFile(p)) return p;
          }
        }
      } catch (_) {}
      return '';
    })(#)""".}

proc nativeProfileProbe*(ctExePath = ""): TerminalProfileProbe =
  ## Build a probe backed by the live host OS environment: on native builds
  ## through `std/os`, and in a JavaScript runtime with Node (the Desktop's
  ## renderer and main process) through `process` and `fs`. A runtime with
  ## neither (the Web build in a browser, the WASM core) gets an empty probe
  ## (`hasLiveProbe` false): its profiles come from its host.
  result.osKind = currentHostOsKind()
  result.ctExePath = ctExePath
  when defined(js):
    if jsHasNode():
      result.osKind = case $jsPlatform()
                      of "win32": tokWindows
                      of "darwin": tokMacOS
                      else: tokLinux
      result.defaultShellEnv =
        if result.osKind == tokWindows: $jsEnv("COMSPEC") else: $jsEnv("SHELL")
      result.exeExists = proc(nameOrPath: string): string =
        if nameOrPath.len == 0: "" else: $jsFindExe(cstring(nameOrPath))
  elif not defined(wasm32) and not defined(emscripten):
    result.defaultShellEnv = getEnv("SHELL")
    result.exeExists = proc(nameOrPath: string): string =
      if nameOrPath.len == 0:
        return ""
      if fileExists(nameOrPath):
        return nameOrPath
      findExe(nameOrPath)

proc hasLiveProbe*(probe: TerminalProfileProbe): bool =
  ## Whether `probe` can look at the host (else profiles are a fixed table).
  not probe.exeExists.isNil

proc discoverNativeTerminalProfiles*(ctExePath = ""): seq[TerminalProfile] =
  ## The installed shells of the host this runs on (see `nativeProfileProbe`),
  ## or, where nothing can be probed, the OS's usual set.
  let probe = nativeProfileProbe(ctExePath)
  if probe.hasLiveProbe:
    discoverTerminalProfiles(probe)
  else:
    defaultProfilesForOs(probe.osKind, ctExePath)

# ---------------------------------------------------------------------------
# Internal Helpers
# ---------------------------------------------------------------------------

proc bump(vm: TerminalGroupsVM) =
  vm.revision.val = vm.revision.val + 1

proc syncGroupsSignal(vm: TerminalGroupsVM; nextGroups: seq[TerminalGroup]) =
  vm.groups.val = nextGroups
  vm.bump()

proc profileById*(vm: TerminalGroupsVM; profileId: string): TerminalProfile =
  let list = vm.profiles.val
  if profileId.len > 0:
    for p in list:
      if p.id == profileId:
        return p
  let defId = vm.defaultProfileId.val
  if defId.len > 0:
    for p in list:
      if p.id == defId:
        return p
  for p in list:
    if p.isDefault:
      return p
  if list.len > 0:
    return list[0]
  ctShellProfile(vm.ctExePath)

proc effectiveDefaultProfileId(profiles: seq[TerminalProfile]): string =
  for p in profiles:
    if p.isDefault:
      return p.id
  if profiles.len > 0:
    return profiles[0].id
  CtShellProfileId

proc paneIdForTab*(tabId: int): string =
  if tabId == 0: PrimaryShellPaneId
  else: PrimaryShellPaneId & ":" & $tabId

proc isShellPaneId*(paneId: string): bool =
  paneId == PrimaryShellPaneId or paneId.startsWith(PrimaryShellPaneId & ":")

proc tabIdFromPaneId*(paneId: string): int =
  if paneId == PrimaryShellPaneId:
    return 0
  if paneId.startsWith(PrimaryShellPaneId & ":"):
    try:
      return parseInt(paneId[PrimaryShellPaneId.len + 1 .. ^1])
    except ValueError:
      return -1
  -1

proc makeTabTitle(vm: TerminalGroupsVM; profile: TerminalProfile): string =
  var base = profile.label
  const defSuffix = " (Default)"
  if base.endsWith(defSuffix):
    base = base[0 ..< base.len - defSuffix.len]
  if base.len == 0:
    base = "Shell"
  var count = 0
  for _, t in vm.tabs:
    if t.profileId == profile.id:
      inc count
  if count == 0:
    base
  else:
    base & " #" & $(count + 1)

proc launchSpecForProfile(profile: TerminalProfile; cwd: string): TerminalLaunchSpec =
  TerminalLaunchSpec(
    profileId: profile.id,
    command: profile.command,
    args: profile.args,
    cwd: cwd,
    extraEnv: profile.extraEnv,
    isCtShell: profile.isCtShell,
  )

proc notifyActiveShell(vm: TerminalGroupsVM) =
  if vm.onActiveShellChanged.isNil:
    return
  let tid = vm.activeTabId.val
  if tid >= 0 and vm.tabs.hasKey(tid):
    vm.onActiveShellChanged(vm.tabs[tid].shellVM)

proc wireTabCallbacks(vm: TerminalGroupsVM; tab: TerminalTab) =
  if not vm.openRecording.isNil and tab.shellVM.openRecording.isNil:
    tab.shellVM.openRecording = vm.openRecording
  if not vm.hostFactory.isNil and tab.shellVM.host.start.isNil:
    tab.shellVM.host = vm.hostFactory(tab)

# ---------------------------------------------------------------------------
# Queries
# ---------------------------------------------------------------------------

proc groupById*(vm: TerminalGroupsVM; groupId: int): TerminalGroup =
  for g in vm.groups.val:
    if g.groupId == groupId:
      return g
  nil

proc tabById*(vm: TerminalGroupsVM; tabId: int): TerminalTab =
  vm.tabs.getOrDefault(tabId, nil)

proc tabByPaneId*(vm: TerminalGroupsVM; paneId: string): TerminalTab =
  for _, t in vm.tabs:
    if t.paneId == paneId:
      return t
  nil

proc groupForTab*(vm: TerminalGroupsVM; tabId: int): TerminalGroup =
  let tab = vm.tabById(tabId)
  if tab.isNil:
    return nil
  vm.groupById(tab.groupId)

proc groupByStackKey*(vm: TerminalGroupsVM; stackKey: string): TerminalGroup =
  if stackKey.len == 0:
    return nil
  for g in vm.groups.val:
    if g.layoutStackKey == stackKey:
      return g
  nil

proc activeTab*(vm: TerminalGroupsVM): TerminalTab =
  vm.tabById(vm.activeTabId.val)

proc activeShellVM*(vm: TerminalGroupsVM): ShellVM =
  let tab = vm.activeTab()
  if not tab.isNil:
    return tab.shellVM
  nil

proc groupTabs*(vm: TerminalGroupsVM; groupId: int): seq[TerminalTab] =
  let g = vm.groupById(groupId)
  if g.isNil:
    return @[]
  for tid in g.tabIds:
    let t = vm.tabById(tid)
    if not t.isNil:
      result.add t

proc allTabs*(vm: TerminalGroupsVM): seq[TerminalTab] =
  for g in vm.groups.val:
    for tid in g.tabIds:
      let t = vm.tabById(tid)
      if not t.isNil:
        result.add t

proc groupCount*(vm: TerminalGroupsVM): int =
  vm.groups.val.len

proc tabCount*(vm: TerminalGroupsVM): int =
  vm.tabs.len

# ---------------------------------------------------------------------------
# Profile Management & Context Menu
# ---------------------------------------------------------------------------

proc setProfiles*(vm: TerminalGroupsVM; profiles: seq[TerminalProfile]) =
  ## Replace the available profile list (e.g. from OS discovery or settings).
  ## Ensures `ct shell` is always present.
  var next = profiles
  var hasCtShell = false
  for p in next:
    if p.isCtShell or p.id == CtShellProfileId:
      hasCtShell = true
      break
  if not hasCtShell:
    next.add ctShellProfile(vm.ctExePath)
  vm.profiles.val = next
  let curDef = vm.defaultProfileId.val
  var curStillPresent = false
  for p in next:
    if p.id == curDef:
      curStillPresent = true
      break
  if not curStillPresent:
    vm.defaultProfileId.val = effectiveDefaultProfileId(next)
  vm.bump()

proc setDefaultProfile*(vm: TerminalGroupsVM; profileId: string): bool =
  var list = vm.profiles.val
  var found = false
  for i in 0 ..< list.len:
    if list[i].id == profileId:
      found = true
  if not found:
    return false
  for i in 0 ..< list.len:
    list[i].isDefault = (list[i].id == profileId)
  vm.profiles.val = list
  vm.defaultProfileId.val = profileId
  vm.bump()
  true

proc profileMenuItems*(vm: TerminalGroupsVM; groupId = -1): seq[TerminalProfileMenuItem] =
  ## Build the right-click context menu items for a terminal group's `+`
  ## button: every available profile plus "Configure Profiles…".
  discard groupId
  let defId = vm.defaultProfileId.val
  for p in vm.profiles.val:
    if not p.available:
      continue
    result.add TerminalProfileMenuItem(
      kind: tpmProfile,
      profileId: p.id,
      label: p.label,
      isDefault: (p.id == defId or p.isDefault),
      isCtShell: p.isCtShell,
      disabled: false,
    )
  result.add TerminalProfileMenuItem(kind: tpmSeparator)
  result.add TerminalProfileMenuItem(
    kind: tpmConfigureProfiles,
    profileId: "",
    label: ConfigureProfilesLabel,
    isDefault: false,
    isCtShell: false,
    # Disabled until a front-end can open the profile settings (the Settings
    # page, CFG-AREQ1, sets `onConfigureProfiles`): an entry that opens
    # nothing must not look like one that works.
    disabled: vm.onConfigureProfiles.isNil,
  )

const ConfigureProfilesUnavailable* =
  "terminal profile settings are not available yet"
  ## What a front-end says when "Configure Profiles…" has nowhere to go.

proc triggerConfigureProfiles*(vm: TerminalGroupsVM): string =
  ## Open the profile settings; answers what the front-end should say: ""
  ## when they opened, else `ConfigureProfilesUnavailable`.
  inc vm.configureProfilesTriggered
  vm.bump()
  if vm.onConfigureProfiles.isNil:
    return ConfigureProfilesUnavailable
  vm.onConfigureProfiles()
  ""

# ---------------------------------------------------------------------------
# Tab & Group Lifecycle
# ---------------------------------------------------------------------------

proc adoptInitialTab*(vm: TerminalGroupsVM; existingShellVM: ShellVM;
                      profileId = ""; cwd = "";
                      layoutStackKey = ""): TerminalTab =
  ## Adopt an existing PLAT-61 `ShellVM` (typically `session.shellVM`) as
  ## tab `0` in group `1` so existing single-shell call sites remain intact.
  if vm.tabs.hasKey(0):
    return vm.tabs[0]
  let prof = vm.profileById(profileId)
  # A `ShellVM` another tab already owns (the session's active alias after
  # tab 0 was closed) is never adopted: two tabs sharing one shell would
  # close each other's process.
  var owned = false
  if not existingShellVM.isNil:
    for _, t in vm.tabs:
      if t.shellVM == existingShellVM:
        owned = true
        break
  let shellVm =
    if existingShellVM.isNil or owned or
       existingShellVM.state.val == sssExited:
      createShellVM(vm.store)
    else: existingShellVM
  let gid = vm.nextGroupId
  inc vm.nextGroupId
  let tab = TerminalTab(
    tabId: 0,
    groupId: gid,
    profileId: prof.id,
    title: vm.makeTabTitle(prof),
    shellVM: shellVm,
    launchSpec: launchSpecForProfile(prof, cwd),
    paneId: PrimaryShellPaneId,
    isCtShell: prof.isCtShell,
  )
  if vm.nextTabId <= 0:
    vm.nextTabId = 1
  vm.tabs[0] = tab
  vm.wireTabCallbacks(tab)
  var nextGroups = vm.groups.val
  nextGroups.add TerminalGroup(
    groupId: gid,
    tabIds: @[0],
    activeTabId: 0,
    layoutStackKey: layoutStackKey,
  )
  vm.activeGroupId.val = gid
  vm.activeTabId.val = 0
  vm.syncGroupsSignal(nextGroups)
  vm.notifyActiveShell()
  tab

proc createTerminal*(vm: TerminalGroupsVM; groupId = -1; profileId = "";
                     cwd = ""; title = "";
                     layoutStackKey = ""): TerminalTab =
  ## Launch a new interactive terminal tab in
  ## `groupId` (or the active group when `groupId < 0`, creating a new group
  ## if none exists) and immediately focus it.
  let prof = vm.profileById(profileId)
  var nextGroups = vm.groups.val
  var targetIdx = -1
  let wantedGid = if groupId >= 0: groupId else: vm.activeGroupId.val
  for i, g in nextGroups:
    if g.groupId == wantedGid:
      targetIdx = i
      break
  if targetIdx < 0 and nextGroups.len > 0 and groupId < 0:
    targetIdx = 0

  var gid: int
  if targetIdx < 0:
    gid = vm.nextGroupId
    inc vm.nextGroupId
    nextGroups.add TerminalGroup(
      groupId: gid,
      tabIds: @[],
      activeTabId: -1,
      layoutStackKey: layoutStackKey,
    )
    targetIdx = nextGroups.high
  else:
    gid = nextGroups[targetIdx].groupId

  while vm.tabs.hasKey(vm.nextTabId) or
        (not vm.tabIdTaken.isNil and vm.tabIdTaken(vm.nextTabId)):
    inc vm.nextTabId
  let tid = vm.nextTabId
  inc vm.nextTabId
  let tabTitle = if title.len > 0: title else: vm.makeTabTitle(prof)
  let shellVm = createShellVM(vm.store)
  let tab = TerminalTab(
    tabId: tid,
    groupId: gid,
    profileId: prof.id,
    title: tabTitle,
    shellVM: shellVm,
    launchSpec: launchSpecForProfile(prof, cwd),
    paneId: paneIdForTab(tid),
    isCtShell: prof.isCtShell,
  )
  vm.tabs[tid] = tab
  vm.wireTabCallbacks(tab)

  let g = TerminalGroup(
    groupId: nextGroups[targetIdx].groupId,
    tabIds: nextGroups[targetIdx].tabIds & @[tid],
    activeTabId: tid,
    layoutStackKey: nextGroups[targetIdx].layoutStackKey,
  )
  nextGroups[targetIdx] = g

  vm.activeGroupId.val = gid
  vm.activeTabId.val = tid
  vm.syncGroupsSignal(nextGroups)
  vm.notifyActiveShell()
  tab

proc restoreTab*(vm: TerminalGroupsVM; tabId: int; profileId = "";
                 cwd = ""): TerminalTab =
  ## A tab for a pane a saved layout brought back under id `tabId` (the
  ## Desktop's GoldenLayout state keeps one Shell item per terminal tab): a
  ## new terminal of `profileId` (the default when empty) in the active
  ## group, under that id, so each restored pane runs its own shell instead
  ## of all of them showing one. Answers the existing tab when there is one.
  if tabId <= 0:
    return vm.tabById(tabId)
  if vm.tabs.hasKey(tabId):
    return vm.tabs[tabId]
  let saved = vm.nextTabId
  vm.nextTabId = tabId
  let taken = vm.tabIdTaken
  vm.tabIdTaken = nil
  result = vm.createTerminal(profileId = profileId, cwd = cwd)
  vm.tabIdTaken = taken
  vm.nextTabId = max(saved, tabId + 1)

proc createTerminalGroup*(vm: TerminalGroupsVM; profileId = "";
                          cwd = ""; title = "";
                          layoutStackKey = ""): tuple[group: TerminalGroup, tab: TerminalTab] =
  ## Create a brand-new terminal tab group with one initial terminal tab.
  let gid = vm.nextGroupId
  inc vm.nextGroupId
  var nextGroups = vm.groups.val
  nextGroups.add TerminalGroup(
    groupId: gid,
    tabIds: @[],
    activeTabId: -1,
    layoutStackKey: layoutStackKey,
  )
  vm.groups.val = nextGroups
  let tab = vm.createTerminal(groupId = gid, profileId = profileId,
                              cwd = cwd, title = title)
  (vm.groupById(gid), tab)

proc activateTab*(vm: TerminalGroupsVM; tabId: int): bool =
  ## Focus `tabId` and its owning group, updating the active `ShellVM` alias.
  let tab = vm.tabById(tabId)
  if tab.isNil:
    return false
  var nextGroups = vm.groups.val
  var updated = false
  for i, g in nextGroups:
    if g.groupId == tab.groupId:
      nextGroups[i] = TerminalGroup(
        groupId: g.groupId,
        tabIds: g.tabIds,
        activeTabId: tabId,
        layoutStackKey: g.layoutStackKey,
      )
      updated = true
      break
  if not updated:
    return false
  vm.activeGroupId.val = tab.groupId
  vm.activeTabId.val = tabId
  vm.syncGroupsSignal(nextGroups)
  vm.notifyActiveShell()
  true

proc closeTab*(vm: TerminalGroupsVM; tabId: int; stopProcess = true): bool =
  ## Explicitly close a terminal tab, tearing down its PTY (when `stopProcess`
  ## is true) and pruning its group if it becomes empty.
  let tab = vm.tabById(tabId)
  if tab.isNil:
    return false
  if stopProcess and not tab.shellVM.isNil:
    tab.shellVM.stopShell()
    # The tab is gone: its VM is exited NOW — whether or not the host's exit
    # message ever reaches it (its pane may already be unmounted), and even
    # if its shell never started — so nothing routes keys to a session that
    # no longer exists, and no pane adopts it again (`adoptInitialTab`).
    if tab.shellVM.state.val != sssExited:
      tab.shellVM.receiveUpdate(exitMessage(ClosedTabExitCode))
  vm.tabs.del(tabId)

  var nextGroups: seq[TerminalGroup] = @[]
  var newActiveGroup = vm.activeGroupId.val
  var newActiveTab = vm.activeTabId.val

  for g in vm.groups.val:
    if g.groupId != tab.groupId:
      nextGroups.add g
      continue
    var kept: seq[int] = @[]
    var removedPos = -1
    for idx, id in g.tabIds:
      if id == tabId:
        removedPos = idx
      else:
        kept.add id
    if kept.len > 0:
      var nextGroupActive = g.activeTabId
      if nextGroupActive == tabId:
        let pickIdx = min(max(0, removedPos), kept.high)
        nextGroupActive = kept[pickIdx]
      nextGroups.add TerminalGroup(
        groupId: g.groupId,
        tabIds: kept,
        activeTabId: nextGroupActive,
        layoutStackKey: g.layoutStackKey,
      )
      if newActiveTab == tabId:
        newActiveGroup = g.groupId
        newActiveTab = nextGroupActive
    else:
      if newActiveGroup == g.groupId:
        newActiveGroup = -1
      if newActiveTab == tabId:
        newActiveTab = -1

  if newActiveTab < 0 and nextGroups.len > 0:
    newActiveGroup = nextGroups[0].groupId
    newActiveTab = nextGroups[0].activeTabId

  vm.activeGroupId.val = newActiveGroup
  vm.activeTabId.val = newActiveTab
  vm.syncGroupsSignal(nextGroups)
  if stopProcess and vm.tabs.len == 0:
    # THE LAST TAB CLOSED: the session gets a fresh, idle tab 0 (its shell
    # starts when a pane shows it), so reopening the Shell pane is a live
    # terminal again and the session's `shellVM` is never a stopped one.
    discard vm.adoptInitialTab(nil)
  else:
    vm.notifyActiveShell()
  true

# ---------------------------------------------------------------------------
# Drag-and-Drop Reparenting — Preserves Live PTY
# ---------------------------------------------------------------------------

proc reparentTabToGroup*(vm: TerminalGroupsVM; tabId: int;
                         targetGroupId: int; insertIndex = -1): bool =
  ## Move `tabId` into an existing terminal tab group `targetGroupId` (merging
  ## it into that group). Never stops or restarts the tab's live PTY or
  ## `ShellVM`. Prunes the source group if it becomes empty.
  let tab = vm.tabById(tabId)
  if tab.isNil:
    return false
  let targetGroup = vm.groupById(targetGroupId)
  if targetGroup.isNil:
    return false

  let oldGroupId = tab.groupId
  var nextGroups: seq[TerminalGroup] = @[]

  if oldGroupId == targetGroupId:
    # Reorder within the same group.
    for g in vm.groups.val:
      if g.groupId != targetGroupId:
        nextGroups.add g
        continue
      var ids: seq[int] = @[]
      for id in g.tabIds:
        if id != tabId:
          ids.add id
      let idx = if insertIndex < 0 or insertIndex > ids.len: ids.len else: insertIndex
      ids.insert(tabId, idx)
      nextGroups.add TerminalGroup(
        groupId: g.groupId,
        tabIds: ids,
        activeTabId: tabId,
        layoutStackKey: g.layoutStackKey,
      )
  else:
    for g in vm.groups.val:
      if g.groupId == oldGroupId:
        var kept: seq[int] = @[]
        for id in g.tabIds:
          if id != tabId:
            kept.add id
        if kept.len > 0:
          let nextAct = if g.activeTabId == tabId: kept[0] else: g.activeTabId
          nextGroups.add TerminalGroup(
            groupId: g.groupId,
            tabIds: kept,
            activeTabId: nextAct,
            layoutStackKey: g.layoutStackKey,
          )
      elif g.groupId == targetGroupId:
        var ids = g.tabIds
        let idx = if insertIndex < 0 or insertIndex > ids.len: ids.len else: insertIndex
        ids.insert(tabId, idx)
        nextGroups.add TerminalGroup(
          groupId: g.groupId,
          tabIds: ids,
          activeTabId: tabId,
          layoutStackKey: g.layoutStackKey,
        )
      else:
        nextGroups.add g
    tab.groupId = targetGroupId

  vm.activeGroupId.val = targetGroupId
  vm.activeTabId.val = tabId
  vm.syncGroupsSignal(nextGroups)
  vm.notifyActiveShell()
  true

proc reparentTabToNewGroup*(vm: TerminalGroupsVM; tabId: int;
                            layoutStackKey = ""): TerminalGroup =
  ## Extract `tabId` from its current group into a brand-new terminal tab group
  ## (e.g. dropped onto a non-terminal panel or split region). Never stops or
  ## restarts the tab's live PTY or `ShellVM`.
  let tab = vm.tabById(tabId)
  if tab.isNil:
    return nil

  let oldGroupId = tab.groupId
  let newGid = vm.nextGroupId
  inc vm.nextGroupId

  var nextGroups: seq[TerminalGroup] = @[]
  for g in vm.groups.val:
    if g.groupId == oldGroupId:
      var kept: seq[int] = @[]
      for id in g.tabIds:
        if id != tabId:
          kept.add id
      if kept.len > 0:
        let nextAct = if g.activeTabId == tabId: kept[0] else: g.activeTabId
        nextGroups.add TerminalGroup(
          groupId: g.groupId,
          tabIds: kept,
          activeTabId: nextAct,
          layoutStackKey: g.layoutStackKey,
        )
    else:
      nextGroups.add g

  let created = TerminalGroup(
    groupId: newGid,
    tabIds: @[tabId],
    activeTabId: tabId,
    layoutStackKey: layoutStackKey,
  )
  tab.groupId = newGid
  nextGroups.add created

  vm.activeGroupId.val = newGid
  vm.activeTabId.val = tabId
  vm.syncGroupsSignal(nextGroups)
  vm.notifyActiveShell()
  created

proc reconcileLayoutStacks*(vm: TerminalGroupsVM;
                            stacks: seq[TerminalLayoutStackSnapshot]) =
  ## Reconcile front-end layout stacks (e.g. after a GoldenLayout drag-and-drop
  ## gesture) into `TerminalGroupsVM` groups while preserving every live
  ## `TerminalTab` and PTY.
  var existingByKey = initTable[string, int]()
  var existingByFirstTab = initTable[int, int]()
  for g in vm.groups.val:
    if g.layoutStackKey.len > 0:
      existingByKey[g.layoutStackKey] = g.groupId
    for tid in g.tabIds:
      existingByFirstTab[tid] = g.groupId

  var usedGroupIds = initTable[int, bool]()
  var nextGroups: seq[TerminalGroup] = @[]
  var seenTabs = initTable[int, bool]()

  for st in stacks:
    var validIds: seq[int] = @[]
    for tid in st.tabIds:
      if vm.tabs.hasKey(tid) and not seenTabs.hasKey(tid):
        validIds.add tid
        seenTabs[tid] = true
    if validIds.len == 0:
      continue

    var gid = -1
    if st.stackKey.len > 0 and existingByKey.hasKey(st.stackKey):
      let candidate = existingByKey[st.stackKey]
      if not usedGroupIds.hasKey(candidate):
        gid = candidate
    if gid < 0:
      for tid in validIds:
        if existingByFirstTab.hasKey(tid):
          let candidate = existingByFirstTab[tid]
          if not usedGroupIds.hasKey(candidate):
            gid = candidate
            break
    if gid < 0:
      gid = vm.nextGroupId
      inc vm.nextGroupId
    usedGroupIds[gid] = true

    var actId = st.activeTabId
    if actId notin validIds:
      actId = validIds[0]
    for tid in validIds:
      vm.tabs[tid].groupId = gid

    nextGroups.add TerminalGroup(
      groupId: gid,
      tabIds: validIds,
      activeTabId: actId,
      layoutStackKey: st.stackKey,
    )

  # Preserve any live tabs not currently present in `stacks` (for example,
  # auto-hide pinned tabs temporarily parked outside the layout tree).
  var unplacedByOldGroup = initTable[int, seq[int]]()
  var unplacedOrder: seq[int] = @[]
  for g in vm.groups.val:
    for tid in g.tabIds:
      if vm.tabs.hasKey(tid) and not seenTabs.hasKey(tid):
        if not unplacedByOldGroup.hasKey(g.groupId):
          unplacedByOldGroup[g.groupId] = @[]
          unplacedOrder.add g.groupId
        unplacedByOldGroup[g.groupId].add tid
        seenTabs[tid] = true
  for oldGid in unplacedOrder:
    let ids = unplacedByOldGroup[oldGid]
    var gid = oldGid
    if usedGroupIds.hasKey(gid):
      gid = vm.nextGroupId
      inc vm.nextGroupId
    usedGroupIds[gid] = true
    for tid in ids:
      vm.tabs[tid].groupId = gid
    nextGroups.add TerminalGroup(
      groupId: gid,
      tabIds: ids,
      activeTabId: ids[0],
      layoutStackKey: "",
    )

  var newActiveGroup = vm.activeGroupId.val
  var newActiveTab = vm.activeTabId.val
  if newActiveTab >= 0 and vm.tabs.hasKey(newActiveTab):
    newActiveGroup = vm.tabs[newActiveTab].groupId
  elif nextGroups.len > 0:
    newActiveGroup = nextGroups[0].groupId
    newActiveTab = nextGroups[0].activeTabId
  else:
    newActiveGroup = -1
    newActiveTab = -1

  vm.activeGroupId.val = newActiveGroup
  vm.activeTabId.val = newActiveTab
  vm.syncGroupsSignal(nextGroups)
  vm.notifyActiveShell()

proc closeAll*(vm: TerminalGroupsVM) =
  ## Stop all live terminal processes and clear groups.
  for _, tab in vm.tabs:
    if not tab.isNil and not tab.shellVM.isNil:
      tab.shellVM.stopShell()
  vm.tabs.clear()
  vm.activeGroupId.val = -1
  vm.activeTabId.val = -1
  vm.syncGroupsSignal(@[])

proc disposeTabs*(vm: TerminalGroupsVM; skipShellVM: ShellVM = nil): bool =
  ## Dispose every tab's `ShellVM`. Returns true if `skipShellVM` was encountered
  ## (and disposed) so `SessionViewModel.dispose` avoids double-disposing its
  ## `shellVM` alias.
  for _, tab in vm.tabs:
    if tab.isNil or tab.shellVM.isNil:
      continue
    tab.shellVM.stopShell()
    if tab.shellVM == skipShellVM:
      result = true
    tab.shellVM.dispose()
  vm.tabs.clear()

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createTerminalGroupsVM*(store: ReplayDataStore = nil;
                             initialShellVM: ShellVM = nil;
                             profiles: seq[TerminalProfile] = @[];
                             ctExePath = ""): TerminalGroupsVM =
  ## Create a `TerminalGroupsVM` inside its own reactive root. When
  ## `initialShellVM` is provided, it is adopted as tab `0` in group `1` so
  ## `session.shellVM` remains valid without duplication.
  let resolvedProfiles =
    if profiles.len > 0: profiles
    else: discoverNativeTerminalProfiles(ctExePath)
  let defId = effectiveDefaultProfileId(resolvedProfiles)
  result = withViewModel proc(dispose: proc()): TerminalGroupsVM =
    TerminalGroupsVM(
      store: store,
      groups: createSignal(newSeq[TerminalGroup]()),
      activeGroupId: createSignal(-1),
      activeTabId: createSignal(-1),
      profiles: createSignal(resolvedProfiles),
      defaultProfileId: createSignal(defId),
      revision: createSignal(0),
      tabs: initTable[int, TerminalTab](),
      nextGroupId: 1,
      nextTabId: 1,
      ctExePath: ctExePath,
      disposeProc: dispose,
    )
  if not initialShellVM.isNil:
    discard result.adoptInitialTab(initialShellVM)
