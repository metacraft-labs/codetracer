## index/agent_harbor_follower.nim — the desktop app follows Agent Harbor
## once, in the main process, for every window (manager decision D92).
##
## A window that shows the session list's item subscribes
## (`CODETRACER::agent-harbor-subscribe`). The first subscriber starts the
## app's one follower (nim-agents-isonim-viewmodels' `node_follower`) on the
## server chosen here; every message it reads goes through the hub
## (`viewmodel/host/agent_harbor_hub.nim`, where the routing rules are and
## are tested) to the windows that should receive it, on
## `CODETRACER::agent-harbor-message`. A window asks for listings with its
## own load ids (`CODETRACER::agent-harbor-load`), follows an opened Agent
## Harbor tab's session with its own follow ids
## (`CODETRACER::agent-harbor-session-follow` and `-unfollow`), sends the
## operator's actions with its own action ids (`CODETRACER::agent-harbor-action`,
## CTF-M13: the window builds each request with no key, the follower sends it
## with the server's), and leaves with
## `CODETRACER::agent-harbor-unsubscribe` or by closing
## (`agentHarborWindowClosed`). When the last window leaves the follower
## stops, and the next subscriber starts a new one, choosing the server
## again (a changed configuration takes effect then).
##
## The inbox (CTF-M7) rides the same follower: a window asks it to follow
## the inbox stream (`CODETRACER::agent-harbor-inbox-follow`), reads the
## inbox with a cursor (`-inbox-read`) and sends presses (`-inbox-post`),
## each with its own ids. The stream's messages reach every window, so the
## user's one walk is shown alike in all of them; answers reach only the
## window that asked. Presses from every window go out one at a time, in
## the order asked, through the follower's one queue.
##
## The server (`chooseAgentHarborServer`) is the configuration's
## `agentHarbor.baseUrl` with its `apiKey` (`index/config` has already
## applied `CODETRACER_AGENT_HARBOR_URL` and `_API_KEY` over it), else the
## local daemon from the PID file it publishes, called with no key: CodeTracer
## sends only what its own surfaces set (operator direction, 2026-11-27).
## The key never leaves the main process.
##
## Windows are named by `window_routing`'s keys; outside every window's
## context (`ct host`, a suite) the key is -1 and messages go through
## `mainWindow`. The guard is `src/frontend/tests/agent_harbor_follower_test.nim`.

when not defined(js):
  {.error: "index/agent_harbor_follower runs in the index process (JS).".}

import std/[asyncjs, jsffi]

import nim_agent_harbor
import nim_agents/agent_harbor/inbox_cursor
import nim_agents_isonim_viewmodels/agent_harbor/node_follower
import ../types
import ../viewmodel/host/[agent_harbor_hub, main_process_wire]
import ../headless_app/agent_harbor_words
import electron_vars, window_routing

type
  AgentHarborChoice* = object
    ## The server the app follows, or why there is none.
    found*: bool
    baseUrl*: string
    apiKey*: string    ## "" for the local daemon
    origin*: string    ## "configuration" or "local daemon"
    reason*: string    ## why none was found, "" when found

var
  hub = newAgentHarborHub()
  follower: NodeHarborFollower = nil
  choice: AgentHarborChoice
  environment: EnvLookup = processEnv()
    ## What discovery reads; `setAgentHarborEnv` replaces it in a suite.
  configSource: proc(): Config = nil
    ## The app's configuration as `index/config.loadConfig` left it, set by
    ## `index/ipc_utils` (`setAgentHarborConfigSource`); this module does not
    ## import `index/config`, so a suite can load it without the app's files.

proc setAgentHarborEnv*(env: EnvLookup) =
  ## The environment discovery reads (the process's by default).
  environment = env

proc setAgentHarborConfigSource*(source: proc(): Config) =
  ## Where the configuration is read from when a follower starts.
  configSource = source

