## shell_terminal_tabs_dom_test.nim — CTFEAT-M1 review findings 2 and 8, on
## the Desktop's own Shell pane code (`ui/shell.nim`) mounted through the
## shipped panel host into a real DOM (jsdom), over a real tab session's
## ViewModels.
##
## The one stand-in is the main process: `data.ipc` records what the renderer
## sends (`CODETRACER::shell-session-start/-input/-stop`, the wire
## `index/shell_sessions` answers), and the session's lines come back through
## the renderer's own `onShellSessionMessage`. A pane's measured size is
## stood in for by starting its shell at 80x24 (jsdom lays nothing out).
##
## What it holds:
## - CLOSE THEN REOPEN IS A LIVE TERMINAL (finding 2). Closing the Shell tab
##   stops its session and exits its ViewModel; View › Shell mounts a fresh
##   tab 0 whose shell starts under a NEW session id, takes the typed keys,
##   and shows its output — and a late line for the old session reaches no
##   pane.
## - Tab 0 closed while another terminal tab lives: the reopened pane gets its
##   own shell, not that tab's.
## - A pane a saved layout brought back (`shellComponent-<n>`) gets a terminal
##   of its own (finding 8), never the session's shell.

import std/[jsffi, dom, json, strutils]

import ../types
import ../dap_backend
import ../ui/session_viewmodels
import ../ui/panel_host
import ../ui/shell
from ../ui/pane_host_lookup import tabOfPaneHost
import ../viewmodel/session_vm
import ../viewmodel/sdk/debugger_session
import ../viewmodel/viewmodels/terminal_groups_vm
from isonim/web/dom_api as isonim_dom import nil
import isonim/core/signals

const ExpectedChecks = 27

var checks = 0
var failedChecks = 0
template ck(cond: untyped) =
  inc checks
  if not (cond):
    inc failedChecks
    echo "    Check failed: ", astToStr(cond)

template scenario(name: string; body: untyped) =
  block:
    let failedBefore = failedChecks
    body
    echo(if failedChecks == failedBefore: "  [OK] " else: "  [FAILED] ", name)

# ---------------------------------------------------------------------------
# The main process, as the renderer sees it: what was sent, in order.
# ---------------------------------------------------------------------------

type Sent = tuple[channel: string; id: string; shell: string; data: string]
var sent: seq[Sent] = @[]

proc str(o: JsObject; key: cstring): string =
  if o.isNil or o[key].isNil or o[key].isUndefined: "" else: $o[key].to(cstring)

let ipc = JsObject{}
ipc.send = proc(channel: cstring, packet: JsObject) =
  sent.add (channel: $channel, id: packet.str("id"),
            shell: packet.str("shell"), data: packet.str("data"))
data.ipc = ipc
data.dapApi.ipc = ipc
for content in Content:
  data.ui.componentMapping[content] = JsAssoc[int, Component]{}
  data.ui.openComponentIds[content] = @[]

let tab0 = data.sessions[0]
block:
  let vms = ensureViewModels(tab0)
  vms.debuggerSession = newDebuggerSession(newDapBackendService(tab0.dapApi))
  vms.vm = vms.debuggerSession.session
  vms.vm.initializePanelViewModels()
let session = viewModelsOf(tab0).vm

let container = document.createElement("div")
container.id = "session-container-0"
container.class = "session-container"
document.body.appendChild(container)

setPanelSessionResolver(proc(h: isonim_dom.Element): SessionViewModel =
  data.sessionVMOfTab(tabOfPaneHost(h)))

proc mountShell(componentId: int): PanelMount =
  let host = document.createElement("div")
  host.id = cstring("shellComponent-" & $componentId)
  container.appendChild(host)
  mountPanel(cast[isonim_dom.Element](host), Content.Shell)

proc lastOf(channel: string): Sent =
  for i in countdown(sent.high, 0):
    if sent[i].channel == channel: return sent[i]

proc deliver(id: string; msg: JsonNode) =
  let response = JsObject{}
  response.id = cstring(id)
  response.message = cstring($msg)
  onShellSessionMessage(nil, response)

proc shows(vm: ShellVM; text: string): bool =
  for line in vm.firstKeptLine .. vm.lastLine:
    if text in vm.lineText(line): return true

const
  Start = "CODETRACER::shell-session-start"
  Input = "CODETRACER::shell-session-input"
  Stop = "CODETRACER::shell-session-stop"

var firstId = ""
var firstVm: ShellVM

scenario "the Shell pane's shell starts, takes keys and shows its output":
  var mount = mountShell(0)
  let tab = session.terminalGroupsVM.tabById(0)
  ck not tab.isNil
  firstVm = tab.shellVM
  firstVm.startShell(80, 24)
  firstId = lastOf(Start).id
  ck firstId.len > 0
  ck firstVm.state.val == sssRunning
  firstVm.sendInput("echo one\r")
  ck lastOf(Input).id == firstId
  deliver(firstId, outputMessage("one\r\n"))
  ck firstVm.shows("one")
  mount.dispose()

scenario "closed, then View › Shell again: a live terminal under a new session":
  closeShellTabInSession(session, 0)
  ck lastOf(Stop).id == firstId
  ck firstVm.state.val == sssExited
  var mount = mountShell(0)
  let tab = session.terminalGroupsVM.tabById(0)
  ck not tab.isNil
  let vm = tab.shellVM
  ck vm != firstVm
  ck session.shellVM == vm
  vm.startShell(80, 24)
  let secondId = lastOf(Start).id
  ck secondId.len > 0 and secondId != firstId
  ck vm.state.val == sssRunning
  # The keys go to the NEW session, never the closed one.
  vm.sendInput("echo two\r")
  ck lastOf(Input).id == secondId
  deliver(secondId, outputMessage("two\r\n"))
  ck vm.shows("two")
  # The closed session's late exit line reaches no pane.
  deliver(firstId, exitMessage(0))
  ck vm.state.val == sssRunning
  ck not vm.shows("one")
  mount.dispose()

scenario "tab 0 closed while another tab lives: the reopened pane has its own shell":
  let other = session.terminalGroupsVM.createTerminal(profileId = "")
  ck not other.isNil
  var otherMount = mountShell(other.tabId)
  other.shellVM.startShell(80, 24)
  let otherId = lastOf(Start).id
  closeShellTabInSession(session, 0)
  ck session.terminalGroupsVM.tabById(0).isNil
  ck session.shellVM == other.shellVM
  var mount = mountShell(0)
  let tab = session.terminalGroupsVM.tabById(0)
  ck not tab.isNil and tab.shellVM != other.shellVM
  tab.shellVM.startShell(80, 24)
  ck lastOf(Start).id != otherId
  ck other.shellVM.state.val == sssRunning
  mount.dispose()
  otherMount.dispose()

scenario "a pane a saved layout brought back gets a terminal of its own":
  let before = session.terminalGroupsVM.tabCount
  var mount = mountShell(42)
  let restored = session.terminalGroupsVM.tabById(42)
  ck not restored.isNil
  ck session.terminalGroupsVM.tabCount == before + 1
  ck restored.shellVM != session.terminalGroupsVM.tabById(0).shellVM
  restored.shellVM.startShell(80, 24)
  let started = lastOf(Start)
  # Started with its profile's shell (the launch spec), under its own id.
  ck started.shell.len > 0
  ck started.id.len > 0
  mount.dispose()

if checks != ExpectedChecks:
  echo "  [FAILED] every check ran: expected ", ExpectedChecks, ", ran ", checks
  inc failedChecks
echo "CHECKS: ", checks
if failedChecks > 0:
  {.emit: "process.exitCode = 1;".}
