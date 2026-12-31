## FDR-4.5 Node Integration Test:
## Exercises the REAL `acp_ipc.nim` `mcpServers` injection + REAL authenticated
## loopback `ui_mcp_bridge.nim` HTTP server + REAL stdio `codetracer_ui_mcp_server.mjs`
## child process end-to-end:
##   1. `onAcpSessionInit` starts the loopback bridge and injects the official
##      ACP stdio `mcpServers` descriptor into `acpClient.newSession`.
##   2. Loopback HTTP `/rpc` rejects missing/bad Bearer tokens with `401`, and
##      unknown routes with `404`.
##   3. Spawning `codetracer_ui_mcp_server.mjs` with the exact injected
##      `{ command, args, env }` handles `initialize`, `notifications/initialized`,
##      `ping`, `tools/list` (every `codetracer_*` tool), and `tools/call` for
##      each of them + graceful error + timeout handling.

include ../index/ipc_subsystems/acp_ipc

import std/os as uiMcpTestOs

const UiMcpServerScript = uiMcpTestOs.parentDir(uiMcpTestOs.parentDir(
  currentSourcePath())) & "/index/codetracer_ui_mcp_server.mjs"
  ## The checkout's own server, named by full path
  ## (`CODETRACER_UI_MCP_SERVER_SCRIPT`), so the suite runs from any folder its
  ## lane compiles it into (`main-process`).

proc useUiMcpServerScript(path: cstring) {.importjs:
  "process.env.CODETRACER_UI_MCP_SERVER_SCRIPT = #".}

{.emit: """
const assert = require('node:assert/strict');
const http = require('node:http');
const { spawn } = require('node:child_process');

let capturedNewSessionParams = null;
const dispatchedRequests = [];
const mainWindowDispatched = [];
let nextToolOutcomeMode = 'ok';

function httpPostRaw(urlStr, headers, bodyStr) {
  return new Promise((resolve, reject) => {
    const u = new URL(urlStr);
    const req = http.request({
      hostname: u.hostname,
      port: u.port,
      path: u.pathname + u.search,
      method: 'POST',
      headers: Object.assign({
        'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(bodyStr, 'utf8')
      }, headers || {})
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        resolve({ statusCode: res.statusCode, body: Buffer.concat(chunks).toString('utf8') });
      });
    });
    req.on('error', reject);
    req.write(bodyStr);
    req.end();
  });
}

function createMcpStdioClient(serverEntry) {
  const childEnv = Object.assign({}, process.env);
  for (const item of serverEntry.env) {
    childEnv[item.name] = item.value;
  }
  const child = spawn(serverEntry.command, serverEntry.args, {
    stdio: ['pipe', 'pipe', 'pipe'],
    env: childEnv
  });
  let stderrText = '';
  child.stderr.on('data', (d) => { stderrText += d.toString('utf8'); });

  let buf = '';
  const pending = new Map();
  child.stdout.on('data', (chunk) => {
    buf += chunk.toString('utf8');
    while (true) {
      const nl = buf.indexOf('\n');
      if (nl < 0) break;
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (!line) continue;
      const msg = JSON.parse(line);
      if (msg.id !== undefined && pending.has(msg.id)) {
        const p = pending.get(msg.id);
        pending.delete(msg.id);
        p.resolve(msg);
      }
    }
  });

  let nextId = 1;
  return {
    request(method, params) {
      const id = nextId++;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          pending.delete(id);
          reject(new Error('MCP request ' + method + ' timed out; stderr=' + stderrText));
        }, 10000);
        pending.set(id, {
          resolve: (v) => { clearTimeout(timer); resolve(v); }
        });
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
      });
    },
    notify(method, params) {
      child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method, params }) + '\n');
    },
    close() {
      return new Promise((resolve) => {
        child.once('exit', () => resolve());
        child.stdin.end();
        setTimeout(() => { try { child.kill(); } catch {} resolve(); }, 2000);
      });
    }
  };
}
""".}

proc fakeWindowWithReply(onRequest: proc(payload: JsObject)): JsObject {.importjs: """
((onRequest) => ({
  webContents: {
    send: (ch, payload) => {
      if (ch === 'CODETRACER::ui-mcp-request') {
        mainWindowDispatched.push(payload);
        onRequest(payload);
      }
    }
  }
}))(#)""".}
proc fakeAcpConnection(): ClientSideConnection {.importjs: """
({
  newSession: (params) => {
    capturedNewSessionParams = params;
    return Promise.resolve({ sessionId: 'acp-ui-mcp-test-1' });
  }
})
""".}

