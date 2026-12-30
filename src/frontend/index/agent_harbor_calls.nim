## Agent Harbor's worktree sessions, asked for by a window's page and made here.
##
## The page starts, follows and stops a session (`ui/agentic_session_launcher`).
## It names a method, a path and a body, and waits (`ipcRenderer.sendSync`); the
## server's address and key are the user's configuration's, known here alone. A
## call is made only if it is one of `HarborCalls` and comes from the window's
## own page.
##
## Agentic-Coding-Integration.md §6.8.

import std/[jsffi, strutils]
import ../types

const
  HarborCallChannel* = "CODETRACER::agent-harbor-call"
  HarborCallTimeoutMs* = 15_000
    ## The page stands still while it waits.
  HarborAnswerLimit* = 8 * 1024 * 1024
  HarborBodyLimit* = 4 * 1024 * 1024
  HarborCalls* = [("POST", "/api/v1/tasks"),
                  ("DELETE", "/api/v1/tasks/{id}"),
                  ("GET", "/api/v1/tasks/{id}/milestones"),
                  ("GET", "/api/v1/sessions/{id}/info"),
                  ("GET", "/api/v1/sessions/{id}/events/history")]
    ## Every call the launcher makes. `{id}` is one id; the history alone may
    ## carry `?limit=<number>`.

func isId(part: string): bool =
  part.len in 1 .. 128 and part[0] notin {'.', '~'} and
    part.allCharsInSet(Letters + Digits + {'-', '_', '.', '~'}) and ".." notin part

func harborCallAllowed*(verb, path: string): bool =
  var bare = path
  const Limit = "/events/history?limit="
  let at = path.find('?')
  if at >= 0:
    let wanted = path.find(Limit)
    if wanted < 0 or wanted + Limit.len - "limit=".len - 1 != at: return false
    let number = path[wanted + Limit.len .. ^1]
    if number.len notin 1 .. 4 or not number.allCharsInSet(Digits): return false
    bare = path[0 ..< at]
  let parts = bare.split('/')
  for (method0, pattern) in HarborCalls:
    if verb != method0: continue
    let wanted = pattern.split('/')
    if parts.len != wanted.len: continue
    var fits = true
    for i, w in wanted:
      if not (if w == "{id}": isId(parts[i]) else: parts[i] == w):
        fits = false
        break
    if fits: return true

type HarborServer = object
  baseUrl, apiKey: string
  quietUntil: float
    ## A server that let a call time out is not asked to be FOLLOWED again
    ## before this moment (ms): the page follows a session every few seconds
    ## and stands still for each call. Starting and stopping are always tried.

const HarborQuietMs = 60_000.0

var server: HarborServer

proc nowMs(): float {.importjs: "Date.now(@)".}

const HarborKeyVariable* = "CODETRACER_AGENT_HARBOR_API_KEY"
  ## The key for one launch (`index/config`).

proc forgetHarborKeyVariable(name: cstring) {.importjs: "(delete process.env[#])".}
  ## What this process starts from here on does not inherit it. A window's
  ## process has its own copy: `public/window/bootstrap.js` drops that one.

proc keepHarborKey*(config: Config) =
  ## Remember the configured server and take its key OUT of `config`: that
  ## object is what every window is sent.
  server = HarborServer()
  forgetHarborKeyVariable(cstring(HarborKeyVariable))
  if config.isNil or config.agentHarbor.isNil: return
  let harbor = config.agentHarbor
  server = HarborServer(baseUrl: (if harbor.baseUrl.isNil: "" else: $harbor.baseUrl),
                        apiKey: (if harbor.apiKey.isNil: "" else: $harbor.apiKey))
  harbor.apiKey = cstring""

proc configuredHarborKey*(config: Config): string =
  ## The configured server's key, for the main process's own use.
  if not config.isNil and not config.agentHarbor.isNil and
      not config.agentHarbor.apiKey.isNil and config.agentHarbor.apiKey.len > 0:
    $config.agentHarbor.apiKey
  else: server.apiKey

