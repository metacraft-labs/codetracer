## ct/shell_command.nim — `ct shell`: interactive and one-off CodeTracer shell
## environment wired with `CODETRACER_SHELL_*` session event reporting.
##
## Usage:
##   ct shell [--shell <prog>] [--output-dir <dir>] [--report-file <path>]
##            [--whitelist <patterns>] [--export] [--cleanup]
##   ct shell [options] -- <command> [args...]
##
## When launched inside a CodeTracer terminal pane (where `ShellSession` already
## set `CODETRACER_SHELL_REPORT_FILE` and `CODETRACER_SESSION_ID`), `ct shell`
## inherits that event channel so recorded builds and commands appear immediately
## in the pane's gutter. When launched standalone, it provisions a private
## session directory and event log, propagates `CODETRACER_SHELL_*` variables to
## all descendants, and forwards the child's exit code.

import std/[os, osproc, strtabs, strutils]
when defined(posix):
  import std/posix
else:
  import std/tempfiles


type
  CtShellOptions* = object
    shell*: string
    cwd*: string
    outputDir*: string
    reportFile*: string
    whitelist*: string
    autoExport*: bool
    cleanupOutput*: bool
    command*: seq[string]
    showHelp*: bool

const CtShellUsage* = """Usage: ct shell [options] [-- <command> [args...]]

Start an interactive CodeTracer shell environment (or run a one-off command)
with CODETRACER_SHELL_* session reporting wired to CodeTracer.

Options:
  --shell <prog>          Shell executable to launch in interactive mode
  --cwd <dir>             Working directory for the shell or command
  --output-dir <dir>      Directory for recorded traces (CODETRACER_SHELL_RECORDS_OUTPUT)
  --report-file <path>    JSONL session event file (CODETRACER_SHELL_REPORT_FILE)
  --whitelist <patterns>  Colon-separated binary patterns (CODETRACER_SHELL_WHITELIST)
  --export                Auto-export recorded traces to zip archives
  --cleanup               Clean up temporary trace output folder on exit
  -h, --help              Show this help message
"""

proc parseCtShellArgs*(args: seq[string]): tuple[opts: CtShellOptions, error: string] =
  var i = 0
  while i < args.len:
    let a = args[i]
    template takeVal(flagName: string): string =
      inc i
      if i >= args.len:
        result.error = "ct shell: missing value for " & flagName
        return
      args[i]
    case a
    of "-h", "--help":
      result.opts.showHelp = true
      return
    of "--":
      result.opts.command = args[i + 1 .. ^1]
      if result.opts.command.len == 0:
        result.error = "ct shell: expected a command after '--'"
        return
      break
    of "--shell":
      result.opts.shell = takeVal("--shell")
    of "--cwd":
      result.opts.cwd = takeVal("--cwd")
    of "--output-dir":
      result.opts.outputDir = takeVal("--output-dir")
    of "--report-file":
      result.opts.reportFile = takeVal("--report-file")
    of "--whitelist":
      result.opts.whitelist = takeVal("--whitelist")
    of "--export":
      result.opts.autoExport = true
    of "--cleanup":
      result.opts.cleanupOutput = true
    else:
      if a.startsWith("--shell="):
        result.opts.shell = a["--shell=".len .. ^1]
      elif a.startsWith("--cwd="):
        result.opts.cwd = a["--cwd=".len .. ^1]
      elif a.startsWith("--output-dir="):
        result.opts.outputDir = a["--output-dir=".len .. ^1]
      elif a.startsWith("--report-file="):
        result.opts.reportFile = a["--report-file=".len .. ^1]
      elif a.startsWith("--whitelist="):
        result.opts.whitelist = a["--whitelist=".len .. ^1]
      elif a.startsWith("-"):
        result.error = "ct shell: unknown option '" & a & "'"
        return
      else:
        # Allow `ct shell <cmd> [args...]` as shorthand for one-off command.
        result.opts.command = args[i .. ^1]
        break
    inc i

proc resolveInteractiveShell*(overrideShell: string): string =
  var candidate = overrideShell.strip()
  if candidate.len == 0:
    candidate = getEnv("SHELL").strip()
  if candidate.len == 0:
    candidate = "bash"
  if candidate.isAbsolute and fileExists(candidate):
    return candidate
  let found = findExe(candidate)
  if found.len > 0:
    return found
  for fallback in ["bash", "zsh", "sh"]:
    let f = findExe(fallback)
    if f.len > 0:
      return f
  ""

