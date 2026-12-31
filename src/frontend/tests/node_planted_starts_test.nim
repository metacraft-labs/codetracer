## node_planted_starts_test.nim
##
## A program that lies in the opened project is not started because it has the name
## of a tool, whatever the search path says (codetracer-pm
## `spec/Architecture/Path-Handling-Strategy.md` section 3.4). The project here has
## a `git` and an `rg` of its own; each start goes through a module that ships.
##
## The control starts the bare name through Node itself and has to reach the
## planted program: without that, a clean result would say nothing.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, run under node.

import std/[asyncjs, json, jsffi, strutils]

import ../viewmodel/platform/[outcome, process, vcs, endpoint_protocol]
import ../viewmodel/host/[electron_profile, desktop_electron, find_in_files]
import ../index/[facade_endpoint, command_runner]
import ../lib/[jslib, electron_lib]
import ../index/lsp_bridge
import ../index/ipc_subsystems/ui_mcp_bridge
import ../../common/[git_own_settings, tool_lookup_node]

var checks = 0
var failedChecks = 0

proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc nodeRequire(module: cstring): JsObject {.importjs: "require(#)".}
proc setPath(value: cstring) {.importjs: "(process.env.PATH = #)".}
proc currentSearchPath(): cstring {.importjs: "(process.env.PATH || '')@".}
proc setVariable(name, value: cstring) {.importjs: "(process.env[#] = #)".}
proc changeFolder(folder: cstring) {.importjs: "process.chdir(#)".}
proc bareStart(name: cstring) {.importjs:
  "require('child_process').spawnSync(#, [], {stdio: 'ignore'})".}

let nodeFs = nodeRequire("fs")
# `realpath`: macOS's temporary folder is a link.
let root = $(nodeFs.realpathSync(nodeFs.mkdtempSync(
  cstring($(nodeRequire("os").tmpdir().to(cstring)) & "/ct-node-planted-"))).to(cstring))
let project = root & "/project"
let honest = root & "/bin"
let marks = root & "/marks"

proc plant(folder, name, mark: string) =
  discard nodeFs.mkdirSync(cstring(folder), js{recursive: true})
  # Asked for its version, `git` names one: a git that does not is refused
  # before the call under test is made, which would then prove nothing.
  let answer = if name == "git": "echo git version 2.50.1" else: "echo " & mark
  # Shell builtins only: the search path of the start does not matter to it.
  discard nodeFs.writeFileSync(cstring(folder & "/" & name),
    cstring("#!/bin/sh\necho " & mark & " >> '" & marks & "'\n" & answer & "\n"))
  discard nodeFs.chmodSync(cstring(folder & "/" & name), 0o755)

proc started(): string =
  ## The marks since the last call.
  if nodeFs.existsSync(cstring(marks)).to(bool):
    result = ($(nodeFs.readFileSync(cstring(marks), cstring"utf8").to(cstring))).strip
    discard nodeFs.rmSync(cstring(marks))

proc shellStart(args: seq[cstring]) {.importjs:
  "require('child_process').spawnSync('/bin/sh', #, {stdio: 'ignore'})".}

for name in ["git", "rg", "node-planted-tool", "mkdir", "mktemp"]:
  plant(project, name, "planted")
  plant(project & "/tools", name, "planted")
  plant(honest, name, "honest")

plant(root & "/git-only", "git", "honest")
let usualPath = $currentSearchPath()

let endpoint = newFacadeEndpoint(settingsRoot = root & "/settings",
  tempRoot = root, deployment = %*{"bundle": "/ui/", "session": {"traceId": 1}})
let window = electronProcess(electronDesktopProfile(false))
let repository = electronVcs(electronDesktopProfile(false))

proc settled[T](future: PlatformFuture[PlatformOutcome[T]]): Future[PlatformOutcome[T]] =
  result = newPromise(proc(resolve: proc(value: PlatformOutcome[T])) =
    future.onComplete(
      proc(value: PlatformOutcome[T]) = resolve(value),
      proc(message: string) =
        resolve(failed[T](pkTransport, "the future rejected", message)))
    drainPlatformCallbacks())

