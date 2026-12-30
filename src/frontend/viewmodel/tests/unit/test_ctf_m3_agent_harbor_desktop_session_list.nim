## test_ctf_m3_agent_harbor_desktop_session_list.nim -- CTF-M3 slice 3d, the
## desktop app: what a window's session list calls each session, and its
## order, when the listing reaches the window through the main process
## (manager decision D92).
##
## The chain is the desktop app's, without Electron: the main process's hub
## (`viewmodel/host/agent_harbor_hub`) routes the listing the follower
## answers to the window that asked for it; the window's `HostFedDataSource`
## asks for the fleet through the hub, as its IPC request does
## (`agent_harbor_window_feed`), and is delivered the hub's message as the
## IPC text a window decodes; the window's strip is the opened-only strip
## `ui/agent_harbor_sessions` makes over that source; and the list is
## `sessionsMenuOf(strip)`, the menu `openAgentHarborSessionList` draws.
##
## What is pinned: a listing whose prompts are withheld reaches the window
## with what else is known of each session (its description, its host, its
## repository and branch, its workspace), so every entry is called by the
## first of those, never by a bare id; and the sessions needing input come
## first, then the running ones, then the rest, each in launch order.
##
## One stand-in, justified: the follower's answer is written by this test in
## the shape `node_follower` posts (`host_messages`, an `hmFleet` message
## carrying the server's JSON body), because the follower runs only on Node
## against a server, and a real server cannot be made to withhold a prompt
## or to wait for input on demand. The follower itself is tested against a
## real server in nim-agents-isonim-viewmodels (`test_node_follower_sessions`).
## The listing is the invented one every host's slice 3d test reads
## (`test_support/agent_harbor_thin_fleet`).

import std/[json, sequtils, unittest]

import isonim/core/owner
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/host_fed_source

import ../../host/agent_harbor_hub
import ../../../headless_app/[agent_harbor_strip_views, pane_clicks]
import ../../../test_support/agent_harbor_thin_fleet

const Window = 7

proc windowSource(hub: AgentHarborHub): HostFedDataSource =
  ## One window's source over the hub; each listing it asks for is answered
  ## with the thin fleet, routed by the hub as IPC text.
  discard hub.subscribe(Window)
  var source: HostFedDataSource
  proc load(loadId, pageSize: int) =
    let id = hub.requestLoad(Window, loadId)
    let answer = HostMessage(kind: hmFleet, loadId: id, ok: true,
                             text: $thinFleetJson())
    for delivery in hub.route(answer):
      if delivery.window == Window:
        discard source.deliver(decodeHostMessage(delivery.text))
  source = newHostFedDataSource(load, label = "live: test")
  source

suite "CTF-M3 slice 3d, desktop: the window's session list":
  test "each session is called by the next thing known of it, needing input first, then running":
    var menu: ContextMenuModel
    createRoot proc(disposeRoot: proc()) =
      let strip = newSessionTabStripVM(windowSource(newAgentHarborHub()),
                                       tabs = tsOpenedOnly)
      strip.load()
      menu = sessionsMenuOf(strip)
      strip.dispose()
      disposeRoot()
    check menu.kind == cmkAgentHarborSessions
    check menu.entries.mapIt(it.label) == @ThinFleetLabelsInListOrder
    check menu.entries.mapIt(it.value) == @ThinFleetIdsInListOrder
