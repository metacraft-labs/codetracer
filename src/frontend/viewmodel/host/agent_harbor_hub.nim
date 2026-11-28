## viewmodel/host/agent_harbor_hub.nim — which window receives each message
## the desktop app's Agent Harbor follower reads.
##
## In the desktop app the main process follows the Agent Harbor server once
## for every window (manager decision D92): one follower
## (`nim_agents_isonim_viewmodels/agent_harbor/node_follower`) and one
## connection, however many windows are open, and no window holds the key.
## A window subscribes when it shows the session list's item, asks for
## listings, and receives what the follower reads through its
## `HostFedDataSource`. This hub is the routing between the two, with no
## Electron in it, so the rules are tested on their own
## (`viewmodel/tests/unit/test_ctf_m3_agent_harbor_hub.nim`); the main
## process's glue is `index/agent_harbor_follower.nim`.
##
## The rules:
##   * every subscribed window receives every stream message (frames, and
##     the connection's state), in the order the windows subscribed;
##   * a listing answers only the window that asked, under the load id that
##     window used: each window numbers its own loads, so the hub gives the
##     follower an id of its own (`requestLoad`) and maps the answer back;
##   * a window that subscribes after the connection changed state is told
##     the current state at once (`subscribe`'s answer), so its source knows
##     whether the feed is up without waiting for the next change;
##   * a window that subscribes again is a reloaded page: it starts afresh,
##     told the state again, and nothing its old page asked for reaches it;
##   * a window that leaves receives nothing more and its listings are
##     dropped; when the last one leaves no follower is needed
##     (`needsFollower`), and once the glue stops it (`followerStopped`) the
##     next window starts from nothing.
##
## Windows are named by the integer key the main process already uses for
## them (`index/window_routing`). Pure: native and JavaScript.

import std/tables
import nim_agents_isonim_viewmodels/agent_harbor/host_messages

export host_messages

type
  HubDelivery* = object
    ## One message for one window, as the IPC text it decodes.
    window*: int
    text*: string

  PendingLoad = object
    window: int
    loadId: int   ## the window's own id

  AgentHarborHub* = ref object
    windows: seq[int]                ## subscribed, in order of subscribing
    loads: Table[int, PendingLoad]   ## the hub's load id -> who asked
    nextLoad: int
    state: HostMessage               ## the connection's last state message
    hasState: bool

proc newAgentHarborHub*(): AgentHarborHub =
  AgentHarborHub(loads: initTable[int, PendingLoad]())

proc needsFollower*(hub: AgentHarborHub): bool =
  ## Whether any window is subscribed.
  hub.windows.len > 0

proc subscribed*(hub: AgentHarborHub; window: int): bool =
  window in hub.windows

proc dropLoadsOf(hub: AgentHarborHub; window: int) =
  var dropped: seq[int]
  for id, pending in hub.loads:
    if pending.window == window: dropped.add id
  for id in dropped: hub.loads.del id

proc subscribe*(hub: AgentHarborHub; window: int): seq[HubDelivery] =
  ## Subscribes `window` and answers what it must be told at once: the
  ## connection's current state, if the follower has reported one. A page
  ## subscribes once per load, so a window already subscribed is a reloaded
  ## page: it keeps its place, its old page's listings are dropped, and it
  ## is told the state again.
  if window in hub.windows:
    hub.dropLoadsOf(window)
  else:
    hub.windows.add window
  if hub.hasState:
    result.add HubDelivery(window: window, text: encodeHostMessage(hub.state))

proc unsubscribe*(hub: AgentHarborHub; window: int) =
  ## `window` receives nothing more; the listings it waits for are dropped.
  let at = hub.windows.find(window)
  if at >= 0: hub.windows.delete(at)
  hub.dropLoadsOf(window)

proc followerStopped*(hub: AgentHarborHub) =
  ## The glue stopped the follower: its connection's state is void, and
  ## every listing it was asked for will not be answered.
  hub.hasState = false
  hub.state = HostMessage()
  hub.loads.clear()

proc requestLoad*(hub: AgentHarborHub; window, loadId: int): int =
  ## The id to pass to the follower's `load` for `window`'s load `loadId`;
  ## -1 when `window` has not subscribed (it is then not answered).
  if window notin hub.windows: return -1
  inc hub.nextLoad
  hub.loads[hub.nextLoad] = PendingLoad(window: window, loadId: loadId)
  hub.nextLoad

proc route*(hub: AgentHarborHub; message: HostMessage): seq[HubDelivery] =
  ## Who receives `message`, and as what text.
  case message.kind
  of hmFleet:
    var pending: PendingLoad
    if not hub.loads.pop(message.loadId, pending): return
    if pending.window notin hub.windows: return
    var answer = message
    answer.loadId = pending.loadId
    result.add HubDelivery(window: pending.window,
                           text: encodeHostMessage(answer))
  of hmConnecting, hmConnected, hmDisconnected, hmFrame:
    if message.kind != hmFrame:
      hub.state = message
      hub.hasState = true
    let text = encodeHostMessage(message)
    for window in hub.windows:
      result.add HubDelivery(window: window, text: text)
