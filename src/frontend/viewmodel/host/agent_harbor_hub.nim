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
##   * the inbox (CTF-M7) is routed the same way: its stream's messages go
##     to every window, so a step taken in one window is followed by every
##     other (one walk per user), and an inbox read's or a cursor press's
##     answer goes only to the window that asked, under its own id
##     (`requestInboxRead`, `requestCursorPost`);
##   * a window that subscribes after a stream's connection changed state is
##     told each stream's current state at once (`subscribe`'s answer), so
##     its source knows whether each feed is up without waiting for the next
##     change; a server without the inbox stream (`hmStreamGone`) is such a
##     state, so a late window does not ask for it in vain;
##   * a window that subscribes again is a reloaded page: it starts afresh,
##     told the state again, and nothing its old page asked for reaches it;
##   * a session's messages (an opened Agent Harbor tab's activity) go to
##     the window that follows that session and to no other, under the
##     follow id that window used: each window numbers its own follows, so
##     the hub gives the follower an id of its own (`requestFollow`) and
##     maps every message back. A session's connection state is that
##     follow's, never the feed's;
##   * a window that unfollows a session, leaves or reloads has its follows
##     stopped: the glue takes them (`takeStoppedFollows`) and stops them in
##     the follower, and nothing more of them is delivered;
##   * an operator's action (CTF-M13) answers only the window that sent it,
##     under the id that window used, as a listing does (`requestAction`);
##     a window that leaves or reloads is not answered for its actions;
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
    loadId: int              ## the window's own id
    answer: HostMessageKind  ## the kind that answers it

  WindowFollow = object
    window: int
    session: string
    follow: int   ## the window's own id

  AgentHarborHub* = ref object
    windows: seq[int]                ## subscribed, in order of subscribing
    loads: Table[int, PendingLoad]   ## the hub's id -> who asked
    nextLoad: int
    state: array[HostStream, HostMessage]  ## each stream's last state message
    hasState: array[HostStream, bool]
    follows: Table[int, WindowFollow]  ## the hub's follow id -> who follows
    nextFollow: int
    stoppedFollows: seq[(string, int)]
      ## Follows to stop in the follower: (session, the hub's follow id).
    actions: Table[int, PendingLoad]   ## the hub's action id -> who sent it
    nextAction: int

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

proc dropActionsOf(hub: AgentHarborHub; window: int) =
  var dropped: seq[int]
  for id, pending in hub.actions:
    if pending.window == window: dropped.add id
  for id in dropped: hub.actions.del id

proc stopFollowsOf(hub: AgentHarborHub; window: int) =
  var dropped: seq[int]
  for id, follow in hub.follows:
    if follow.window == window: dropped.add id
  for id in dropped:
    hub.stoppedFollows.add (hub.follows[id].session, id)
    hub.follows.del id

proc subscribe*(hub: AgentHarborHub; window: int): seq[HubDelivery] =
  ## Subscribes `window` and answers what it must be told at once: the
  ## connection's current state, if the follower has reported one. A page
  ## subscribes once per load, so a window already subscribed is a reloaded
  ## page: it keeps its place, its old page's listings are dropped, and it
  ## is told the state again.
  if window in hub.windows:
    hub.dropLoadsOf(window)
    hub.dropActionsOf(window)
    hub.stopFollowsOf(window)
  else:
    hub.windows.add window
  for stream in HostStream:
    if hub.hasState[stream]:
      result.add HubDelivery(window: window,
                             text: encodeHostMessage(hub.state[stream]))

proc unsubscribe*(hub: AgentHarborHub; window: int) =
  ## `window` receives nothing more; the listings it waits for are dropped.
  let at = hub.windows.find(window)
  if at >= 0: hub.windows.delete(at)
  hub.dropLoadsOf(window)
  hub.dropActionsOf(window)
  hub.stopFollowsOf(window)

proc followerStopped*(hub: AgentHarborHub) =
  ## The glue stopped the follower: its connection's state is void, and
  ## every listing it was asked for will not be answered.
  for stream in HostStream:
    hub.hasState[stream] = false
    hub.state[stream] = HostMessage()
  hub.loads.clear()
  hub.actions.clear()
  hub.follows.clear()
  hub.stoppedFollows = @[]

proc request(hub: AgentHarborHub; window, own: int;
             answer: HostMessageKind): int =
  if window notin hub.windows: return -1
  inc hub.nextLoad
  hub.loads[hub.nextLoad] = PendingLoad(window: window, loadId: own,
                                        answer: answer)
  hub.nextLoad

