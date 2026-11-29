## `ct completion <shell>` prints clispec's completion script for the shell,
## and `ct __complete <shell> <words...>`, the request that script makes on
## every Tab, is answered by clispec's completion engine over `ct`'s
## command-line description, before any of `ct`'s own dispatch runs.
##
## Everything runs the BUILT `ct` (no in-process stand-in for the binary):
##
##   * `ct completion bash|zsh|fish|powershell|pwsh` prints exactly what
##     `cliCompletionScript(<shell>, "ct")` (nim-cli-spec's
##     `clispec/completion_scripts`) renders in this process, exits 0 and
##     writes nothing on stderr; `pwsh` prints PowerShell's script; every
##     script calls `ct __complete`; zsh's starts with `#compdef ct`.  A shell
##     clispec does not know, or no shell at all, is a usage error: exit
##     non-zero, nothing on stdout, and (for an unknown one) every accepted
##     name on stderr.  `ct --help` lists the command.
##   * `ct __complete` in each shell's argument form (see the protocol table
##     in `clispec/completion`): subcommands (`rec` offers `record` and
##     `record-test`), flags, an enum's values, the closed value set of
##     `completion`'s own positional (equal to `CtCompletionShells`, in
##     order), and the path completers the description names (`ct record`'s
##     program narrowed to the extensions a recorder exists for, `ct
##     review`'s dataset to `.json`, directories always kept, plain files for
##     `ct edit`).  Lines the hand-written dispatch would act on (`--ui=bogus`,
##     which the `--ui` prologue refuses with exit 2; `review collect`; a
##     `record ... --` line; `shell-session`; `agent`) are answered with exit
##     0 and nothing on stderr, and no file appears in the scratch `HOME` or
##     `CODETRACER_HOME`.
##   * The completion `ct` had before clispec's is gone: `ct-complete` and
##     `ct-completions` are not commands (a usage error, nothing on stdout),
##     and `COMP_LINE` / `COMP_POINT` (confutils' `complete -C` protocol) are
##     not read: `ct --version` with them set prints the version, where the
##     old answer printed candidates instead.  The help delegate advertises
##     `completion` in `ct ct-describe-commands` and `ct ct-help`, because
##     the launcher passes `ct completion` to it unchanged.
##   * Real shells, as a user installs the script: bash (with
##     bash-completion's loader and the script in the per-user completions
##     directory when a loader is found, and always with `source <(ct
##     completion bash)`), zsh (`_ct` on `$fpath`, then `compinit`) and fish
##     (`ct.fish` in the user's completions directory), each started without
##     the user's startup files, with `HOME` (and the XDG directories) in a
##     fresh `mktemp` directory and the built `ct` first on `PATH`.  The test
##     types `ct compl<Tab>`, `ct reco<Tab>` and the like on a
##     pseudo-terminal and reads back the completed line; a file the
##     description's completer filters out is not completed, because none of
##     these shells falls back to file completion when the program offers
##     nothing.  A control shell with nothing installed does not complete.
##
## A missing shell (zsh, fish, or a bash with programmable completion) or a
## missing bash-completion loader FAILS its case: a case that did not run is
## not a pass.  `CT_E2E_OPTIONAL_SHELLS` (comma-separated: bash, zsh, fish,
## bash-completion) names the ones a run may do without, and each of those
## is then a loud SKIP.  CI's shells (`nix/shells/ci-base.nix`) carry all
## four.  The bash-completion loader is `$CT_TEST_BASH_COMPLETION`, else
## `bash-completion/bash_completion` under the first `$XDG_DATA_DIRS` entry
## that has it (a Nix shell lists its packages' `share/` there), else the
## first of the usual system paths.
##
## The binary is `$CODETRACER_E2E_CT_PATH`, else `$CODETRACER_BUILD_DIR/bin/ct`,
## else `src/build-debug-repro/bin/ct` (the order the other CLI suites use).
## The test kills only the processes it started, by pid.  Nothing is mocked.
##
## Lane: `cli-record` (`ci/lib/test-lane-files.sh` globs `src/tests/cli`).

when not (defined(linux) or defined(macosx)):
  {.error: "cs_m8d_ct_completion_test: needs POSIX shells and a pseudo-terminal".}

import std/[base64, os, osproc, posix, sequtils, streams, strtabs, strutils,
            tempfiles,
            times, unittest]
import confutils/clispec_config
import ../../ct/cli/ct_completion

