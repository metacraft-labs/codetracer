## The VCS panel's auto-refresh lives as long as the panel.
##
## An open panel asks git every five seconds, and when the window gets the
## focus, whether its repository changed. A closed panel went on doing both,
## and a panel that was reset did both twice. This suite counts the change
## checks and the git commands: an open panel makes one check per five seconds
## and one per focus, also after a reset, and a closed panel starts nothing,
## whatever it was doing when it was closed. Closing another session tab, whose
## panes have the same ids, closes no panel of the shown one.
##
## REAL: the mounted VCS pane, the layout's `closeLayoutTab`, GoldenLayout and
## the session tabs in the last two tests, `git_cli`, the Electron renderer's
## process and VCS facades and `git` over a repository made here.
## STAND-INS: a clock for timers of a second and more, moved by the suite, so
## five seconds take none; a note taken of each command and each status read on
## its way into the facades, which then run it; and, for a layout's first load,
## a main process that hears everything and answers nothing. What a test leaves,
## a timer or a focus listener, is removed before the next one, so a fault shows
## in the test it belongs to.
##
## Lane: renderer-dom.
import ./legacy_loop_dom_bootstrap
import std/[asyncjs, jsffi, dom, strutils]
import ../lib/jslib
import ../types
import ../utils
import ../renderer
import ../ui/layout
import ../ui/vcs
import ../ui/panel_host
import ../ui/session_viewmodels
import ../ui/session_switch
import ../dap_backend
import ../viewmodel/platform/platform
import ../viewmodel/host/electron_profile
import ../viewmodel/host/desktop_electron
import ../viewmodel/sdk/debugger_session
import ../viewmodel/session_vm
from ../viewmodel/platform/vcs as platform_vcs import nil
from isonim/web/dom_api as idom import nil

const ExpectedChecks = 32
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
    await answers()
    fresh()
  if failedHere == 0: echo "  [OK] ", name
  else:
    inc failures
    echo "  [FAILED] ", name

proc nodeRequire(module: cstring): JsObject {.importjs: "require(#)".}
proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
proc runGit(args: seq[cstring]; cwd: cstring): cstring {.importjs:
  "require('child_process').execFileSync('git', #, {cwd: #, encoding: 'utf8'})".}
proc focusWindow() {.importjs:
  "window.dispatchEvent(new window.Event('focus'))@".}
proc pause(ms: int): Future[void] =
  newPromise(proc(resolve: proc()) =
    discard nodeRequire("timers").setTimeout(resolve, ms))

# ---------------------------------------------------------------------------
# The clock. Shorter timers than a second stay real.
# ---------------------------------------------------------------------------

{.emit: """
globalThis.ctClock = {now: 0, id: 1000000, due: new Map()};
{
  const clock = globalThis.ctClock;
  const set = globalThis.setTimeout, clear = globalThis.clearTimeout;
  globalThis.setTimeout = (f, ms, ...args) => {
    if (!(ms >= 1000)) return set(f, ms, ...args);
    clock.due.set(++clock.id, {at: clock.now + ms, f: () => f(...args)});
    return clock.id;
  };
  globalThis.clearTimeout = (id) => {
    if (!clock.due.delete(id)) clear(id);
  };
}
""".}
proc fireNext(ms: int): bool {.importjs: """((ms) => {
  const clock = globalThis.ctClock;
  let next = null;
  for (const [id, t] of clock.due)
    if (t.at <= ms && (next === null || t.at < next[1].at)) next = [id, t];
  if (next === null) { clock.now = ms; return false; }
  clock.now = next[1].at;
  clock.due.delete(next[0]);
  next[1].f();
  return true;
})(#)""".}
proc countListeners() {.importjs: """(() => {
  const add = window.addEventListener;
  globalThis.ctFocus = [];
  window.addEventListener = function (type, f, options) {
    if (type === 'focus') globalThis.ctFocus.push(f);
    return add.call(window, type, f, options);
  };
})()@""".}
proc fresh() {.importjs: """(() => {
  globalThis.ctClock.due.clear();
  for (const f of globalThis.ctFocus.splice(0))
    window.removeEventListener('focus', f);
})()@""".}
proc now(): int {.importjs: "globalThis.ctClock.now@".}

# ---------------------------------------------------------------------------
# The repository
# ---------------------------------------------------------------------------

