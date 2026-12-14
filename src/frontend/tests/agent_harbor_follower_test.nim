## agent_harbor_follower_test.nim
##
## THE DESKTOP APP FOLLOWS AGENT HARBOR ONCE, IN THE MAIN PROCESS, AND EACH
## WINDOW RECEIVES WHAT IT ASKED FOR (manager decision D92).
##
## `index/agent_harbor_follower.nim` is the main process's glue: it chooses
## the server, runs one follower for every window, and routes what the
## follower reads through `viewmodel/host/agent_harbor_hub.nim` to the windows
## that subscribed, over the `CODETRACER::agent-harbor-*` channels.
##
## ## The claims
##
##   1. The server is the configuration's (`agentHarbor.baseUrl`, with
##      `agentHarbor.apiKey`; `index/config` has already applied
##      `CODETRACER_AGENT_HARBOR_URL` and `_API_KEY` over it), else the local
##      daemon from its PID file, called with no key (operator direction
##      2026-11-27: only what CodeTracer's own surfaces set), else none, with
##      the reason.
##   2. A window that subscribes is told the server, then the feed's state;
##      its listing comes back to it alone, under its own load id.
##   3. A second window subscribing is told the feed's current state at once,
##      and a session created on the server reaches both windows as its
##      lifecycle frame, over one connection.
##   4. A closed window receives nothing more; when the last window leaves the
##      follower stops.
##   5. A refused key is the listing's error, never an empty fleet.
##   6. With no server, a window is told so with the reason, and no follower
##      starts.
##   7. The inbox (CTF-M7) rides the same follower: the inbox stream's state
##      reaches every window (a server without the stream is said to each,
##      once), and an inbox read or a cursor press is answered to the window
##      that asked alone, under its own id. The step a window sees from
##      another window's press is held by nim-agents-isonim-viewmodels'
##      `test_node_follower_inbox` against a server that walks a cursor;
##      the `ah` this suite starts serves no inbox routes yet, so here the
##      answers are its refusals, which are still routed.
##
## ## What is real, and the stand-ins
##
## REAL: the follower (nim-agents-isonim-viewmodels' `node_follower`) and a
## private `ah server start` from nim-agent-harbor's Node harness
## (`testing/real_server_node`: its own state directory, loopback, its own
## key), and the hub.
##
## THE WINDOWS are `window_routing`'s, registered with recorders for their
## `send`: delivering to a window is `window_routing`'s, held by
## `desktop_window_routing_test.nim`. The configuration is handed over as
## `index/config.loadConfig` leaves it (`setAgentHarborConfigSource`).
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, run under
## node). Needs `ah` on PATH (or `AH_SERVER_BIN`) and `git`; without a server
## binary the suite fails, never skips.

import std/[asyncjs, jsffi, json, sequtils, strutils]