const
  ThisDir = currentSourcePath.parentDir
  RepoRoot = ThisDir.parentDir.parentDir.parentDir
  DeadlineSeconds = 60
  BashWordBreaks = " \t\n\"'><=;|&(:"
    ## bash's default `COMP_WORDBREAKS`, which the bash script passes first.
  LineMarker = "CTM8D_LINE:"
    ## What the echo a shell case types prints before the completed line;
    ## typed as `CT''M8D_LINE:`, so the echoed command never contains it.
  EchoLine = "\x01echo CT''M8D_LINE:"
    ## Ctrl-A (start of line in readline, zle and fish), then the echo.

type Run = tuple[output, errors: string, code: int]

proc ctBinary(): string =
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len == 0:
    result = getEnv("CODETRACER_BUILD_DIR", RepoRoot / "src" / "build-debug-repro") /
      "bin" / "ct"
  result = absolutePath(result)

proc newScratch(name: string): string =
  ## A fresh directory with `home`, `cthome`, `tmp` and `work` in it.
  result = createTempDir("cs_m8d_" & name & "_", "")
  for d in ["home", "cthome", "tmp", "work"]:
    createDir(result / d)

proc filesUnder(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcDir, pcLinkToFile,
      pcLinkToDir}):
    result.add p

proc runCt(scratch: string; args: openArray[string]; cwd = "";
           extraEnv: openArray[(string, string)] = []): Run =
  ## Runs the built `ct args` under `timeout`, in `cwd` (the scratch `work`
  ## directory by default), with a scratch `HOME`, `TMPDIR` and
  ## `CODETRACER_HOME`, and stdout and stderr read separately.
  var env = newStringTable(modeCaseSensitive)
  env["PATH"] = getEnv("PATH")
  env["HOME"] = scratch / "home"
  env["TMPDIR"] = scratch / "tmp"
  env["CODETRACER_HOME"] = scratch / "cthome"
  for v in ["CODETRACER_LD_LIBRARY_PATH", "LD_LIBRARY_PATH", "LOCALE_ARCHIVE"]:
    if existsEnv(v): env[v] = getEnv(v)
  for (k, v) in extraEnv:
    env[k] = v
  # Not followed: on a coreutils multi-call install `timeout` is a link to
  # `coreutils`, which acts as `timeout` only when called by that name.
  let timeoutExe = findExe("timeout", followSymlinks = false)
  doAssert timeoutExe.len > 0, "no `timeout` on PATH"
  let errFile = scratch / "tmp" / "stderr.txt"
  # stderr goes to a file so that neither pipe can fill while the other is
  # read.
  let p = startProcess("/bin/sh", workingDir = (if cwd.len > 0: cwd
                       else: scratch / "work"),
    args = @["-c", "exec \"$@\" 2>" & quoteShell(errFile), "sh", timeoutExe,
             "-k", "5", $DeadlineSeconds, ctBinary()] & @args,
    env = env, options = {})
  p.inputStream.close()
  let o = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  result = (o, readFile(errFile), code)

proc values(answer: string): seq[string] =
  ## The values of a zsh or fish answer (`value` or `value<TAB>description`
  ## lines).
  for line in answer.splitLines:
    if line.len > 0:
      result.add line.split('\t')[0]

proc shellOf(name: string): CliShell =
  doAssert cliParseShell(name, result), name

# ---------------------------------------------------------------------------
# `ct completion <shell>`
# ---------------------------------------------------------------------------

suite "ct completion <shell> prints clispec's script":
  test "every accepted shell prints cliCompletionScript(<shell>, \"ct\")":
    check CtCompletionShells == ["bash", "zsh", "fish", "powershell", "pwsh"]
    let s = newScratch("scripts")
    for name in CtCompletionShells:
      let r = runCt(s, ["completion", name])
      checkpoint name & ": exit " & $r.code & ", stderr: " & r.errors
      check r.code == 0
      check r.errors == ""
      check r.output == cliCompletionScript(shellOf(name), "ct")
      check "__complete" in r.output
    check runCt(s, ["completion", "pwsh"]).output ==
      runCt(s, ["completion", "powershell"]).output
    check runCt(s, ["completion", "zsh"]).output.startsWith("#compdef ct")

  test "an unknown or missing shell is a usage error":
    let s = newScratch("badshell")
    let bad = runCt(s, ["completion", "tcsh"])
    checkpoint bad.errors
    check bad.code != 0
    check bad.output == ""
    check "tcsh" in bad.errors
    for name in CtCompletionShells:
      check name in bad.errors
    let missing = runCt(s, ["completion"])
    checkpoint missing.errors
    check missing.code != 0
    check missing.output == ""
    check missing.errors.len > 0

  test "ct --help lists the command":
    let s = newScratch("help")
    let r = runCt(s, ["--help"])
    check r.code == 0
    var listed = false
    for line in r.output.splitLines:
      if line.strip.startsWith("completion ") and "completion script" in line:
        listed = true
    check listed

