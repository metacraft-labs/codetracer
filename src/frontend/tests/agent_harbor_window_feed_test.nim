## agent_harbor_window_feed_test.nim
##
## A DESKTOP WINDOW'S SESSION LIST IS FED BY THE MAIN PROCESS, END TO END
## (manager decision D92).
##
## `viewmodel/host/agent_harbor_window_feed.nim` is the window's half: it
## subscribes over IPC, makes a `HostFedDataSource` when the main process
## names the server, asks for listings through it, and delivers every
## message the main process forwards. Here both halves run in one node
## process, joined by a loopback in place of Electron's IPC, against a
## private, real `ah server`, with the session strip a window shows over the
## feed's source.
##
## ## The claims
##
##   1. A window's strip lists the server's sessions, and a session created
##      on the server joins the list from its lifecycle frame.
##   2. The feed says which server it follows; with none, it says why and
##      makes no source.
##   3. A server that refuses CodeTracer's key leaves the strip in error,
##      and the feed's words for it are that Agent Harbor must be configured
##      for this client (operator direction 2026-11-27), never an empty list.
##   4. Closing the feed unsubscribes: the main process's follower stops with
##      the last window.
##   5. An opened session's tab follows the session's activity through the
##      main process, for that window: its timeline (kept by the module the
##      native hosts use, `headless_app/agent_harbor_timelines`) loads the
##      session's events; a second window that opens the same session gets
##      them too; closing the tab stops that window's follow.
##   6. The window's Inbox (CTF-M7) reads through the main process: its
##      `InboxVM` over the feed's source asks for the read and the inbox
##      stream over IPC and gets the server's answers: ready with the
##      server's inbox, or in error with the server's words, never left
##      loading. The `ah` this suite starts walks no cursor yet, so a cursor
##      walk through the same source is held by nim-agents-isonim-viewmodels'
##      `test_node_follower_inbox` against a server that walks one.
##   7. The operator's actions go through the main process (CTF-M13): the
##      window builds each request with no key, the main process sends it
##      with the server's key, and the answer comes back to that window; a
##      refusal is a failure with the server's reason, a 404 is missing.
##
## ## What is real, and the stand-in
##
## REAL: both halves (`index/agent_harbor_follower.nim` with its follower,
## and the feed with its source and the strip), and a private `ah server
## start` from nim-agent-harbor's Node harness.
##
## THE IPC is a loopback: what the window sends is handled by the main
## process's handlers as if it came from a registered window, and what the
## main process sends to that window is handed to the window's listeners.
## Electron's own IPC is not under test (`window_routing`'s delivery is
## `desktop_window_routing_test.nim`'s).
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, under node).
## Needs `ah` (or `AH_SERVER_BIN`) and `git` on PATH; fails without a server.

import std/[asyncjs, jsffi, json, sequtils, strutils, tables]

import isonim/core/owner
import nim_agent_harbor
import nim_agent_harbor/testing/real_server_node
import nim_agents_isonim_viewmodels
import ../types
import ../viewmodel/host/[desktop_electron, agent_harbor_window_feed, main_process_wire]
import ../index/[window_routing, agent_harbor_follower]
import ../headless_app/agent_harbor_timelines
import nim_agents_isonim_viewmodels/agent_harbor/host_fed_source
import nim_agents/agent_harbor/operator_actions

proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc JSON_stringify(value: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "new Promise(function (resolve) { setTimeout(resolve, #); })".}
proc makeTempDir(): cstring {.importjs:
  "require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'ct-ahw-'))@".}
proc removeTree(path: cstring) {.importjs:
  "require('fs').rmSync(#, {recursive: true, force: true})".}
proc execGit(args: seq[cstring]; cwd: cstring) {.importjs:
  "require('child_process').execFileSync('git', #, {cwd: #, stdio: 'ignore'})".}
proc postJson(url, auth, body: cstring): Future[cstring] {.importjs: """
  ((url, auth, body) => fetch(url, {method: 'POST', body,
      headers: {'Content-Type': 'application/json', Authorization: auth}})
    .then(r => r.text()))(#, #, #)""".}

const ApiKey = "codetracer-window-feed-test-key"

var checks, failed = 0
proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failed
    echo "  [FAILED] ", name

var current: Config
proc useConfig(baseUrl, apiKey: string) =
  current = Config()
  if baseUrl.len > 0:
    current.agentHarbor = AgentHarborConfig(baseUrl: cstring baseUrl,
      apiKey: cstring apiKey)
  setAgentHarborConfigSource(proc(): Config = current)

