## When the Agent Activity pane reads its repository's branches, and how.
##
## A read is three git commands, 100 ms and more together. It was part of the
## pane's general sync and the window waited for it, at every key typed in the
## prompt and for every chunk of a streamed answer. This suite counts the git
## processes the window starts: none while typing, while an answer streams, and
## for the agent's other news; one read when the pane opens, when its session
## changes, when a prompt is sent, ends, is stopped or fails, and after a
## checkout in the VCS panel. Until the first answer the pane names no branch.
## None of them is waited for, and an answer that a later read has replaced, or
## whose pane is closed, changes nothing.
##
## REAL: the mounted Agent Activity and VCS panes and their host callbacks, the
## ACP handlers, `git_cli`, the Electron renderer's process facade and `git`
## over repositories made here.
## STAND-INS: the IPC, recorded at the main process's boundary; a note taken of
## each command on its way into the process facade, which then runs it, so a
## command counts when it is started; and a `git` first on PATH that waits half
## a second in a folder named `slow` before it runs the real one, so an answer
## can be overtaken with certainty.
##
## Lane: renderer-dom. The exit status is set here.
import ./legacy_loop_dom_bootstrap
import std/[asyncjs, jsffi, dom, strutils]
import ../lib/jslib
import ../types
import ../utils
import ../renderer
import ../ui/layout
import ../ui/agent_activity
import ../ui/vcs
import ../ui/panel_host
import ../ui/session_viewmodels
import ../dap_backend
import ../viewmodel/platform/platform
import ../viewmodel/host/electron_profile
import ../viewmodel/host/desktop_electron
import ../viewmodel/sdk/debugger_session
import ../viewmodel/session_vm
import ../viewmodel/viewmodels/agent_activity_vm
import isonim/core/signals
from isonim/web/dom_api as idom import nil

const
  ExpectedChecks = 51
  Session = cstring"session-1"
var checks = 0
var failures = 0
var failedHere = 0

proc ck(cond: bool; what: string) =
  inc checks
  if not cond:
    inc failedHere
    echo "    check failed: ", what

template test(name: string; body: untyped) =
  failedHere = 0
  block:
    body
  if failedHere == 0: echo "  [OK] ", name
  else:
    inc failures
    echo "  [FAILED] ", name

