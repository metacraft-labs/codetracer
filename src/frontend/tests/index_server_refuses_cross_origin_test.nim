## index_server_refuses_cross_origin_test.nim
##
## `ct host` ANSWERS ITS OWN PAGE ONLY — asserted with real HTTP requests,
## carrying real `Origin` headers, to the two listeners the Electron main
## process starts: the page server and the socket.io server.
##
## ## Why this matters even on loopback
##
## Both listeners bind 127.0.0.1 by default, but a loopback bind is not a
## boundary against a web page: any page the operator's browser opens can
## make the browser send requests to `127.0.0.1:<port>` and open WebSockets
## to it (WebSockets are not subject to CORS at all). The socket carries the
## index IPC surface (file reads, searches, process starts), so `ct host`
## admits a session only when the request presents the run's session secret
## AND, when it carries an `Origin`, comes from the page `ct host` serves
## (`index/host_session_guard.nim`). A folder's `.config.yaml` can no longer
## start this server at all (`ui` is a user-only setting), but the user's own
## `ui: webui` and an explicit `ct host` still do, so these guards are what
## keeps the server answering its own page only.
##
## ## The guards, one case each, and the mutation that each case catches
##
## 1. Every request with a foreign `Origin` is refused before any route
##    answers (`refuseForeignOrigin`), the static bundle included. Only the
##    static case can show this guard on its own: the descriptor route would
##    refuse the same request again through `admitted`. Removing the
##    middleware turns that case green-to-red (200 instead of 403).
## 2. The routes that carry the session need the secret (`admitted`). An
##    allowed origin without the secret is refused; making `admitted` always
##    true serves the descriptor (200).
## 3. The socket.io handshake runs `allowRequest` for the polling and the
##    WebSocket transport alike. A foreign origin, a `null` origin and a
##    missing secret are refused; allowing every handshake answers them (200
##    and 101).
## 4. The socket.io server's CORS answer names the page's origin only. A
##    foreign origin gets no `Access-Control-Allow-Origin` header, so even a
##    response it provoked cannot be read by the page that sent it.
##
## ## The controls, and why the refusals are not vacuous
##
## A 403 proves nothing by itself: a server that serves nothing, or a route
## that does not exist, refuses too. So every refusal has a control on the
## same listener and the same path that is ADMITTED, with only the origin or
## the secret changed: the descriptor is served (200) to the allowed origin
## with the secret, the static file (200) to the allowed origin without it,
## the polling handshake (200, an engine.io OPEN packet) and the WebSocket
## upgrade (101) to the allowed origin with it. The controls run first, so a
## server that never started stops the suite with a failure instead of
## letting the refusals pass.
##
## ## What is real
##
## REAL: `index/server_config.nim`'s `setupServer` (express, its middleware
## and routes, the socket.io server with its `allowRequest` and CORS options,
## both `listen` calls) and `index/host_session_guard.nim`, over the real
## `data.startOptions` defaults. The suite assigns the two ports (a test cannot
## probe a port it cannot name) and supplies the session secret through
## `CODETRACER_HOST_SESSION_SECRET`, the supervisor interface `ct host`
## documents, so it can present it. The secret is random per run and never
## printed.
##
## The static case needs a file under the page server's `/public/` mount,
## whose root is `codetracerExeDir`, which `common/paths.nim` reads from
## `CODETRACER_PREFIX` once, at module initialisation. So the suite runs
## itself again as a child with `CODETRACER_PREFIX` naming a scratch prefix
## that holds `public/probe.txt`; the child does every check and the parent
## only passes its exit status on.
##
## Lane: `main-process` — `nim js -d:nodejs -d:ctIndex -d:server`, the defines
## `server_index.js` is built with, run under node.

import std/[jsffi, strutils]

import lib/src_relative_require
import ../index/config
import ../index/server_config

var checks = 0
var failedChecks = 0

proc ck(cond: bool, name: string) =
  inc checks
  if cond:
    echo "  [OK] ", name
  else:
    inc failedChecks
    echo "  [FAILED] ", name