proc runAssertions(clearDispatcherFn: proc()): Future[void] {.importjs: """
(async (clearDispatcherFn) => {
  assert.ok(capturedNewSessionParams, 'newSession must have been called');
  assert.ok(Array.isArray(capturedNewSessionParams.mcpServers), 'mcpServers must be an array');
  assert.equal(capturedNewSessionParams.mcpServers.length, 1, 'expected 1 injected codetracer-ui MCP server');

  const srv = capturedNewSessionParams.mcpServers[0];
  assert.equal(srv.name, 'codetracer-ui');
  assert.ok(typeof srv.command === 'string' && srv.command.length > 0);
  assert.ok(Array.isArray(srv.args) && srv.args.length === 1);
  assert.ok(srv.args[0].endsWith('codetracer_ui_mcp_server.mjs'), 'args[0] must point to codetracer_ui_mcp_server.mjs');
  assert.ok(Array.isArray(srv.env), 'ACP stdio env must be an array of { name, value }');

  const envMap = {};
  for (const e of srv.env) {
    assert.equal(typeof e.name, 'string');
    assert.equal(typeof e.value, 'string');
    envMap[e.name] = e.value;
  }
  assert.ok(envMap.CODETRACER_UI_MCP_URL.startsWith('http://127.0.0.1:'));
  assert.ok(envMap.CODETRACER_UI_MCP_TOKEN.length >= 32);
  assert.equal(envMap.CODETRACER_UI_MCP_SESSION_ID, 'client-session-ui-mcp');

  // Verify HTTP auth rejection (401) and unknown path rejection (404)
  const unauthRes = await httpPostRaw(
    envMap.CODETRACER_UI_MCP_URL + '/rpc',
    {},
    JSON.stringify({ tool: 'codetracer_get_state', arguments: {} })
  );
  assert.equal(unauthRes.statusCode, 401, 'missing Bearer token must return 401');

  const badTokRes = await httpPostRaw(
    envMap.CODETRACER_UI_MCP_URL + '/rpc',
    { Authorization: 'Bearer wrong-token-value' },
    JSON.stringify({ tool: 'codetracer_get_state', arguments: {} })
  );
  assert.equal(badTokRes.statusCode, 401, 'mismatched Bearer token must return 401');

  const notFoundRes = await httpPostRaw(
    envMap.CODETRACER_UI_MCP_URL + '/other',
    { Authorization: 'Bearer ' + envMap.CODETRACER_UI_MCP_TOKEN },
    '{}'
  );
  assert.equal(notFoundRes.statusCode, 404, 'unknown path must return 404');

  // Spawn real codetracer_ui_mcp_server.mjs over stdio using the injected ACP descriptor
  const mcp = createMcpStdioClient(srv);
  try {
    const initResp = await mcp.request('initialize', {
      protocolVersion: '2024-11-05',
      capabilities: {},
      clientInfo: { name: 'codetracer-test-client', version: '1.0.0' }
    });
    assert.equal(initResp.result.protocolVersion, '2024-11-05');
    assert.equal(initResp.result.serverInfo.name, 'codetracer-ui');
    assert.ok(initResp.result.capabilities && initResp.result.capabilities.tools);

    mcp.notify('notifications/initialized', {});

    const pingResp = await mcp.request('ping', {});
    assert.deepEqual(pingResp.result, {});

    const listResp = await mcp.request('tools/list', {});
    const toolNames = listResp.result.tools.map((t) => t.name);
    assert.deepEqual(toolNames, [
      'codetracer_get_state',
      'codetracer_jump_to_value_origin',
      'codetracer_add_tracepoint',
      'codetracer_step_to_tracepoint_row',
      'codetracer_show_evidence',
      'codetracer_re_record_trace'
    ]);
    for (const t of listResp.result.tools) {
      assert.equal(t.inputSchema.type, 'object');
    }

    // Exercise a tools/call round-trip of every listed tool through stdio -> HTTP bridge -> IPC dispatcher -> replyFn
    const cases = [
      { name: 'codetracer_get_state', args: {} },
      { name: 'codetracer_jump_to_value_origin', args: { variable: 'can_settle_insolvent', path: 'src/settlement.nr', line: 40 } },
      { name: 'codetracer_add_tracepoint', args: { path: 'src/settlement.nr', line: 21, expression: 'i, remaining_vault' } },
      { name: 'codetracer_step_to_tracepoint_row', args: { row: 2, path: 'src/settlement.nr', line: 21 } },
      { name: 'codetracer_show_evidence', args: { path: 'src/settlement.nr', line: 40, title: 'Insolvent settlement' } },
      { name: 'codetracer_re_record_trace', args: { projectOnly: false } }
    ];

    for (const tc of cases) {
      const resp = await mcp.request('tools/call', { name: tc.name, arguments: tc.args });
      assert.equal(resp.result.isError, false, tc.name + ' should succeed');
      assert.equal(resp.result.content.length, 1);
      assert.equal(resp.result.content[0].type, 'text');
      const parsed = JSON.parse(resp.result.content[0].text);
      assert.equal(parsed.echoTool, tc.name);
      assert.deepEqual(parsed.echoArgs, tc.args);
      assert.equal(parsed.echoSessionId, 'client-session-ui-mcp');
    }

    // Each listed tool reached the dispatcher once, so a new tool needs a call above.
    assert.deepEqual(dispatchedRequests.map((r) => r.tool), toolNames);

    // Graceful operational error (e.g. no active trace) -> isError: true
    nextToolOutcomeMode = 'error';
    const errResp = await mcp.request('tools/call', {
      name: 'codetracer_jump_to_value_origin',
      arguments: { variable: 'x' }
    });
    assert.equal(errResp.result.isError, true);
    const errBody = JSON.parse(errResp.result.content[0].text);
    assert.equal(errBody.ok, false);
    assert.ok(errBody.error.includes('No active trace'));

    // Timeout guard -> bridge responds 504 -> MCP returns isError: true with timeout details
    nextToolOutcomeMode = 'timeout';
    const timeoutResp = await mcp.request('tools/call', {
      name: 'codetracer_get_state',
      arguments: {}
    });
    assert.equal(timeoutResp.result.isError, true);
    const timeoutBody = JSON.parse(timeoutResp.result.content[0].text);
    assert.equal(timeoutBody.ok, false);
    assert.ok(timeoutBody.error.toLowerCase().includes('timed out'));
  } finally {
    await mcp.close();
  }
    // Regression check for Fix 1: clear test dispatcher and exercise the real
    // default mainWindow.webContents.send path (must not throw ReferenceError
    // on Nim-mangled mainWindow inside real Electron index.js).
    clearDispatcherFn();
    const mwRes = await httpPostRaw(
      envMap.CODETRACER_UI_MCP_URL + '/rpc',
      { Authorization: 'Bearer ' + envMap.CODETRACER_UI_MCP_TOKEN },
      JSON.stringify({ tool: 'codetracer_get_state', arguments: {}, sessionId: 'main-window-direct' })
    );
    assert.equal(mwRes.statusCode, 200, 'default mainWindow dispatch must return 200');
    const mwParsed = JSON.parse(mwRes.body);
    assert.equal(mwParsed.ok, true, 'default mainWindow dispatch must succeed');
    assert.equal(mwParsed.result.viaMainWindow, true);
    assert.equal(mainWindowDispatched.length, 1, 'expected 1 direct mainWindow.webContents.send call');

    // Switch back to custom dispatcher assertions below (already verified via runAssertions)
    console.log('PASS: UI MCP loopback bridge + stdio MCP server integration (mainWindow mangling, auth, every tool, error, timeout)');
})(#)""".}

