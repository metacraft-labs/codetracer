## index/ipc_subsystems/ui_mcp_bridge.nim — Authenticated loopback HTTP bridge
## for the CodeTracer Desktop UI-Control MCP server (`codetracer_ui_mcp_server.mjs`).
##
## Architecture:
##   ACP Agent (codex-acp / claude-code-acp)
##     <-- stdio MCP JSON-RPC 2.0 --> codetracer_ui_mcp_server.mjs
##       <-- HTTP POST http://127.0.0.1:<port>/rpc (Bearer token) --> ui_mcp_bridge.nim
##         <-- Electron IPC CODETRACER::ui-mcp-request / ui-mcp-response --> renderer (agent_trace_sync.nim)

import
  std/[async, jsffi, strutils, asyncjs, strformat, tables, json],
  ../../lib/[jslib],
  ../../../common/ct_logging,
  ../../../frontend/index/electron_vars,
  ../../viewmodel/agent_ui_mcp_config

type
  UiMcpBridgeEndpoint* = object
    url*: string
    token*: string
    port*: int
    scriptPath*: string
    nodeCommand*: string
    extraEnv*: seq[UiMcpEnvEntry]

  PendingUiMcpRequest = object
    resolve: proc(outcome: JsObject)
    timerId: JsObject
    tool: string

var
  bridgeServer: JsObject = jsNull
  bridgeEndpoint: UiMcpBridgeEndpoint
  bridgeStarted = false
  bridgeStartInFlight: Future[UiMcpBridgeEndpoint] = nil
  pendingRequests = initTable[string, PendingUiMcpRequest]()
  requestCounter = 0

  ## Optional override for unit/integration tests that want to intercept
  ## renderer IPC dispatches without an Electron BrowserWindow.
  uiMcpRequestDispatcher*: proc(payload: JsObject): bool = nil

  ## Optional timeout override (> 0) for fast unit tests.
  uiMcpTimeoutOverrideMs*: int = 0

proc nodeGetEnv(name: cstring): cstring {.importjs: "(process.env[#] || '')".}
proc jsHasKeyBridge(obj: JsObject; key: cstring): bool {.
  importjs: "((o, k) => o != null && Object.prototype.hasOwnProperty.call(o, k))(#, #)".}
proc jsonParseJs(s: cstring): JsObject {.importjs: "JSON.parse(#)".}
proc jsonStringifyJs(obj: JsObject): cstring {.importjs: "JSON.stringify(#)".}
proc generateRandomHex(numBytes: int): cstring {.
  importjs: "require('node:crypto').randomBytes(#).toString('hex')".}
proc timingSafeBearerEquals(authHeader: cstring; expectedToken: cstring): bool {.importjs: """
((hdr, tok) => {
  if (typeof hdr !== 'string' || typeof tok !== 'string' || tok.length === 0) return false;
  const expected = 'Bearer ' + tok;
  const a = Buffer.from(hdr, 'utf8');
  const b = Buffer.from(expected, 'utf8');
  if (a.length !== b.length) return false;
  return require('node:crypto').timingSafeEqual(a, b);
})(#, #)""".}

proc jsSetTimer(cb: proc(); ms: int): JsObject {.importjs: "setTimeout(#, #)".}
proc jsClearTimer(timerId: JsObject) {.importjs: "((t) => { if (t != null) clearTimeout(t); })(#)".}

proc resolveScriptCandidateJs(scriptName: cstring; envOverride: cstring): cstring {.importjs: """
((scriptName, envOverride) => {
  const fs = require('node:fs');
  const path = require('node:path');
  const candidates = [];
  if (envOverride && envOverride.trim().length > 0) {
    candidates.push(path.resolve(envOverride.trim()));
  }
  if (typeof __dirname === 'string' && __dirname.length > 0) {
    candidates.push(path.join(__dirname, scriptName));
    candidates.push(path.join(__dirname, 'src', scriptName));
    candidates.push(path.resolve(__dirname, '..', 'index', scriptName));
    candidates.push(path.resolve(__dirname, '..', 'src', 'frontend', 'index', scriptName));
  }
  try {
    const cwd = process.cwd();
    candidates.push(path.join(cwd, 'src', 'frontend', 'index', scriptName));
    candidates.push(path.join(cwd, 'src', scriptName));
    candidates.push(path.join(cwd, scriptName));
  } catch (e) {}
  for (const c of candidates) {
    try {
      if (fs.existsSync(c) && fs.statSync(c).isFile()) {
        return c;
      }
    } catch (e) {}
  }
  return '';
})(#, #)""".}

