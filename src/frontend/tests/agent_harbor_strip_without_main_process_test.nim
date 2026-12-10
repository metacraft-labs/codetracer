## agent_harbor_strip_without_main_process_test.nim
##
## THE DESKTOP RENDERER DRAWS ITS SESSION STRIP IN A PAGE WITH NO MAIN PROCESS.
##
## `ct host` serves the build's own `ui.js`, compiled without `-d:ctWeb`, to a
## browser, so that page runs the desktop renderer's arm: as it loads it
## installs the caption bar's Agent Harbor half
## (`ui/agent_harbor_sessions.installCaptionBarSessions`), and the strip's first
## draw, which `onTraceLoaded` asks for, starts the window's Agent Harbor feed.
## That feed is served by the Electron main process
## (`viewmodel/host/agent_harbor_window_feed`), and it reached for Electron's
## `ipcRenderer` whether or not the page had a main process. In a browser
## `require` is not defined: the exception escaped `onTraceLoaded`, and the
## page stayed blank.
##
## The feed is now started only in a window whose main process is known
## (`viewmodel/host/window_ipc.rendererIpc`, which the renderer installs when
## the runtime says it runs in Electron). This suite holds both halves, and
## the feed's own part:
##
##   1. In a page with no main process, the strip's first draw throws
##      nothing, draws the recording's tab and holds no Agent Harbor item,
##      session tab or inbox group. Here that page is jsdom under node, where
##      `require('electron')` fails as `require` itself does in a browser.
##   2. Once the window has a main process, the next draw starts the feed over
##      it: the feed subscribes; a main process that follows no server leaves
##      the strip with the recording's tab alone, and one that names a server
##      gets the strip's request for the server's sessions.
##   3. A feed made with no IPC at all starts nothing, says why and makes no
##      source; closing it sends nothing.
##
## REAL: `ui/agent_harbor_sessions`, installed as the desktop renderer installs
## it, `ui/session_tabs.requestSessionTabsRender` (the call `onTraceLoaded` and
## every redraw make), the window's `data` and the feed
## (`agent_harbor_window_feed`), over jsdom's DOM. `legacy_loop_dom_bootstrap`
## supplies the import-time Monaco models the legacy UI tree builds when it
## loads, as for the other renderer suites.
##
## THE ONE STAND-IN is the main process of case 2: a recorder installed at the
## renderer's IPC seam (`rendererIpc`), where the other DOM suites install
## theirs. Cases 1 and 3 install nothing, which is the point.
##
## Lane: `renderer-dom` (`nim js -d:ctRenderer`, run by `jsdom-run.mjs`).
## Without `-d:nodejs` `std/unittest` cannot set the exit status, so this
## suite sets it.

import ./legacy_loop_dom_bootstrap
import std/[jsffi, dom]

import ../types
from ../lib/electron_presence import inElectron
# The renderer's IPC seam, for case 2's main process (the module re-exports
# it from the host-free `window_ipc`).
import ../viewmodel/host/desktop_electron
import ../viewmodel/host/[main_process_wire, agent_harbor_window_feed]
import nim_agents_isonim_viewmodels
from ../viewmodel/views/isonim_session_tabs_view import SessionTabAgentHarborClass,
  SessionTabAgentSessionClass, SessionTabInboxGroupClass
import ../ui/[agent_activity, agent_workspace, layout, editor, trace,
              session_switch, session_tabs, agent_harbor_sessions]

proc failExit() {.importjs: "(function() { process.exitCode = 1; })()".}
proc thrownBy(action: proc()): cstring {.importjs: """
  ((action) => {
    try { action(); return ''; }
    catch (e) { return String((e && e.message) || e); }
  })(#)""".}
  ## What `action` threw ("" when it threw nothing): a JavaScript error is not
  ## a Nim exception, so it is caught here, and the suite goes on to report it.

const ExpectedChecks = 19
var checks = 0
var failedChecks = 0
var caseFailed = false

template ck(cond: untyped; detail: string = "") =
  inc checks
  if not (cond):
    inc failedChecks
    caseFailed = true
    echo "    Check failed: " & astToStr(cond) &
      (if detail.len > 0: "  -- " & detail else: "")

proc endCase(name: string) =
  echo(if caseFailed: "  [FAILED] " else: "  [OK] ", name)
  caseFailed = false

proc count(selector: string): int =
  document.querySelectorAll(cstring selector).len

