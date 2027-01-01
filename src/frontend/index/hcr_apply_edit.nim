## Runs the project's apply-edit command: the one runner behind the live-edit
## panel (`ipc_utils.onHcrApplyEdit`) and a saved file (`applySavedFile`).
##
## One command runs at a time. Edits that arrive during a run wait their turn,
## and a file that is already waiting is not queued again: the command reads the
## file when it starts, so it sees the latest save.
##
## An edit belongs to the session it was made in. When that one is over at its
## turn, it does not run: a waiting save is dropped, and a waiting typed edit is
## answered with `edit-dropped`. So is one whose project is no longer the opened
## one.
##
## Nothing here judges an edit. The command's JSON report is forwarded as it is,
## and a run without a report is its own named outcome, `command-failed`.

import
  std / [ asyncjs, jsffi, strformat ],
  electron_vars, config, command_runner, hcr_launch, served_client, tab_answers,
  ../lib/[ jslib ],
  ../../common/[ ct_logging, tool_lookup, tool_lookup_node ]
from ./workspace_trust import nil

type
  ApplyEditRun* = ref object
    request*: JsObject
      ## The renderer message that asked: its tab gets the answer.
    edit*: cstring
      ## What the panel shows while it runs: a saved file's path, or the typed
      ## text.
    folder*: cstring
      ## Where `command` runs: the project folder.
    command*: cstring
    interpreter*: cstring
      ## Optional executable that runs `command`.
    args*: JsObject
    reportPath*: cstring
      ## The file that `args` tell the command to write its report to.
    ownsReportDir*: bool
      ## Whether the report's directory is removed once the report is read.
    timeoutMs*: int
      ## Ends a command that runs longer.

  QueuedEdit = object
    request: JsObject
    savedFile: string
      ## The absolute path of a saved file, or `""` for a typed edit.
    session: int
      ## The session the edit was made in, or 0.
    prepare: proc(request: JsObject): ApplyEditRun
      ## Called when the edit's turn comes. `nil` drops it.

var
  # Variables only so that a test does not wait for minutes.
  sessionRunTimeoutMs* = 120_000
    ## A command that never ended would hold up every later edit.
  oneShotRunTimeoutMs* = 600_000
    ## The same without a session, where the command may first wait for a marker
    ## of the running program (`CODETRACER_HCR_MARKER_TIMEOUT_MS`).
  hardKillDelayMs* = 5_000
    ## A command that is still there this long after it was told to stop is
    ## killed, with every process it started.
  posixShell*: cstring = "/bin/sh"
    ## Runs the few lines that do this when CodeTracer itself has quit.

var
  waiting: seq[QueuedEdit] = @[]
  running = false
  announced: JsObject = nil
    ## The request whose command the panel was told has started.
  announcedEdit: cstring
    ## What the panel was told it is.
  announcedTo: JsObject = nil
    ## The window that was told. It gets the answer too.
  sessionRuns = 0