# ---------------------------------------------------------------------------
# node primitives
# ---------------------------------------------------------------------------

proc exitProcess(code: int) {.importjs: "process.exit(#)".}

## The scratch prefix the parent made for the child, or "" in the parent.
proc childPrefix(): cstring {.importjs:
  "(process.env.CT_HOST_ORIGIN_TEST_PREFIX || '')".}

## Parent: make a scratch prefix holding `public/probe.txt`, run this file
## again under node with `CODETRACER_PREFIX` naming it, remove the prefix,
## and return the child's exit status (1 when it died of a signal or ran out
## of time). The child's output goes straight to this process's stdout, where
## the lane counts it.
proc runAsChild(): int {.importjs: """(function () {
  var fs = require('fs'), os = require('os'), path = require('path');
  var cp = require('child_process');
  var prefix = fs.mkdtempSync(path.join(os.tmpdir(), 'ct-host-origin-'));
  try {
    fs.mkdirSync(path.join(prefix, 'public'));
    fs.writeFileSync(path.join(prefix, 'public', 'probe.txt'), 'probe');
    var env = Object.assign({}, process.env, {
      CODETRACER_PREFIX: prefix,
      CT_HOST_ORIGIN_TEST_PREFIX: prefix,
    });
    var r = cp.spawnSync(process.execPath, [process.argv[1]], {
      env: env, stdio: 'inherit', timeout: 120000,
    });
    if (r.error) {
      console.log('  [FAILED] the child run did not complete: ' + r.error.message);
      return 1;
    }
    if (r.status === null) {
      console.log('  [FAILED] the child run ended by signal ' + r.signal);
      return 1;
    }
    return r.status;
  } finally {
    fs.rmSync(prefix, { recursive: true, force: true });
  }
})()""".}

## A fresh session secret in the form `ct host` accepts: 32 random bytes,
## base64url (43 characters).
proc newSecret(): cstring {.importjs:
  "require('crypto').randomBytes(32).toString('base64url')".}

proc setEnv(name, value: cstring) {.importjs: "process.env[#] = #".}

## One free TCP port, taken by binding port 0 on loopback and closing.
proc freePort(cb: proc(port: int)) {.importjs: """(function (cb) {
  var srv = require('net').createServer();
  srv.listen(0, '127.0.0.1', function () {
    var p = srv.address().port;
    srv.close(function () { cb(p); });
  });
})(#)""".}

## Calls `cb(true)` once `port` on loopback accepts a TCP connection, or
## `cb(false)` after about five seconds of refusals.
proc whenListening(port: int, cb: proc(ok: bool)) {.importjs: """(function (port, cb) {
  var tries = 0;
  (function attempt() {
    var s = require('net').connect({ host: '127.0.0.1', port: port });
    s.on('connect', function () { s.destroy(); cb(true); });
    s.on('error', function () {
      s.destroy();
      if (++tries >= 50) cb(false); else setTimeout(attempt, 100);
    });
  })();
})(#, #)""".}

type Answer = ref object
  status: int        ## HTTP status, or 0 when no response came
  allowOrigin: cstring ## the `Access-Control-Allow-Origin` header, or ""
  body: cstring      ## the response body, or the error when status is 0

## `GET http://127.0.0.1:<port><path>` with the given `Origin` and
## `X-CodeTracer-Session` headers; an empty value sends no such header.
proc httpGet(port: int, path, origin, secret: cstring,
             cb: proc(answer: Answer)) {.importjs: """(function (port, path, origin, secret, cb) {
  var headers = {};
  if (origin.length > 0) headers['Origin'] = origin;
  if (secret.length > 0) headers['X-CodeTracer-Session'] = secret;
  var done = false;
  var finish = function (a) { if (!done) { done = true; cb(a); } };
  var req = require('http').request(
    { host: '127.0.0.1', port: port, path: path, method: 'GET',
      headers: headers, agent: false },
    function (res) {
      var chunks = [];
      res.on('data', function (c) { chunks.push(c); });
      res.on('end', function () {
        finish({ status: res.statusCode,
                 allowOrigin: res.headers['access-control-allow-origin'] || '',
                 body: Buffer.concat(chunks).toString('utf8') });
      });
    });
  req.setTimeout(5000, function () { req.destroy(new Error('timeout')); });
  req.on('error', function (e) {
    finish({ status: 0, allowOrigin: '', body: 'error: ' + e.message });
  });
  req.end();
})(#, #, #, #, #)""".}

