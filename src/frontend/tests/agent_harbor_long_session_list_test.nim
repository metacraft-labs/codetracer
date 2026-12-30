## agent_harbor_long_session_list_test.nim
##
## A DESKTOP WINDOW LISTS THE SESSIONS OF A SERVER THAT HOLDS MORE THAN ONE
## PAGE OF THEM.
##
## Agent Harbor servers from 0.6.18 on name the next page by a cursor path
## (`/api/v1/sessions?after=<opaque value>&perPage=200`), and only when there
## is a next page. A client that cannot read that path must not lose the
## sessions it was sent: this window's list was empty, with an error, on
## every such server that held more than 200 sessions.
##
## ## The claims
##
##   1. The window's strip is ready and lists the 200 sessions the server sent
##      first, and says that it shows the newest 200 of 230.
##   2. It asked for that page once, with the page size it reads.
##
## ## What is real, and the stand-ins
##
## REAL: both halves of the feed (`index/agent_harbor_follower.nim` with its
## follower, and `viewmodel/host/agent_harbor_window_feed.nim` with its
## source and the session strip), and HTTP over the loopback interface.
##
## THE SERVER is a fake in this process: a real one needs more than 200
## sessions, each of which starts an agent. Its answer has the shape measured
## with `ah` 0.6.28; the client library's own suite holds the shape against a
## real server.
##
## THE IPC is a loopback, as in `agent_harbor_window_feed_test.nim`.
##
## Lane: `main-process` (`nim js -d:nodejs -d:ctIndex -d:server`, under node).

import std/[algorithm, asyncjs, jsffi, sequtils, strutils, tables]

import isonim/core/owner
import nim_agents_isonim_viewmodels
import ../types
import ../viewmodel/host/[desktop_electron, agent_harbor_window_feed, main_process_wire]
import ../index/[window_routing, agent_harbor_follower]

const
  Held = 230   ## the sessions the server holds
  Page = 200   ## the most a server sends in one page

proc newJsArray(): JsObject {.importjs: "([])@".}
proc exitProcess(code: int) {.importjs: "process.exit(#)".}
proc sleepMs(ms: int): Future[void] {.importjs:
  "new Promise(function (resolve) { setTimeout(resolve, #); })".}
proc startFakeServer(held: int; asked: JsObject): Future[int] {.importjs: """
  ((held, asked) => new Promise(resolve => {
    const session = i => ({id: 'session-' + i, status: 'running',
      task: {prompt: 'Session ' + i},
      createdAt: '2026-12-01T08:00:00Z', updatedAt: '2026-12-01T08:00:00Z'});
    const server = require('http').createServer((req, res) => {
      const url = new URL(req.url, 'http://127.0.0.1');
      if (url.pathname !== '/api/v1/sessions') {
        res.writeHead(404, {'Content-Type': 'application/json'});
        return res.end('{"status":404,"detail":"API route not found"}');
      }
      asked.push(req.url);
      const size = Number(url.searchParams.get('perPage') || 50);
      const from = Number(url.searchParams.get('after') || 0);
      const items = [];
      for (let i = from; i < Math.min(held, from + size); i++) items.push(session(i));
      const next = from + size < held
        ? '/api/v1/sessions?after=' + (from + size) + '&perPage=' + size : null;
      res.writeHead(200, {'Content-Type': 'application/json'});
      res.end(JSON.stringify({items, total: held, nextPage: next}));
    });
    server.listen(0, '127.0.0.1', () => resolve(server.address().port));
  }))(#, #)""".}

var checks, failed = 0
proc ck(cond: bool; name: string) =
  inc checks
  if cond: echo "  [OK] ", name
  else:
    inc failed
    echo "  [FAILED] ", name

proc loopback(): RendererIpc =
  ## One window's IPC, joined to the main process's modules in this process.
  var listeners = initTable[string, seq[proc(payload: JsObject)]]()
  let w = registerAppWindow(1, 501, JsObject{},
    proc(channel: cstring; payload: JsObject) =
      for handler in listeners.getOrDefault($channel): handler(payload))
  result = RendererIpc(
    send: proc(channel: cstring; payload: JsObject) =
      runAsWindow(w, proc() =
        case $channel
        of AgentHarborSubscribeChannel:
          discard onAgentHarborSubscribe(nil, payload)
        of AgentHarborLoadChannel:
          discard onAgentHarborLoad(nil, payload)
        of AgentHarborUnsubscribeChannel:
          discard onAgentHarborUnsubscribe(nil, payload)
        else: discard),
    listen: proc(channel: cstring; handler: proc(payload: JsObject)) =
      listeners.mgetOrPut($channel, @[]).add handler)

proc run() {.async.} =
  let asked = newJsArray()
  let port = await startFakeServer(Held, asked)
  let config = Config()
  config.agentHarbor = AgentHarborConfig(
    baseUrl: cstring("http://127.0.0.1:" & $port), apiKey: cstring"")
  setAgentHarborConfigSource(proc(): Config = config)

  echo "[Suite] a server with more than one page of sessions"
  let feed = newAgentHarborWindowFeed(loopback())
  var vm: SessionTabStripVM = nil
  feed.start(proc(source: AgentHarborDataSource) =
    createRoot proc(disposeRoot: proc()) =
      vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load())
  var waited = 0
  while (vm.isNil or vm.state.val == asLoading) and waited < 10_000:
    await sleepMs(20)
    waited += 20
  ck not vm.isNil, "the window's list has a source"
  if vm.isNil: return
  ck vm.state.val == asReady, "the list is ready (its error: \"" & vm.error.val & "\")"
  ck sorted(vm.listedSessions.mapIt(it.id)) ==
       sorted(toSeq(0 ..< Page).mapIt("session-" & $it)),
     "it lists the " & $Page & " sessions the server sent (" &
     $vm.listedSessions.len & " listed)"
  ck vm.partialListingNote == "showing newest " & $Page & " of " & $Held,
     "and says that the server holds more (\"" & vm.partialListingNote & "\")"
  let requests = asked.to(seq[cstring])
  ck requests.len == 1 and ("perPage=" & $Page) in $requests[0],
     "one page was asked for, with the size the window reads"
  feed.close()

proc main() {.async.} =
  try:
    await run()
  except:
    inc failed
    echo "  [FAILED] the suite raised: ", getCurrentExceptionMsg()
  echo checks, " checks, ", failed, " failed"
  exitProcess(if failed == 0 and checks > 0: 0 else: 1)

discard main()
