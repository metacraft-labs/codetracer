## The desktop's workspace trust (`src/frontend/index/workspace_trust.nim`,
## compiled with `-d:ctIndex -d:ctWorkspaceTrust`) as a node module, for
## `main.cjs`, which drives it in real Electron windows.
import std/[asyncjs, json, jsffi, strutils]
# First: `index/config.nim` requires `./helpers` beside the file that loads it,
# which here is the compiled harness; this finds the checkout's `src/` one
# (run from the checkout's root, as the recipe does).
import ../../../src/frontend/tests/lib/src_relative_require
import ../../../src/frontend/index/workspace_trust
# The places that start a project's program, driven as the renderer's
# messages would: they must ask before they start (Workspace-Trust.md §2.1).
import ../../../src/frontend/index/[build_runner, electron_vars, traces,
  verification_runner, nim_c_listing, hcr_apply_edit, hcr_launch, lsp_bridge,
  config]
import ../../../src/lsp/bridge_reduced

var module {.importc.}: JsObject
module.exports.useCt = proc(path: cstring) = trustCt = $path
module.exports.usePublic = proc(dir: cstring) = trustPublicDir = $dir
module.exports.offer = proc(window: JsObject; folder: cstring): Future[void] =
  offerWorkspaceTrust(window, $folder)
module.exports.state = proc(window: JsObject): cstring =
  cstring($windowTrust(window).state)
module.exports.levels = proc(window: JsObject): cstring =
  ## The folders the newest answer offers, one per line.
  var text = ""
  for level in windowTrust(window).levels: text.add level.folder & "\n"
  cstring(text)
module.exports.answerChannel = cstring(AnswerChannel)
module.exports.questionChannel = cstring(QuestionChannel)

proc commandOf(text: cstring): StartCommand =
  let j = parseJson($text)
  result.program = j["program"].getStr
  for a in j["args"]: result.args.add a.getStr
  result.cwd = j["cwd"].getStr
  for pair in j["env"]: result.env.add (pair[0].getStr, pair[1].getStr)

module.exports.mayStart = proc(window: JsObject; kind: cstring): Future[cstring] {.
    async.} =
  let v = await mayStart(window, parseEnum[StartKind]($kind))
  return cstring($(%*{"allowed": v.allowed, "replaced": v.replaced,
                      "reason": v.reason, "detail": v.detail,
                      "mayRunOnce": v.mayRunOnce}))
module.exports.askToStart = proc(window: JsObject; kind, command: cstring):
    Future[cstring] {.async.} =
  return cstring($(await askToStart(window, parseEnum[StartKind]($kind),
                                    commandOf(command))).grant)
module.exports.endOnWithdrawal = proc(window: JsObject; name: cstring;
                                      stop: proc()) =
  endOnWithdrawal(window, $name, stop)
module.exports.forgetStart = proc(window: JsObject; name: cstring;
                                  stop: proc()) =
  forgetStart(window, $name, stop)

module.exports.useMainWindow = proc(window: JsObject) =
  ## The window the main process sends its answers to.
  electron_vars.mainWindow = window
module.exports.build = proc(command, cwd: cstring) =
  ## `CODETRACER::build-start`, as the toolbar sends it.
  onBuildStart(jsUndefined, js{"command": command, "cwd": cwd})
# `CODETRACER::run-program` (sender, {workspaceRoot}), as the toolbar sends it:
# `ct record <workspaceRoot>`.
module.exports.runProgram = toJs(onRunProgram)
# `CODETRACER::run-test` (sender, {testName, path, line, column}):
# `ct record-test <name> <path> ...`.
module.exports.runTest = toJs(onRunTest)
# `CODETRACER::new-record` (sender, {filename, args, options, projectOnly,
# recordBackend}): `ct build <file>` first for a file that is no program.
module.exports.newRecord = toJs(onNewRecord)
module.exports.forgetRecordProcess = proc() =
  ## The recording a case started is not the next case's, and no recording
  ## is open.
  data.recordProcess = nil
  data.trace = nil
module.exports.verify = proc(argv: JsObject; cwd: cstring) =
  ## `CODETRACER::verification-start` {argv, cwd}, as the panel sends it.
  onVerificationStart(jsUndefined, js{"argv": argv, "cwd": cwd})
module.exports.listing = proc(nim, source, cache: cstring): Future[cstring] {.
    async.} =
  ## Edit mode's generated C: the compile, and its message ("" when it ran).
  return cstring((await compileNimCListing($nim, $source, $cache)).message)
module.exports.useFolder = proc(folder: cstring) =
  ## The project folder that is open (`data.workspaceFolder`).
  data.workspaceFolder = folder
module.exports.applyEdit = proc(command, reportPath: cstring;
                                args: JsObject) =
  ## A typed edit's apply-edit command, queued as `ipc_utils` queues it.
  enqueueApplyEdit(ApplyEditRun(request: js{}, edit: cstring"edit",
    command: command, interpreter: cstring"", args: args,
    reportPath: reportPath, ownsReportDir: false, timeoutMs: 20_000))
module.exports.launchUnderHcr = proc(name: cstring): Future[void] =
  ## `CODETRACER::hcr-launch-target` {name}.
  onHcrLaunchTarget(jsUndefined, js{"name": name})
module.exports.languageServerMayStart = proc(command, cwd: cstring):
    Future[bool] {.async.} =
  ## What the LSP bridge asks before it starts a language server: whether it
  ## may.
  gateLanguageServers()
  return (await languageServerMayStart($command, $cwd)).may
module.exports.languageServerStarted = proc(stop: proc()): proc() =
  ## What the LSP bridge tells once a language server started; the answer
  ## is what it calls when the server's connection closes.
  gateLanguageServers()
  languageServerStarted(stop)