proc nodeEnv*(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc nodePid(): int {.importjs: "(process.pid)@".}
proc resolvePath(path: cstring): cstring {.importjs: "require('path').resolve(#)".}
proc absoluteProgram(folder, program: cstring): cstring {.importjs: """
  (function (folder, program) {
    var path = require('path');
    var byPath = program.includes('/') || program.includes(path.sep);
    return byPath ? path.resolve(folder, program) : program;
  })(#, #)""".}
  ## A program named by a path, seen from `folder`. A bare name stays: it is
  ## looked up in `PATH`.
proc joinPath(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}
proc realPath(path: cstring): cstring {.importjs: """
  (function (p) {
    try { return require('fs').realpathSync(p); } catch (e) { return ''; }
  })(#)""".}
  ## The path with every symbolic link resolved, or `""` when that fails.
proc isBelow(folder, path: cstring): bool {.importjs: """
  (function (folder, path) {
    var p = require('path'), rel = p.relative(folder, path);
    return rel !== '' && rel !== '..' && !rel.startsWith('..' + p.sep) && !p.isAbsolute(rel);
  })(#, #)""".}

proc clearFile(path: cstring): bool {.importjs: """
  (function (p) {
    var fs = require('fs');
    try { fs.truncateSync(p); return true; }
    catch (e) { if (e.code === 'ENOENT') { return true; } }
    try { fs.unlinkSync(p); return true; } catch (e) { return false; }
  })(#)""".}
  ## Whether no old content is left. A link stays, and so does what it leads to.

proc prependProcessArg(args: JsObject, value: cstring): JsObject {.
  importjs: "((function(a, v) { a.unshift(v); return a; })(#, #))".}

proc readJsonReport(path: cstring): JsObject {.importjs: """
  ((function(p){
    try { return JSON.parse(require('fs').readFileSync(p, 'utf8')); }
    catch (e) { return null; }
  })(#))
""".}
  ## Read the apply-edit command's JSON report, or `null` if it is absent or
  ## unreadable. The two failures are deliberately one answer here: either way
  ## the command produced no verdict, and the caller reports that as its own
  ## named outcome rather than guessing at one.

proc isJsNull(value: JsObject): bool {.importjs: "(# == null)".}

proc sendApplyEditResult(request, status, surfaceRow, message, remedy: JsObject) =
  if mainWindow.isNil:
    return
  # Twice: the window's one live-edit panel shows every edit, so its message
  # names no tab. The tab that asked gets the notification. An edit that is
  # refused at once can be answered while the command of another still runs, so
  # the panel is told whether this one ran.
  let ran = not announced.isNil and announced == request
  if ran:
    announced = nil
  mainWindow.webContents.send "CODETRACER::hcr-apply-edit-ended", js{
    ran: ran, status: status, surfaceRow: surfaceRow, message: message, remedy: remedy}
  mainWindow.webContents.send "CODETRACER::hcr-apply-edit-result", answerFor(request, js{
    status: status, surfaceRow: surfaceRow, message: message, remedy: remedy})

proc sendApplyEditStarted(run: ApplyEditRun) =
  ## Tell the panel which edit is being applied. `hcr-apply-edit-ended` with
  ## `ran` always follows.
  if mainWindow.isNil:
    return
  announced = run.request
  announcedEdit = run.edit
  announcedTo = currentClient()
  mainWindow.webContents.send "CODETRACER::hcr-apply-edit-started", js{edit: run.edit}

proc tellRunningEdit*() =
  ## Tell a page that loaded again which edit is running: it has forgotten.
  ## Another window is not told, because it would never hear the answer.
  if mainWindow.isNil or announced.isNil or announcedTo != currentClient():
    return
  mainWindow.webContents.send "CODETRACER::hcr-apply-edit-started",
    js{edit: announcedEdit}

proc refuseApplyEdit*(request: JsObject, status, message: cstring) =
  ## Answer an edit that never reached the command.
  sendApplyEditResult(request, status.toJs, cstring"".toJs, message.toJs, cstring"".toJs)

proc refuseWithoutCommand*(request: JsObject) =
  refuseApplyEdit(request, cstring"not-configured",
    cstring"no apply-edit command is configured for this project; name it as `hcr.applyEditCommand` in the project's .vscode/launch.json, or set CODETRACER_HCR_APPLY_EDIT_CMD")

proc nodeEnvPath*(name: cstring): cstring =
  ## A path from the environment, not of a program or a script. A relative one
  ## is meant from where CodeTracer was started, but the command runs in the
  ## project folder.
  result = nodeEnv(name)
  if result.len > 0:
    result = resolvePath(result)

proc nodeEnvProgram*(name: cstring): tuple[program, problem: cstring] =
  ## The program that a variable names: by its full path, or by a bare name, which
  ## is looked up. `problem` says why there is none although one is named.
  let value = $nodeEnv(name)
  let refused = relativePathProblem($name, value)
  if refused.len > 0: return (cstring"", cstring(refused))
  if value.len == 0 or value.hasFolder: return (cstring(value), cstring"")
  let found = findToolOnNode(value)
  if found.len > 0: (cstring(found), cstring"")
  else: (cstring"", cstring($name & " is set to '" & value &
    "', and there is no such program on the search path."))

proc applyEditCommand*(): tuple[command, interpreter, problem: cstring] =
  ## The command and its interpreter. A session that this process launched
  ## names its own, seen from its project folder; otherwise the environment
  ## does. `problem` says why what the environment names is not used.
  const
    CommandEnv = cstring"CODETRACER_HCR_APPLY_EDIT_CMD"
    InterpreterEnv = cstring"CODETRACER_HCR_APPLY_EDIT_INTERPRETER"
  let launched = activeHcrApplyEditCommand()
  if activeHcrSessionDir().len > 0:
    result.interpreter =
      absoluteProgram(activeHcrFolder(), activeHcrApplyEditInterpreter())
  else:
    (result.interpreter, result.problem) = nodeEnvProgram(InterpreterEnv)
  if launched.len > 0:
    result.command = absoluteProgram(activeHcrFolder(), launched)
  elif result.problem.len > 0: return
  elif result.interpreter.len > 0:
    # An interpreter does not look its script up in `PATH`.
    result.command = nodeEnv(CommandEnv)
    result.problem = cstring(fullPathProblem($CommandEnv, $result.command))
  else:
    (result.command, result.problem) = nodeEnvProgram(CommandEnv)

proc openFolder(): cstring =
  ## The project folder that is open now, or `""`.
  if data.workspaceFolder.isNil: cstring"" else: data.workspaceFolder

proc sessionReportPath*(sessionDir: cstring): cstring =
  ## A new report file for each run, so that no run can read another's answer.
  inc sessionRuns
  joinPath(sessionDir, cstring(&"apply-edit-{nodePid()}-{sessionRuns}.json"))

proc makeReportDir(): cstring {.importjs: """
  ((function () {
    var path = require('path');
    return require('fs').mkdtempSync(path.join(require('os').tmpdir(), 'ct-hcr-report-'));
  })()@)
""".}

proc removeDirOf(path: cstring) {.importjs: """
  (function (p) {
    try { require('fs').rmSync(require('path').dirname(p), {recursive: true, force: true}); }
    catch (e) {}
  })(#)
""".}

proc atProcessExit(action: proc()) {.importjs: "process.on('exit', #)".}

var
  ownedReports: seq[cstring] = @[]
    ## The reports whose directories are still to be removed.
  removesAtExit = false

proc newReportPath*(): cstring =
  ## A report file for a run without a session, in a new directory of its own.
  ## Set `ownsReportDir` for the run: the directory goes when the run is over,
  ## or when CodeTracer quits before that.
  result = joinPath(makeReportDir(), cstring"apply-edit.json")
  ownedReports.add result
  if not removesAtExit:
    removesAtExit = true
    atProcessExit(proc() =
      for report in ownedReports: removeDirOf(report))

proc releaseReport(run: ApplyEditRun) =
  if run.ownsReportDir:
    removeDirOf(run.reportPath)
    let index = ownedReports.find(run.reportPath)
    if index >= 0: ownedReports.delete(index)

proc startNext()

proc finishRun(run: ApplyEditRun, outcome: CommandOutcome) =
  # The command's EXIT CODE is not the answer and is not read here: 0 is
  # applied, 2 is a refusal and 1 is the command itself failing. The JSON report
  # is the answer, and its absence is its own named outcome. A command that
  # reported and then ran too long has still given its answer.
  let report = readJsonReport(run.reportPath)
  releaseReport(run)
  if not isJsNull(report):
    sendApplyEditResult(run.request, report.status, report.surfaceRow, report.message,
                        report.remedy)
  elif outcome.timedOut:
    refuseApplyEdit(run.request, cstring"command-failed",
      cstring(&"the apply-edit command did not finish within {run.timeoutMs div 1000} s"))
  else:
    var detail = $outcome.error
    if detail.len == 0:
      detail = $outcome.stderr
    if detail.len == 0:
      detail = $outcome.stdout
    refuseApplyEdit(run.request, cstring"command-failed",
      cstring("the apply-edit command produced no report: " & detail))

proc start(run: ApplyEditRun) =
  # Taken before the question, links followed: what is shown is what starts.
  let command =
    cstring(workspace_trust.resolvedBeforeAsking($run.command, $run.folder))
  let interpreter =
    cstring(workspace_trust.resolvedBeforeAsking($run.interpreter, $run.folder))
  let executable =
    if run.interpreter.len > 0: interpreter else: command
  let args =
    if run.interpreter.len > 0: prependProcessArg(run.args, command)
    else: run.args
  # A report that is kept (`CODETRACER_HCR_REPORT`) may still be there from the
  # run before. It is not the answer to this one.
  if not clearFile(run.reportPath):
    raise newException(IOError, "the report of an earlier run cannot be removed: " &
      $run.reportPath)
  proc go(folder = run.folder) =
    runCommand(executable, args, folder, run.timeoutMs, hardKillDelayMs,
        posixShell) do (outcome: CommandOutcome):
      try:
        finishRun(run, outcome)
      except:
        errorPrint "apply-edit result: ", getCurrentExceptionMsg()
      running = false
      startNext()
  when workspace_trust.ctWorkspaceTrust:
    # The project's apply-edit command is one of its tasks: it runs in a
    # trusted workspace, or once when the user says so (Workspace-Trust.md
    # §2.1, §2.3). It ends within `timeoutMs`, so a withdrawal does not
    # wait on it long.
    proc words(a: JsObject): seq[cstring] {.importjs:
      "((a) => (Array.isArray(a) ? a.map(String) : []))(#)".}
    var shownArgs: seq[string]
    for word in words(args): shownArgs.add $word
    proc notRun(why: string) =
      # Answered, its report folder let go, and the queue moves on.
      try:
        releaseReport(run)
        refuseApplyEdit(run.request, cstring"command-failed", cstring(why))
      except:
        errorPrint "apply-edit result: ", getCurrentExceptionMsg()
      running = false
      startNext()
    proc gated() {.async.} =
      let answer = await workspace_trust.askToStart(mainWindow,
        workspace_trust.skTask, workspace_trust.StartCommand(
          program: $executable, args: shownArgs, cwd: $run.folder))
      if answer.grant == workspace_trust.sgRefused:
        notRun(workspace_trust.notStarted(answer, "the apply-edit command"))
      else:
        try:
          go(cstring(workspace_trust.runIn(answer, $run.folder)))
        except:
          notRun("the apply-edit command could not be started: " &
            getCurrentExceptionMsg())
    discard gated()
  else:
    go()

proc startNext() =
  while not running and waiting.len > 0:
    let next = waiting[0]
    waiting.delete(0)
    try:
      let run = next.prepare(next.request)
      if run.isNil:
        continue
      running = true
      sendApplyEditStarted(run)
      start(run)
    except:
      running = false
      refuseApplyEdit(next.request, cstring"command-failed",
        cstring("the apply-edit command could not be started: " &
          getCurrentExceptionMsg()))

proc dropTypedEdit(run: ApplyEditRun, reason: cstring) =
  releaseReport(run)
  refuseApplyEdit(run.request, cstring"edit-dropped",
    cstring("the edit was not applied: " & $reason))

proc enqueueApplyEdit*(run: ApplyEditRun) =
  ## Run a typed edit after the edits that came before it. It runs in the
  ## project it was typed in, or not at all.
  let
    session = activeHcrSessionNumber()
    folder = openFolder()
  # A session's command belongs to the project the session was launched from.
  run.folder = if session != 0: activeHcrFolder() else: folder
  waiting.add QueuedEdit(
    request: run.request, savedFile: "", session: session,
    prepare: proc(request: JsObject): ApplyEditRun =
      if session != 0 and activeHcrSessionNumber() != session:
        dropTypedEdit(run,
          cstring"the live-edit session it was typed in ended before its turn came")
        return nil
      # Back in the session's own project is as good as never having left it.
      if openFolder() != folder and openFolder() != run.folder:
        dropTypedEdit(run,
          cstring"another project was opened before its turn came")
        return nil
      run)
  startNext()

proc savedFileArgs(file, sessionDir, reportPath: cstring): JsObject {.importjs:
  "(['--edit-file', #, '--session-dir', #, '--json-out', #])".}

proc isApplied(file: cstring): bool =
  ## Whether the open session applies this file when it is saved: it asked for
  ## that, and the file is inside the folder it was launched from.
  ##
  ## Inside means where the file really is, with every symbolic link resolved.
  if not activeHcrApplyOnSave():
    return false
  let
    folder = realPath(activeHcrFolder())
    real = realPath(file)
  folder.len > 0 and real.len > 0 and isBelow(folder, real)

proc prepareSavedFile(file: string, session: int, request: JsObject): ApplyEditRun =
  # Asked again when the turn comes: the session may have ended in between,
  # another one may be open, and the file may have become a link to somewhere
  # else.
  if activeHcrSessionNumber() != session or not isApplied(cstring(file)):
    return nil
  let (command, interpreter, problem) = applyEditCommand()
  if problem.len > 0:
    refuseApplyEdit(request, cstring"not-configured", problem)
    return nil
  if command.len == 0:
    refuseWithoutCommand(request)
    return nil
  let sessionDir = activeHcrSessionDir()
  let reportPath = sessionReportPath(sessionDir)
  infoPrint "index: running the apply-edit command for the saved file " & file
  ApplyEditRun(
    request: request,
    edit: cstring(file),
    folder: activeHcrFolder(),
    command: command,
    interpreter: interpreter,
    args: savedFileArgs(cstring(file), sessionDir, reportPath),
    reportPath: reportPath,
    timeoutMs: sessionRunTimeoutMs)

proc applySavedFile*(path: cstring, request: JsObject) =
  ## Hand a file that was just written to the project's apply-edit command, when
  ## the live-edit session that CodeTracer launched asks for it
  ## (`hcr.applyOnSave`) and the file is inside that session's project folder.
  ## Returns without waiting for the command, which gets the path as it was
  ## saved.
  if not isApplied(path):
    return
  let
    file = $resolvePath(path)
    session = activeHcrSessionNumber()
  for index in 0 ..< waiting.len:
    if waiting[index].savedFile == file and waiting[index].session == session:
      waiting[index].request = request
      return
  waiting.add QueuedEdit(
    request: request,
    savedFile: file,
    session: session,
    prepare: proc(request: JsObject): ApplyEditRun =
      prepareSavedFile(file, session, request))
  startNext()
