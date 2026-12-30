## viewmodel/agent_ui_mcp_config.nim — Shared pure ACP stdio MCP server
## descriptor and tool/deduplication helpers for CodeTracer UI control.
##
## Pure Nim (C + JS, zero Electron/DOM/I/O imports) so both:
##   * `src/frontend/index/ipc_subsystems/acp_ipc.nim` (Electron / NodeJS), and
##   * `src/frontend/viewmodel/host/native_agent_host.nim` (GPUI / TUI / C)
## construct the exact same official ACP stdio `mcpServers` entry:
##
##   {
##     "name": "codetracer-ui",
##     "command": "<node-or-electron-run-as-node>",
##     "args": ["<path/to/codetracer_ui_mcp_server.mjs>"],
##     "env": [
##       { "name": "CODETRACER_UI_MCP_URL", "value": "http://127.0.0.1:<port>" },
##       { "name": "CODETRACER_UI_MCP_TOKEN", "value": "<hex-token>" },
##       { "name": "CODETRACER_UI_MCP_SESSION_ID", "value": "<session-id>" }
##     ]
##   }

import std/[json, strutils]

const
  CodetracerUiMcpServerName* = "codetracer-ui"
  CodetracerUiMcpServerScript* = "codetracer_ui_mcp_server.mjs"

  CodetracerUiMcpUrlEnv* = "CODETRACER_UI_MCP_URL"
  CodetracerUiMcpTokenEnv* = "CODETRACER_UI_MCP_TOKEN"
  CodetracerUiMcpSessionIdEnv* = "CODETRACER_UI_MCP_SESSION_ID"
  CodetracerUiMcpScriptEnv* = "CODETRACER_UI_MCP_SERVER_SCRIPT"
  CodetracerUiMcpNodeEnv* = "CODETRACER_UI_MCP_NODE"

  ToolGetState* = "codetracer_get_state"
  ToolJumpToValueOrigin* = "codetracer_jump_to_value_origin"
  ToolAddTracepoint* = "codetracer_add_tracepoint"
  ToolStepToTracepointRow* = "codetracer_step_to_tracepoint_row"
  ToolReRecordTrace* = "codetracer_re_record_trace"
  ToolShowEvidence* = "codetracer_show_evidence"

  CodetracerUiMcpTools* = [
    ToolGetState,
    ToolJumpToValueOrigin,
    ToolAddTracepoint,
    ToolStepToTracepointRow,
    ToolReRecordTrace,
    ToolShowEvidence,
  ]

  DefaultUiMcpToolTimeoutMs* = 15_000
  ReRecordUiMcpToolTimeoutMs* = 30_000
  DefaultUiMcpDedupWindowMs* = 10_000

type
  UiMcpEnvEntry* = object
    name*: string
    value*: string

  UiMcpServerConfig* = object
    serverName*: string
    nodeCommand*: string
    scriptPath*: string
    bridgeUrl*: string
    authToken*: string
    sessionId*: string
    extraEnv*: seq[UiMcpEnvEntry]

  UiMcpDedupEntry* = object
    canonicalTool*: string
    fingerprint*: string
    timestampMs*: int64

  UiMcpCallDeduplicator* = object
    windowMs*: int64
    entries*: seq[UiMcpDedupEntry]

proc isConfigured*(cfg: UiMcpServerConfig): bool =
  ## True when the minimum fields required to spawn the stdio MCP server and
  ## authenticate against the loopback bridge are present.
  cfg.scriptPath.strip().len > 0 and
    cfg.bridgeUrl.strip().len > 0 and
    cfg.authToken.strip().len > 0

proc buildUiMcpServerEntry*(cfg: UiMcpServerConfig): JsonNode =
  ## Build a single official ACP stdio `mcpServers` entry:
  ## `{ "name": ..., "command": ..., "args": [...], "env": [{ "name": ..., "value": ... }] }`.
  let name =
    if cfg.serverName.strip().len > 0: cfg.serverName.strip()
    else: CodetracerUiMcpServerName
  let command =
    if cfg.nodeCommand.strip().len > 0: cfg.nodeCommand.strip()
    else: "node"

  var envArr = newJArray()
  var seenNames: seq[string] = @[]

  proc addEnv(envName, envVal: string) =
    let k = envName.strip()
    if k.len == 0 or k in seenNames:
      return
    seenNames.add(k)
    envArr.add(%*{
      "name": k,
      "value": envVal,
    })

  addEnv(CodetracerUiMcpUrlEnv, cfg.bridgeUrl.strip())
  addEnv(CodetracerUiMcpTokenEnv, cfg.authToken.strip())
  if cfg.sessionId.strip().len > 0:
    addEnv(CodetracerUiMcpSessionIdEnv, cfg.sessionId.strip())
  for extra in cfg.extraEnv:
    addEnv(extra.name, extra.value)

  %*{
    "name": name,
    "command": command,
    "args": [cfg.scriptPath.strip()],
    "env": envArr,
  }

