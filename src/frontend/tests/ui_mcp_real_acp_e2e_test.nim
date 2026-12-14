## FDR-4.5 Live Real-ACP-Agent E2E Proof:
## Drives the REAL production `acp_ipc.nim` (`onAcpSessionInit` + `onAcpPrompt`)
## against the REAL `codex-acp` binary (configured via `CODETRACER_AGENT_ACP_COMMAND`
## with an isolated temp `CODEX_HOME` pointing at a local loopback mock OpenAI
## Responses API server — zero external network, zero user credentials):
##
##   acp_ipc.nim (production)
##     --> spawns real `codex-acp` over stdio ACP
##     --> injects official ACP stdio `mcpServers` via `ui_mcp_bridge.nim`
##   real `codex-acp`
##     --> spawns real `codetracer_ui_mcp_server.mjs` over stdio MCP
##     --> discovers all 5 `codetracer_*` tools via MCP `tools/list`
##     --> calls `codetracer_get_state` and `codetracer_add_tracepoint`
##   real `codetracer_ui_mcp_server.mjs`
##     --> authenticated HTTP POST /rpc to real `ui_mcp_bridge.nim`
##     --> correlated `onUiMcpResponse` returns live trace state & tracepoint rows
##   real `codex-acp`
##     --> receives tool outputs, completes turn with `stopReason: "end_turn"`

include ../index/ipc_subsystems/acp_ipc

{.emit: """
const assert = require('node:assert/strict');
const http = require('node:http');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const ipcSent = [];
const bridgeRpcCalls = [];
const discoveredToolSets = [];
const receivedToolOutputs = [];
let mockLlmServer = null;
let tempCodexHome = null;

function startMockResponsesServer() {
  let reqNum = 0;
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      reqNum += 1;
      const raw = Buffer.concat(chunks).toString('utf8');
      let body = {};
      try { body = JSON.parse(raw); } catch (e) {}

      if (Array.isArray(body.tools)) {
        const names = body.tools.map((t) => t.name || (t.function && t.function.name) || t.type);
        discoveredToolSets.push(names);
      }
      if (Array.isArray(body.input)) {
        for (const item of body.input) {
          if (item && item.type === 'function_call_output') {
            receivedToolOutputs.push(item);
          }
        }
      }

      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        'Cache-Control': 'no-cache',
        Connection: 'keep-alive'
      });

      const writeEvents = (events) => {
        for (const ev of events) {
          res.write('event: ' + ev.type + '\ndata: ' + JSON.stringify(ev) + '\n\n');
        }
        res.end();
      };

      const latestTools = discoveredToolSets.length > 0 ? discoveredToolSets[discoveredToolSets.length - 1] : [];

      if (reqNum === 1) {
        const getStateTool = latestTools.find((n) => n && n.includes('codetracer_get_state')) ||
          'mcp__codetracer-ui__codetracer_get_state';
        const item = {
          id: 'fc_e2e_1',
          type: 'function_call',
          status: 'completed',
          call_id: 'call_e2e_get_state',
          name: getStateTool,
          arguments: '{}'
        };
        writeEvents([
          { type: 'response.created', response: { id: 'resp_e2e_1', status: 'in_progress', output: [] } },
          { type: 'response.output_item.added', output_index: 0, item: Object.assign({}, item, { status: 'in_progress', arguments: '' }) },
          { type: 'response.function_call_arguments.delta', item_id: item.id, output_index: 0, delta: '{}' },
          { type: 'response.function_call_arguments.done', item_id: item.id, output_index: 0, arguments: '{}' },
          { type: 'response.output_item.done', output_index: 0, item },
          { type: 'response.completed', response: { id: 'resp_e2e_1', status: 'completed', output: [item], usage: { input_tokens: 10, output_tokens: 5, total_tokens: 15 } } }
        ]);
      } else if (reqNum === 2) {
        const addTpTool = latestTools.find((n) => n && n.includes('codetracer_add_tracepoint')) ||
          'mcp__codetracer-ui__codetracer_add_tracepoint';
        const tpArgs = JSON.stringify({ path: 'src/settlement.nr', line: 21, expression: 'log(i, remaining_vault)' });
        const item = {
          id: 'fc_e2e_2',
          type: 'function_call',
          status: 'completed',
          call_id: 'call_e2e_add_tp',
          name: addTpTool,
          arguments: tpArgs
        };
        writeEvents([
          { type: 'response.created', response: { id: 'resp_e2e_2', status: 'in_progress', output: [] } },
          { type: 'response.output_item.added', output_index: 0, item: Object.assign({}, item, { status: 'in_progress', arguments: '' }) },
          { type: 'response.function_call_arguments.delta', item_id: item.id, output_index: 0, delta: tpArgs },
          { type: 'response.function_call_arguments.done', item_id: item.id, output_index: 0, arguments: tpArgs },
          { type: 'response.output_item.done', output_index: 0, item },
          { type: 'response.completed', response: { id: 'resp_e2e_2', status: 'completed', output: [item], usage: { input_tokens: 20, output_tokens: 10, total_tokens: 30 } } }
        ]);
      } else {
        const text = 'Verified live state at src/settlement.nr:40 and evaluated tracepoint at line 21 with 2 rows.';
        const item = {
          id: 'msg_e2e_final',
          type: 'message',
          status: 'completed',
          role: 'assistant',
          content: [{ type: 'output_text', text }]
        };
        writeEvents([
          { type: 'response.created', response: { id: 'resp_e2e_3', status: 'in_progress', output: [] } },
          { type: 'response.output_item.added', output_index: 0, item: Object.assign({}, item, { status: 'in_progress', content: [] }) },
          { type: 'response.output_text.delta', item_id: item.id, output_index: 0, content_index: 0, delta: text },
          { type: 'response.output_item.done', output_index: 0, item },
          { type: 'response.completed', response: { id: 'resp_e2e_3', status: 'completed', output: [item], usage: { input_tokens: 30, output_tokens: 15, total_tokens: 45 } } }
        ]);
      }
    });
  });

  return new Promise((resolve, reject) => {
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      mockLlmServer = server;
      resolve(server.address().port);
    });
  });
}

function setupCodexEnv(codexBin, mockPort) {
  tempCodexHome = fs.mkdtempSync(path.join(os.tmpdir(), 'ct-ui-mcp-codex-e2e-'));
  fs.writeFileSync(path.join(tempCodexHome, 'config.toml'), [
    'model = "gpt-5"',
    'model_provider = "localmock"',
    '',
    '[model_providers.localmock]',
    'name = "Local Mock"',
    'base_url = "http://127.0.0.1:' + mockPort + '/v1"',
    'env_key = "OPENAI_API_KEY"',
    'wire_api = "responses"',
    ''
  ].join('\n'));
  process.env.CODEX_HOME = tempCodexHome;
  process.env.OPENAI_API_KEY = 'sk-local-mock-e2e-only';
  process.env.CODETRACER_AGENT_ACP_COMMAND = codexBin;
  process.env.CODETRACER_AGENT_ACP_ARGS = '';
}

function cleanupEnvAndServers(childProc) {
  try { if (childProc && typeof childProc.kill === 'function') childProc.kill('SIGTERM'); } catch (e) {}
  try { if (mockLlmServer) mockLlmServer.close(); } catch (e) {}
  try { if (tempCodexHome) fs.rmSync(tempCodexHome, { recursive: true, force: true }); } catch (e) {}
}
""".}