proc nodeRequire(module: cstring): JsObject {.importjs: "require(#)".}
proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc getEnv(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc runGit(git: cstring; args: seq[cstring]; cwd: cstring): cstring {.importjs:
  "require('child_process').execFileSync(#, #, {cwd: #, encoding: 'utf8'})".}
proc typeInto(el: JsObject; value: cstring) {.importjs:
  "((e, v) => { e.value = v; e.dispatchEvent(new window.Event('input', {bubbles: true})); })(#, #)".}
proc click(el: JsObject) {.importjs:
  "#.dispatchEvent(new window.MouseEvent('click', {bubbles: true}))".}
proc vcsBranch(name: cstring): JsObject {.importjs:
  "Array.from(document.querySelectorAll('.vcs-branch-dropdown > *')).find(e => e.textContent.trim() === #)".}
proc forgetPane(mapping: JsAssoc[int, Component]; id: int) {.importjs:
  "delete #[#]".}
proc pause(ms: int): Future[void] =
  newPromise(proc(resolve: proc()) =
    discard nodeRequire("timers").setTimeout(resolve, ms))

# ---------------------------------------------------------------------------
# The repositories and the git the window finds
# ---------------------------------------------------------------------------

let nodeFs = nodeRequire("fs")
let workspace = $(nodeFs.mkdtempSync(cstring(
  $(nodeRequire("os").tmpdir().to(cstring)) & "/ct-agent-branches-")).to(cstring))
let realGit = ($(nodeRequire("child_process").execFileSync(cstring"/bin/sh",
  @[cstring"-c", cstring"command -v git"],
  js{encoding: cstring"utf8"}).to(cstring))).strip()

setEnv(cstring"GIT_CONFIG_GLOBAL", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_SYSTEM", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_NOSYSTEM", cstring"1")
setEnv(cstring"GIT_CEILING_DIRECTORIES", cstring(workspace))
for role in ["AUTHOR", "COMMITTER"]:
  setEnv(cstring("GIT_" & role & "_NAME"), cstring"Agent Branches Test")
  setEnv(cstring("GIT_" & role & "_EMAIL"), cstring"branches@test.invalid")

proc git(cwd: string; args: varargs[string]) =
  ## The suite's own git, which is not counted.
  var jsArgs: seq[cstring] = @[]
  for a in args: jsArgs.add cstring(a)
  discard runGit(cstring(realGit), jsArgs, cstring(cwd))

proc newRepository(name, branch: string): string =
  result = workspace & "/" & name
  discard nodeFs.mkdirSync(cstring(result))
  git(result, "-c", "init.defaultBranch=" & branch, "init", "-q", ".")
  git(result, "commit", "-q", "--allow-empty", "-m", "first")

let project = newRepository("project", "trunk")
let worktree = newRepository("worktree", "agent-work")
let slow = newRepository("slow", "overtaken")
git(project, "branch", "side")

let ownBin = workspace & "/bin"
discard nodeFs.mkdirSync(cstring(ownBin))
discard nodeFs.writeFileSync(cstring(ownBin & "/git"), cstring(
  "#!/bin/sh\ncase \"$PWD\" in */slow) sleep 0.5;; esac\nexec '" & realGit &
  "' \"$@\"\n"))
discard nodeFs.chmodSync(cstring(ownBin & "/git"), 0o755)
setEnv(cstring"PATH", cstring(ownBin & ":" & $getEnv(cstring"PATH")))

# ---------------------------------------------------------------------------
# The platform, with a note of each command
# ---------------------------------------------------------------------------

var started: seq[string] = @[]
  ## The arguments of every command the window started.
var waitedReads = 0
  ## How many commands of a read of the branches the window waited for.
var pending = 0
  ## Commands started without waiting whose answer is not there yet.

# Under node there is no `require('electron')`, and the platform found instead
# cannot run programs, so no git would run at all.
let desktop = block:
  let profile = electronDesktopProfile(false)
  let process = electronProcess(profile)
  let run = process.run
  let runLater = process.runLater
  process.run = proc(spec: ProcessSpec): PlatformFuture[PlatformOutcome[ProcessRunResult]] =
    started.add spec.args.join(" ")
    for part in ["--is-inside-work-tree", "--show-current", "--format=%(refname"]:
      if part in started[^1]: inc waitedReads
    run(spec)
  process.runLater = proc(spec: ProcessSpec): PlatformFuture[PlatformOutcome[ProcessRunResult]] =
    started.add spec.args.join(" ")
    inc pending
    result = runLater(spec)
    result.onComplete(
      proc(settled: PlatformOutcome[ProcessRunResult]) = dec(pending),
      proc(message: string) = dec pending)
  let made = newPlatform(profile)
  made.process = process
  made.vcs = electronVcs(profile)
  made
installPlatform(desktop)

proc calls(): int = started.len
proc reads(): int =
  ## Each read of the branches asks once for the current one.
  for command in started:
    if "--show-current" in command: inc result

proc answers() {.async.} =
  ## Until every command started has answered and its answer was used.
  var quiet = 0
  var turns = 0
  while quiet < 3:
    await pause(10)
    inc turns
    if turns > 3000: raise newException(ValueError, "git did not answer")
    if pending == 0: inc quiet
    else: quiet = 0

# ---------------------------------------------------------------------------
# The window
# ---------------------------------------------------------------------------

let ipc = JsObject{}
ipc.send = proc(channel: cstring; payload: JsObject) = discard
data.ipc = ipc
data.dapApi.ipc = ipc
for content in Content:
  data.ui.componentMapping[content] = JsAssoc[int, Component]{}
data.startOptions.folder = cstring(project)
let fixtureSession = newDebuggerSession(newDapBackendService(data.dapApi))
let session = fixtureSession.session
session.initializePanelViewModels()
initAgentActivityVMWithStore(session.store)
let component = data.makeAgentActivityComponent(73)
component.syncLegacyAgentActivityIntoVM()
setPanelSession(session)

proc newHost(id: cstring): JsObject =
  let host = document.createElement("div")
  host.id = id
  document.body.appendChild(host)
  host.toJs

proc receive(id, key, value: cstring) =
  ## A message of the main process about a turn: `content` is a chunk,
  ## `stopReason` or `error` its end.
  let message = js{"sessionId": Session, "id": id}
  message[key] = value
  discard onAcpReceiveResponse(nil, message)

proc ready(clientId, folder: cstring) =
  discard onAcpSessionReady(nil, js{
    "clientSessionId": clientId, "sessionId": Session,
    "response": js{"_ah": js{"workspaceDir": folder}}})

proc toolCallCount(pane: AgentActivityComponent): int =
  for message in pane.sessionMessageIds[Session]:
    result += message.toolCalls.len

proc runTests() {.async.} =
  echo "[Suite] the Agent Activity pane reads its branches"
  let host = newHost("agentActivityComponent-73")
  let beforeOpening = reads()
  let mounted = mountPanel(cast[idom.Element](host), Content.AgentActivity)
  let vm = agentActivityVMInstances[data.tabScopedId(component)]
  let field = host.querySelector(cstring"textarea")

  test "no branch name before git has answered":
    ck host.querySelector(cstring".agent-branch-text").textContent.to(
      cstring) == cstring"", "the button names none"
    ck host.querySelector(cstring".agent-branch-button").title.to(
      cstring) == cstring"", "nor does its tooltip"
  await answers()

  test "once when it opens":
    ck reads() - beforeOpening == 1, "one read"
    ck vm.currentBranch.val == "trunk", "the project's branch"
    ck vm.branches.val == @["side", "trunk"], "the project's branches"
    ck host.querySelector(cstring".agent-branch-text").textContent.to(
      cstring) == cstring"trunk", "the late answer is drawn by itself"

  test "never while typing, and the text arrives":
    let before = calls()
    for text in ["w", "wh", "why", "why ", "why n"]:
      typeInto(field, cstring(text))
    await answers()
    ck calls() - before == 0, "no git"
    ck vm.inputValue.val == "why n", "the ViewModel has the text"
    # The host's copy too: a later sync writes it into the ViewModel.
    ck component.inputValue == cstring"why n", "the host has the text"
    component.syncLegacyAgentActivityIntoVM()
    ck vm.inputValue.val == "why n", "a sync keeps the text"
    ck field.value.to(cstring) == cstring"why n", "the field has the text"

  test "once when the session changes, from the session's own folder":
    let before = reads()
    ready(component.pendingSessionId, cstring(worktree))
    await answers()
    ck reads() - before == 1, "one read"
    ck vm.currentBranch.val == "agent-work", "the session's branch"
    ck vm.branches.val == @["agent-work"], "the session's branches"
    ck vm.inputValue.val == "why n", "the text stays"

  test "once when a prompt is sent":
    git(worktree, "checkout", "-q", "-b", "before-sending")
    let before = reads()
    component.updateAgentUi(cstring"why now")
    await answers()
    ck reads() - before == 1, "one read"
    ck vm.currentBranch.val == "before-sending", "a checkout before it shows"

  test "never while an answer streams, once when it ends":
    git(worktree, "checkout", "-q", "-b", "feature")
    let before = calls()
    var answer = ""
    for i in 1 .. 40:
      receive(cstring"answer-1", cstring"content", cstring($i & " "))
      answer.add $i & " "
    await answers()
    ck calls() - before == 0, "no git for 40 chunks"
    ck vm.messages.val[^1].content == answer, "the chunks arrive"
    let readsBefore = reads()
    receive(cstring"answer-1", cstring"stopReason", cstring"end_turn")
    await answers()
    ck reads() - readsBefore == 1, "one read at the end"
    ck vm.currentBranch.val == "feature", "the agent's branch"
    ck vm.branches.val == @["agent-work", "before-sending", "feature"],
       "all branches"

  test "once when a prompt is stopped":
    component.updateAgentUi(cstring"and then")
    component.isLoading = true
    component.syncLegacyAgentActivityIntoVM()
    receive(cstring"answer-2", cstring"content", cstring"well")
    await answers()
    git(worktree, "checkout", "-q", "-b", "stopped-here")
    let before = calls()
    click(host.querySelector(cstring".agent-stop-button"))
    await answers()
    ck calls() - before == 0, "asking to stop runs no git"
    ck not component.promptInFlight, "the stop button was heard"
    # The main process answers the stop with the end of the turn.
    let readsBefore = reads()
    receive(cstring"answer-2", cstring"stopReason", cstring"cancelled")
    await answers()
    ck reads() - readsBefore == 1, "one read"
    ck vm.currentBranch.val == "stopped-here", "the branch it stopped on"

  test "once when a prompt fails":
    component.updateAgentUi(cstring"once more")
    await answers()
    git(worktree, "checkout", "-q", "agent-work")
    let before = reads()
    receive(cstring"answer-3", cstring"error", cstring"refused")
    await answers()
    ck reads() - before == 1, "one read"
    ck vm.currentBranch.val == "agent-work", "the branch it failed on"
    ck vm.messages.val[^1].failed, "the turn is marked failed"

  test "never for the agent's other news":
    let before = calls()
    discard onAcpPromptStart(nil, js{"sessionId": Session, "id": cstring"answer-4"})
    discard onAcpToolCall(nil, js{"sessionId": Session,
      "toolCallId": cstring"call-1", "toolName": cstring"Read a file"})
    discard onAcpToolCallUpdate(nil, js{"sessionId": Session,
      "toolCallId": cstring"call-1", "status": cstring"completed"})
    discard onAcpRenderDiff(nil, js{"sessionId": Session,
      "path": cstring"/project/a.nim", "original": cstring"a",
      "modified": cstring"b"})
    discard onAcpClearDiffs(nil, js{"sessionId": Session})
    discard onAcpRequestPermission(nil, js{
      "sessionId": Session, "description": cstring"run it"})
    discard onAcpSessionLoadError(nil, js{"sessionId": Session})
    await answers()
    ck calls() - before == 0, "no git"
    ck component.toolCallCount() == 1, "the tool call was heard"
    ck vm.permissionInfo.val == "run it", "the permission request was heard"
    ck component.acpInitFailed, "the load error was heard"

  test "for a worktree session: when it is another one or has ended, not at each poll":
    let tab = component.pendingSessionId
    component.isLoading = true
    ck not component.adoptWorktreeSession(Session, tab, cstring(worktree), running = true),
       "the same session again"
    ck component.adoptWorktreeSession(Session, tab, cstring(worktree), running = false),
       "its run has ended"
    ck not component.adoptWorktreeSession(Session, tab, cstring(worktree), running = false),
       "ended before"
    ck component.adoptWorktreeSession(Session, tab, cstring(project), running = false),
       "another folder"
    ck component.adoptWorktreeSession(cstring"w2", tab, cstring(project), running = false),
       "another session"
    component.sessionId = Session

  test "a pane opened before the page has its platform reads once it has":
    # A page served by `ct host` starts on the web profile, which runs no
    # programs; the container's platform comes with the handshake's answer.
    installPlatform(newPlatform(webProfile))
    let shown = vm.currentBranch.val
    let before = calls()
    component.syncBranchesIntoVM()
    await answers()
    ck calls() - before == 0, "no git on the web profile"
    ck vm.currentBranch.val == shown, "nothing was written"
    installPlatform(desktop)
    let readsBefore = reads()
    syncBranchesOfTab(data.sessions[data.activeSessionIndex])
    await answers()
    ck reads() - readsBefore == 1, "one read"
    ck vm.currentBranch.val == "trunk", "the folder's branch"

  test "an answer that a later read has replaced is dropped":
    let before = reads()
    ready(component.pendingSessionId, cstring(slow))
    ready(component.pendingSessionId, cstring(worktree))
    await answers()
    ck reads() - before == 2, "both were read"
    ck vm.currentBranch.val == "agent-work", "the later folder's branch"

  test "a checkout in the VCS panel, or one it notices, reaches the agent's pane":
    ready(component.pendingSessionId, cstring(project))
    let panel = data.makeVCSComponent(74)
    let vcsHost = newHost("vcsComponent-74")
    let vcsMounted = mountPanel(cast[idom.Element](vcsHost), Content.VCS)
    await answers()
    ck vm.currentBranch.val == "trunk", "both start on the project's branch"
    click(vcsHost.querySelector(cstring".vcs-branch-current"))
    click(vcsBranch(cstring"side"))
    await answers()
    ck panel.currentBranch == cstring"side", "the VCS panel has changed"
    ck vm.currentBranch.val == "side", "the agent's pane after a checkout there"
    git(project, "checkout", "-q", "trunk")
    panel.refreshVCSData()
    await answers()
    ck vm.currentBranch.val == "trunk", "the agent's pane after one outside"
    vcsMounted.dispose()

  test "the answer for a closed pane is dropped":
    git(project, "checkout", "-q", "-b", "after-closing")
    let before = reads()
    component.syncBranchesIntoVM()
    forgetPane(data.ui.componentMapping[Content.AgentActivity], 73)
    await answers()
    ck reads() - before == 1, "it was read"
    ck vm.currentBranch.val == "trunk", "nothing was written"

  mounted.dispose()

proc main() {.async.} =
  try:
    await runTests()
    test "the window waits for none of these reads":
      ck waitedReads == 0, $waitedReads & " commands waited for"
  except:
    inc failures
    echo "  [FAILED] the suite itself raised: ", getCurrentExceptionMsg()
  session.dispose()
  window.toJs.close()
  discard nodeFs.rmSync(cstring(workspace), js{recursive: true, force: true})
  echo "CHECKS: ", checks, " FAILED: ", failures
  if checks != ExpectedChecks:
    inc failures
    echo "  [FAILED] expected ", ExpectedChecks, " checks, ran ", checks
  # Exits explicitly: a closed VCS panel's periodic check would keep node alive.
  exitProcess(if failures == 0: 0 else: 1)

discard main()
