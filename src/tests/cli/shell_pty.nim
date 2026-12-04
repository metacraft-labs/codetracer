## Interactive shells on a pseudo-terminal, driven by keystrokes, for the
## tests that check what a real Bash, Zsh or Fish completes: completion runs
## in a shell's line editor, and a line editor runs only on a terminal, so
## nothing lighter can drive it.
##
## `spawnShell` starts a shell as the session leader of a new
## pseudo-terminal with exactly the environment given; `send` types (`\t` is
## Tab, `\r` is Enter); `ready` runs a setup command and waits for it;
## `completedLine` types a partial line and Tab and returns the line as the
## shell completed it; `stop` ends the session, signalling only the shell it
## started.  Shared by `cs_m8d_ct_completion_test.nim`,
## `cs_m8d_ct_install_registers_completion_test.nim` and
## `e2e_cs_m8d_nix_installed_tool_completes.nim`.

when not (defined(linux) or defined(macosx)):
  {.error: "shell_pty: needs POSIX pseudo-terminals".}

import std/[os, osproc, posix, strutils, times]

const
  LineMarker* = "CTM8D_LINE:"
    ## What the echo `completedLine` types prints before the completed line;
    ## typed as `CT''M8D_LINE:`, so the echoed command never contains it.
  EchoLine = "\x01echo CT''M8D_LINE:"
    ## Ctrl-A (start of line in readline, zle and fish), then the echo.

proc posix_openpt(flags: cint): cint {.importc, header: "<stdlib.h>".}
proc grantpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc unlockpt(fd: cint): cint {.importc, header: "<stdlib.h>".}
proc ptsname(fd: cint): cstring {.importc, header: "<stdlib.h>".}
proc ioctlArg(fd: cint; request: culong): cint {.importc: "ioctl",
  header: "<sys/ioctl.h>", varargs.}
var TIOCSCTTY {.importc, header: "<sys/ioctl.h>".}: culong
var TIOCSWINSZ {.importc, header: "<sys/ioctl.h>".}: culong
type
  Winsize {.importc: "struct winsize", header: "<sys/ioctl.h>".} = object
    ws_row, ws_col, ws_xpixel, ws_ypixel: cushort

type
  ShellSession* = object
    ## One interactive shell on one pseudo-terminal, driven by keystrokes:
    ## completion runs in a shell's line editor, which runs only on a
    ## terminal, so nothing lighter can drive it.
    pid: Pid
    fd: cint
    output*: string  ## everything the shell drew so far
    seen: int       ## how much of `output` earlier waits consumed
    exited: bool

proc spawnShell*(exe: string; args: openArray[string];
                env: openArray[(string, string)]; cwd: string): ShellSession =
  ## Starts `exe args` with exactly `env`, in `cwd`, as the session leader
  ## of a new pseudo-terminal 250 columns wide (so no line wraps).
  let master = posix_openpt(O_RDWR or O_NOCTTY)
  doAssert master >= 0, "posix_openpt failed: no pseudo-terminal"
  doAssert grantpt(master) == 0 and unlockpt(master) == 0,
    "grantpt/unlockpt failed"
  let slaveName = $ptsname(master)
  var size = Winsize(ws_row: 50, ws_col: 250)
  discard ioctlArg(master, TIOCSWINSZ, addr size)
  # Everything the child needs is prepared before fork.
  var argvList = @[exe]
  for a in args: argvList.add a
  var envList: seq[string]
  for (k, v) in env: envList.add k & "=" & v
  let argv = allocCStringArray(argvList)
  let envp = allocCStringArray(envList)
  let cSlave = slaveName.cstring
  let cExe = exe.cstring
  let cCwd = cwd.cstring
  let pid = fork()
  doAssert pid >= 0, "fork failed"
  if pid == 0:
    discard setsid()
    let slave = posix.open(cSlave, O_RDWR)
    if slave < 0:
      exitnow(126)
    discard ioctlArg(slave, TIOCSCTTY, 0)
    discard ioctlArg(slave, TIOCSWINSZ, addr size)
    discard dup2(slave, 0)
    discard dup2(slave, 1)
    discard dup2(slave, 2)
    if slave > 2:
      discard close(slave)
    discard close(master)
    discard chdir(cCwd)
    discard execve(cExe, argv, envp)
    exitnow(127)
  deallocCStringArray(argv)
  deallocCStringArray(envp)
  ShellSession(pid: pid, fd: master)

proc send*(s: var ShellSession; text: string) =
  ## Types `text` (`\t` is Tab, `\r` is Enter).
  var off = 0
  while off < text.len:
    let n = posix.write(s.fd, unsafeAddr text[off], text.len - off)
    if n <= 0:
      break
    off += n