## A WebSocket upgrade request to the socket.io server: "101" when the server
## switches protocols, else "status:<n>" or "error:<message>". The upgraded
## socket is closed at once; no socket.io session is ever opened on it.
proc wsUpgrade(port: int, path, origin: cstring,
               cb: proc(outcome: cstring)) {.importjs: """(function (port, path, origin, cb) {
  var headers = {
    'Connection': 'Upgrade',
    'Upgrade': 'websocket',
    'Sec-WebSocket-Version': '13',
    'Sec-WebSocket-Key': require('crypto').randomBytes(16).toString('base64'),
  };
  if (origin.length > 0) headers['Origin'] = origin;
  var done = false;
  var finish = function (r) { if (!done) { done = true; cb(r); } };
  var req = require('http').request(
    { host: '127.0.0.1', port: port, path: path, method: 'GET',
      headers: headers, agent: false });
  req.on('upgrade', function (res, socket) { socket.destroy(); finish('101'); });
  req.on('response', function (res) {
    res.resume();
    finish('status:' + res.statusCode);
  });
  req.setTimeout(5000, function () { req.destroy(new Error('timeout')); });
  // engine.io refuses an upgrade by writing a status line and closing the
  // connection, which node's client can report as a parse or reset error
  // instead of a response, depending on timing; either way it is not a 101.
  req.on('error', function (e) { finish('error:' + e.message); });
  req.end();
})(#, #, #, #)""".}

# ---------------------------------------------------------------------------

# The lane counts `[OK]` lines, and a case that asserts nothing prints one.
# `ExpectedChecks` is what turns a case dropped from the callback chain below,
# which silently drops every case nested after it, into a red run.
const ExpectedChecks = 16

proc finish() =
  echo "CHECKS: ", checks
  if checks != ExpectedChecks:
    inc failedChecks
    echo "  [FAILED] the suite ran ", checks, " of ", ExpectedChecks,
      " cases; the callback chain was cut short"
  echo ""
  echo checks, " check(s): ", checks - failedChecks, " OK, ", failedChecks, " FAILED"
  exitProcess(if failedChecks == 0: 0 else: 1)

## An origin no page of this server has: what a request from a site the
## operator merely visits carries.
const OtherSite = "http://other-site.example"

proc socketCases(pagePort, socketPort: int, secret: cstring) =
  let page = "http://127.0.0.1:" & $pagePort
  let handshake = "/socket.io/?EIO=4&transport=polling"
  let withSecret = handshake & "&ct_session=" & $secret
  let upgrade = "/socket.io/?EIO=4&transport=websocket&ct_session=" & $secret

  httpGet(socketPort, withSecret.cstring, page.cstring, cstring"", proc(a: Answer) =
    # CONTROL: the handshake the page itself makes is admitted. An engine.io
    # OPEN packet is `0` followed by the JSON handshake.
    ck(a.status == 200 and ($a.body).startsWith("0{"),
      "CONTROL: the socket handshake from the page's origin with the secret " &
      "is admitted (got " & $a.status & ")")
    ck($a.allowOrigin == page,
      "CONTROL: the socket server's CORS answer names the page's origin " &
      "(got '" & $a.allowOrigin & "')")
    httpGet(socketPort, withSecret.cstring, OtherSite.cstring, cstring"", proc(b: Answer) =
      ck(b.status == 403,
        "a socket handshake from another site is refused even with the " &
        "secret (got " & $b.status & ")")
      ck(($b.allowOrigin).len == 0,
        "the socket server's CORS answer does not name another site " &
        "(got '" & $b.allowOrigin & "')")
      httpGet(socketPort, withSecret.cstring, cstring"null", cstring"", proc(c: Answer) =
        ck(c.status == 403,
          "a socket handshake from an opaque (`null`) origin is refused " &
          "(got " & $c.status & ")")
        httpGet(socketPort, handshake.cstring, page.cstring, cstring"", proc(d: Answer) =
          ck(d.status == 403,
            "a socket handshake from the page's origin without the secret " &
            "is refused (got " & $d.status & ")")
          wsUpgrade(socketPort, upgrade.cstring, page.cstring, proc(e: cstring) =
            ck($e == "101",
              "CONTROL: the WebSocket upgrade from the page's origin with the " &
              "secret is admitted (got " & $e & ")")
            wsUpgrade(socketPort, upgrade.cstring, OtherSite.cstring, proc(f: cstring) =
              ck($f != "101",
                "a WebSocket upgrade from another site is refused even with " &
                "the secret (got " & $f & ")")
              finish()))))))