proc resolveNodeBinaryJs(envOverride: cstring): JsObject {.importjs: """
((envOverride) => {
  const fs = require('node:fs');
  const path = require('node:path');
  if (envOverride && envOverride.trim().length > 0) {
    return { command: envOverride.trim(), runAsElectronNode: false };
  }
  const isElectron = !!(process.versions && process.versions.electron);
  if (!isElectron) {
    return { command: process.execPath || 'node', runAsElectronNode: false };
  }
  const exeName = process.platform === 'win32' ? 'node.exe' : 'node';
  const rawPath = process.env.PATH || '';
  const sep = process.platform === 'win32' ? ';' : ':';
  for (const dir of rawPath.split(sep)) {
    if (!dir) continue;
    const candidate = path.join(dir, exeName);
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) {
        return { command: candidate, runAsElectronNode: false };
      }
    } catch (e) {}
  }
  return { command: process.execPath || 'node', runAsElectronNode: true };
})(#)""".}

proc resolveUiMcpServerScriptPath*(): string =
  $resolveScriptCandidateJs(
    cstring(CodetracerUiMcpServerScript),
    nodeGetEnv(cstring(CodetracerUiMcpScriptEnv)))

proc resolveUiMcpNodeCommand*(): tuple[command: string, extraEnv: seq[UiMcpEnvEntry]] =
  let info = resolveNodeBinaryJs(nodeGetEnv(cstring(CodetracerUiMcpNodeEnv)))
  let cmd = $info[cstring"command"].to(cstring)
  let runAsNode = info[cstring"runAsElectronNode"].to(bool)
  var extra: seq[UiMcpEnvEntry] = @[]
  if runAsNode:
    extra.add(UiMcpEnvEntry(name: "ELECTRON_RUN_AS_NODE", value: "1"))
  (cmd, extra)

proc canDispatchToWindow(win: JsObject): bool {.importjs: """
((w) => !!(w && w.webContents && typeof w.webContents.send === 'function'))(#)
""".}

proc sendToWindowUiMcp(win: JsObject; payload: JsObject) {.importjs: """
(#).webContents.send('CODETRACER::ui-mcp-request', #)
""".}

proc dispatchUiMcpToRenderer(payload: JsObject): bool =
  if not uiMcpRequestDispatcher.isNil:
    return uiMcpRequestDispatcher(payload)
  if canDispatchToWindow(mainWindow):
    sendToWindowUiMcp(mainWindow, payload)
    return true
  false

proc onUiMcpResponse*(sender: js, response: JsObject) =
  ## Electron IPC handler for `CODETRACER::ui-mcp-response` from the renderer.
  if response.isNil or response.isUndefined:
    return
  if not jsHasKeyBridge(response, cstring"requestId"):
    return
  let requestId = $response[cstring"requestId"].to(cstring)
  if requestId.len == 0 or not pendingRequests.hasKey(requestId):
    return
  let pending = pendingRequests[requestId]
  pendingRequests.del(requestId)
  jsClearTimer(pending.timerId)
  pending.resolve(response)

proc invokeRendererUiMcp(tool: string; arguments: JsObject;
                         sessionId: string): Future[JsObject] =
  let reqNum = (inc requestCounter; requestCounter)
  let reqId = fmt"ui-mcp-{reqNum}-{$generateRandomHex(6)}"
  let timeoutMs =
    if uiMcpTimeoutOverrideMs > 0: uiMcpTimeoutOverrideMs
    else: uiMcpToolTimeoutMs(tool)

  let payload = js{
    "requestId": cstring(reqId),
    "tool": cstring(tool),
    "arguments": arguments,
    "sessionId": cstring(sessionId)
  }

  newPromise(proc(resolve: proc(val: JsObject)) =
    let capturedId = reqId
    let capturedTool = tool
    let capturedTimeout = timeoutMs
    let timerId = jsSetTimer(proc() =
      if pendingRequests.hasKey(capturedId):
        let entry = pendingRequests[capturedId]
        pendingRequests.del(capturedId)
        entry.resolve(js{
          "requestId": cstring(capturedId),
          "ok": false,
          "statusCode": 504,
          "error": cstring(fmt"Timed out after {capturedTimeout}ms waiting for CodeTracer renderer to execute {capturedTool}")
        })
    , timeoutMs)

    pendingRequests[reqId] = PendingUiMcpRequest(
      resolve: resolve,
      timerId: timerId,
      tool: tool,
    )

    if not dispatchUiMcpToRenderer(payload):
      if pendingRequests.hasKey(capturedId):
        let entry = pendingRequests[capturedId]
        pendingRequests.del(capturedId)
        jsClearTimer(entry.timerId)
        entry.resolve(js{
          "requestId": cstring(capturedId),
          "ok": false,
          "statusCode": 503,
          "error": cstring"CodeTracer renderer window is not available to execute UI MCP tools"
        })
  )

