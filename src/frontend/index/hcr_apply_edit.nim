## Runs the project's apply-edit command: the one runner behind the live-edit
## panel (`ipc_utils.onHcrApplyEdit`) and a saved file (`applySavedFile`).
##
## One command runs at a time. Edits that arrive during a run wait their turn,
## and a file that is already waiting is not queued again: the command reads the
## file when it starts, so it sees the latest save.
##
## Nothing here judges an edit. The command's JSON report is forwarded as it is,
## and a run without a report is its own named outcome, `command-failed`.

import
  std / [ jsffi, strformat ],
  electron_vars, config, hcr_launch, tab_answers,
  ../lib/[ jslib ],
  ../../common/[ ct_logging, trace_source_paths ]

type
  ApplyEditRun* = ref object
    request*: JsObject
      ## The renderer message that asked: its tab gets the answer.
    command*: cstring
    interpreter*: cstring
      ## Optional executable that runs `command`.
    args*: JsObject
    reportPath*: cstring
      ## The file that `args` tell the command to write its report to.
    ownsReportDir*: bool
      ## Whether the report's directory is removed once the report is read.
    timeoutMs*: int
      ## Ends a command that runs longer; 0 waits for ever.

  QueuedEdit = object
    request: JsObject
    savedFile: string
      ## The absolute path of a saved file, or `""` for a typed edit.
    prepare: proc(request: JsObject): ApplyEditRun
      ## Called when the edit's turn comes. `nil` drops it.

var
  # Variables only so that a test does not wait for minutes.
  sessionRunTimeoutMs* = 120_000
    ## A command that never ended would hold up every later edit.
  hardKillDelayMs* = 5_000
    ## A command that is still there this long after it was told to stop is
    ## killed.

var
  waiting: seq[QueuedEdit] = @[]
  running = false
  sessionRuns = 0

