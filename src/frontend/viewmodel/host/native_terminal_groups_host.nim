## viewmodel/host/native_terminal_groups_host.nim — Native PTY host helpers for
## `TerminalGroupsVM`, layered over PLAT-61's
## `native_shell_host.nim` and `common/shell_session.nim`.

import std/os

import ../../../common/shell_session
import ../viewmodels/terminal_groups_vm
import ./native_shell_host

export native_shell_host, terminal_groups_vm

proc pid*(n: NativeShell): int =
  ## Live PTY child PID, or -1 if not running.
  if n.isNil or n.session.isNil or n.session.finished:
    return -1
  n.session.pid

proc shellOptionsForLaunch*(spec: TerminalLaunchSpec; cols, rows: int;
                            defaultCwd = ""; ctExe = ""): ShellSessionOptions =
  ## Build `ShellSessionOptions` for a `TerminalTab`'s launch specification,
  ## resolving `"ct"` to the local `ct` binary when available.
  let binDir = ctBinDir()
  let cwd = if spec.cwd.len > 0: spec.cwd
            elif defaultCwd.len > 0: defaultCwd
            else: getCurrentDir()
  var cmd = spec.command
  if cmd == "ct":
    if ctExe.len > 0 and fileExists(ctExe):
      cmd = ctExe
    elif binDir.len > 0 and fileExists(binDir / "ct"):
      cmd = binDir / "ct"
  if cmd.len > 0:
    result = ShellSessionOptions(
      shell: cmd,
      args: spec.args,
      cols: cols,
      rows: rows,
      ctBinDir: binDir,
      cwd: cwd,
      extraEnv: spec.extraEnv,
    )
  else:
    result = shellOptionsFromEnv(cols, rows)
    result.cwd = cwd
    result.extraEnv.add spec.extraEnv

proc wireNativeTerminalTab*(tab: TerminalTab;
                            openFolder: proc(path: string): string;
                            defaultCwd = "";
                            ctExe = ""): NativeShell =
  ## Wire a `TerminalTab`'s `ShellVM` to an in-process `ShellSession` launched
  ## using `tab.launchSpec`.
  let n = NativeShell(vm: tab.shellVM)
  let spec = tab.launchSpec
  tab.shellVM.host.start = proc(cols, rows: int): string =
    try:
      n.session = startShellSession(
        shellOptionsForLaunch(spec, cols, rows, defaultCwd = defaultCwd,
                              ctExe = ctExe))
      ""
    except CatchableError as e:
      "could not start the shell: " & e.msg
  tab.shellVM.host.input = proc(data: string) =
    if not n.session.isNil: n.session.sendInput(data)
  tab.shellVM.host.resize = proc(cols, rows: int) =
    if not n.session.isNil: n.session.resize(cols, rows)
  tab.shellVM.host.stop = proc() =
    if not n.session.isNil: n.session.close()
  tab.shellVM.openRecording = proc(a: ShellAction): string =
    if a.traceFolder.len == 0:
      return "the recording reported no folder"
    if not dirExists(a.traceFolder):
      return "the recording's folder is gone: " & a.traceFolder
    if openFolder.isNil:
      return "this front-end cannot open " & a.traceFolder
    openFolder(a.traceFolder)
  n