proc writeJsonHttpResponse(res: JsObject; statusCode: int; body: JsObject) {.importjs: """
((res, code, obj) => {
  const payload = JSON.stringify(obj);
  res.writeHead(code, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(payload, 'utf8'),
    'Cache-Control': 'no-store'
  });
  res.end(payload);
})(#, #, #)""".}

proc handleRpcRequest(toolRaw: cstring; argsObj: JsObject;
                      sessionIdRaw: cstring): Future[JsObject] {.async.} =
  let canonicalTool = canonicalUiMcpToolName($toolRaw)
  if canonicalTool.len == 0:
    return js{
      "ok": false,
      "statusCode": 400,
      "error": cstring(fmt"Unknown CodeTracer UI MCP tool: {$toolRaw}")
    }
  let safeArgs =
    if argsObj.isNil or argsObj.isUndefined: js{}
    else: argsObj
  return await invokeRendererUiMcp(canonicalTool, safeArgs, $sessionIdRaw)

proc createLoopbackServerJs(expectedToken: cstring;
                            rpcHandler: proc(tool: cstring; args: JsObject; sessionId: cstring): Future[JsObject];
                            authChecker: proc(hdr, tok: cstring): bool): Future[JsObject] {.importjs: """
((expectedToken, rpcHandler, authChecker) => new Promise((resolve, reject) => {
  const http = require('node:http');
  const MAX_BODY_BYTES = 1024 * 1024;

  const sendJson = (res, statusCode, obj) => {
    const body = JSON.stringify(obj);
    res.writeHead(statusCode, {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': Buffer.byteLength(body, 'utf8'),
      'Cache-Control': 'no-store'
    });
    res.end(body);
  };

  const server = http.createServer((req, res) => {
    const urlPath = (req.url || '').split('?')[0];
    if (req.method !== 'POST' || urlPath !== '/rpc') {
      sendJson(res, 404, { ok: false, error: 'Not found' });
      return;
    }

    const authHeader = typeof req.headers.authorization === 'string'
      ? req.headers.authorization
      : '';
    if (!authChecker(authHeader, expectedToken)) {
      sendJson(res, 401, { ok: false, error: 'Unauthorized' });
      return;
    }

    const chunks = [];
    let totalBytes = 0;
    let tooLarge = false;

    req.on('data', (chunk) => {
      if (tooLarge) return;
      totalBytes += chunk.length;
      if (totalBytes > MAX_BODY_BYTES) {
        tooLarge = true;
        sendJson(res, 413, { ok: false, error: 'Request payload too large' });
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });

    req.on('end', () => {
      if (tooLarge) return;
      let parsed = null;
      try {
        const raw = Buffer.concat(chunks).toString('utf8');
        parsed = raw.length > 0 ? JSON.parse(raw) : null;
      } catch (e) {
        sendJson(res, 400, { ok: false, error: 'Invalid JSON request body' });
        return;
      }

      if (!parsed || typeof parsed !== 'object' || typeof parsed.tool !== 'string' || parsed.tool.trim().length === 0) {
        sendJson(res, 400, { ok: false, error: 'Missing required "tool" string in request body' });
        return;
      }

      const argsObj = (parsed.arguments && typeof parsed.arguments === 'object') ? parsed.arguments : {};
      const sessionId = typeof parsed.sessionId === 'string' ? parsed.sessionId : '';

      Promise.resolve(rpcHandler(parsed.tool, argsObj, sessionId))
        .then((outcome) => {
          const ok = !!(outcome && outcome.ok === true);
          const statusCode = (outcome && typeof outcome.statusCode === 'number' && outcome.statusCode >= 100)
            ? outcome.statusCode
            : 200;
          if (ok) {
            sendJson(res, statusCode, { ok: true, result: outcome.result });
          } else {
            sendJson(res, statusCode, {
              ok: false,
              error: (outcome && typeof outcome.error === 'string' && outcome.error.length > 0)
                ? outcome.error
                : 'UI MCP execution failed'
            });
          }
        })
        .catch((err) => {
          sendJson(res, 500, {
            ok: false,
            error: String(err && err.message ? err.message : err)
          });
        });
    });
  });

  server.on('error', (err) => reject(err));
  server.listen(0, '127.0.0.1', () => {
    const addr = server.address();
    // Do not block process exit when no renderer/host loop keeps Node alive.
    if (typeof server.unref === 'function') {
      server.unref();
    }
    resolve({ server, port: addr.port });
  });
}))(#, #, #)""".}