proc buildCtShellEnv*(opts: CtShellOptions; sessionId: int;
                      sessionDir: string; reportFile: string;
                      ctBinPath: string): StringTableRef =
  ## Assemble the environment inherited by the interactive shell or one-off
  ## child command, wiring all `CODETRACER_SHELL_*` variables and putting
  ## `ct`'s directory first on `PATH`.
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    # `CODETRACER_SHELL_SOCKET` / `_ADDRESS` name a listener that tells
    # `ct record` to report there (CodeTracer-Shell.md §2.1 steps 2 and 5).
    # `ct shell` does not listen on one, and an inherited value would name
    # somebody else's: neither reaches the shell, so a recording made in it
    # reports through the report file only and never calls a socket that
    # does not exist.
    if k in ["CODETRACER_IN_UI_TEST", "CODETRACER_RECORDING",
             "CODETRACER_SHELL_SOCKET", "CODETRACER_SHELL_ADDRESS"]:
      continue
    result[k] = v

  let ctDir = if ctBinPath.len > 0: parentDir(ctBinPath) else: ""
  let existingPath = result.getOrDefault("PATH", "")
  if ctDir.len > 0:
    if existingPath.len > 0:
      result["PATH"] = ctDir & PathSep & existingPath
    else:
      result["PATH"] = ctDir
  if ctBinPath.len > 0:
    result["CODETRACER_BINARY_PATH"] = ctBinPath

  result["CODETRACER_SHELL_ACTIVE"] = "1"
  result["CODETRACER_SHELL_ID"] = $sessionId
  result["CODETRACER_SESSION_ID"] = $sessionId
  result["CODETRACER_SHELL_REPORT_FILE"] = reportFile
  if not result.hasKey("CODETRACER_SHELL_BASH_LOG_FILE") or
     result["CODETRACER_SHELL_BASH_LOG_FILE"].len == 0:
    result["CODETRACER_SHELL_BASH_LOG_FILE"] = sessionDir / "line"

  if opts.outputDir.len > 0:
    result["CODETRACER_SHELL_RECORDS_OUTPUT"] = opts.outputDir
  if opts.whitelist.len > 0:
    result["CODETRACER_SHELL_WHITELIST"] = opts.whitelist
  if opts.autoExport:
    result["CODETRACER_SHELL_EXPORT"] = "1"
  if opts.cleanupOutput:
    result["CODETRACER_SHELL_CLEANUP_OUTPUT_FOLDER"] = "1"
  if not result.hasKey("TERM") or result["TERM"].len == 0:
    result["TERM"] = "xterm-256color"

var runningChild {.global.}: int = 0
  ## The shell or command `ct shell` waits for (0: none), for the signal
  ## handler below.

when defined(posix):
  proc forwardToChild(sig: cint) {.noconv.} =
    ## SIGHUP (its terminal tab closed), SIGTERM (stopped) and SIGINT (Ctrl+C
    ## with `ct shell` in the terminal's foreground group) reach `ct shell`:
    ## pass the signal to the child and keep waiting for it, so `ct shell`
    ## returns through its cleanup (the session directory) instead of dying
    ## first. A child in the same foreground group already got the Ctrl+C
    ## from the terminal; a second SIGINT changes nothing for it. `kill` is
    ## async-signal-safe.
    if runningChild > 0:
      discard posix.kill(Pid(runningChild), sig)

  proc installSignalForwarding() =
    for sig in [SIGHUP, SIGTERM, SIGINT]:
      discard posix.signal(sig, forwardToChild)

proc runtimeDirUsable*(path: string): bool =
  ## Whether `path` may hold `ct shell`'s private session directory: an
  ## ABSOLUTE path to a real directory (not a symlink, checked with `lstat`)
  ## owned by this user with no group or other permission bits — what the
  ## XDG Base Directory spec promises of `$XDG_RUNTIME_DIR`
  ## (https://specifications.freedesktop.org/basedir-spec/latest/), checked
  ## rather than trusted, since any environment can set the variable.
  when defined(posix):
    if path.len == 0 or not path.isAbsolute:
      return false
    var st: Stat
    if lstat(path.cstring, st) != 0:
      return false
    S_ISDIR(st.st_mode) and st.st_uid == getuid() and
      (int(st.st_mode) and 0o077) == 0
  else:
    false

proc sessionDirBase*(): string =
  ## Where the session directory is made: `$XDG_RUNTIME_DIR` when it passes
  ## `runtimeDirUsable`, else the temp directory (where `mkdtemp` still makes
  ## a fresh 0700 directory).
  let xdg = getEnv("XDG_RUNTIME_DIR")
  if runtimeDirUsable(xdg): xdg else: getTempDir()

proc privateSessionDir(sessionId: int): string =
  ## A directory only this user can enter, created fresh under
  ## `sessionDirBase` through `mkdtemp`, which creates a NEW directory with
  ## mode 0700 and fails rather than reuse a path someone else made. The bash
  ## rcfile `ct shell` sources lives here: a predictable path under a shared
  ## /tmp would let another local user plant it.
  let base = sessionDirBase()
  when defined(posix):
    var tmpl = base / ("codetracer-ct-shell-" & $sessionId & "-XXXXXX")
    let made = posix.mkdtemp(tmpl.cstring)
    if made.isNil:
      raise newException(OSError, "ct shell: cannot create a private session " &
                         "directory under " & base & ": " & osErrorMsg(osLastError()))
    # `mkdtemp` filled the X's in place: the template is the directory now.
    tmpl
  else:
    createTempDir("codetracer-ct-shell-" & $sessionId & "-", "", base)