proc chooseAgentHarborServer*(config: Config;
                              env: EnvLookup = processEnv()): AgentHarborChoice =
  ## The configuration's server with its key, else the local daemon with no
  ## key, else none with the reason.
  if not config.isNil and not config.agentHarbor.isNil and
      config.agentHarbor.baseUrl.len > 0:
    return AgentHarborChoice(found: true, origin: "configuration",
      baseUrl: $config.agentHarbor.baseUrl,
      apiKey: (if config.agentHarbor.apiKey.isNil: ""
               else: $config.agentHarbor.apiKey))
  let local = findLocalServer(env)
  if local.found:
    return AgentHarborChoice(found: true, origin: "local daemon",
      baseUrl: local.baseUrl)
  AgentHarborChoice(found: false, reason: local.reason)

proc agentHarborFollowing*(): bool =
  ## Whether the app's follower is running.
  not follower.isNil

proc agentHarborConnections*(): int =
  ## The feed connections the running follower has opened (0 when none).
  if follower.isNil: 0 else: follower.connections

proc sendToWindow(window: int; channel: cstring; payload: JsObject) =
  if window < 0:
    if not mainWindow.isNil:
      mainWindow.webContents.send(channel, payload)
    return
  let w = windowWithId(window)
  if not w.isNil:
    w.sendTo(channel, payload)

proc deliver(deliveries: seq[HubDelivery]) =
  for i in 0 ..< deliveries.len:
    let window = deliveries[i].window
    let text = cstring(deliveries[i].text)
    sendToWindow(window, cstring(AgentHarborMessageChannel), JsObject{text: text})

proc stopReplacedFollows() =
  ## Stops in the follower the follows the hub let go of (a window that
  ## left, reloaded, or followed a session again).
  for (session, follow) in hub.takeStoppedFollows():
    if not follower.isNil: follower.unfollowSession(session, follow)

proc stopFollower() =
  if not follower.isNil:
    follower.close()
    follower = nil
  hub.followerStopped()

proc startFollower() =
  let auth = if choice.apiKey.len > 0: apiKeyAuth(choice.apiKey)
             else: HarborAuth(kind: akNone)
  follower = newNodeHarborFollower(choice.baseUrl,
    proc(message: HostMessage) = deliver(hub.route(message)), auth = auth)

proc leave(window: int) =
  hub.unsubscribe(window)
  stopReplacedFollows()
  if not hub.needsFollower:
    stopFollower()

proc onAgentHarborSubscribe*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-subscribe` {}: the asking window follows the
  ## feed. It is told the server (or why there is none), then the feed's
  ## current state.
  let window = currentWindowKey()
  if follower.isNil:
    let config = if configSource.isNil: nil else: configSource()
    choice = chooseAgentHarborServer(config, environment)
  # Subscribed, and the follower running, BEFORE the window is told: a
  # window makes its source and asks for its listing as soon as it hears
  # the server, and that request must find both.
  var told: seq[HubDelivery]
  if choice.found:
    told = hub.subscribe(window)
    stopReplacedFollows()
    if follower.isNil:
      startFollower()
  sendToWindow(window, cstring(AgentHarborServerChannel), JsObject{
    found: choice.found,
    label: cstring(if choice.found: agentHarborServerLabel(choice.baseUrl, choice.origin)
                   else: ""),
    reason: cstring(choice.reason)})
  deliver(told)

proc onAgentHarborLoad*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-load` {loadId, pageSize}: the newest page for
  ## the asking window, answered to it alone under its own `loadId`.
  let window = currentWindowKey()
  if follower.isNil: return
  let id = hub.requestLoad(window, request[cstring"loadId"].to(int))
  if id < 0: return
  let pageSize = if request[cstring"pageSize"].isUndefined: 200
                 else: request[cstring"pageSize"].to(int)
  follower.load(id, pageSize)