suite "the completion ct had before clispec's is retired":
  test "ct-complete and ct-completions are not commands":
    let s = newScratch("retired")
    for args in [@["ct-complete"], @["ct-complete", "record", ""],
                 @["ct-completions", "bash"]]:
      let r = runCt(s, args)
      checkpoint $args & ": exit " & $r.code & ", stdout: " & r.output &
        ", stderr: " & r.errors
      check r.code == 1
      check r.output == ""
      check "no such subcommand" in r.errors

  test "COMP_LINE and COMP_POINT are not read":
    let s = newScratch("compline")
    let version = runCt(s, ["--version"])
    check version.code == 0
    check version.output.len > 0
    let r = runCt(s, ["--version"],
                  extraEnv = [("COMP_LINE", "ct li"), ("COMP_POINT", "5")])
    checkpoint "exit " & $r.code & ", stdout: " & r.output & ", stderr: " &
      r.errors
    check r.code == 0
    check r.errors == ""
    check r.output == version.output
    check "list" notin r.output.splitLines

  test "the help delegate advertises completion":
    let s = newScratch("describe")
    let d = runCt(s, ["ct-describe-commands"])
    check d.code == 0
    check "command completion\n" in d.output
    check "command ct-complete" notin d.output
    check "command ct-completions" notin d.output
    let h = runCt(s, ["ct-help"])
    check h.code == 0
    var listed = false
    for line in h.output.splitLines:
      if line.strip.startsWith("completion "): listed = true
    checkpoint h.output
    check listed

# ---------------------------------------------------------------------------
# `ct __complete <shell> <words...>`
# ---------------------------------------------------------------------------