proc lookup(pairs: openArray[(string, string)]): EnvLookup =
  let table = @pairs
  result = proc(name: string): string =
    for (k, v) in table:
      if k == name: return v
    ""

var sentByWindows: seq[string]
  ## Every payload a window sent, as text: no window may hold the key.

proc loopback(windowId: int): RendererIpc =
  ## One window's IPC, joined to the main process's modules in this process.
  var listeners = initTable[string, seq[proc(payload: JsObject)]]()
  let w = registerAppWindow(windowId, 500 + windowId, JsObject{},
    proc(channel: cstring; payload: JsObject) =
      for handler in listeners.getOrDefault($channel): handler(payload))
  result = RendererIpc(
    send: proc(channel: cstring; payload: JsObject) =
      sentByWindows.add $JSON_stringify(payload)
      runAsWindow(w, proc() =
        case $channel
        of AgentHarborSubscribeChannel:
          discard onAgentHarborSubscribe(nil, payload)
        of AgentHarborLoadChannel:
          discard onAgentHarborLoad(nil, payload)
        of AgentHarborFollowChannel:
          discard onAgentHarborSessionFollow(nil, payload)
        of AgentHarborUnfollowChannel:
          discard onAgentHarborSessionUnfollow(nil, payload)
        of AgentHarborActionChannel:
          discard onAgentHarborAction(nil, payload)
        of AgentHarborUnsubscribeChannel:
          discard onAgentHarborUnsubscribe(nil, payload)
        of AgentHarborInboxFollowChannel:
          discard onAgentHarborInboxFollow(nil, payload)
        of AgentHarborInboxReadChannel:
          discard onAgentHarborInboxRead(nil, payload)
        of AgentHarborInboxPostChannel:
          discard onAgentHarborInboxPost(nil, payload)
        else: discard),
    listen: proc(channel: cstring; handler: proc(payload: JsObject)) =
      listeners.mgetOrPut($channel, @[]).add handler)

proc waitFor(pred: proc(): bool; ms = 30_000): Future[bool] {.async.} =
  var waited = 0
  while not pred() and waited < ms:
    await sleepMs(50)
    waited += 50
  return pred()