import nim_agent_harbor/testing/real_server_node
import nim_agent_harbor
import nim_agents_isonim_viewmodels/agent_harbor/host_messages
import ../types
import ../viewmodel/host/main_process_wire
import ../index/[electron_vars, window_routing]
import ../index/agent_harbor_follower

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "new Promise(function (resolve) { setTimeout(resolve, #); })".}
proc makeTempDir(): cstring {.importjs:
  "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-ahf-'))@".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc writeText(path, text: cstring) {.importjs: "require('fs').writeFileSync(#, #)".}
proc execGit(args: seq[cstring]; cwd: cstring) {.importjs:
  "require('child_process').execFileSync('git', #, {cwd: #, stdio: 'ignore'})".}
proc postJson(url, auth, body: cstring): Future[cstring] {.importjs: """
  ((url, auth, body) => fetch(url, {method: 'POST', body,
      headers: {'Content-Type': 'application/json', Authorization: auth}})
    .then(r => r.text()))(#, #, #)""".}

const ApiKey = "codetracer-follower-test-key"

var checks, failed = 0
proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failed
    echo "  [FAILED] ", name

type Received = ref object
  server: seq[JsObject]        ## on AgentHarborServerChannel
  messages: seq[HostMessage]   ## on AgentHarborMessageChannel, decoded

proc recorder(into: Received): WindowSend =
  result = proc(channel: cstring; payload: JsObject) =
    if channel == cstring(AgentHarborServerChannel):
      into.server.add payload
    elif channel == cstring(AgentHarborMessageChannel):
      into.messages.add decodeHostMessage($payload[cstring"text"].to(cstring))

proc openWindow(id: int; into: Received): AppWindow =
  registerAppWindow(id, 100 + id, JsObject{}, recorder(into))

proc asWindow(w: AppWindow; call: proc(): Future[void]): Future[void] =
  ## Runs `call` as serving `w`, as an IPC request from `w` is run.
  var started: Future[void]
  runAsWindow(w, proc() = started = call())
  started

proc waitFor(pred: proc(): bool; ms = 30_000): Future[bool] {.async.} =
  var waited = 0
  while not pred() and waited < ms:
    await sleepMs(50)
    waited += 50
  return pred()

proc lookup(pairs: openArray[(string, string)]): EnvLookup =
  var table: seq[(string, string)] = @pairs
  result = proc(name: string): string =
    for (k, v) in table:
      if k == name: return v
    ""

proc configWith(baseUrl, apiKey: string): Config =
  result = Config()
  if baseUrl.len > 0 or apiKey.len > 0:
    result.agentHarbor = AgentHarborConfig(baseUrl: cstring baseUrl,
      apiKey: cstring apiKey)

var current: Config
proc useConfig(config: Config) =
  current = config
  setAgentHarborConfigSource(proc(): Config = current)

proc createSession(server: NodeServer; repo: string): Future[string] {.async.} =
  let body = $taskToJson(probeTask(repo, "created while the windows follow"))
  let answer = taskResponseFromJson(parseJson($(await postJson(
    cstring(server.baseUrl & "/api/v1/tasks"), cstring("ApiKey " & ApiKey),
    cstring body))))
  return answer.sessionIds[0]

proc run() {.async.} =
  let binary = serverBinaryNode()
  ck binary.len > 0, "a server binary is installed (`ah` on PATH or AH_SERVER_BIN)"
  if binary.len == 0: return
  let scratch = $makeTempDir()
  defer: removeTree(cstring scratch)
  let server = await startServerNode(binary, apiKey = ApiKey)

  echo "[Suite] which server the app follows"
  let fromConfig = chooseAgentHarborServer(configWith(server.baseUrl, ApiKey),
                                           lookup({"AH_HOME": scratch}))
  ck fromConfig.found and fromConfig.baseUrl == server.baseUrl and
     fromConfig.apiKey == ApiKey,
     "the configuration's server, with its key"
  writeText(cstring(scratch & "/server.pid"), cstring($(%*{"pid": 1,
    "rest": {"host": "127.0.0.1", "port": parseInt(server.baseUrl.split(':')[^1])}})))
  let local = chooseAgentHarborServer(configWith("", ""), lookup({"AH_HOME": scratch}))
  ck local.found and local.baseUrl == server.baseUrl and local.apiKey == "",
     "else the local daemon from its PID file, with no key"
  let none = chooseAgentHarborServer(configWith("", ""),
                                     lookup({"AH_HOME": scratch & "/nowhere"}))
  ck not none.found and none.reason.len > 0, "else none, with the reason"

  echo "[Suite] two windows, one follower"
  useConfig configWith(server.baseUrl, ApiKey)
  let a = Received()
  let b = Received()
  let wa = openWindow(1, a)
  let wb = openWindow(2, b)
  await asWindow(wa, proc(): Future[void] =
    onAgentHarborSubscribe(nil, JsObject{}))
  ck a.server.len == 1 and a.server[0][cstring"found"].to(bool) and
     $a.server[0][cstring"label"].to(cstring) == server.baseUrl & " (configuration)",
     "a window that subscribes is told the server"
  ck agentHarborFollowing(), "the follower started"
  ck await waitFor(proc(): bool =
       for m in a.messages:
         if m.kind == hmConnected: return true
       false),
     "and the window is told the feed is up"
  await asWindow(wa, proc(): Future[void] =
    onAgentHarborLoad(nil, JsObject{loadId: 1, pageSize: 200}))
  ck await waitFor(proc(): bool =
       for m in a.messages:
         if m.kind == hmFleet: return true
       false),
     "its listing comes back"
  var listing: HostMessage
  for m in a.messages:
    if m.kind == hmFleet: listing = m
  ck listing.ok and listing.loadId == 1 and
     parseJson(listing.text)["total"].getInt == 0,
     "to it, under its own load id, the server's (empty) fleet"
  await asWindow(wb, proc(): Future[void] =
    onAgentHarborSubscribe(nil, JsObject{}))
  ck b.messages.len >= 1 and b.messages[0].kind == hmConnected,
     "a second window is told the feed's state at once"
  ck not b.messages.anyIt(it.kind == hmFleet),
     "and receives no listing it did not ask for"
  let repo = scratch & "/repo"
  execGit(@[cstring"init", cstring"-q", cstring"-b", cstring"main", cstring repo], cstring scratch)
  execGit(@[cstring"-c", cstring"user.name=t", cstring"-c", cstring"user.email=t@example.invalid",
            cstring"commit", cstring"-q", cstring"--allow-empty", cstring"-m", cstring"i"], cstring repo)
  let id = await server.createSession(repo)
  proc framed(r: Received): bool =
    for m in r.messages:
      if m.kind == hmFrame and id in m.data: return true
    false
  ck await waitFor(proc(): bool = framed(a) and framed(b)),
     "a session created on the server reaches both windows as its frame"
  ck agentHarborConnections() == 1, "over one connection"

  echo "[Suite] the inbox, over the same follower"
  await asWindow(wa, proc(): Future[void] =
    onAgentHarborInboxFollow(nil, JsObject{}))
  await asWindow(wb, proc(): Future[void] =
    onAgentHarborInboxFollow(nil, JsObject{}))
  proc inboxState(r: Received): seq[HostMessage] =
    r.messages.filterIt(it.stream == hsInbox and
      it.kind in {hmConnected, hmStreamGone})
  ck await waitFor(proc(): bool = inboxState(a).len > 0 and inboxState(b).len > 0),
     "the inbox stream's state reaches both windows"
  ck inboxState(a).filterIt(it.kind == hmStreamGone).len <= 1 and
     inboxState(b).filterIt(it.kind == hmStreamGone).len <= 1,
     "a server without the stream is said to each window once"
  await asWindow(wb, proc(): Future[void] =
    onAgentHarborInboxRead(nil, JsObject{loadId: 1, cursorName: cstring"default"}))
  ck await waitFor(proc(): bool = b.messages.anyIt(it.kind == hmInboxRead)),
     "an inbox read is answered"
  var read: HostMessage
  for m in b.messages:
    if m.kind == hmInboxRead: read = m
  ck read.loadId == 1 and not a.messages.anyIt(it.kind == hmInboxRead),
     "to the window that asked alone, under its own id"
  await asWindow(wa, proc(): Future[void] =
    onAgentHarborInboxPost(nil, JsObject{postId: 4, cursorName: cstring"default",
      direction: cstring"next", expectedVersion: 0, landedOn: cstring"item-a"}))
  ck await waitFor(proc(): bool = a.messages.anyIt(it.kind == hmCursorAnswer)),
     "a press is answered"
  var answer: HostMessage
  for m in a.messages:
    if m.kind == hmCursorAnswer: answer = m
  ck answer.loadId == 4 and not b.messages.anyIt(it.kind == hmCursorAnswer),
     "to the window that pressed alone, under its own id"
  ck agentHarborConnections() == 1,
     "and the session feed is still the one connection"

  echo "[Suite] windows that leave"
  agentHarborWindowClosed(1)
  discard closeAppWindow(wa)
  let before = a.messages.len
  discard await server.createSession(repo)
  ck await waitFor(proc(): bool = b.messages.len > 0 and
       b.messages.filterIt(it.kind == hmFrame).len >= 2),
     "the open window still follows"
  await sleepMs(500)
  ck a.messages.len == before, "the closed window receives nothing more"
  await asWindow(wb, proc(): Future[void] =
    onAgentHarborUnsubscribe(nil, JsObject{}))
  ck not agentHarborFollowing(), "when the last window leaves the follower stops"
  discard closeAppWindow(wb)

  echo "[Suite] a refused key"
  useConfig configWith(server.baseUrl, "not-the-key")
  let c = Received()
  let wc = openWindow(3, c)
  await asWindow(wc, proc(): Future[void] =
    onAgentHarborSubscribe(nil, JsObject{}))
  await asWindow(wc, proc(): Future[void] =
    onAgentHarborLoad(nil, JsObject{loadId: 1, pageSize: 200}))
  ck await waitFor(proc(): bool = c.messages.anyIt(it.kind == hmFleet)),
     "the listing is answered"
  var refused: HostMessage
  for m in c.messages:
    if m.kind == hmFleet: refused = m
  ck not refused.ok and "401" in refused.text,
     "as the server's refusal, never an empty fleet"
  await asWindow(wc, proc(): Future[void] =
    onAgentHarborUnsubscribe(nil, JsObject{}))
  discard closeAppWindow(wc)

  echo "[Suite] no server"
  useConfig configWith("", "")
  setAgentHarborEnv(lookup({"AH_HOME": scratch & "/nowhere"}))
  let d = Received()
  let wd = openWindow(4, d)
  await asWindow(wd, proc(): Future[void] =
    onAgentHarborSubscribe(nil, JsObject{}))
  ck d.server.len == 1 and not d.server[0][cstring"found"].to(bool) and
     ($d.server[0][cstring"reason"].to(cstring)).len > 0,
     "a window is told there is none, with the reason"
  ck not agentHarborFollowing(), "and no follower starts"
  discard closeAppWindow(wd)

  await stopNode(server)

proc main() {.async.} =
  try:
    await run()
  except:
    inc failed
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  echo checks, " checks, ", failed, " failed"
  exitProcess(if failed == 0 and checks > 0: 0 else: 1)

discard main()