proc pageCases(pagePort, socketPort: int, secret: cstring) =
  let page = "http://127.0.0.1:" & $pagePort
  let descriptor = cstring"/deployment.json"
  let asset = cstring"/public/probe.txt"

  httpGet(pagePort, descriptor, page.cstring, secret, proc(a: Answer) =
    # CONTROL: the route exists and serves the page that presents the secret.
    ck(a.status == 200 and ($a.body).startsWith("{"),
      "CONTROL: the session descriptor is served to the page's origin with " &
      "the secret (got " & $a.status & ")")
    httpGet(pagePort, descriptor, OtherSite.cstring, secret, proc(b: Answer) =
      ck(b.status == 403,
        "the session descriptor is refused to another site even with the " &
        "secret (got " & $b.status & ")")
      ck(not ($b.body).contains($secret),
        "the refusal does not repeat the presented secret")
      httpGet(pagePort, descriptor, cstring"null", secret, proc(c: Answer) =
        ck(c.status == 403,
          "the session descriptor is refused to an opaque (`null`) origin " &
          "(got " & $c.status & ")")
        httpGet(pagePort, descriptor, page.cstring, cstring"", proc(d: Answer) =
          ck(d.status == 403,
            "the session descriptor is refused to the page's origin without " &
            "the secret (got " & $d.status & ")")
          httpGet(pagePort, asset, page.cstring, cstring"", proc(e: Answer) =
            # CONTROL: the static bundle needs no secret (it is the same bytes
            # for every session), so this 200 is what makes the next 403 the
            # origin rule's and nothing else's.
            ck(e.status == 200 and $e.body == "probe",
              "CONTROL: a static file is served to the page's origin without " &
              "the secret (got " & $e.status & ")")
            httpGet(pagePort, asset, OtherSite.cstring, cstring"", proc(f: Answer) =
              ck(f.status == 403,
                "a static file is refused to another site (got " & $f.status & ")")
              socketCases(pagePort, socketPort, secret)))))))

proc runChild() =
  echo "index_server_refuses_cross_origin_test"
  freePort(proc(pagePort: int) =
    freePort(proc(socketPort: int) =
      let secret = newSecret()
      # The supervisor interface: `ct host` reads the secret once, at
      # `setupServer`, and removes it from the environment.
      setEnv(cstring"CODETRACER_HOST_SESSION_SECRET", secret)
      data.startOptions.port = pagePort
      data.startOptions.backendSocket.port = socketPort
      setupServer()
      whenListening(pagePort, proc(pageUp: bool) =
        whenListening(socketPort, proc(socketUp: bool) =
          ck(pageUp and socketUp,
            "CONTROL: both listeners accept connections on loopback")
          if not (pageUp and socketUp):
            echo "  the server did not start; the refusals below would be vacuous"
            finish()
          else:
            pageCases(pagePort, socketPort, secret)))))

if ($childPrefix()).len == 0:
  exitProcess(runAsChild())
else:
  runChild()