proc closeServerJs(srv: JsObject) {.importjs: """
((s) => {
  if (!s) return;
  try {
    if (typeof s.closeAllConnections === 'function') s.closeAllConnections();
  } catch (e) {}
  try {
    s.close();
  } catch (e) {}
})(#)""".}

proc checkBearerAuth(hdr, tok: cstring): bool =
  timingSafeBearerEquals(hdr, tok)

proc ensureUiMcpBridgeStarted*(): Future[UiMcpBridgeEndpoint] {.async.} =
  ## Start the authenticated loopback HTTP UI-control bridge on `127.0.0.1:0`
  ## (idempotent). Returns the active endpoint details.
  if bridgeStarted and not bridgeServer.isNull and not bridgeServer.isUndefined:
    return bridgeEndpoint
  if not bridgeStartInFlight.isNil:
    return await bridgeStartInFlight

  let startFut = (proc(): Future[UiMcpBridgeEndpoint] {.async.} =
    let token = $generateRandomHex(24)
    let started = await createLoopbackServerJs(
      cstring(token),
      handleRpcRequest,
      checkBearerAuth)
    let srv = started[cstring"server"]
    let port = started[cstring"port"].to(int)
    let scriptPath = resolveUiMcpServerScriptPath()
    let (nodeCmd, extraEnv) = resolveUiMcpNodeCommand()
    bridgeServer = srv
    bridgeEndpoint = UiMcpBridgeEndpoint(
      url: fmt"http://127.0.0.1:{port}",
      token: token,
      port: port,
      scriptPath: scriptPath,
      nodeCommand: nodeCmd,
      extraEnv: extraEnv,
    )
    bridgeStarted = true
    echo fmt"[ui_mcp_bridge] listening on {bridgeEndpoint.url} script={bridgeEndpoint.scriptPath}"
    return bridgeEndpoint
  )()

  bridgeStartInFlight = startFut
  try:
    return await startFut
  finally:
    bridgeStartInFlight = nil

proc stopUiMcpBridge*() =
  ## Cleanly shut down the loopback bridge and fail any in-flight RPCs.
  if pendingRequests.len > 0:
    var ids: seq[string] = @[]
    for k in pendingRequests.keys:
      ids.add(k)
    for idx in 0 ..< ids.len:
      let id = ids[idx]
      if pendingRequests.hasKey(id):
        let entry = pendingRequests[id]
        pendingRequests.del(id)
        jsClearTimer(entry.timerId)
        entry.resolve(js{
          "requestId": cstring(id),
          "ok": false,
          "statusCode": 503,
          "error": cstring"CodeTracer UI MCP bridge is shutting down"
        })
  if not bridgeServer.isNull and not bridgeServer.isUndefined:
    closeServerJs(bridgeServer)
  bridgeServer = jsNull
  bridgeStarted = false
  bridgeStartInFlight = nil
  bridgeEndpoint = UiMcpBridgeEndpoint()

proc currentUiMcpBridgeEndpoint*(): UiMcpBridgeEndpoint =
  bridgeEndpoint

proc isUiMcpBridgeRunning*(): bool =
  bridgeStarted

proc buildActiveUiMcpServersJs*(sessionId: cstring = cstring""): Future[JsObject] {.async.} =
  ## Build the ACP `mcpServers` JS array for `newSession` / `loadSession` using
  ## the shared pure Nim `buildUiMcpServersArray` helper.
  if $nodeGetEnv(cstring"CODETRACER_DISABLE_UI_MCP") == "1":
    return jsonParseJs(cstring"[]")
  try:
    let ep = await ensureUiMcpBridgeStarted()
    let cfg = UiMcpServerConfig(
      serverName: CodetracerUiMcpServerName,
      nodeCommand: ep.nodeCommand,
      scriptPath: ep.scriptPath,
      bridgeUrl: ep.url,
      authToken: ep.token,
      sessionId: $sessionId,
      extraEnv: ep.extraEnv,
    )
    let arrJson = buildUiMcpServersArray(cfg)
    return jsonParseJs(cstring($arrJson))
  except:
    errorPrint cstring(fmt"[ui_mcp_bridge] failed to prepare mcpServers: {getCurrentExceptionMsg()}")
    return jsonParseJs(cstring"[]")
