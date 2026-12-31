## Unit tests for `viewmodel/agent_ui_mcp_config.nim` and MCP/ACP deduplication
## in `ui/agent_trace_sync.nim`. They are portable and run on all three backends.
## The native host's case is `test_agent_ui_mcp_config_native.nim`: it needs
## `host/native_agent_host`, whose live worker runs on a `Thread`, which a
## wasm32 build (`--threads:off`) does not have.

import std/[json, unittest]

when defined(js):
  import std/jsffi

import ../../agent_ui_mcp_config
import ../../../ui/agent_trace_sync


suite "FDR-4.5: shared ACP stdio mcpServers descriptor and deduplication":
  test "buildUiMcpServerEntry emits official ACP stdio shape":
    let cfg = UiMcpServerConfig(
      serverName: CodetracerUiMcpServerName,
      nodeCommand: "/usr/bin/node",
      scriptPath: "/app/src/codetracer_ui_mcp_server.mjs",
      bridgeUrl: "http://127.0.0.1:41234",
      authToken: "deadbeef0123456789",
      sessionId: "agent-session-0",
      extraEnv: @[UiMcpEnvEntry(name: "ELECTRON_RUN_AS_NODE", value: "1")],
    )
    check cfg.isConfigured()

    let entry = buildUiMcpServerEntry(cfg)
    check entry.kind == JObject
    check entry["name"].getStr() == "codetracer-ui"
    check entry["command"].getStr() == "/usr/bin/node"
    check entry["args"].kind == JArray
    check entry["args"].len == 1
    check entry["args"][0].getStr() == "/app/src/codetracer_ui_mcp_server.mjs"
    check entry["env"].kind == JArray
    check entry["env"].len == 4
    check entry["env"][0] == %*{"name": CodetracerUiMcpUrlEnv, "value": "http://127.0.0.1:41234"}
    check entry["env"][1] == %*{"name": CodetracerUiMcpTokenEnv, "value": "deadbeef0123456789"}
    check entry["env"][2] == %*{"name": CodetracerUiMcpSessionIdEnv, "value": "agent-session-0"}
    check entry["env"][3] == %*{"name": "ELECTRON_RUN_AS_NODE", "value": "1"}

    let arr = buildUiMcpServersArray(cfg)
    check arr.kind == JArray
    check arr.len == 1
    check arr[0] == entry

  test "unconfigured descriptor produces empty mcpServers array":
    let emptyCfg = UiMcpServerConfig()
    check not emptyCfg.isConfigured()
    check buildUiMcpServersArray(emptyCfg) == newJArray()

    let partialCfg = UiMcpServerConfig(
      scriptPath: "/app/codetracer_ui_mcp_server.mjs",
      bridgeUrl: "http://127.0.0.1:1234",
    )
    check not partialCfg.isConfigured()
    check buildUiMcpServersArray(partialCfg) == newJArray()

  test "canonicalizes all 6 UI MCP tool names and timeout budgets":
    check CodetracerUiMcpTools.len == 6
    check canonicalUiMcpToolName("codetracer_get_state") == ToolGetState
    check canonicalUiMcpToolName("Tool: codetracer-ui/codetracer_get_state") == ToolGetState
    check canonicalUiMcpToolName("mcp__codetracer-ui__codetracer_jump_to_value_origin") == ToolJumpToValueOrigin
    check canonicalUiMcpToolName("codetracer-ui/codetracer_add_tracepoint") == ToolAddTracepoint
    check canonicalUiMcpToolName("codetracer-ui:codetracer_step_to_tracepoint_row") == ToolStepToTracepointRow
    check canonicalUiMcpToolName("codetracer_re_record_trace()") == ToolReRecordTrace
    check canonicalUiMcpToolName("mcp__codetracer-ui__codetracer_show_evidence") == ToolShowEvidence
    check canonicalUiMcpToolName("read_file") == ""

    # Real codex-acp wraps MCP arguments inside `{ server, tool, arguments }`
    let wrapped = parseAgentDebuggerCommand(
      "Tool: codetracer-ui/codetracer_add_tracepoint",
      """{"server":"codetracer-ui","tool":"codetracer_add_tracepoint","arguments":{"path":"src/settlement.nr","line":21,"expression":"remaining_vault"}}""")
    check wrapped.kind == adaAddTracepoint
    check wrapped.path == "src/settlement.nr"
    check wrapped.line == 21
    check wrapped.expression == "remaining_vault"
    check commandFingerprint(wrapped) == "settlement.nr:21"

    check isUiMcpToolName("mcp__codetracer-ui__codetracer_get_state")
    check not isUiMcpToolName("bash")

    check uiMcpToolTimeoutMs(ToolGetState) == DefaultUiMcpToolTimeoutMs
    check uiMcpToolTimeoutMs(ToolAddTracepoint) == DefaultUiMcpToolTimeoutMs
    check uiMcpToolTimeoutMs(ToolReRecordTrace) == ReRecordUiMcpToolTimeoutMs
    check uiMcpToolTimeoutMs(ToolShowEvidence) == DefaultUiMcpToolTimeoutMs

  test "deduplicator prevents double execution whether MCP arrives before or after ACP notification":
    var dedup = initUiMcpCallDeduplicator(windowMs = 5_000)
    var nowMs: int64 = 10_000
    var scheduled: seq[proc()] = @[]
    var executed: seq[string] = @[]

    let hooks = AgentTraceSyncHooks(
      hasActiveTrace: proc(): bool = true,
      shouldSkip: proc(cmd: AgentDebuggerCommand): bool =
        wasRecentlyExecutedByMcp(dedup, $cmd.kind, commandFingerprint(cmd), nowMs),
      schedule: proc(delayMs: int; action: proc()) =
        scheduled.add(action),
      onAddTracepoint: proc(cmd: AgentDebuggerCommand): bool =
        executed.add("tp:" & cmd.path & ":" & $cmd.line)
        true,
      onJumpToValueOrigin: proc(cmd: AgentDebuggerCommand): bool =
        executed.add("origin:" & cmd.variable)
        true,
    )

    # Case A: MCP bridge executed FIRST, then ACP notification arrives.
    let tpCmd = parseAgentDebuggerCommand(
      "mcp__codetracer-ui__codetracer_add_tracepoint",
      """{"path":"src/settlement.nr","line":21,"expression":"remaining_vault"}""")
    recordMcpExecution(dedup, ToolAddTracepoint, commandFingerprint(tpCmd), nowMs)
    check not dispatchAgentDebuggerCommand(tpCmd, hooks)
    check scheduled.len == 0
    check executed.len == 0

    # Case B: ACP notification arrives FIRST (schedules 400ms beat), then MCP
    # bridge executes 5ms later before the timer fires -> timer skips cleanly.
    let originCmd = parseAgentDebuggerCommand(
      "codetracer_jump_to_value_origin",
      """{"variable":"can_settle_insolvent","delayMs":400}""")
    check dispatchAgentDebuggerCommand(originCmd, hooks)
    check scheduled.len == 1
    nowMs += 5
    recordMcpExecution(dedup, ToolJumpToValueOrigin, commandFingerprint(originCmd), nowMs)
    nowMs += 395
    scheduled[0]()
    check executed.len == 0

    # Case C: After TTL expires (or for a mock-agent scenario that never calls
    # the MCP bridge), legacy ACP notification sync executes normally.
    nowMs += 6_000
    let legacyCmd = parseAgentDebuggerCommand(
      "jump_to_value_origin(\"total_fees\")",
      """{"variable":"total_fees","delayMs":400}""")
    check dispatchAgentDebuggerCommand(legacyCmd, hooks)
    check scheduled.len == 2
    scheduled[1]()
    check executed == @["origin:total_fees"]

  test "resolveJumpTargetPath and shouldQueryOriginChain regressions":
    check resolveJumpTargetPath("src/settlement.nr", "/tmp/demo/project") == "/tmp/demo/project/src/settlement.nr"
    check resolveJumpTargetPath("./src/settlement.nr", "/tmp/demo/project/") == "/tmp/demo/project/src/settlement.nr"
    check resolveJumpTargetPath("/abs/path/main.nr", "/tmp/demo/project") == "/abs/path/main.nr"
    check resolveJumpTargetPath("src/main.nr", "") == "src/main.nr"
    check resolveJumpTargetPath("   ", "/tmp/demo/project") == ""

    # Explicit path+line jump must not query CtOriginChain (avoids opening an empty Origin drawer over Agent Activity).
    let explicitJump = parseAgentDebuggerCommand(
      "codetracer_jump_to_value_origin",
      """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":40}""")
    check not shouldQueryOriginChain(explicitJump)
    let varOnlyJump = parseAgentDebuggerCommand(
      "codetracer_jump_to_value_origin",
      """{"variable":"can_settle_insolvent"}""")
    check shouldQueryOriginChain(varOnlyJump)

  when defined(js):
    test "JS BigInt timestamp arithmetic and null stop.location guard":
      proc jsNowBigInt(): int64 {.importjs: "BigInt(Date.now())".}
      proc jsNowFloat(): float {.importjs: "Date.now()".}
      proc stopLocTicks(stopObj: JsObject): int {.importjs: """
((s) => (s && s.location && typeof s.location.rrTicks === 'number') ? s.location.rrTicks : 0)(#)
""".}
      proc mkNullLocStop(): JsObject {.importjs: "({ event: 7, rrTicks: 42 })".}
      proc mkExplicitNullLocStop(): JsObject {.importjs: "({ event: 7, rrTicks: 42, location: null })".}
      proc mkValidLocStop(): JsObject {.importjs: "({ event: 7, rrTicks: 42, location: { rrTicks: 99 } })".}

      # BigInt(Date.now()) must interoperate cleanly with int64 deduplicator TTL without BigInt/Number TypeError.
      var jsDedup = initUiMcpCallDeduplicator(windowMs = 10_000)
      let t0 = jsNowBigInt()
      let t1 = t0 + 5_000'i64
      recordMcpExecution(jsDedup, ToolAddTracepoint, "settlement.nr:21", t0)
      check wasRecentlyExecutedByMcp(jsDedup, ToolAddTracepoint, "settlement.nr:21", t1)
      check not wasRecentlyExecutedByMcp(jsDedup, ToolAddTracepoint, "settlement.nr:21", t0 + 24_000'i64)

      # Float deadline arithmetic must stay plain JS Number without BigInt mixing.
      let deadline = jsNowFloat() + 24_000.0
      check deadline > jsNowFloat()

      # Noir tracepoint stops omitting `location` must return 0 instead of throwing TypeError.
      check stopLocTicks(mkNullLocStop()) == 0
      check stopLocTicks(mkExplicitNullLocStop()) == 0
      check stopLocTicks(mkValidLocStop()) == 99