proc onAgentHarborSessionFollow*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-session-follow` {sessionId, follow,
  ## alreadyRead}: the asking window follows one session's activity, under
  ## its own follow id; the session's messages go to it alone.
  let window = currentWindowKey()
  if follower.isNil: return
  let session = $request[cstring"sessionId"].to(cstring)
  let alreadyRead = if request[cstring"alreadyRead"].isUndefined: 0
                    else: request[cstring"alreadyRead"].to(int)
  let id = hub.requestFollow(window, session, request[cstring"follow"].to(int),
                             alreadyRead)
  stopReplacedFollows()
  if id < 0: return
  follower.followSession(session, id, alreadyRead)

proc onAgentHarborSessionUnfollow*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-session-unfollow` {sessionId, follow}: the
  ## asking window stops that follow.
  let window = currentWindowKey()
  if follower.isNil: return
  let session = $request[cstring"sessionId"].to(cstring)
  let id = hub.requestUnfollow(window, session, request[cstring"follow"].to(int))
  if id >= 0: follower.unfollowSession(session, id)

proc stringField(request: JsObject; name: cstring): string =
  if request[name].isUndefined or request[name].isNull: ""
  else: $request[name].to(cstring)

proc onAgentHarborInboxFollow*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-inbox-follow` {}: the follower follows the
  ## inbox stream, once for the app; every subscribed window receives its
  ## messages, so a step taken in one window is followed by the others.
  if follower.isNil or not hub.subscribed(currentWindowKey()): return
  follower.followInbox()

proc onAgentHarborInboxRead*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-inbox-read` {loadId, cursorName}: the inbox
  ## with the cursor, answered to the asking window alone under its own id.
  let window = currentWindowKey()
  if follower.isNil: return
  let id = hub.requestInboxRead(window, request[cstring"loadId"].to(int))
  if id < 0: return
  follower.readInbox(id, request.stringField(cstring"cursorName"))

proc onAgentHarborInboxPost*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-inbox-post` {postId, cursorName, direction,
  ## expectedVersion, landedOn}: one press, sent after every press asked for
  ## before it (from any window: one walk), answered to the pressing window
  ## alone under its own id.
  let window = currentWindowKey()
  if follower.isNil: return
  let id = hub.requestCursorPost(window, request[cstring"postId"].to(int))
  if id < 0: return
  let direction = if request.stringField(cstring"direction") == "prev": pdPrev
                  else: pdNext
  follower.postCursor(id, request.stringField(cstring"cursorName"),
    CursorPost(direction: direction,
               expectedVersion:
                 if request[cstring"expectedVersion"].isUndefined: -1'i64
                 else: request[cstring"expectedVersion"].to(float).int64,
               landedOn: request.stringField(cstring"landedOn")))

proc onAgentHarborAction*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-action` {text}: one operator action of the
  ## asking window, its request as `encodeActionRequest` writes it. The
  ## follower sends it with the server's key and the answer goes to that
  ## window alone, under the window's own id. A request the main process
  ## must not send (`decodeActionRequest` refuses any but POST or PUT under
  ## `/api/v1/`), or one that comes while no server is followed, is answered
  ## at once as refused.
  let window = currentWindowKey()
  var action: HostActionRequest
  try:
    action = decodeActionRequest($request[cstring"text"].to(cstring))
  except ValueError as refused:
    # Nothing names the window's id in a request that cannot be read, so it
    # cannot be answered; its action stays unanswered, as a lost IPC would.
    echo "agent-harbor-action: refused a request: ", refused.msg
    return
  if follower.isNil or not hub.subscribed(window):
    deliver(@[HubDelivery(window: window, text: encodeHostMessage(HostMessage(
      kind: hmActionAnswer, loadId: action.id,
      text: "the " & action.what & " was not sent: no Agent Harbor server " &
            "is followed for this window")))])
    return
  let id = hub.requestAction(window, action.id)
  if id < 0: return
  action.id = id
  follower.sendAction(action)

proc onAgentHarborUnsubscribe*(sender: JsObject; request: JsObject) {.async.} =
  ## `CODETRACER::agent-harbor-unsubscribe` {}: the asking window stops
  ## following; the follower stops with the last one.
  leave(currentWindowKey())

proc agentHarborWindowClosed*(window: int) =
  ## `window` closed: as if it had unsubscribed.
  leave(window)