suite "ct __complete is clispec's engine over ct's description":
  test "subcommands, in each shell's argument form":
    let s = newScratch("subcommands")
    for shell in ["zsh", "fish"]:
      let r = runCt(s, ["__complete", shell, "rec"])
      checkpoint shell & ": " & r.output
      check r.code == 0
      check r.errors == ""
      check values(r.output) == @["record", "record-test"]
    let b = runCt(s, ["__complete", "bash", BashWordBreaks, "ct rec"])
    checkpoint "bash: " & b.output
    check b.code == 0
    check b.output.splitLines.filterIt(it.len > 0) == @["record", "record-test"]
    # PowerShell passes each word as `:` and base64 of its UTF-8 bytes, and
    # reads `completion text<TAB>list text<TAB>tooltip` lines.
    let p = runCt(s, ["__complete", "powershell", ":" & encode("rec")])
    checkpoint "powershell: " & p.output
    check p.code == 0
    check values(p.output) == @["record", "record-test"]
    # The new command itself, and its closed value set in declaration order.
    check "completion" in values(runCt(s, ["__complete", "zsh", "compl"]).output)
    check values(runCt(s, ["__complete", "zsh", "completion", ""]).output) ==
      @CtCompletionShells

  test "flags and an enum's values":
    let s = newScratch("flags")
    check "--output-folder" in
      values(runCt(s, ["__complete", "zsh", "record", "--output-f"]).output)
    check "--trace-folder" in
      values(runCt(s, ["__complete", "zsh", "replay", "--trace-f"]).output)
    check values(runCt(s, ["__complete", "zsh", "upload",
        "--omniscient-db="]).output) == @["--omniscient-db=off",
        "--omniscient-db=on", "--omniscient-db=lazy",
        "--omniscient-db=pre-prepared"]
    # bash breaks the word at `=`, and gets back the part after it.
    let b = runCt(s, ["__complete", "bash", BashWordBreaks,
                      "ct upload --omniscient-db=pre"])
    check b.output.splitLines.filterIt(it.len > 0) == @["pre-prepared"]

  test "the path completers the description names":
    let s = newScratch("paths")
    let w = s / "work"
    createDir(w / "sub")
    for f in ["prog.py", "notes.txt", "data.json"]:
      writeFile(w / f, "")
    # `record`'s program: a file a recorder exists for, and directories.
    check values(runCt(s, ["__complete", "zsh", "record", ""]).output) ==
      @["prog.py", "sub/"]
    check values(runCt(s, ["__complete", "zsh", "run", ""]).output) ==
      @["prog.py", "sub/"]
    # `record-test`'s test source (its second positional).
    check values(runCt(s, ["__complete", "zsh", "record-test", "t",
        ""]).output) == @["prog.py", "sub/"]
    # `review`'s dataset: a `.json` file or a directory.
    check values(runCt(s, ["__complete", "zsh", "review", ""]).output) ==
      @["data.json", "sub/"]
    # `edit`'s path: any file.
    check values(runCt(s, ["__complete", "zsh", "edit", ""]).output) ==
      @["data.json", "notes.txt", "prog.py", "sub/"]
    # `record --output-folder`: directories only.
    check values(runCt(s, ["__complete", "zsh", "record", "--output-folder",
        ""]).output) == @["sub/"]
    # Into a directory, keeping what was typed.
    writeFile(w / "sub" / "inner.rb", "")
    check values(runCt(s, ["__complete", "zsh", "record", "sub/"]).output) ==
      @["sub/inner.rb"]

  test "nothing of ct's own dispatch runs for a completion request":
    let s = newScratch("intercept")
    let before = filesUnder(s / "home") & filesUnder(s / "cthome")
    for words in [@["replay", "--ui=bogus", ""], @["run", "--ui=bogus", "x"],
        @["review", "collect", "--"], @["record", "prog.py", "--", "-x"],
        @["record", "--lang", "--", "p"], @["shell-session", ""],
        @["agent", ""], @["test", ""], @["--deepreview", ""]]:
      let r = runCt(s, @["__complete", "zsh"] & words)
      checkpoint $words & ": exit " & $r.code & ", stderr: " & r.errors &
        ", stdout: " & r.output
      check r.code == 0
      check r.errors == ""
    # The `--ui` prologue reads `--ui` up to the first positional after the
    # command word, which in a well-formed request is the shell's name, so
    # the lines above cannot reach it.  A request with no shell name can:
    # `ct __complete --ui=bogus` is still a completion request (clispec's
    # empty answer, exit 0), and the prologue, had it run first, would have
    # refused it with exit 2, as it refuses the same flag on a real command.
    for words in [@["--ui=bogus"], @["--ui", "bogus", "replay"]]:
      let r = runCt(s, @["__complete"] & words)
      checkpoint "__complete " & $words & ": exit " & $r.code & ", stderr: " &
        r.errors
      check r.code == 0
      check r.output == ""
      check r.errors == ""
    let control = runCt(s, ["replay", "--ui=bogus"])
    check control.code == 2
    check filesUnder(s / "home") & filesUnder(s / "cthome") == before
    # An unknown shell gets clispec's empty answer, still exit 0.
    let unknown = runCt(s, ["__complete", "tcsh", "rec"])
    check unknown.code == 0
    check unknown.output == ""

# ---------------------------------------------------------------------------
# Real shells on a pseudo-terminal.
# ---------------------------------------------------------------------------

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
  ShellSession = object
    ## One interactive shell on one pseudo-terminal, driven by keystrokes:
    ## completion runs in a shell's line editor, which runs only on a
    ## terminal, so nothing lighter can drive it.
    pid: Pid
    fd: cint
    output: string  ## everything the shell drew so far
    seen: int       ## how much of `output` earlier waits consumed
    exited: bool

