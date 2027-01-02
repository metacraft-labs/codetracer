## The places that start a project's program, as `ct host` compiles them
## (`-d:ctIndex -d:server -d:ctWorkspaceTrust`), as a node module for
## `main.cjs`, which drives them as a client's messages would.
import std/[asyncjs, json, jsffi, strutils]
# First: `index/config.nim` requires `./helpers` beside the file that loads it,
# which here is the compiled harness; this finds the checkout's `src/` one
# (run from the checkout's root, as the recipe does).
import ../../../src/frontend/tests/lib/src_relative_require
import ../../../src/frontend/index/workspace_trust
import ../../../src/frontend/index/[build_runner, electron_vars, traces,
  verification_runner, nim_c_listing, hcr_apply_edit, hcr_launch, lsp_bridge,
  config]
import ../../../src/lsp/bridge_reduced
import ../../../src/frontend/types

var module {.importc.}: JsObject
module.exports.useCt = proc(path: cstring) = trustCt = $path
module.exports.useMainWindow = proc(window: JsObject) =
  ## Where the host sends its answers.
  electron_vars.mainWindow = window
module.exports.useFolder = proc(folder: cstring) =
  ## The open workspace (`data.workspaceFolder`); nil for none.
  data.workspaceFolder = folder
module.exports.build = proc(command, cwd: cstring) =
  ## `CODETRACER::build-start` {command, cwd}.
  onBuildStart(jsUndefined, js{"command": command, "cwd": cwd})
module.exports.verify = proc(argv: JsObject; cwd: cstring) =
  ## `CODETRACER::verification-start` {argv, cwd}.
  onVerificationStart(jsUndefined, js{"argv": argv, "cwd": cwd})
module.exports.listing = proc(nim, source, cache: cstring): Future[cstring] {.
    async.} =
  ## Edit mode's generated C: its message ("" when it compiled).
  return cstring((await compileNimCListing($nim, $source, $cache)).message)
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
    Future[JsObject] {.async.} =
  ## What the LSP bridge asks before it starts a language server: whether it
  ## may, and in which folder.
  gateLanguageServers()
  let (may, folder) = await languageServerMayStart($command, $cwd)
  return js{"may": may, "cwd": cstring(folder)}
# `CODETRACER::run-program` (sender, {workspaceRoot}): `ct record <root>`.
module.exports.runProgram = toJs(onRunProgram)
# `CODETRACER::run-test` (sender, {testName, path, line, column}):
# `ct record-test <name> <path> ...`.
module.exports.runTest = toJs(onRunTest)
# `CODETRACER::new-record` (sender, {filename, args, options, projectOnly,
# recordBackend}): `ct build <file>` first for a file that is no program.
module.exports.newRecord = toJs(onNewRecord)
var keptWorkspace: proc(): string = nil
module.exports.breakQuestion = proc(broken: bool) =
  ## Makes the next questions fail (the workspace cannot be told), and
  ## mends them again.
  if broken:
    keptWorkspace = workspace_trust.openWorkspace
    workspace_trust.openWorkspace = proc(): string =
      raise newException(IOError, "the question broke")
  else:
    workspace_trust.openWorkspace = keptWorkspace
module.exports.forgetRecordProcess = proc() =
  ## The recording a case started is not the next case's.
  data.recordProcess = nil
  data.trace = nil
module.exports.startLive = proc(program, cwd: cstring): Future[cstring] {.
    async.} =
  ## A live session's start (`prepareForLiveTrace`), with no session manager
  ## to start its replay: the folder and program the trace is left with, as
  ## JSON.
  if data.pluginClient.isNil: data.pluginClient = PluginClient()
  let trace = Trace(recordingId: cstring"live-case", program: program,
                    workdir: cwd)
  await prepareForLiveTrace(trace, program, @[], cwd, cstring"", 0)
  return cstring($(%*{"workdir": $trace.workdir, "program": $trace.program}))
module.exports.askToStart = proc(kind, program, cwd: cstring):
    Future[JsObject] {.async.} =
  ## The question itself, for the cases about which folder is judged.
  let answer = await askToStart(jsUndefined, parseEnum[StartKind]($kind),
    StartCommand(program: $program, cwd: $cwd))
  return js{"grant": cstring($answer.grant), "folder": cstring(answer.folder),
            "line": cstring(notStarted(answer, "it"))}