proc fakeWindow(): JsObject {.importjs: "({webContents: {send: (ch, payload) => ipcSent.push({ ch, payload })}})".}
proc startMockLlm(): Future[int] {.importjs: "startMockResponsesServer()".}
proc configureCodexEnv(binPath: cstring; port: int) {.importjs: "setupCodexEnv(#, #)".}
proc cleanupAll(childProc: JsObject) {.importjs: "cleanupEnvAndServers(#)".}
proc recordBridgeCall(payload: JsObject) {.importjs: "bridgeRpcCalls.push(#)".}
proc getEnvOrDefault(name, fallback: cstring): cstring {.importjs: "(process.env[#] || #)".}

proc verifyE2eAssertions() {.importjs: """
(() => {
  // 1. Real codex-acp must have discovered all 5 codetracer_* MCP tools from codetracer_ui_mcp_server.mjs
  assert.ok(discoveredToolSets.length >= 3, 'expected 3 LLM turns (get_state -> add_tracepoint -> final)');
  const firstTools = discoveredToolSets[0];
  for (const expected of [
    'codetracer_get_state',
    'codetracer_jump_to_value_origin',
    'codetracer_add_tracepoint',
    'codetracer_step_to_tracepoint_row',
    'codetracer_re_record_trace'
  ]) {
    assert.ok(
      firstTools.some((name) => typeof name === 'string' && name.includes(expected)),
      'real codex-acp must discover MCP tool ' + expected + '; got: ' + JSON.stringify(firstTools)
    );
  }

  // 2. Real codex-acp must have executed both tools/call round-trips through stdio -> HTTP bridge -> dispatcher
  assert.equal(bridgeRpcCalls.length, 2, 'expected 2 real UI MCP bridge RPC calls');
  assert.equal(bridgeRpcCalls[0].tool, 'codetracer_get_state');
  assert.equal(bridgeRpcCalls[0].sessionId, 'e2e-client-session-1');
  assert.equal(bridgeRpcCalls[1].tool, 'codetracer_add_tracepoint');
  assert.equal(bridgeRpcCalls[1].arguments.path, 'src/settlement.nr');
  assert.equal(bridgeRpcCalls[1].arguments.line, 21);
  assert.equal(bridgeRpcCalls[1].arguments.expression, 'log(i, remaining_vault)');

  // 3. Tool outputs must have round-tripped back into codex-acp's subsequent LLM turn
  const joinedOutputs = receivedToolOutputs.map((o) => String(o.output || '')).join('\n');
  assert.ok(joinedOutputs.includes('check_solvency'), 'codetracer_get_state result must reach codex-acp LLM context');
  assert.ok(joinedOutputs.includes('remaining_vault'), 'codetracer_add_tracepoint result must reach codex-acp LLM context');

  // 4. Production acp_ipc.nim IPC forwarding assertions
  const readyMsgs = ipcSent.filter((m) => m.ch === 'CODETRACER::acp-session-ready');
  assert.equal(readyMsgs.length, 1, 'expected 1 acp-session-ready');

  const finalMsgs = ipcSent.filter((m) => m.ch === 'CODETRACER::acp-receive-response' && m.payload && m.payload.stopReason);
  assert.equal(finalMsgs.length, 1, 'expected 1 final acp-receive-response with stopReason');
  assert.equal(finalMsgs[0].payload.stopReason, 'end_turn');

  const textChunks = ipcSent
    .filter((m) => m.ch === 'CODETRACER::acp-receive-response' && m.payload && typeof m.payload.content === 'string')
    .map((m) => m.payload.content)
    .join('');
  assert.ok(textChunks.includes('src/settlement.nr:40'), 'expected final agent message text to stream through acp_ipc');

  const bogusDiffs = ipcSent.filter((m) => m.ch === 'CODETRACER::acp-render-diff');
  assert.equal(bogusDiffs.length, 0, 'MCP debugger tool calls must not emit bogus render-diff IPC');
  const bogusReloads = ipcSent.filter((m) => m.ch === 'CODETRACER::reload-file');
  assert.equal(bogusReloads.length, 0, 'MCP debugger tool calls must not emit bogus reload-file IPC');

  console.log('PASS: LIVE real codex-acp E2E via production acp_ipc + ui_mcp_bridge + codetracer_ui_mcp_server.mjs (all 5 tools discovered, 2 live tools/call executed)');
})()""".}

