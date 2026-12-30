## The Agent Harbor calls a window's page asks the main process for
## (`index/agent_harbor_calls`), against a real HTTP server on this machine.
## Run under node.

import std/[asyncjs, json, jsffi, strutils]
import ../index/agent_harbor_calls
import ../types

const Page = "file:///opt/ct/index.html"
var checks, failures = 0
proc check(ok: bool; what: string) =
  if not ok: inc failures
  inc checks
  echo (if ok: "  [OK] " else: "  [FAILED] "), what

proc startServer(seen: JsObject): Future[int] {.importjs: """((seen) => new Promise((ready) => {
    const http = require('http');
    globalThis.srv = http.createServer((q, r) => {
      let body = ''; q.on('data', (d) => body += d); q.on('end', () => {
        seen.push([q.method, q.url, body, q.headers['x-api-key'] || '', q.headers.authorization || ''].join(' '));
        if (q.url.includes('/moved/')) { r.statusCode = 302; r.setHeader('location', '/api/v1/tasks/other/milestones'); r.end(); }
        else if (q.url.includes('/slow/')) { /* never answers */ }
        else if (q.url.includes('/large/')) { r.write('x'.repeat(5000)); r.end('x'.repeat(5000)); }
        else if (q.url.includes('/gone/')) { r.statusCode = 404; r.end('no such task'); }
        else { r.setHeader('content-type', 'application/json'); r.end(JSON.stringify({ made: q.method + ' ' + q.url })); } }); });
    srv.listen(0, '127.0.0.1', () => ready(srv.address().port)); }))(#)""".}
proc stopServer() {.importjs: "(srv.closeAllConnections(), srv.close())@".}
proc newSeen(): JsObject {.importjs: "([])@".}
proc count(a: JsObject): int {.importjs: "#.length".}
proc last(a: JsObject): cstring {.importjs: "#.at(-1)".}
proc ask(verb, path, body, url: cstring; frame: bool; ms, limit: int; call: proc(event, request: JsObject; ms, limit: int)): Future[cstring] {.importjs: """
  ((verb, path, body, url, inFrame, ms, limit, call) => new Promise((done) => {
    const main = { processId: 1, routingId: 1, url: url };
    const event = { sender: { mainFrame: main }, senderFrame: inFrame ? { processId: 1, routingId: 2, url: url } : main,
                    set returnValue(v) { done(v); } };
    call(event, { method: verb, path: path, body: body }, ms, limit); }))(#, #, #, #, #, #, #, #)""".}