proc requestLoad*(hub: AgentHarborHub; window, loadId: int): int =
  ## The id to pass to the follower's `load` for `window`'s load `loadId`;
  ## -1 when `window` has not subscribed (it is then not answered).
  hub.request(window, loadId, hmFleet)

proc requestInboxRead*(hub: AgentHarborHub; window, loadId: int): int =
  ## The id to pass to the follower's `readInbox` for `window`'s read
  ## `loadId`; -1 when `window` has not subscribed.
  hub.request(window, loadId, hmInboxRead)

proc requestCursorPost*(hub: AgentHarborHub; window, postId: int): int =
  ## The id to pass to the follower's `postCursor` for `window`'s press
  ## `postId`; -1 when `window` has not subscribed.
  hub.request(window, postId, hmCursorAnswer)

proc requestAction*(hub: AgentHarborHub; window, actionId: int): int =
  ## The id to give the follower's `sendAction` for `window`'s action
  ## `actionId`; -1 when `window` has not subscribed (it is then not sent).
  if window notin hub.windows: return -1
  inc hub.nextAction
  hub.actions[hub.nextAction] = PendingLoad(window: window, loadId: actionId)
  hub.nextAction

proc findFollow(hub: AgentHarborHub; window: int; session: string;
                follow: int): int =
  for id, known in hub.follows:
    if known.window == window and known.session == session and
        known.follow == follow:
      return id
  -1

proc requestUnfollow*(hub: AgentHarborHub; window: int; session: string;
                      follow: int): int =
  ## The follower's id of `window`'s follow `follow` of `session`, to stop
  ## in the follower; -1 when there is none (already stopped). Nothing more
  ## of it is delivered.
  result = hub.findFollow(window, session, follow)
  if result >= 0: hub.follows.del result

proc requestFollow*(hub: AgentHarborHub; window: int; session: string;
                    follow: int; alreadyRead = 0): int =
  ## The id to pass to the follower's `followSession` for `window`'s follow
  ## `follow` of `session`; -1 when `window` has not subscribed. A follow
  ## the window already has (a session read once in a final state that left
  ## it, followed again from the events held) is a new follow of the
  ## follower: the old one is stopped (`takeStoppedFollows`).
  if window notin hub.windows: return -1
  let old = hub.requestUnfollow(window, session, follow)
  if old >= 0: hub.stoppedFollows.add (session, old)
  inc hub.nextFollow
  hub.follows[hub.nextFollow] = WindowFollow(window: window, session: session,
                                             follow: follow)
  hub.nextFollow

proc takeStoppedFollows*(hub: AgentHarborHub): seq[(string, int)] =
  ## The follows to stop in the follower since the last call, as (session,
  ## the follower's follow id): those of a window that left or reloaded, and
  ## those a new follow replaced.
  result = hub.stoppedFollows
  hub.stoppedFollows = @[]

proc route*(hub: AgentHarborHub; message: HostMessage): seq[HubDelivery] =
  ## Who receives `message`, and as what text.
  if message.stream == hsSession and message.kind notin
      {hmFleet, hmInboxRead, hmCursorAnswer, hmActionAnswer}:
    if not hub.follows.hasKey(message.follow): return
    let follow = hub.follows[message.follow]
    if follow.session != message.session or follow.window notin hub.windows:
      return
    var mapped = message
    mapped.follow = follow.follow
    return @[HubDelivery(window: follow.window, text: encodeHostMessage(mapped))]
  case message.kind
  of hmFleet, hmInboxRead, hmCursorAnswer:
    var pending: PendingLoad
    if not hub.loads.pop(message.loadId, pending): return
    if pending.answer != message.kind or pending.window notin hub.windows:
      return
    var answer = message
    answer.loadId = pending.loadId
    result.add HubDelivery(window: pending.window,
                           text: encodeHostMessage(answer))
  of hmActionAnswer:
    var pending: PendingLoad
    if not hub.actions.pop(message.loadId, pending): return
    if pending.window notin hub.windows: return
    var answer = message
    answer.loadId = pending.loadId
    result.add HubDelivery(window: pending.window,
                           text: encodeHostMessage(answer))
  of hmConnecting, hmConnected, hmDisconnected, hmFrame, hmStreamGone:
    if message.kind != hmFrame:
      hub.state[message.stream] = message
      hub.hasState[message.stream] = true
    let text = encodeHostMessage(message)
    for window in hub.windows:
      result.add HubDelivery(window: window, text: text)
  else:
    # A session's messages are routed above (one on another stream is not a
    # message this hub was given), and the inbox's are not followed for the
    # desktop windows here.
    discard