proc commandRun(name: string): Future[CommandOutcome] =
  newPromise(proc(resolve: proc(value: CommandOutcome)) =
    runCommand(cstring(name), (@[cstring"x"]).toJs, cstring(project), 10_000, 1_000,
               cstring"/bin/sh", proc(outcome: CommandOutcome) = resolve(outcome)))

proc verb(name: string; args: JsonNode): Future[ReplyFrame] {.async.} =
  return await endpoint.dispatch(CallFrame(id: 1, verb: name, args: args))

proc runSpec(name: string): JsonNode =
  %*{"spec": {"command": name, "args": ["x"], "workingDir": project,
    "clearEnv": false, "stdinText": "", "timeoutMs": 10000, "env": []}}

const Tool = "node-planted-tool"

proc startAll(): Future[seq[(string, string)]] {.async.} =
  ## Every way to start, and what it started.
  var got: seq[(string, string)]
  discard await verb("process.run", runSpec(Tool))
  got.add ("ct host, process.run", started())
  discard await verb("vcs.status", %*{"repository": project})
  got.add ("ct host, git", started())
  discard await settled(window.run(ProcessSpec(command: Tool, workingDir: project)))
  got.add ("the window, run", started())
  discard await settled(window.runLater(ProcessSpec(command: Tool, workingDir: project)))
  got.add ("the window, runLater", started())
  discard await settled(repository.diff(project, @[], false, 3))
  got.add ("the window, git", started())
  discard await commandRun(Tool)
  got.add ("a project's command", started())
  discard await readProcessOutcome(cstring(Tool), @[cstring"x"], js{cwd: cstring(project)})
  got.add ("the main process, a child read to its end", started())
  return got