let nodeFs = nodeRequire("fs")
let workspace = $(nodeFs.mkdtempSync(cstring(
  $(nodeRequire("os").tmpdir().to(cstring)) & "/ct-vcs-close-")).to(cstring))
setEnv(cstring"GIT_CONFIG_GLOBAL", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_SYSTEM", cstring(workspace & "/absent-gitconfig"))
setEnv(cstring"GIT_CONFIG_NOSYSTEM", cstring"1")
setEnv(cstring"GIT_CEILING_DIRECTORIES", cstring(workspace))
for role in ["AUTHOR", "COMMITTER"]:
  setEnv(cstring("GIT_" & role & "_NAME"), cstring"VCS Close Test")
  setEnv(cstring("GIT_" & role & "_EMAIL"), cstring"vcs@test.invalid")

let project = workspace & "/project"
discard nodeFs.mkdirSync(cstring(project))
discard runGit(@[cstring"-c", cstring"init.defaultBranch=trunk", cstring"init",
                 cstring"-q", cstring"."], cstring(project))

proc commit(message: cstring) =
  ## A commit made outside the window; its git is not counted.
  discard runGit(@[cstring"commit", cstring"-q", cstring"--allow-empty",
                   cstring"-m", message], cstring(project))
commit(cstring"first")

# ---------------------------------------------------------------------------
# The platform, with a note of each command
# ---------------------------------------------------------------------------

var commands = 0
  ## Every command and facade read of git the window started.
var changeChecks = 0
  ## The panel's change checks: each reads the status once.
var loads = 0
  ## The panel's loads: each asks once for the current branch.
var pending = 0
  ## What was started and has not answered.

proc noted[T](future: PlatformFuture[T]): PlatformFuture[T] =
  inc commands
  inc pending
  future.onComplete(proc(settled: T) = dec(pending),
                    proc(message: string) = dec(pending))
  future

# Under node there is no `require('electron')`, and the platform found instead
# cannot run programs, so no git would run at all.
block:
  let profile = electronDesktopProfile(false)
  let process = electronProcess(profile)
  let run = process.run
  let runLater = process.runLater
  process.run = proc(spec: ProcessSpec): PlatformFuture[PlatformOutcome[ProcessRunResult]] =
    noted(run(spec))
  process.runLater = proc(spec: ProcessSpec): PlatformFuture[PlatformOutcome[ProcessRunResult]] =
    if "--show-current" in spec.args: inc loads
    noted(runLater(spec))
  let vcs = electronVcs(profile)
  let status = vcs.status
  let log = vcs.log
  vcs.status = proc(repository: string): PlatformFuture[PlatformOutcome[VcsStatus]] =
    inc changeChecks
    noted(status(repository))
  vcs.log = proc(repository: string; maxCount: int; path: string):
      PlatformFuture[PlatformOutcome[seq[platform_vcs.VcsCommit]]] =
    noted(log(repository, maxCount, path))
  let desktop = newPlatform(profile)
  desktop.process = process
  desktop.vcs = vcs
  installPlatform(desktop)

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

proc pass(ms: int) {.async.} =
  ## Move the clock on, and let git answer after each timer.
  let until = now() + ms
  while fireNext(until):
    await answers()

# ---------------------------------------------------------------------------
# The window
# ---------------------------------------------------------------------------

let ipc = JsObject{}
ipc.send = proc(channel: cstring; payload: JsObject) = discard
data.ipc = ipc
renderer.ipc = ipc
data.dapApi.ipc = ipc
for content in Content:
  data.ui.componentMapping[content] = JsAssoc[int, Component]{}
data.startOptions.folder = cstring(project)
let fixtureSession = newDebuggerSession(newDapBackendService(data.dapApi))
let session = fixtureSession.session
session.initializePanelViewModels()
setPanelSession(session)

# GoldenLayout, which takes the browser's names from the global scope, and the
# element its containers stand in.
{.emit: """
for (const name of Object.getOwnPropertyNames(window))
  if (/^(HTML|Custom|Mouse|Node|Element|Event$)/.test(name)) globalThis[name] = window[name];
for (const name of ['addEventListener', 'removeEventListener', 'dispatchEvent'])
  if (!globalThis[name]) globalThis[name] = (...args) => window[name](...args);
{ // as frontend_imports.js
  const golden = require(globalThis.ctRepoRoot + '/node_modules/golden-layout/dist/cjs/index.js');
  globalThis.GoldenLayout = golden.GoldenLayout;
  window.LayoutConfig = golden.LayoutConfig;
  window.ItemConfig = golden.ItemConfig;
}
globalThis.electron = {ipcRenderer: new Proxy({}, {get: () => () => null})};
{
  const root = document.createElement('div');
  root.id = 'ROOT';
  document.body.appendChild(root);
}
""".}

proc layoutOf(id: int): GoldenLayoutResolvedConfig =
  ## A layout whose one pane is the VCS panel `id`.
  let state = js{"id": id, "label": cstring("vCSComponent-" & $id),
                 "content": ord(Content.VCS), "isEditor": false}
  let pane = js{"type": cstring"component",
                "componentType": cstring"genericUiComponent",
                "title": cstring"VCS", "componentState": state}
  cast[GoldenLayoutResolvedConfig](js{
    "settings": js{}, "root": js{"type": cstring"stack", "content": [pane]}})

proc containerOf(tab: int): dom.Element =
  result = document.getElementById(cstring("session-container-" & $tab))
  if result.isNil:
    result = document.createElement("div")
    result.id = cstring("session-container-" & $tab)
    document.getElementById("ROOT").appendChild(result)

proc closePane(layout: GoldenLayout) {.importjs: """((layout) => {
  let item = layout.groundItem;
  while (!item.isComponent) item = item.contentItems[0];
  item.close();
})(#)""".}
  ## As the cross on the pane's tab does.

proc layoutPanel(id: int): VCSComponent =
  VCSComponent(data.ui.componentMapping[Content.VCS][id])

proc open(id: int): VCSComponent =
  ## A VCS panel as the layout opens one; its first load is under way.
  result = data.makeVCSComponent(id)
  let host = document.createElement("div")
  host.id = cstring("vcsComponent-" & $id)
  document.body.appendChild(host)
  discard mountPanel(cast[idom.Element](host.toJs), Content.VCS)

proc close(panel: VCSComponent) =
  data.closeLayoutTab(Content.VCS, panel.id)

proc newest(panel: VCSComponent): string =
  if panel.commits.len == 0: "" else: $panel.commits[0].message

proc runTests() {.async.} =
  echo "[Suite] the VCS panel's auto-refresh lives as long as the panel"

  countListeners()

  test "an open panel checks every five seconds and on focus":
    let first = open(81)
    await answers()
    ck first.newest == "first", "the first load shows"
    var before = changeChecks
    await pass(10_000)
    ck changeChecks - before == 2, "two checks in ten seconds"
    commit(cstring"second")
    await pass(5_000)
    ck first.newest == "second", "a commit made outside shows"
    await pass(2_000)
    commit(cstring"third")
    before = changeChecks
    focusWindow()
    await answers()
    ck changeChecks - before == 1, "one check on focus"
    ck first.newest == "third", "and it shows the commit"

  test "a closed panel runs no git, and does not hear the focus":
    let panel = open(89)
    await answers()
    await pass(2_000)
    panel.close()
    commit(cstring"after closing")
    let before = commands
    await pass(11_000)
    ck commands == before, $(commands - before) & " commands by the timer"
    focusWindow()
    await answers()
    ck commands == before, $(commands - before) & " commands after the focus"

  test "a check under way when the panel is closed leads to nothing":
    let panel = open(82)
    await answers()
    await pass(2_000)
    commit(cstring"seen by the check")
    focusWindow()
    focusWindow()
    let before = commands
    ck pending > 0, "the check is under way"
    panel.close()
    await answers()
    ck commands == before, $(commands - before) & " commands after it"

  test "a reset panel has one timer and one focus listener":
    let panel = open(83)
    await answers()
    await pass(2_500)
    panel.resetAndRefreshVCS()
    await answers()
    var before = changeChecks
    await pass(10_000)
    ck changeChecks - before == 2, $(changeChecks - before) &
      " checks in ten seconds"
    await pass(2_000)
    before = changeChecks
    focusWindow()
    await answers()
    ck changeChecks - before == 1, $(changeChecks - before) & " checks on focus"
    commit(cstring"after the reset")
    await pass(5_000)
    ck panel.newest == "after the reset", "it still refreshes"
    panel.close()
    await answers()
    before = commands
    await pass(11_000)
    focusWindow()
    await answers()
    ck commands == before, "nothing after it is closed"

  test "the second of rest after a check is whole after a reset":
    let panel = open(84)
    await answers()
    await pass(500)
    panel.resetAndRefreshVCS()
    await answers()
    await pass(700)
    let before = changeChecks
    focusWindow()
    await answers()
    ck changeChecks == before, "no check 0.7 s after the last one"
    await pass(500)
    focusWindow()
    await answers()
    ck changeChecks - before == 1, "one 1.2 s after it"
    panel.close()

  test "a panel closed during its first load starts no check":
    let panel = open(85)
    ck pending > 0, "the load is under way"
    panel.close()
    await answers()
    let before = commands
    let checksBefore = changeChecks
    await pass(11_000)
    focusWindow()
    await answers()
    ck commands == before, $(commands - before) & " commands after the load"
    # As the end of a discard does, which can come after the closing.
    panel.refreshVCSData()
    await answers()
    await pass(11_000)
    ck changeChecks == checksBefore, "a late reload starts none either"

  test "a load waiting behind another does not start once the panel is closed":
    let panel = open(86)
    await answers()
    await pass(2_000)
    let before = loads
    panel.refreshVCSData()
    panel.refreshVCSData()
    panel.close()
    await answers()
    ck loads - before <= 1, $(loads - before) & " loads"

  test "closing one panel leaves another one's refresh":
    let gone = open(87)
    let kept = open(88)
    await answers()
    gone.close()
    commit(cstring"for the other")
    let before = changeChecks
    await pass(5_000)
    ck changeChecks - before == 1, "one check"
    ck kept.newest == "for the other", "the other panel shows the commit"
    kept.close()

  test "closing a hidden session tab leaves the shown tab's panel":
    data.startOptions.welcomeScreen = false
    data.ui.fontSize = 14
    discard data.makeVCSComponent(0)
    initLayout(layoutOf(0), containerOf(0))
    await answers()
    let shown = layoutPanel(0)
    # A second tab, as the "+" makes it, then a layout in it with the same id.
    createNewSession(data)
    data.startOptions.welcomeScreen = false
    data.startOptions.folder = cstring(project)
    discard data.makeVCSComponent(0)
    initLayout(layoutOf(0), containerOf(1))
    await answers()
    ck data.activeSessionIndex == 1 and layoutPanel(0) != shown,
       "two tabs, each with a panel of this id"
    switchSession(data, 0)
    await pass(2_000)
    var before = changeChecks
    await pass(5_000)
    ck changeChecks - before == 2, $(changeChecks - before) & " checks with both open"
    closeSession(data, 1)
    await answers()
    ck data.sessions.len == 1, "the hidden tab is closed"
    ck data.ui.componentMapping[Content.VCS].hasKey(0) and layoutPanel(0) == shown,
       "the shown panel stands in the registry"
    await pass(2_000)
    commit(cstring"after the hidden tab")
    before = changeChecks
    await pass(5_000)
    ck changeChecks - before == 1, $(changeChecks - before) & " checks after closing one"
    ck shown.newest == "after the hidden tab", "the shown panel shows the commit"

  test "closing a pane in the shown tab still unregisters it":
    discard data.makeVCSComponent(3)
    swapLayout(data, layoutOf(3))
    await answers()
    let panel = layoutPanel(3)
    ck panel.newest == "after the hidden tab", "the pane is loaded"
    await pass(2_000)
    var before = changeChecks
    await pass(5_000)
    ck changeChecks - before == 1, $(changeChecks - before) & " checks while open"
    closePane(data.ui.layout)
    await answers()
    ck not data.ui.componentMapping[Content.VCS].hasKey(3), "it left the registry"
    ck panel.api.isNil, "it was unregistered"
    before = commands
    await pass(11_000)
    focusWindow()
    await answers()
    ck commands == before, $(commands - before) & " commands afterwards"

proc main() {.async.} =
  try:
    await runTests()
  except:
    inc failures
    echo "  [FAILED] the suite itself raised: ", getCurrentExceptionMsg()
  await answers()
  session.dispose()
  window.toJs.close()
  discard nodeFs.rmSync(cstring(workspace), js{recursive: true, force: true})
  echo "CHECKS: ", checks, " FAILED: ", failures
  if checks != ExpectedChecks:
    inc failures
    echo "  [FAILED] expected ", ExpectedChecks, " checks, ran ", checks
  # Exits explicitly: what a layout's first load starts keeps node alive.
  exitProcess(if failures == 0: 0 else: 1)

discard main()