proc recordDispatched(payload: JsObject): cstring {.importjs: """
((p) => {
  dispatchedRequests.push(p);
  return nextToolOutcomeMode;
})(#)""".}

proc run() {.async.} =
  useUiMcpServerScript(cstring(UiMcpServerScript))
  mainWindow = fakeWindowWithReply(proc(payload: JsObject) =
    let reqId = payload[cstring"requestId"].to(cstring)
    onUiMcpResponse(jsUndefined, js{
      "requestId": reqId,
      "ok": true,
      "result": js{ "viaMainWindow": true }
    })
  )
  acpClient = fakeAcpConnection()
  acpInitialized = true
  uiMcpTimeoutOverrideMs = 200

  uiMcpRequestDispatcher = proc(payload: JsObject): bool =
    let mode = $recordDispatched(payload)
    let reqId = payload[cstring"requestId"].to(cstring)
    let tool = payload[cstring"tool"].to(cstring)
    let args = payload[cstring"arguments"]
    let sid = payload[cstring"sessionId"].to(cstring)
    if mode == "ok":
      onUiMcpResponse(jsUndefined, js{
        "requestId": reqId,
        "ok": true,
        "result": js{
          "echoTool": tool,
          "echoArgs": args,
          "echoSessionId": sid
        }
      })
    elif mode == "error":
      onUiMcpResponse(jsUndefined, js{
        "requestId": reqId,
        "ok": false,
        "error": cstring"No active trace is loaded in CodeTracer."
      })
    # When mode == "timeout", intentionally send no reply so the bridge timeout guard triggers.
    true

  try:
    await onAcpSessionInit(jsUndefined, js{"clientSessionId": cstring"client-session-ui-mcp"})
    await runAssertions(proc() = uiMcpRequestDispatcher = nil)
  finally:
    uiMcpRequestDispatcher = nil
    uiMcpTimeoutOverrideMs = 0
    stopUiMcpBridge()

proc checkRun(future: Future[void]) {.importjs: """(#).then(
  () => console.log('[OK] the UI MCP bridge and its stdio server answer every tool, refuse bad tokens and time out'),
  error => { console.error(error);
             console.log('[FAILED] the UI MCP bridge and its stdio server answer every tool, refuse bad tokens and time out');
             process.exitCode = 1; })""".}
checkRun(run())