proc nodeEnv*(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc nodePid(): int {.importjs: "(process.pid)@".}
proc resolvePath(path: cstring): cstring {.importjs: "require('path').resolve(#)".}
proc joinPath(a, b: cstring): cstring {.importjs: "require('path').join(#, #)".}
proc realPath(path: cstring): cstring {.importjs: """
  (function (p) {
    try { return require('fs').realpathSync(p); } catch (e) { return ''; }
  })(#)""".}
  ## The path with every symbolic link resolved, or `""` when that fails.

proc execFileJson(
    command: cstring, args: JsObject, timeoutMs, hardKillMs: int,
    callback: proc(err: JsObject, stdout: cstring, stderr: cstring)) {.importjs: """
  (function (command, args, timeoutMs, hardKillMs, callback) {
    var hardKill = null;
    var child = require('child_process').execFile(command, args,
      {maxBuffer: 8 * 1024 * 1024, timeout: timeoutMs},
      function (err, stdout, stderr) {
        clearTimeout(hardKill);
        callback(err, stdout, stderr);
      });
    if (timeoutMs > 0 && child.pid !== undefined) {
      hardKill = setTimeout(function () { child.kill('SIGKILL'); }, timeoutMs + hardKillMs);
    }
  })(#, #, #, #, #)""".}
  ## Node's `timeout` asks the command to stop. One that ignores it is killed
  ## `hardKillMs` later.

proc wasTimedOut(err: JsObject): bool {.importjs: "(#?.killed === true)".}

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
  mainWindow.webContents.send "CODETRACER::hcr-apply-edit-result", answerFor(request, js{
    status: status, surfaceRow: surfaceRow, message: message, remedy: remedy})

proc refuseApplyEdit*(request: JsObject, status, message: cstring) =
  ## Answer an edit that never reached the command.
  sendApplyEditResult(request, status.toJs, cstring"".toJs, message.toJs, cstring"".toJs)

proc refuseWithoutCommand*(request: JsObject) =
  refuseApplyEdit(request, cstring"not-configured",
    cstring"no apply-edit command is configured for this project; name it as `hcr.applyEditCommand` in the project's .vscode/launch.json, or set CODETRACER_HCR_APPLY_EDIT_CMD")

proc applyEditCommand*(): tuple[command, interpreter: cstring] =
  ## The command and its interpreter. A session that this process launched
  ## names its own; otherwise the environment does.
  let launched = activeHcrApplyEditCommand()
  result.command =
    if launched.len > 0: launched
    else: nodeEnv(cstring"CODETRACER_HCR_APPLY_EDIT_CMD")
  result.interpreter =
    if activeHcrSessionDir().len > 0: activeHcrApplyEditInterpreter()
    else: nodeEnv(cstring"CODETRACER_HCR_APPLY_EDIT_INTERPRETER")

proc sessionReportPath*(sessionDir: cstring): cstring =
  ## A new report file for each run, so that no run can read another's answer.
  inc sessionRuns
  joinPath(sessionDir, cstring(&"apply-edit-{nodePid()}-{sessionRuns}.json"))

proc newReportPath*(): cstring {.importjs: """
  ((function () {
    var path = require('path');
    var dir = require('fs').mkdtempSync(path.join(require('os').tmpdir(), 'ct-hcr-report-'));
    return path.join(dir, 'apply-edit.json');
  })()@)
""".}
  ## A report file for a run without a session, in a new directory of its own.
  ## Set `ownsReportDir` for the run.

proc removeDirOf(path: cstring) {.importjs: """
  (function (p) {
    try { require('fs').rmSync(require('path').dirname(p), {recursive: true, force: true}); }
    catch (e) {}
  })(#)
""".}

proc startNext()

proc finishRun(run: ApplyEditRun, err: JsObject, stdout, stderr: cstring) =
  # The command's EXIT CODE is not the answer and is not read here: 0 is
  # applied, 2 is a refusal and 1 is the command itself failing, and all three
  # arrive in `err` as "non-zero" with no way to tell them apart. The JSON
  # report is the answer, and its absence is its own named outcome rather than
  # being folded into whichever of the three happened to be true.
  let report = readJsonReport(run.reportPath)
  if run.ownsReportDir:
    removeDirOf(run.reportPath)
  if not isJsNull(report):
    sendApplyEditResult(run.request, report.status, report.surfaceRow, report.message,
                        report.remedy)
  elif wasTimedOut(err):
    refuseApplyEdit(run.request, cstring"command-failed",
      cstring(&"the apply-edit command did not finish within {run.timeoutMs div 1000} s"))
  else:
    var detail = $stderr
    if detail.len == 0:
      detail = $stdout
    refuseApplyEdit(run.request, cstring"command-failed",
      cstring("the apply-edit command produced no report: " & detail))

proc start(run: ApplyEditRun) =
  let executable =
    if run.interpreter.len > 0: run.interpreter else: run.command
  let args =
    if run.interpreter.len > 0: prependProcessArg(run.args, run.command)
    else: run.args
  execFileJson(executable, args, run.timeoutMs, hardKillDelayMs) do (
      err: JsObject, stdout: cstring, stderr: cstring):
    try:
      finishRun(run, err, stdout, stderr)
    except:
      errorPrint "apply-edit result: ", getCurrentExceptionMsg()
    running = false
    startNext()

proc startNext() =
  while not running and waiting.len > 0:
    let next = waiting[0]
    waiting.delete(0)
    try:
      let run = next.prepare(next.request)
      if run.isNil:
        continue
      running = true
      start(run)
    except:
      running = false
      refuseApplyEdit(next.request, cstring"command-failed",
        cstring("the apply-edit command could not be started: " &
          getCurrentExceptionMsg()))

proc enqueueApplyEdit*(run: ApplyEditRun) =
  ## Run a typed edit after the edits that came before it.
  waiting.add QueuedEdit(
    request: run.request, savedFile: "",
    prepare: proc(request: JsObject): ApplyEditRun = run)
  startNext()

proc savedFileArgs(file, sessionDir, reportPath: cstring): JsObject {.importjs:
  "(['--edit-file', #, '--session-dir', #, '--json-out', #])".}

proc prepareSavedFile(file: string, request: JsObject): ApplyEditRun =
  # Asked again when the turn comes: the session may have ended in between.
  if not activeHcrApplyOnSave():
    return nil
  let (command, interpreter) = applyEditCommand()
  if command.len == 0:
    refuseWithoutCommand(request)
    return nil
  let sessionDir = activeHcrSessionDir()
  let reportPath = sessionReportPath(sessionDir)
  infoPrint "index: running the apply-edit command for the saved file " & file
  ApplyEditRun(
    request: request,
    command: command,
    interpreter: interpreter,
    args: savedFileArgs(cstring(file), sessionDir, reportPath),
    reportPath: reportPath,
    timeoutMs: sessionRunTimeoutMs)

proc applySavedFile*(path: cstring, request: JsObject) =
  ## Hand a file that was just written to the project's apply-edit command, when
  ## the live-edit session that CodeTracer launched asks for it
  ## (`hcr.applyOnSave`) and the file is inside the opened folder. Returns
  ## without waiting for the command.
  ##
  ## Inside means where the file really is, with every symbolic link resolved.
  ## The command still gets the path as it was saved.
  if not activeHcrApplyOnSave():
    return
  if data.workspaceFolder.isNil or data.workspaceFolder.len == 0:
    return
  let file = $resolvePath(path)
  let
    realRoot = $realPath(data.workspaceFolder)
    realFile = $realPath(path)
  if realFile.len == 0 or not isPathWithinRoot(realRoot, realFile):
    return
  for index in 0 ..< waiting.len:
    if waiting[index].savedFile == file:
      waiting[index].request = request
      return
  waiting.add QueuedEdit(
    request: request,
    savedFile: file,
    prepare: proc(request: JsObject): ApplyEditRun =
      prepareSavedFile(file, request))
  startNext()