proc run() {.async.} =
  let codexBin = getEnvOrDefault(
    cstring"CODETRACER_E2E_CODEX_ACP_BIN",
    cstring"/nix/store/sxnvn1p0q5m9kqrj5s51mhih1iy5ks1f-codex-acp-0.9.2/bin/codex-acp")

  mainWindow = fakeWindow()
  let mockPort = await startMockLlm()
  configureCodexEnv(codexBin, mockPort)

  uiMcpRequestDispatcher = proc(payload: JsObject): bool =
    recordBridgeCall(payload)
    let reqId = payload[cstring"requestId"].to(cstring)
    let tool = $payload[cstring"tool"].to(cstring)
    if tool == ToolGetState:
      onUiMcpResponse(jsUndefined, js{
        "requestId": reqId,
        "ok": true,
        "result": js{
          "hasActiveTrace": true,
          "activeFile": cstring"src/settlement.nr",
          "currentLocation": js{
            "path": cstring"src/settlement.nr",
            "line": 40,
            "functionName": cstring"check_solvency"
          },
          "locals": @[
            js{"name": cstring"can_settle_insolvent", "value": cstring"true"}
          ]
        }
      })
    elif tool == ToolAddTracepoint:
      onUiMcpResponse(jsUndefined, js{
        "requestId": reqId,
        "ok": true,
        "result": js{
          "path": cstring"src/settlement.nr",
          "line": 21,
          "expression": cstring"log(i, remaining_vault)",
          "resultCount": 2,
          "rows": @[
            js{"row": 0, "iteration": 0, "values": js{"i": cstring"0", "remaining_vault": cstring"1000"}},
            js{"row": 1, "iteration": 1, "values": js{"i": cstring"1", "remaining_vault": cstring"21888242871839275222246405745257275088548364400416034343698204186575808495367"}}
          ]
        }
      })
    else:
      onUiMcpResponse(jsUndefined, js{
        "requestId": reqId,
        "ok": true,
        "result": js{"tool": cstring(tool)}
      })
    true

  try:
    await onAcpSessionInit(jsUndefined, js{"clientSessionId": cstring"e2e-client-session-1"})
    let acpSid = acpSessionForClient(cstring"e2e-client-session-1")
    doAssert acpSid.len > 0, "expected real codex-acp sessionId after onAcpSessionInit"
    await onAcpPrompt(jsUndefined, js{
      "clientSessionId": cstring"e2e-client-session-1",
      "sessionId": acpSid,
      "text": cstring"Inspect live CodeTracer state and add a tracepoint at src/settlement.nr:21."
    })
    verifyE2eAssertions()
  finally:
    uiMcpRequestDispatcher = nil
    stopUiMcpBridge()
    cleanupAll(acpProcess)

proc checkRun(future: Future[void]) {.
  importjs: "(#).catch(error => { console.error(error); process.exitCode = 1; })".}
checkRun(run())