proc spawnShell(exe: string; args: openArray[string];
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

proc send(s: var ShellSession; text: string) =
  ## Types `text` (`\t` is Tab, `\r` is Enter).
  var off = 0
  while off < text.len:
    let n = posix.write(s.fd, unsafeAddr text[off], text.len - off)
    if n <= 0:
      break
    off += n

proc pump(s: var ShellSession; waitMs: int): bool =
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

proc waitFor(s: var ShellSession; marker: string; timeoutMs: int): int =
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

proc settle(s: var ShellSession; quietMs, timeoutMs: int) =
  ## Reads until the terminal has been quiet for `quietMs`.
  let deadline = epochTime() + timeoutMs / 1000
  while epochTime() < deadline:
    if not s.pump(quietMs):
      return

proc lineAfter(s: var ShellSession; marker: string; timeoutMs: int): string =
  ## The rest of the line on which `marker` next appears ("" at the
  ## deadline), `marker` included.
  let at = s.waitFor(marker, timeoutMs)
  if at < 0:
    return ""
  discard s.waitFor("\n", timeoutMs)
  s.output[at ..< s.seen].strip()

proc stop(s: var ShellSession) =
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

proc ready(s: var ShellSession; command: string): bool =
  ## Runs `command`, then an echo of a marker, and waits for the marker.
  s.settle(300, 10_000)
  s.send(command & "; echo CTM8D_READ''Y\r")
  s.waitFor("CTM8D_READY", 30_000) >= 0

proc completedLine(s: var ShellSession; typed: string): string =
  ## Types `typed` and Tab, then turns the line into an echo of itself and
  ## runs it: the line as the shell completed it.
  s.settle(300, 10_000)
  s.send(typed & "\t")
  # The shell runs `ct __complete` before it redraws the line.
  s.settle(1500, 15_000)
  s.send(EchoLine & "\r")
  s.lineAfter(LineMarker, 15_000).replace(LineMarker, "").strip()

proc optional(what: string): bool =
  ## Whether this run was told it may do without `what` (a shell, or
  ## `bash-completion`); without that, a missing one fails its case.
  what in getEnv("CT_E2E_OPTIONAL_SHELLS").split(',')

proc hasCompleteBuiltin(bash: string): bool =
  ## Whether `bash` has programmable completion (Nix's default `bash` is
  ## built without readline and has no `complete` builtin).
  execCmdEx(quoteShell(bash) & " -c 'type complete' ").exitCode == 0

proc findShell(name: string): string =
  ## The first `name` on PATH (for bash: the first that can complete).
  for dir in getEnv("PATH").split(PathSep):
    let exe = dir / name
    if dir.len > 0 and fileExists(exe):
      if name != "bash" or hasCompleteBuiltin(exe):
        return exe
  ""

proc bashLoader(): string =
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

type World = object
  dir, home, bin, path: string

proc newWorld(name: string): World =
  ## A scratch HOME (with the XDG directories under it), a `bin` holding a
  ## link to the built `ct` and links to the shells only, and a `work`
  ## directory holding `prog.py` and `notes.txt`.
  result.dir = newScratch(name)
  result.home = result.dir / "home"
  result.bin = result.dir / "bin"
  createDir(result.bin)
  createSymlink(ctBinary(), result.bin / "ct")
  let shells = result.dir / "shells"
  createDir(shells)
  for name in ["bash", "zsh", "fish"]:
    let exe = findShell(name)
    if exe.len > 0:
      createSymlink(exe, shells / name)
  result.path = result.bin & ":" & shells
  writeFile(result.dir / "work" / "prog.py", "")
  writeFile(result.dir / "work" / "notes.txt", "")

proc shellEnv(w: World): seq[(string, string)] =
  writeFile(w.dir / "inputrc", "set bell-style none\n")
  result = @[("HOME", w.home), ("PATH", w.path), ("CTM8D_PATH", w.path),
    ("XDG_DATA_HOME", w.home / ".local/share"),
    ("XDG_CONFIG_HOME", w.home / ".config"),
    ("XDG_DATA_DIRS", w.dir / "share"),
    ("TMPDIR", w.dir / "tmp"), ("CODETRACER_HOME", w.dir / "cthome"),
    ("TERM", "xterm-256color"), ("INPUTRC", w.dir / "inputrc"),
    ("PS1", "CTM8D> "), ("HISTFILE", w.dir / "history"),
    ("LANG", getEnv("LANG", "C.UTF-8"))]
  for v in ["CODETRACER_LD_LIBRARY_PATH", "LD_LIBRARY_PATH", "LOCALE_ARCHIVE"]:
    if existsEnv(v): result.add (v, getEnv(v))

proc startShell(w: World; shell: string): ShellSession =
  let args =
    case shell
    of "bash": @["--norc", "--noprofile", "-i"]
    of "zsh": @["-f", "-i"]
    else: @["--no-config", "-i"]
  result = spawnShell(w.dir / "shells" / shell, args, w.shellEnv, w.dir / "work")
  result.settle(1500, 20_000)

proc resetPath(shell: string): string =
  ## Startup files the options do not skip may assign PATH (NixOS's
  ## /etc/zshenv does): set it again, to the built ct and the shells only.
  if shell == "fish": "set -gx PATH (string split : $CTM8D_PATH)"
  else: "export PATH=\"$CTM8D_PATH\""

proc installScript(w: World; shell, dest: string) =
  ## Saves what the built `ct completion <shell>` prints at `dest`.
  let r = runCt(w.dir, ["completion", shell])
  doAssert r.code == 0, r.errors
  createDir(dest.parentDir)
  writeFile(dest, r.output)

const ShellCases = [
  # (typed, completed line)
  ("ct compl", "ct completion"),
  ("ct completion po", "ct completion powershell"),
  ("ct record --output-f", "ct record --output-folder"),
  # `record`'s completer offers the recordable file...
  ("ct record pr", "ct record prog.py"),
  # ...and not the text file, and the shell does not fall back to its own
  # file completion.
  ("ct record no", "ct record no")]

template checkCases(s: var ShellSession; shell: string) =
  for (typed, expected) in ShellCases:
    let got = s.completedLine(typed)
    checkpoint shell & ": " & typed & "<Tab> -> " & got
    check got == expected

template withShell(w: World; shell: string; body: untyped) =
  if (w.dir / "shells" / shell).fileExists or
      (w.dir / "shells" / shell).symlinkExists:
    var s {.inject.} = w.startShell(shell)
    try:
      body
    finally:
      checkpoint s.output.replace("\e", "<ESC>")
      s.stop()
  elif optional(shell):
    echo "SKIP-LOUD: " & shell & " is not on PATH and CT_E2E_OPTIONAL_SHELLS " &
      "names it; its real-shell case did not run"
    skip()
  else:
    checkpoint shell & " is not on PATH (CT_E2E_OPTIONAL_SHELLS does not " &
      "name it, so its case fails rather than being skipped)"
    fail()

suite "real shells complete ct from the script ct completion prints":
  test "bash, the script sourced":
    let w = newWorld("bash_source")
    withShell(w, "bash"):
      check s.ready(resetPath("bash") & "; source <(ct completion bash)")
      checkCases(s, "bash")
      # An ambiguous word completes to what the candidates share.
      check s.completedLine("ct reco") == "ct record"

  test "bash, bash-completion's loader and the per-user completions file":
    let loader = bashLoader()
    if loader.len == 0:
      if optional("bash-completion"):
        echo "SKIP-LOUD: no bash-completion loader on this machine and " &
          "CT_E2E_OPTIONAL_SHELLS names it; the loader case did not run"
        skip()
      else:
        checkpoint "no bash-completion loader (set CT_TEST_BASH_COMPLETION, " &
          "or name bash-completion in CT_E2E_OPTIONAL_SHELLS)"
        fail()
    else:
      let w = newWorld("bash_loader")
      w.installScript("bash", w.home / ".local/share/bash-completion/completions/ct")
      withShell(w, "bash"):
        check s.ready(resetPath("bash") & "; source " & quoteShell(loader))
        checkCases(s, "bash")

  test "zsh, _ct on fpath before compinit":
    let w = newWorld("zsh")
    w.installScript("zsh", w.home / ".zfunc" / "_ct")
    withShell(w, "zsh"):
      check s.ready(resetPath("zsh") & "; fpath=(" &
        quoteShell(w.home / ".zfunc") & " $fpath); autoload -U compinit && " &
        "compinit -u -D")
      checkCases(s, "zsh")
      check s.completedLine("ct reco") == "ct record"

  test "fish, ct.fish in the user's completions directory":
    let w = newWorld("fish")
    w.installScript("fish", w.home / ".config/fish/completions/ct.fish")
    withShell(w, "fish"):
      # `--no-config` leaves fish's search path empty: set it in fish's
      # documented order, the user's directory first.
      check s.ready(resetPath("fish") & "; set -g fish_complete_path " &
        "$XDG_CONFIG_HOME/fish/completions $__fish_data_dir/completions")
      checkCases(s, "fish")
      # fish's own completion machinery, asked for the whole list.
      s.settle(300, 10_000)
      let mark = s.output.len
      s.send("complete -C 'ct rec'; echo CTM8D_LIST''_END\r")
      discard s.waitFor("CTM8D_LIST_END", 15_000)
      let drawn = s.output[mark .. ^1]
      check "record" in drawn
      check "record-test" in drawn

  test "a shell with nothing installed does not complete (control)":
    let w = newWorld("control")
    withShell(w, "bash"):
      check s.ready(resetPath("bash"))
      check s.completedLine("ct compl") == "ct compl"
    withShell(w, "zsh"):
      check s.ready(resetPath("zsh") & "; autoload -U compinit && compinit -u -D")
      check s.completedLine("ct compl") == "ct compl"
    withShell(w, "fish"):
      check s.ready(resetPath("fish") & "; set -g fish_complete_path " &
        "$XDG_CONFIG_HOME/fish/completions $__fish_data_dir/completions")
      check s.completedLine("ct compl") == "ct compl"
