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

import std/[json, os, osproc, strtabs, strutils, times]

import ../common/types
import ../common/trace_index
import ./trace/shell as trace_shell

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
    if k in ["CODETRACER_IN_UI_TEST", "CODETRACER_RECORDING"]:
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
  if not result.hasKey("CODETRACER_SHELL_SOCKET") or
     result["CODETRACER_SHELL_SOCKET"].len == 0:
    result["CODETRACER_SHELL_SOCKET"] = sessionDir / "events.sock"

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

proc emitCommandSessionEvent*(reportFile: string; sessionId, actionId: int;
                              commandText: string; status: SessionEventStatus;
                              errorMessage = ""; program = "") =
  ## Append one `SessionEvent` line (and write an OSC 6973 action mark to
  ## `/dev/tty` when available) so `ShellVM` marks the command's output lines.
  let statusWord =
    case status
    of WorkingStatus: "working"
    of OkStatus: "ok"
    of ErrorStatus: "error"
  trace_shell.markShellTerminal(actionId, statusWord)
  if reportFile.len == 0:
    return
  let ev = SessionEvent(
    kind: RecordingCommand,
    status: status,
    sessionId: sessionId,
    actionId: actionId,
    command: commandText,
    firstLine: -1,
    lastLine: -1,
    errorMessage: errorMessage,
    time: $getTime(),
    recordPid: actionId,
    trace: Trace(program: program),
  )
  appendReportLine(reportFile, $sessionEventJson(ev))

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

proc runOneOffCommand(opts: CtShellOptions; sessionId: int;
                      reportFile: string; env: StringTableRef): int =
  let prog = opts.command[0]
  let childArgs = if opts.command.len > 1: opts.command[1 .. ^1] else: @[]
  let cmdLine = opts.command.join(" ")
  let workDir = if opts.cwd.len > 0: opts.cwd else: getCurrentDir()
  var p: Process
  try:
    p = startProcess(prog, workingDir = workDir, args = childArgs, env = env,
                     options = {poUsePath, poParentStreams})
  except CatchableError as e:
    let aid = getCurrentProcessId()
    emitCommandSessionEvent(reportFile, sessionId, aid, cmdLine, ErrorStatus,
                            errorMessage = e.msg, program = prog)
    stderr.writeLine("ct shell: could not run '" & prog & "': " & e.msg)
    return 127
  let aid = p.processID
  emitCommandSessionEvent(reportFile, sessionId, aid, cmdLine, WorkingStatus,
                          program = prog)
  let code = p.waitForExit()
  p.close()
  if code == 0:
    emitCommandSessionEvent(reportFile, sessionId, aid, cmdLine, OkStatus,
                            program = prog)
  else:
    emitCommandSessionEvent(reportFile, sessionId, aid, cmdLine, ErrorStatus,
                            errorMessage = "exited with status " & $code,
                            program = prog)
  code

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
    result = p.waitForExit()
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
    sessionId = getCurrentProcessId() * 100 + 1

  let sessionDir = getTempDir() / ("codetracer-ct-shell-" & $sessionId & "-" &
                                   $getCurrentProcessId())
  createDir(sessionDir)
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
    runOneOffCommand(opts, sessionId, reportFile, env)
  else:
    runInteractiveShell(opts, sessionId, sessionDir, env)