proc main() {.async.} =
  let seen = newSeen()
  let port = await startServer(seen)
  proc setKeyVariable() {.importjs: "(process.env.CODETRACER_AGENT_HARBOR_API_KEY = 'secret-key')@".}
  proc keyVariable(): cstring {.importjs: "(process.env.CODETRACER_AGENT_HARBOR_API_KEY || '')@".}
  setKeyVariable()
  let config = Config(agentHarbor: AgentHarborConfig(
    baseUrl: cstring("http://127.0.0.1:" & $port & "/"), apiKey: cstring"secret-key"))
  keepHarborKey(config)
  check config.agentHarbor.apiKey.len == 0, "the key is gone from what the windows are sent"
  check keyVariable().len == 0, "and from what this process hands on"
  check configuredHarborKey(config) == "secret-key", "and the main process still has it"
  check ($config.agentHarbor.baseUrl).len > 0, "the page can still tell that a server is configured"

  proc call(event, request: JsObject; ms, limit: int) = answerHarborCall(event, request, Page, ms, limit)
  proc send(verb, path: string; body = ""; url = Page; frame = false; ms = 2000; limit = 1_000_000): Future[JsonNode] {.async.} =
    let raw = await ask(cstring verb, cstring path, cstring body, cstring url, frame, ms, limit, call)
    check "secret-key" notin $raw, "no key in the answer to " & verb & " " & path[0 ..< min(path.len, 50)]
    return parseJson($raw)

  for (verb, path, body) in [("POST", "/api/v1/tasks", """{"prompt":"fix é"}"""),
      ("GET", "/api/v1/sessions/s-1/info", ""), ("GET", "/api/v1/sessions/s-1/events/history", ""),
      ("GET", "/api/v1/sessions/s-1/events/history?limit=50", ""),
      ("GET", "/api/v1/tasks/t_1.2/milestones", ""), ("DELETE", "/api/v1/tasks/t_1.2", "")]:
    let answer = await send(verb, path, body)
    check answer["status"].getInt == 200 and answer["body"].getStr.contains(verb & " " & path), "made: " & verb & " " & path
    check $seen.last == [verb, path, body, "secret-key", "ApiKey secret-key"].join(" "), "with its body and the key"

  let before = seen.count
  for (verb, path) in [("GET", "/api/v1/tasks"), ("GET", "/api/v1/sessions"), ("POST", "/api/v1/sessions"),
      ("DELETE", "/api/v1/sessions/s-1"), ("PUT", "/api/v1/tasks/t"), ("get", "/api/v1/tasks/t/milestones"),
      ("GET", "/api/v1/sessions/../tasks/t/milestones"), ("GET", "/api/v1/sessions/../info"), ("GET", "/api/v1/sessions/..%2f/info"),
      ("GET", "/api/v1/sessions/%2e%2e/info"), ("GET", "/api/v1/sessions//info"), ("GET", "/api/v1/sessions/s-1/info/"),
      ("GET", "/api/v1/sessions/s-1/info?limit=5"), ("GET", "/api/v1/sessions/s-1/events/history?limit=5&x=1"),
      ("GET", "/api/v1/sessions/s-1/events/history?limit="), ("GET", "/api/v1/sessions/s-1/events/history?before=5"),
      ("GET", "/api/v1/sessions/s-1/info#x"), ("GET", "/api/v1/sessions/s 1/info"), ("GET", "/api/v1/sessions/s-1\r\nX: 1/info"),
      ("GET", "http://127.0.0.1:" & $port & "/api/v1/sessions/s-1/info"), ("GET", "//example.com/api/v1/sessions/s-1/info"),
      ("GET", "@example.com/api/v1/sessions/s-1/info"), ("DELETE", "/api/v1/tasks/"), ("GET", "")]:
    check (await send(verb, path))["status"].getInt == 0, "refused: " & verb & " " & path.escape
  check (await send("GET", "/api/v1/sessions/s-1/info", url = "file:///tmp/other.html"))["status"].getInt == 0, "refused: another page"
  check (await send("GET", "/api/v1/sessions/s-1/info", frame = true))["status"].getInt == 0, "refused: a frame of the page"
  check seen.count == before, "and the server saw none of them"
  proc callOnDrive(event, request: JsObject; ms, limit: int) = answerHarborCall(event, request, "file:///c:/ct/index.html", ms, limit)
  check "\"status\":200" in $(await ask("GET", "/api/v1/sessions/s-1/info", "", "file:///C:/ct/index.html", false, 2000, 100000, callOnDrive)),
    "a drive letter in the other case is the same page"
  check "\"status\":0" in $(await ask("GET", "/api/v1/sessions/s-1/info", "", "file:///D:/ct/index.html", false, 2000, 100000, callOnDrive)),
    "another drive is not"

  let moved = await send("GET", "/api/v1/tasks/moved/milestones")
  check moved["status"].getInt == 0 and "redirect" in moved["body"].getStr and "/moved/" in $seen.last, "a redirect is not followed"
  let gone = await send("GET", "/api/v1/tasks/gone/milestones")
  check gone["status"].getInt == 404 and gone["body"].getStr == "no such task", "the server's own refusal comes through"
  check "within" in (await send("GET", "/api/v1/tasks/slow/milestones", ms = 200))["body"].getStr, "a server that does not answer is given up"
  let asked = seen.count
  check "a moment ago" in (await send("GET", "/api/v1/sessions/s-1/info"))["body"].getStr and seen.count == asked,
    "and not followed again for a while, so that the window can be used"
  check (await send("DELETE", "/api/v1/tasks/t-1"))["status"].getInt == 200, "stopping is tried all the same"
  check (await send("GET", "/api/v1/sessions/s-1/info"))["status"].getInt == 200, "and an answer ends the pause"
  check "too large" in (await send("GET", "/api/v1/tasks/large/milestones", limit = 6000))["body"].getStr, "an answer that is too large is given up"
  stopServer()
  keepHarborKey(Config())
  check "no server" in (await send("GET", "/api/v1/sessions/s-1/info"))["body"].getStr, "a configuration without the block forgets the server"
  keepHarborKey(Config(agentHarbor: AgentHarborConfig(baseUrl: cstring"", apiKey: cstring"")))
  check "no server" in (await send("GET", "/api/v1/sessions/s-1/info"))["body"].getStr, "with no server configured it says so"
  echo "CHECKS: ", checks
  proc exitWith(code: int) {.importjs: "process.exit(#)".}
  exitWith(if failures == 0: 0 else: 1)

discard main()