proc createSession(server: NodeServer; repo: string): Future[string] {.async.} =
  let body = $taskToJson(probeTask(repo, "created while the window is open"))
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
  let repo = scratch & "/repo"
  execGit(@[cstring"init", cstring"-q", cstring"-b", cstring"main", cstring repo], cstring scratch)
  execGit(@[cstring"-c", cstring"user.name=t", cstring"-c", cstring"user.email=t@example.invalid",
            cstring"commit", cstring"-q", cstring"--allow-empty", cstring"-m", cstring"i"], cstring repo)
  let before = await server.createSession(repo)

  echo "[Suite] a window's session list, fed by the main process"
  useConfig(server.baseUrl, ApiKey)
  let feed = newAgentHarborWindowFeed(loopback(1))
  var vm: SessionTabStripVM = nil
  var endRoot: proc() = nil
  feed.start(proc(source: AgentHarborDataSource) =
    createRoot proc(disposeRoot: proc()) =
      endRoot = disposeRoot
      vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load())
  ck feed.found and feed.label == server.baseUrl & " (configuration)",
     "the feed says which server it follows"
  ck await waitFor(proc(): bool = not vm.isNil and vm.state.val == asReady),
     "the strip loads"
  ck vm.listedSessions.mapIt(it.id) == @[before],
     "and lists the server's session"
  let later = await server.createSession(repo)
  ck await waitFor(proc(): bool = vm.listedSessions.anyIt(it.id == later)),
     "a session created on the server joins the list from its frame"

  echo "[Suite] an opened session's activity, followed by the main process"
  # A second window, open on the same server.
  let second = newAgentHarborWindowFeed(loopback(4))
  var vm2: SessionTabStripVM = nil
  var endRoot2: proc() = nil
  second.start(proc(source: AgentHarborDataSource) =
    createRoot proc(disposeRoot: proc()) =
      endRoot2 = disposeRoot
      vm2 = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm2.load())
  ck await waitFor(proc(): bool = not vm2.isNil and vm2.state.val == asReady),
     "a second window's strip loads"
  let first = feed
  let timelines = newOpenedTimelines(feed.source,
    proc(id: string) = first.unfollowSession(id))
  let timelines2 = newOpenedTimelines(second.source,
    proc(id: string) = second.unfollowSession(id))
  ck vm.openSession(before) and timelines.sync(vm),
     "the first window opens the session's tab"
  ck await waitFor(proc(): bool =
       let t = timelines.timelineOf(before)
       not t.isNil and t.state.val == asReady and t.lines.len > 0),
     "its timeline loads the session's events, through the main process"
  ck vm2.openSession(before) and timelines2.sync(vm2),
     "the second window opens the same session"
  ck await waitFor(proc(): bool =
       let t = timelines2.timelineOf(before)
       not t.isNil and t.state.val == asReady and
         t.lines.len == timelines.timelineOf(before).lines.len),
     "and its timeline draws the same lines"
  ck vm.close(before) and timelines.sync(vm), "the first window closes the tab"
  ck not HostFedDataSource(feed.source).following(before),
     "and stops following the session"
  ck HostFedDataSource(second.source).following(before),
     "while the second window still follows it"
  timelines2.clear()
  vm2.dispose()
  endRoot2()
  second.close()


  echo "[Suite] the window's Inbox, through the main process"
  var inbox: InboxVM = nil
  var endInbox: proc() = nil
  createRoot proc(disposeRoot: proc()) =
    endInbox = disposeRoot
    inbox = newInboxVM(feed.source)
    inbox.load()
  ck await waitFor(proc(): bool = inbox.state.val != asLoading),
     "the Inbox's read is answered through the main process"
  echo "    the Inbox: ", inbox.state.val, " ", inbox.error.val
  ck (inbox.state.val == asReady and inbox.error.val.len == 0) or
     (inbox.state.val == asError and inbox.error.val.len > 0),
     "as the server's inbox, or its words for why not"
  inbox.dispose()
  endInbox()

  echo "[Suite] the operator's actions, sent by the main process (CTF-M13)"
  # The session `before` has ended (its probe agent fails at once), so the
  # server accepts the viewing heartbeat and refuses an answer to a question
  # it is not held on; an unknown session is a 404.
  var answers: seq[DataResult[ActionReceipt]]
  proc submit(action: OperatorAction) =
    feed.source.submitAction(action, proc(answer: DataResult[ActionReceipt]) =
      answers.add answer)
  submit(markViewing(before))
  ck await waitFor(proc(): bool = answers.len == 1),
     "the viewing heartbeat is answered through the main process"
  ck answers.len == 1 and answers[0].ok and
       answers[0].value.action.kind == oaMarkViewing,
     "and accepted"
  submit(answerQuestion(before, before & ":native-question:1", text = "yes"))
  ck await waitFor(proc(): bool = answers.len == 2),
     "an answer to a question the session is not held on is answered"
  ck answers.len == 2 and not answers[1].ok and
       "question_not_held" in answers[1].error,
     "as a failure carrying the server's reason, never as accepted"
  submit(stopSession("no-such-session"))
  ck await waitFor(proc(): bool = answers.len == 3),
     "a stop of a session the server does not have is answered"
  ck answers.len == 3 and not answers[2].ok and answers[2].missing,
     "as missing"
  ck sentByWindows.len > 0 and not sentByWindows.anyIt(ApiKey in it),
     "no window sent the key: the main process adds it"

  vm.dispose()
  endRoot()
  feed.close()
  ck not agentHarborFollowing(), "closing the feed stops the main process's follower"

  echo "[Suite] a refused key"
  useConfig(server.baseUrl, "not-the-key")
  let refused = newAgentHarborWindowFeed(loopback(2))
  var rvm: SessionTabStripVM = nil
  var endRefusedRoot: proc() = nil
  refused.start(proc(source: AgentHarborDataSource) =
    createRoot proc(disposeRoot: proc()) =
      endRefusedRoot = disposeRoot
      rvm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      rvm.load())
  ck await waitFor(proc(): bool = not rvm.isNil and rvm.state.val == asError),
     "the strip is in error, not an empty list"
  ck refused.errorWords(rvm.error.val) ==
       "Agent Harbor must be configured for this client",
     "and the words for it say Agent Harbor must be configured for this client"
  rvm.dispose()
  endRefusedRoot()
  refused.close()

  echo "[Suite] no server"
  useConfig("", "")
  setAgentHarborEnv(lookup({"AH_HOME": scratch & "/nowhere"}))
  let none = newAgentHarborWindowFeed(loopback(3))
  var made = false
  none.start(proc(source: AgentHarborDataSource) = made = true)
  ck not none.found and none.reason.len > 0, "the feed says there is none, and why"
  ck not made, "and makes no source"
  none.close()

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
