## GAP-1 unit test: `CODETRACER_AGENT_ACP_COMMAND` / `CODETRACER_AGENT_ACP_ARGS`
## launch resolution and `rawInput` / `rawInputJson` forwarding through
## `acp_ipc.nim` for both `tool_call` and `tool_call_update` notifications.
include ../index/ipc_subsystems/acp_ipc

{.emit: """
const assert = require('node:assert/strict');
const forwarded = [];
""".}

proc fakeWindow(): JsObject {.importjs: "({webContents: {send: (...args) => forwarded.push(args)}})".}
proc drainEvents(): Future[void] {.importjs: "new Promise(resolve => setImmediate(() => setImmediate(resolve)))".}
proc invokeUpdate(params: JsObject): Future[void] =
  jsAsFunction[proc(params: JsObject): Future[void]](handleSessionUpdate)(params)

proc run() {.async.} =
  # 1. Default launch config when env vars are empty/whitespace
  let defCfg = resolveAcpLaunchConfig("", "   ")
  doAssert $defCfg.cmd == "codex-acp"
  doAssert defCfg.args.len == 0

  # 2. Override command + whitespace-separated args (matching native_agent_host.nim)
  let wsCfg = resolveAcpLaunchConfig(
    "/opt/agent-harbor/target/debug/mock-agent",
    "--scenario /tmp/nimdemo-script/zk_settle_scene2.yaml --disable-follower --grace-period-ms 2000")
  doAssert $wsCfg.cmd == "/opt/agent-harbor/target/debug/mock-agent"
  doAssert wsCfg.args.len == 5
  doAssert $wsCfg.args[0] == "--scenario"
  doAssert $wsCfg.args[1] == "/tmp/nimdemo-script/zk_settle_scene2.yaml"
  doAssert $wsCfg.args[2] == "--disable-follower"
  doAssert $wsCfg.args[3] == "--grace-period-ms"
  doAssert $wsCfg.args[4] == "2000"

  # 3. Quoted path with spaces
  let quotedCfg = resolveAcpLaunchConfig(
    "  /usr/local/bin/mock-agent  ",
    "--scenario \"/tmp/noir demo/zk settle.yaml\" --disable-follower")
  doAssert $quotedCfg.cmd == "/usr/local/bin/mock-agent"
  doAssert quotedCfg.args.len == 3
  doAssert $quotedCfg.args[1] == "/tmp/noir demo/zk settle.yaml"
  doAssert $quotedCfg.args[2] == "--disable-follower"

  # 4. JSON array args
  let jsonCfg = resolveAcpLaunchConfig(
    "/usr/local/bin/mock-agent",
    """["--scenario", "/tmp/zk settle.yaml", "--disable-follower"]""")
  doAssert $jsonCfg.cmd == "/usr/local/bin/mock-agent"
  doAssert jsonCfg.args.len == 3
  doAssert $jsonCfg.args[0] == "--scenario"
  doAssert $jsonCfg.args[1] == "/tmp/zk settle.yaml"
  doAssert $jsonCfg.args[2] == "--disable-follower"

  # 5. rawInput forwarding on tool_call and tool_call_update
  mainWindow = fakeWindow()
  clientSessionIdsByAcp[cstring"acp-s1"] = cstring"client-s1"
  saveSessionState(cstring"acp-s1", SessionState(
    activePrompt: true, currentMessageId: cstring"msg-42"))

  await invokeUpdate(js{
    "sessionId": cstring"acp-s1",
    "update": js{
      "sessionUpdate": cstring"tool_call",
      "toolCallId": cstring"ct-origin-1",
      "title": cstring("🔍 jump_to_value_origin(\"can_settle_insolvent\")"),
      "rawInput": js{
        "variable": cstring"can_settle_insolvent",
        "path": cstring"src/main.nr",
        "line": 31,
        "delayMs": 400
      }
    }
  })
  await invokeUpdate(js{
    "sessionId": cstring"acp-s1",
    "update": js{
      "sessionUpdate": cstring"tool_call_update",
      "toolCallId": cstring"ct-origin-1",
      "title": cstring("🔍 jump_to_value_origin(\"can_settle_insolvent\")"),
      "status": cstring"completed",
      "rawInput": js{
        "variable": cstring"can_settle_insolvent",
        "path": cstring"src/main.nr",
        "line": 31,
        "delayMs": 400
      }
    }
  })
  await invokeUpdate(js{
    "sessionId": cstring"acp-s1",
    "update": js{
      "sessionUpdate": cstring"tool_call",
      "toolCallId": cstring"ct-tp-1",
      "title": cstring"add_tracepoint",
      "rawInput": js{
        "path": cstring"src/settlement.nr",
        "line": 21,
        "expression": cstring"i, note.amount, remaining_vault, remaining_vault as u64",
        "delayMs": 400
      }
    }
  })
  await drainEvents()

  {.emit: """
  const toolCalls = forwarded.filter(item => item[0] === 'CODETRACER::acp-tool-call');
  const toolUpdates = forwarded.filter(item => item[0] === 'CODETRACER::acp-tool-call-update');
  const diffs = forwarded.filter(item => item[0] === 'CODETRACER::acp-render-diff');
  const reloads = forwarded.filter(item => item[0] === 'CODETRACER::reload-file');

  assert.equal(toolCalls.length, 2, 'expected 2 acp-tool-call forwards');
  assert.equal(toolCalls[0][1].toolCallId, 'ct-origin-1');
  assert.equal(toolCalls[0][1].rawInput.variable, 'can_settle_insolvent');
  assert.equal(toolCalls[0][1].rawInput.line, 31);
  assert.deepEqual(JSON.parse(toolCalls[0][1].rawInputJson), {
    variable: 'can_settle_insolvent',
    path: 'src/main.nr',
    line: 31,
    delayMs: 400
  });

  assert.equal(toolCalls[1][1].toolCallId, 'ct-tp-1');
  assert.equal(toolCalls[1][1].rawInput.expression, 'i, note.amount, remaining_vault, remaining_vault as u64');
  assert.equal(JSON.parse(toolCalls[1][1].rawInputJson).line, 21);

  assert.equal(toolUpdates.length, 1, 'expected 1 acp-tool-call-update forward');
  assert.equal(toolUpdates[0][1].toolCallId, 'ct-origin-1');
  assert.equal(toolUpdates[0][1].status, 'completed');
  assert.equal(toolUpdates[0][1].rawInput.variable, 'can_settle_insolvent');
  assert.equal(JSON.parse(toolUpdates[0][1].rawInputJson).path, 'src/main.nr');

  assert.equal(diffs.length, 0, 'debugger tool_call_update must not emit bogus render-diff');
  assert.equal(reloads.length, 0, 'debugger tool_call_update must not emit bogus reload-file');
  console.log('PASS: ACP env launch config & rawInput forwarding');
  """.}

proc checkRun(future: Future[void]) {.
  importjs: "(#).catch(error => { console.error(error); process.exitCode = 1; })".}
checkRun(run())