proc callHarbor(baseUrl, apiKey, verb, path, body: cstring; timeoutMs, limit: int;
                answer: proc(reply: cstring; timedOut: bool)) {.importjs: """
  ((base, key, verb, path, body, ms, limit, answer) => {
    let done = false, request = null, timer = null;
    const say = (status, text, timedOut) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      if (request) request.destroy();
      answer(JSON.stringify({ status: status, body: text }), !!timedOut);
    };
    const fail = (why) => say(0, 'Agent Harbor: ' + why);
    try {
      const target = new URL(base + path);
      const library = { 'http:': 'http', 'https:': 'https' }[target.protocol];
      if (!library) { fail('the configured address is not http or https'); return; }
      const headers = { Accept: 'application/json' };
      // The two forms the launcher's calls have always used.
      if (key) { headers['X-API-Key'] = key; headers.Authorization = 'ApiKey ' + key; }
      if (body) { headers['Content-Type'] = 'application/json'; headers['Content-Length'] = Buffer.byteLength(body); }
      timer = setTimeout(() => say(0, 'Agent Harbor: no answer within ' + ms / 1000 + ' seconds', true), ms);
      request = require(library).request(target, { method: verb, headers: headers }, (response) => {
        if (response.statusCode >= 300 && response.statusCode < 400) { fail('the server answered with a redirect'); return; }
        const pieces = [];
        let size = 0;
        response.on('data', (piece) => {
          size += piece.length;
          if (size > limit) fail('the answer is too large'); else pieces.push(piece);
        });
        response.on('end', () => say(response.statusCode, Buffer.concat(pieces).toString('utf8')));
        response.on('error', (e) => fail(e.message));
        response.on('aborted', () => fail('the answer broke off'));
      });
      request.on('error', (e) => fail(e.message));
      request.end(body || undefined);
    } catch (e) { fail(e && e.message || String(e)); }
  })(#, #, #, #, #, #, #, #)""".}

proc fromOwnPage(event: JsObject; page: cstring): bool {.importjs: """
  ((event, page) => {
    try {
      const frame = event.senderFrame, main = event.sender.mainFrame;
      if (!frame || !main || frame.processId !== main.processId ||
          frame.routingId !== main.routingId) return false;
      const at = new URL(frame.url), own = new URL(page);
      // One drive, in either case: who writes the address decides which.
      const path = (u) => u.pathname.replace(/^[/][a-z]:/, (drive) => drive.toUpperCase());
      return at.protocol === own.protocol && at.host === own.host && path(at) === path(own);
    } catch (e) { return false; }
  })(#, #)""".}

proc textField(request: JsObject; name: cstring): cstring {.importjs:
  "((r, n) => (r && typeof r[n] === 'string' ? r[n] : null))(#, #)".}

proc giveAnswer(event: JsObject; reply: cstring) {.importjs: "(#.returnValue = #)".}

proc refusal(why: string): cstring =
  cstring("{\"status\":0,\"body\":\"Agent Harbor: " & why & "\"}")

proc answerHarborCall*(event, request: JsObject; page: string;
                       timeoutMs = HarborCallTimeoutMs; limit = HarborAnswerLimit) =
  let verb = request.textField("method")
  let path = request.textField("path")
  let body = request.textField("body")
  if not event.fromOwnPage(cstring(page)):
    event.giveAnswer(refusal("the request did not come from the window's page"))
  elif verb.isNil or path.isNil or body.isNil or body.len > HarborBodyLimit or
      not harborCallAllowed($verb, $path):
    event.giveAnswer(refusal("this request is not one the window makes"))
  elif server.baseUrl.len == 0:
    event.giveAnswer(refusal("no server is configured"))
  elif verb == cstring"GET" and nowMs() < server.quietUntil:
    event.giveAnswer(refusal("the server did not answer a moment ago"))
  else:
    callHarbor(cstring(server.baseUrl.strip(leading = false, chars = {'/'})), cstring(server.apiKey), verb, path, body,
      timeoutMs, limit, proc(reply: cstring; timedOut: bool) =
        server.quietUntil = if timedOut: nowMs() + HarborQuietMs else: 0.0
        event.giveAnswer(reply))

proc installAgentHarborCalls*(ipcMain: JsObject; page: string) =
  ## Answer the pages' calls; `page` is the URL the windows load.
  ipcMain.on(cstring(HarborCallChannel), proc(event, request: JsObject) =
    answerHarborCall(event, request, page))