proc buildUiMcpServersArray*(cfg: UiMcpServerConfig): JsonNode =
  ## Return `[buildUiMcpServerEntry(cfg)]` when `cfg` is configured, else `[]`.
  result = newJArray()
  if cfg.isConfigured():
    result.add(buildUiMcpServerEntry(cfg))

proc canonicalUiMcpToolName*(rawName: string): string =
  ## Normalize a plain or MCP-prefixed tool name (e.g.
  ## `codetracer_add_tracepoint`, `mcp__codetracer-ui__codetracer_add_tracepoint`,
  ## `codetracer-ui/codetracer_get_state`) to its canonical `codetracer_*` name,
  ## or `""` when it is not one of the CodeTracer UI MCP tools.
  let trimmed = rawName.strip()
  if trimmed.len == 0:
    return ""
  let parenIdx = trimmed.find('(')
  let base = (if parenIdx >= 0: trimmed[0 ..< parenIdx] else: trimmed).strip().toLowerAscii()
  for tool in CodetracerUiMcpTools:
    if base == tool or base.endsWith("__" & tool) or
       base.endsWith("/" & tool) or base.endsWith(":" & tool) or
       base.endsWith("." & tool) or base.endsWith(" " & tool):
      return tool
  ""

proc isUiMcpToolName*(rawName: string): bool =
  canonicalUiMcpToolName(rawName).len > 0

proc uiMcpToolTimeoutMs*(toolName: string): int =
  ## Timeout budget for a UI MCP bridge round-trip.
  if canonicalUiMcpToolName(toolName) == ToolReRecordTrace:
    ReRecordUiMcpToolTimeoutMs
  else:
    DefaultUiMcpToolTimeoutMs

proc initUiMcpCallDeduplicator*(windowMs: int64 = DefaultUiMcpDedupWindowMs): UiMcpCallDeduplicator =
  UiMcpCallDeduplicator(
    windowMs: (if windowMs > 0: windowMs else: int64(DefaultUiMcpDedupWindowMs)),
    entries: @[],
  )

proc normalizeDedupTool(toolName: string): string =
  ## Map both `codetracer_*` MCP names and legacy ACP titles (`jump_to_value_origin`,
  ## `add_tracepoint`, `step_to_tracepoint_row`, `step_to_event`, `re_record_trace`)
  ## to the same canonical key so deduplication works regardless of naming style.
  let canonical = canonicalUiMcpToolName(toolName)
  if canonical.len > 0:
    return canonical
  let lower = toolName.toLowerAscii()
  if lower.contains("get_state"):
    return ToolGetState
  if lower.contains("jump_to_value_origin"):
    return ToolJumpToValueOrigin
  if lower.contains("add_tracepoint"):
    return ToolAddTracepoint
  if lower.contains("step_to_tracepoint_row") or lower.contains("step_to_event"):
    return ToolStepToTracepointRow
  if lower.contains("re_record_trace"):
    return ToolReRecordTrace
  if lower.contains("show_evidence") or lower.contains("present_finding"):
    return ToolShowEvidence
  ""

proc pruneExpired(dedup: var UiMcpCallDeduplicator; nowMs: int64) =
  let ttl = if dedup.windowMs > 0: dedup.windowMs else: int64(DefaultUiMcpDedupWindowMs)
  var kept: seq[UiMcpDedupEntry] = @[]
  for entry in dedup.entries:
    if nowMs - entry.timestampMs <= ttl:
      kept.add(entry)
  dedup.entries = kept

proc recordMcpExecution*(dedup: var UiMcpCallDeduplicator;
                         toolName: string;
                         fingerprint: string;
                         nowMs: int64) =
  ## Record that a debugger tool call was executed via the real MCP bridge.
  let canon = normalizeDedupTool(toolName)
  if canon.len == 0:
    return
  dedup.pruneExpired(nowMs)
  dedup.entries.add(UiMcpDedupEntry(
    canonicalTool: canon,
    fingerprint: fingerprint.strip().toLowerAscii(),
    timestampMs: nowMs,
  ))

proc wasRecentlyExecutedByMcp*(dedup: var UiMcpCallDeduplicator;
                               toolName: string;
                               fingerprint: string;
                               nowMs: int64): bool =
  ## True when an identical (or same-tool empty-fingerprint) MCP execution was
  ## recorded within `dedup.windowMs`. Used by `agent_trace_sync` so legacy ACP
  ## notification sync does not double-execute a real MCP tool call.
  let canon = normalizeDedupTool(toolName)
  if canon.len == 0:
    return false
  dedup.pruneExpired(nowMs)
  let fp = fingerprint.strip().toLowerAscii()
  for entry in dedup.entries:
    if entry.canonicalTool != canon:
      continue
    if fp.len == 0 or entry.fingerprint.len == 0 or entry.fingerprint == fp:
      return true
  false