proc recordingTabs(): int =
  count("#session-tab-bar .session-tab:not(." & SessionTabAgentSessionClass & ")")

proc agentHarborParts(): int =
  ## The strip's Agent Harbor elements: session tabs, the item, the inbox group.
  count("#session-tab-bar ." & SessionTabAgentSessionClass) +
    count("#session-tab-bar ." & SessionTabAgentHarborClass) +
    count("#session-tab-bar ." & SessionTabInboxGroupClass)

echo ""
echo "[Suite] the desktop renderer's session strip in a page with no main process"

block:
  # The page the browser case gives: the runtime has no Electron renderer.
  ck not inElectron, "this page runs in no Electron renderer"
  # What the desktop renderer does as it loads (`ui_js`'s desktop arm) ...
  installCaptionBarSessions()
  # ... and what `onTraceLoaded` asks for once a recording is loaded.
  let thrown = thrownBy(proc() = requestSessionTabsRender(data))
  ck thrown.len == 0, "the strip's first draw threw: " & $thrown
  ck recordingTabs() == 1, "the strip draws the recording's tab: " & $recordingTabs()
  ck agentHarborParts() == 0,
    "the strip holds no Agent Harbor part: " & $agentHarborParts()
  ck agentHarborStrip().isNil, "no Agent Harbor strip is made"
  ck agentHarborInbox().isNil, "no Agent Harbor inbox is made"
  # Every redraw of the window asks for the strip again.
  let again = thrownBy(proc() = requestSessionTabsRender(data))
  ck again.len == 0, "a redraw threw: " & $again
  endCase("a page with no main process draws the recording's tab and no Agent Harbor")

block:
  var sent: seq[string]
  var listening: seq[tuple[channel: string; handler: proc(payload: JsObject)]]
  proc deliver(channel: string; payload: JsObject) =
    for entry in listening:
      if entry.channel == channel: entry.handler(payload)
  proc listensOn(channel: string): bool =
    for entry in listening:
      if entry.channel == channel: return true
  proc send(channel: cstring; payload: JsObject) =
    sent.add $channel
  proc listen(channel: cstring; handler: proc(payload: JsObject)) =
    listening.add (channel: $channel, handler: handler)
  desktop_electron.rendererIpc = RendererIpc(send: send, listen: listen)
  let thrown = thrownBy(proc() = requestSessionTabsRender(data))
  ck thrown.len == 0, "the draw threw: " & $thrown
  ck AgentHarborSubscribeChannel in sent,
    "the feed subscribes over the window's main process: " & $sent
  ck listensOn(AgentHarborServerChannel),
    "and listens for the server the main process follows"
  deliver(AgentHarborServerChannel, JsObject{found: false,
    reason: cstring"no Agent Harbor server is configured"})
  ck thrownBy(proc() = requestSessionTabsRender(data)).len == 0,
    "a draw after the main process's answer throws nothing"
  ck agentHarborStrip().isNil, "with no server, no Agent Harbor strip is made"
  ck recordingTabs() == 1 and agentHarborParts() == 0,
    "the strip holds the recording's tab alone: " & $recordingTabs() & " / " &
    $agentHarborParts()
  deliver(AgentHarborServerChannel, JsObject{found: true,
    label: cstring"live: http://127.0.0.1:9"})
  ck not agentHarborStrip().isNil,
    "when the main process names a server, the strip is made over the feed"
  ck AgentHarborLoadChannel in sent,
    "and asks the main process for the server's sessions: " & $sent
  ck not agentHarborInbox().isNil, "the window's inbox is made over the feed too"
  endCase("a window with a main process starts the feed over it")

block:
  # The feed itself, made with no IPC: there is no main process to ask.
  let lone = newAgentHarborWindowFeed(nil)
  var sourced = false
  proc onSource(source: AgentHarborDataSource) =
    sourced = true
  proc startThenClose() =
    lone.start(onSource)
    lone.close()
  let thrown = thrownBy(startThenClose)
  ck thrown.len == 0, "a feed with no IPC threw: " & $thrown
  ck not lone.found and lone.reason.len > 0,
    "it follows no server and says why: \"" & lone.reason & "\""
  ck not sourced and lone.source.isNil, "and makes no source"
  endCase("a feed with no IPC starts nothing and says why")

echo "CHECKS: " & $checks
if checks != ExpectedChecks:
  echo "  [FAILED] assertion count is " & $checks & ", expected " & $ExpectedChecks
  failExit()
if failedChecks > 0:
  failExit()