proc pump*(s: var ShellSession; waitMs: int): bool =
  ## Reads what is available within `waitMs`; false when nothing came.
  ## Answers the terminal queries a line editor waits for (the cursor
  ## position, the device attributes).
  var fds = [TPollfd(fd: s.fd, events: POLLIN)]
  if poll(addr fds[0], 1, cint(waitMs)) <= 0:
    return false
  var buf: array[4096, char]
  let n = posix.read(s.fd, addr buf[0], buf.len)
  if n <= 0:
    s.exited = true
    return false
  var fresh = newString(n)
  copyMem(addr fresh[0], addr buf[0], n)
  s.output.add fresh
  if "\e[6n" in fresh: s.send("\e[1;1R")
  if "\e[c" in fresh or "\e[0c" in fresh: s.send("\e[?62;22c")
  true

proc waitFor*(s: var ShellSession; marker: string; timeoutMs: int): int =
  ## Reads until `marker` appears after what earlier waits consumed; its
  ## index in `output`, or -1 at the deadline.
  let deadline = epochTime() + timeoutMs / 1000
  while true:
    let at = s.output.find(marker, s.seen)
    if at >= 0:
      s.seen = at + marker.len
      return at
    if s.exited or epochTime() > deadline:
      return -1
    discard s.pump(200)

proc settle*(s: var ShellSession; quietMs, timeoutMs: int) =
  ## Reads until the terminal has been quiet for `quietMs`.
  let deadline = epochTime() + timeoutMs / 1000
  while epochTime() < deadline:
    if not s.pump(quietMs):
      return

proc lineAfter*(s: var ShellSession; marker: string; timeoutMs: int): string =
  ## The rest of the line on which `marker` next appears ("" at the
  ## deadline), `marker` included.
  let at = s.waitFor(marker, timeoutMs)
  if at < 0:
    return ""
  discard s.waitFor("\n", timeoutMs)
  s.output[at ..< s.seen].strip()

proc stop*(s: var ShellSession) =
  ## Ends the session: `exit`, then SIGKILL to this session's own pid if it
  ## is still running.  Nothing else is signalled.
  if s.pid <= 0:
    return
  s.send("\x03\rexit\r")
  let deadline = epochTime() + 5
  var status: cint
  while epochTime() < deadline:
    discard s.pump(100)
    if waitpid(s.pid, status, WNOHANG) == s.pid:
      s.pid = 0
      break
  if s.pid > 0:
    discard kill(s.pid, SIGKILL)
    discard waitpid(s.pid, status, 0)
    s.pid = 0
  discard close(s.fd)

proc ready*(s: var ShellSession; command: string): bool =
  ## Runs `command`, then an echo of a marker, and waits for the marker.
  s.settle(300, 10_000)
  s.send(command & "; echo CTM8D_READ''Y\r")
  s.waitFor("CTM8D_READY", 30_000) >= 0

proc completedLine*(s: var ShellSession; typed: string): string =
  ## Types `typed` and Tab, then turns the line into an echo of itself and
  ## runs it: the line as the shell completed it.
  s.settle(300, 10_000)
  s.send(typed & "\t")
  # The shell runs `ct __complete` before it redraws the line.
  s.settle(1500, 15_000)
  s.send(EchoLine & "\r")
  s.lineAfter(LineMarker, 15_000).replace(LineMarker, "").strip()

# ---------------------------------------------------------------------------
# Finding the shells and bash-completion's loader.
# ---------------------------------------------------------------------------

proc optional*(what: string): bool =
  ## Whether this run was told it may do without `what` (a shell, or
  ## `bash-completion`); without that, a missing one fails its case.
  what in getEnv("CT_E2E_OPTIONAL_SHELLS").split(',')

proc hasCompleteBuiltin*(bash: string): bool =
  ## Whether `bash` has programmable completion (Nix's default `bash` is
  ## built without readline and has no `complete` builtin).
  execCmdEx(quoteShell(bash) & " -c 'type complete' ").exitCode == 0

proc findShell*(name: string): string =
  ## The first `name` on PATH (for bash: the first that can complete).
  for dir in getEnv("PATH").split(PathSep):
    let exe = dir / name
    if dir.len > 0 and fileExists(exe):
      if name != "bash" or hasCompleteBuiltin(exe):
        return exe
  ""

proc bashLoader*(): string =
  ## A bash-completion loader: `$CT_TEST_BASH_COMPLETION`, else the first
  ## `$XDG_DATA_DIRS` entry's, else the first of the usual system paths,
  ## else "".
  let given = getEnv("CT_TEST_BASH_COMPLETION")
  if given.len > 0 and fileExists(given):
    return given
  for dir in getEnv("XDG_DATA_DIRS").split(PathSep):
    if dir.len > 0 and fileExists(dir / "bash-completion" / "bash_completion"):
      return dir / "bash-completion" / "bash_completion"
  for p in ["/usr/share/bash-completion/bash_completion",
      "/usr/local/share/bash-completion/bash_completion",
      "/run/current-system/sw/share/bash-completion/bash_completion",
      "/opt/homebrew/share/bash-completion/bash_completion"]:
    if fileExists(p):
      return p
  ""