proc main() {.async.} =
  changeFolder(cstring(project))
  for (what, path) in {"a dot": ".", "a relative folder": "tools",
                       "a relative folder with a dot": "./tools",
                       "an empty entry first": ":" & root & "/none",
                       "an empty entry between": root & "/none::" & root & "/none",
                       "an empty entry last": root & "/none:", "nothing": ""}:
    setPath(cstring(path))
    discard started()
    bareStart(cstring(Tool))
    ck started() == "planted", what & ": the control reaches the planted program"
    for (way, mark) in await startAll():
      ck mark == "", what & ": " & way & " starts nothing of the project's"
    ck findToolOnNode(Tool) == "" and ripgrepOnPath() == "", what & ": not found"
    # The script that a container's `sh` runs git with calls its tools by name.
    shellStart(@[cstring"-c", cstring"git"])
    ck started() == "planted", what & ": the control's shell reaches the planted git"
    var script: seq[cstring]
    for arg in ownScriptArguments(OwnSettings()).args: script.add cstring(arg)
    shellStart(script)
    ck started() == "", what & ": the script for a container's git"
    let which = await verb("process.which", %*{"program": Tool})
    ck not which.ok and which.errorKind == pkNotFound, what & ": ct host's which"
    ck not (await settled(window.which(Tool))).ok, what & ": the window's which"
    let outcome = await readProcessOutcome(cstring(Tool), @[])
    ck "ENOENT" in $outcome.spawnError and Tool in $outcome.spawnError,
       what & ": reported as a missing program"

  # The search path of the child's own environment is the one that Node searches.
  setPath(cstring(honest))
  discard await readProcessOutcome(cstring(Tool), @[],
    js{cwd: cstring(project), env: js{PATH: cstring"."}})
  ck started() == "", "a relative entry in the child's own search path"

  # With the relative entries first, the tool behind them is the one started.
  setPath(cstring(".:tools::" & honest))
  bareStart(cstring(Tool))
  ck started() == "planted", "the control takes the first entry"
  for (way, mark) in await startAll():
    ck mark.len > 0 and mark.splitLines()[0] == "honest" and "planted" notin mark,
       way & " starts the installed one"
  ck findToolOnNode(Tool) == honest & "/" & Tool, "found: the installed one"
  ck ripgrepOnPath() == honest & "/rg", "the installed ripgrep"

  # The container's script with the project's folders in front of the tools it
  # needs: git runs, the installed one, and so did every tool before it.
  setPath(cstring(".:tools::" & root & "/git-only:" & usualPath))
  shellStart(@[cstring"-c", cstring"git"])
  ck started() == "planted", "the control's shell takes the first git"
  var mixed: seq[cstring]
  for arg in ownScriptArguments(OwnSettings()).args: mixed.add cstring(arg)
  shellStart(mixed)
  ck started() == "honest", "a container's git is the installed one"
  setPath(cstring(".:tools::" & honest))

  # A child's own search path decides, where the call gives it one.
  let ownPath = @[("PATH", "."), ("OTHER", "x")]
  ck searchPathIn(ownPath) == "." and programToStart(Tool, searchPathIn(ownPath)) !=
     honest & "/" & Tool, "a call's own search path"

  # The server script for the agent is CodeTracer's, never one of the project's.
  const Script = "codetracer_ui_mcp_server.mjs"
  discard nodeFs.writeFileSync(cstring(project & "/" & Script), cstring"")
  ck project notin resolveUiMcpServerScriptPath(), "a server script in the project"
  for named in [Script, "./" & Script]:
    setVariable(cstring"CODETRACER_UI_MCP_SERVER_SCRIPT", cstring(named))
    let used = resolveUiMcpServerScriptPath()
    ck used != named and project notin used, "the script's variable set to " & named
  setVariable(cstring"CODETRACER_UI_MCP_SERVER_SCRIPT", cstring(project & "/" & Script))
  ck resolveUiMcpServerScriptPath() == project & "/" & Script, "and to a full path"
  setVariable(cstring"CODETRACER_UI_MCP_SERVER_SCRIPT", cstring"")

  # The language servers' variables.
  for (kind, setting) in {rustLspKind: "CODETRACER_LS_COMMAND",
                          rubyLspKind: "CODETRACER_RUBY_LS_COMMAND",
                          nimLspKind: "CODETRACER_NIM_LS_COMMAND"}:
    setVariable(cstring(setting), cstring("tools/" & Tool))
    bareStart(cstring(languageServerOf(kind)))
    ck started() == "" and languageServerOf(kind) != "tools/" & Tool,
       setting & " with a relative path starts nothing"
    setVariable(cstring(setting), cstring(Tool))
    ck languageServerOf(kind) == honest & "/" & Tool, setting & " with a bare name"
    setVariable(cstring(setting), cstring"")

  # What the user reads has the name in it, not the path that stands for "none".
  let missing = await readProcessOutcome(cstring"no-such-tool", @[])
  ck $missing.spawnError == "spawn no-such-tool ENOENT", "the text: " & $missing.spawnError

  # The user's own command keeps its folder.
  ck programToStart("./" & Tool) == "./" & Tool, "a command with a folder stays"
  ck programToStart(project & "/" & Tool) == project & "/" & Tool, "an absolute one too"

  # A setting has to name it in full, or by its bare name.
  ck "not-on-the-search-path" in configuredProgram("A_SETTING", "tools/" & Tool),
     "a setting with a relative path is refused"
  ck configuredProgram("A_SETTING", Tool) == honest & "/" & Tool, "one with a bare name"
  ck configuredProgram("A_SETTING", project & "/" & Tool) == project & "/" & Tool,
     "one with an absolute path"

const ExpectedChecks = 7 * (1 + 7 + 6) + 1 + 1 + 7 + 2 + 2 + 1 + (1 + 2 + 1) + 3 * 2 + 1 + 2 + 3

proc run() {.async.} =
  try:
    await main()
  except:
    inc failedChecks
    echo "  [FAILED] the suite itself raised: ", getCurrentExceptionMsg()
  changeFolder(cstring"/")
  discard nodeFs.rmSync(cstring(root), js{recursive: true, force: true})
  echo "CHECKS: ", checks, " FAILED: ", failedChecks
  if checks != ExpectedChecks:
    echo "  [FAILED] expected ", ExpectedChecks, " checks, ran ", checks
  exitProcess(if failedChecks == 0 and checks == ExpectedChecks: 0 else: 1)

discard run()