proc writeBashRcFile(sessionDir: string; sessionId: int): string =
  result = sessionDir / "ct_shell_bashrc.sh"
  let content = """# Auto-generated CodeTracer Shell rcfile
if [ -f "$HOME/.bashrc" ]; then
  . "$HOME/.bashrc"
fi
export CODETRACER_SHELL_ACTIVE=1
export PS1='(ct shell) \w \$ '
printf 'CodeTracer Shell active (session %s) — run "ct record <prog>" or "ct shell -- <cmd>"\n' """ &
    quoteShell($sessionId) & "\n"
  writeFile(result, content)

proc runOneOffCommand(opts: CtShellOptions; env: StringTableRef): int =
  ## `ct shell -- <cmd>`: run `<cmd>` in the CodeTracer shell's environment.
  ## The command itself reports NOTHING: the session events are recordings'
  ## (`ct record` run inside it reports its own), and a plain command is not
  ## one (CodeTracer-Shell.md §2.3 has no plain-command event), so `ct shell
  ## -- make` adds no recording mark to the pane.
  let prog = opts.command[0]
  let childArgs = if opts.command.len > 1: opts.command[1 .. ^1] else: @[]
  let workDir = if opts.cwd.len > 0: opts.cwd else: getCurrentDir()
  var p: Process
  try:
    p = startProcess(prog, workingDir = workDir, args = childArgs, env = env,
                     options = {poUsePath, poParentStreams})
  except CatchableError as e:
    stderr.writeLine("ct shell: could not run '" & prog & "': " & e.msg)
    return 127
  runningChild = p.processID
  result = p.waitForExit()
  runningChild = 0
  p.close()

proc runInteractiveShell(opts: CtShellOptions; sessionId: int;
                         sessionDir: string; env: StringTableRef): int =
  let shellBin = resolveInteractiveShell(opts.shell)
  if shellBin.len == 0:
    stderr.writeLine("ct shell: could not find an interactive shell (tried $SHELL, bash, zsh, sh)")
    return 1
  let workDir = if opts.cwd.len > 0: opts.cwd else: getCurrentDir()
  let base = extractFilename(shellBin).toLowerAscii()
  var args: seq[string] = @[]
  if base == "bash" or base == "bash.exe":
    let rcPath = writeBashRcFile(sessionDir, sessionId)
    args = @["--rcfile", rcPath, "-i"]
  elif base == "zsh" or base == "zsh.exe":
    env["PS1"] = "(ct shell) %~ %# "
    args = @["-i"]
  elif base == "fish" or base == "fish.exe":
    args = @["-i"]
  else:
    env["PS1"] = "(ct shell) $ "
    args = @["-i"]

  try:
    let p = startProcess(shellBin, workingDir = workDir, args = args, env = env,
                         options = {poUsePath, poParentStreams})
    runningChild = p.processID
    result = p.waitForExit()
    runningChild = 0
    p.close()
  except CatchableError as e:
    stderr.writeLine("ct shell: failed to start '" & shellBin & "': " & e.msg)
    result = 1

proc runCtShellCommand*(args: seq[string]): int =
  ## Entry point for `ct shell`.
  let parsed = parseCtShellArgs(args)
  if parsed.error.len > 0:
    stderr.writeLine(parsed.error)
    return 2
  let opts = parsed.opts
  if opts.showHelp:
    stdout.write(CtShellUsage)
    return 0

  var sessionId = 0
  let existingSession = getEnv("CODETRACER_SESSION_ID").strip()
  if existingSession.len > 0:
    try:
      sessionId = parseInt(existingSession)
    except ValueError:
      sessionId = 0
  if sessionId <= 0:
    # CodeTracer-Shell.md §2.1 step 1 has the trace index hand out the
    # session id; `ct shell` has no index session yet, so outside a pane
    # (which passes its own `CODETRACER_SESSION_ID`) it derives one from its
    # pid. Ids are only compared within one shell's report file.
    sessionId = getCurrentProcessId() * 100 + 1

  let sessionDir =
    try: privateSessionDir(sessionId)
    except OSError as e:
      stderr.writeLine(e.msg)
      return 1
  when defined(posix):
    installSignalForwarding()
  defer:
    try:
      removeDir(sessionDir)
    except CatchableError:
      discard

  var reportFile = opts.reportFile
  if reportFile.len == 0:
    reportFile = getEnv("CODETRACER_SHELL_REPORT_FILE").strip()
  if reportFile.len == 0:
    reportFile = sessionDir / "events.jsonl"
    writeFile(reportFile, "")
  else:
    let rpDir = parentDir(reportFile)
    if rpDir.len > 0 and not dirExists(rpDir):
      createDir(rpDir)
    if not fileExists(reportFile):
      writeFile(reportFile, "")

  let ctBinPath = getAppFilename()
  let env = buildCtShellEnv(opts, sessionId, sessionDir, reportFile, ctBinPath)

  if opts.command.len > 0:
    runOneOffCommand(opts, env)
  else:
    runInteractiveShell(opts, sessionId, sessionDir, env)
