## ui/agent_trace_sync.nim
##
## Agent-to-UI Live Synchronization Bridge (M4.1b / GAP-2).
##
## Parses CodeTracer debugger tool calls arriving over ACP (`tool_call` and
## `tool_call_update` with `rawInput` JSON) and executes the real active
## frontend debugger actions in lockstep with the left editor:
##
##   * `jump_to_value_origin`   — queries real Value Origin (`CtOriginChain`),
##                                reveals the target/origin line after a 400ms
##                                visual beat, and pulses `.ct-agent-focus-pulse`.
##   * `add_tracepoint`         — creates and evaluates a real inline Tracepoint
##                                via `toggleTrace` + `runTracepoints`.
##   * `step_to_tracepoint_row` / `step_to_event`
##                              — jumps the active replay to the exact
##                                tracepoint row (`CtTraceJump`) or execution
##                                step (`CtEventJump` / `CtGotoTicks`).
##   * `re_record_trace`        — triggers CodeTracer's real `RestartRerecord`
##                                (`reRecordCurrent`) flow.
##
## Pure parsing and dispatch live above the JS guard so C unit tests and
## headless JS tests can exercise every action, argument alias, 400ms pacing
## beat, and no-trace graceful degradation without Electron or Monaco.

import std/[json, strutils]
import ../viewmodel/agent_ui_mcp_config

const
  DefaultAgentSyncDelayMs* = 400
  AgentFocusPulseDurationMs* = 1400
  AgentFocusPulseClass* = "ct-agent-focus-pulse"

type
  AgentDebuggerActionKind* = enum
    adaNone = "none"
    adaJumpToValueOrigin = "jump_to_value_origin"
    adaAddTracepoint = "add_tracepoint"
    adaStepToTracepointRow = "step_to_tracepoint_row"
    adaReRecordTrace = "re_record_trace"
    adaShowEvidence = "show_evidence"

  AgentDebuggerCommand* = object
    kind*: AgentDebuggerActionKind
    toolCallId*: string
    rawToolName*: string
    variable*: string
    path*: string
    line*: int
    expression*: string
    row*: int          ## >= 0 when targeting a tracepoint row index
    step*: int         ## >= 0 when targeting a step / event / ticks index
    delayMs*: int      ## visual beat before executing UI sync (default 400ms)
    projectOnly*: bool ## optional flag for `re_record_trace`
    revealUi*: bool    ## calm headless-first default (false); true only when explicitly requested or show_evidence

  AgentTraceSyncHooks* = object
    hasActiveTrace*: proc(): bool
    shouldSkip*: proc(cmd: AgentDebuggerCommand): bool
    schedule*: proc(delayMs: int; action: proc())
    onJumpToValueOrigin*: proc(cmd: AgentDebuggerCommand): bool
    onAddTracepoint*: proc(cmd: AgentDebuggerCommand): bool
    onStepToTracepointRow*: proc(cmd: AgentDebuggerCommand): bool
    onReRecordTrace*: proc(cmd: AgentDebuggerCommand): bool
    onShowEvidence*: proc(cmd: AgentDebuggerCommand): bool
    onPulseLine*: proc(path: string; line: int; durationMs: int)

var followAgentUi* = false
  ## Calm headless-first default: intermediate agent debugging tool calls run
  ## without yanking the user's open editor tab/viewport. Explicit evidence
  ## reveals (`codetracer_show_evidence` or user click on "Show in editor")
  ## always navigate calmly.

proc stripQuotes(s: string): string =
  result = s.strip()
  if result.len >= 2:
    if (result[0] == '"' and result[^1] == '"') or
       (result[0] == '\'' and result[^1] == '\''):
      result = result[1 .. ^2]

proc detectActionKind*(toolName: string): AgentDebuggerActionKind =
  ## Classify an ACP tool call title or MCP tool name into one of CodeTracer's
  ## synchronized debugger actions. Matches plain names, MCP-prefixed names
  ## (`mcp__codetracer__*`), and scenario-formatted titles with leading icons
  ## and arguments (`🔍 jump_to_value_origin("x")`).
  let lower = toolName.toLowerAscii()
  if lower.contains("jump_to_value_origin"):
    return adaJumpToValueOrigin
  if lower.contains("add_tracepoint"):
    return adaAddTracepoint
  if lower.contains("step_to_tracepoint_row") or lower.contains("step_to_event"):
    return adaStepToTracepointRow
  if lower.contains("re_record_trace"):
    return adaReRecordTrace
  if lower.contains("show_evidence") or lower.contains("present_finding"):
    return adaShowEvidence
  adaNone

proc extractParenArgs(toolName: string): string =
  let openIdx = toolName.find('(')
  let closeIdx = toolName.rfind(')')
  if openIdx >= 0 and closeIdx > openIdx:
    return toolName[openIdx + 1 ..< closeIdx].strip()
  ""

proc splitTopLevelArgs(argText: string): seq[string] =
  var cur = ""
  var inSingle = false
  var inDouble = false
  var depth = 0
  for ch in argText:
    if ch == '\'' and not inDouble:
      inSingle = not inSingle
      cur.add(ch)
    elif ch == '"' and not inSingle:
      inDouble = not inDouble
      cur.add(ch)
    elif not inSingle and not inDouble and ch in {'(', '[', '{'}:
      inc depth
      cur.add(ch)
    elif not inSingle and not inDouble and ch in {')', ']', '}'}:
      if depth > 0: dec depth
      cur.add(ch)
    elif ch == ',' and not inSingle and not inDouble and depth == 0:
      result.add(cur.strip())
      cur = ""
    else:
      cur.add(ch)
  let tail = cur.strip()
  if tail.len > 0:
    result.add(tail)

proc jsonFirstStr(node: JsonNode; keys: openArray[string]): string =
  if node.isNil or node.kind != JObject:
    return ""
  for k in keys:
    if node.hasKey(k):
      let v = node[k]
      if v.kind == JString:
        let s = v.getStr().strip()
        if s.len > 0:
          return s
  ""

proc jsonFirstInt(node: JsonNode; keys: openArray[string]; defaultVal: int): int =
  if node.isNil or node.kind != JObject:
    return defaultVal
  for k in keys:
    if node.hasKey(k):
      let v = node[k]
      case v.kind
      of JInt:
        return v.getInt()
      of JFloat:
        return int(v.getFloat())
      of JString:
        try:
          return parseInt(v.getStr().strip())
        except ValueError:
          discard
      else:
        discard
  defaultVal

proc jsonFirstBool(node: JsonNode; keys: openArray[string]; defaultVal: bool): bool =
  if node.isNil or node.kind != JObject:
    return defaultVal
  for k in keys:
    if node.hasKey(k) and node[k].kind == JBool:
      return node[k].getBool()
  defaultVal

proc parseFileLineSpec(spec: string): tuple[path: string, line: int] =
  let cleaned = stripQuotes(spec)
  let colonIdx = cleaned.rfind(':')
  if colonIdx > 0 and colonIdx < cleaned.len - 1:
    try:
      let parsedLine = parseInt(cleaned[colonIdx + 1 .. ^1].strip())
      return (cleaned[0 ..< colonIdx].strip(), parsedLine)
    except ValueError:
      discard
  (cleaned, 0)

proc parseAgentDebuggerCommand*(toolName: string;
                                rawInputJson: string = "";
                                toolCallId: string = ""): AgentDebuggerCommand =
  ## Parse an ACP tool call name + `rawInput` JSON into a structured
  ## `AgentDebuggerCommand`. Falls back to extracting arguments from `toolName`
  ## when `rawInputJson` is empty or omits fields.
  result = AgentDebuggerCommand(
    kind: detectActionKind(toolName),
    toolCallId: toolCallId,
    rawToolName: toolName,
    row: -1,
    step: -1,
    delayMs: DefaultAgentSyncDelayMs,
  )
  if result.kind == adaNone:
    return

  var inputNode: JsonNode = nil
  let trimmedJson = rawInputJson.strip()
  if trimmedJson.len > 0:
    try:
      let parsed = parseJson(trimmedJson)
      if parsed.kind == JObject:
        inputNode = parsed
      elif parsed.kind == JString:
        if result.kind == adaJumpToValueOrigin:
          result.variable = parsed.getStr().strip()
      elif parsed.kind == JInt:
        if result.kind == adaStepToTracepointRow:
          if toolName.toLowerAscii().contains("step_to_event"):
            result.step = parsed.getInt()
          else:
            result.row = parsed.getInt()
    except CatchableError:
      discard

  if not inputNode.isNil:
    # Real ACP agents (e.g. codex-acp) wrap MCP tool arguments inside
    # `{ "server": "codetracer-ui", "tool": "...", "arguments": { ... } }`.
    let argNode =
      if inputNode.hasKey("arguments") and inputNode["arguments"].kind == JObject:
        inputNode["arguments"]
      else:
        inputNode
    result.variable = jsonFirstStr(argNode, ["variable", "varName", "var", "name", "expression"])
    result.path = jsonFirstStr(argNode, ["path", "file", "filePath", "filepath", "targetPath"])
    result.line = jsonFirstInt(argNode, ["line", "lineNumber", "targetLine"], 0)
    result.expression = jsonFirstStr(argNode, ["expression", "expr", "code"])
    result.row = jsonFirstInt(argNode, ["row", "rowIndex", "iteration"], -1)
    result.step = jsonFirstInt(argNode, ["step", "stepId", "event", "eventId", "ticks", "rrTicks"], -1)
    result.delayMs = max(0, jsonFirstInt(argNode, ["delayMs", "delay_ms"], DefaultAgentSyncDelayMs))
    result.projectOnly = jsonFirstBool(argNode, ["projectOnly", "project_only"], false)
    result.revealUi = jsonFirstBool(argNode, ["reveal", "focusUi", "focus_ui", "showInEditor"],
                                    result.kind == adaShowEvidence)
  else:
    result.revealUi = (result.kind == adaShowEvidence)

  # Fallback: extract arguments embedded in the formatted tool title, e.g.:
  #   jump_to_value_origin("can_settle_insolvent")
  #   add_tracepoint(settlement.nr:21, "i, note.amount")
  #   step_to_tracepoint_row(2)
  #   step_to_event(14)
  let parenArgs = extractParenArgs(toolName)
  if parenArgs.len > 0:
    let parts = splitTopLevelArgs(parenArgs)
    case result.kind
    of adaJumpToValueOrigin:
      if result.variable.len == 0 and parts.len >= 1:
        result.variable = stripQuotes(parts[0])
      if result.path.len == 0 and parts.len >= 2:
        let (p, l) = parseFileLineSpec(parts[1])
        result.path = p
        if result.line <= 0 and l > 0:
          result.line = l
    of adaAddTracepoint:
      if parts.len >= 1 and (result.path.len == 0 or result.line <= 0):
        let (p, l) = parseFileLineSpec(parts[0])
        if result.path.len == 0 and p.len > 0:
          result.path = p
        if result.line <= 0 and l > 0:
          result.line = l
      if result.expression.len == 0:
        if parts.len >= 2 and result.line > 0:
          result.expression = stripQuotes(parts[1])
        elif parts.len >= 3:
          if result.line <= 0:
            try: result.line = parseInt(stripQuotes(parts[1])) except ValueError: discard
          result.expression = stripQuotes(parts[2])
    of adaStepToTracepointRow:
      if result.row < 0 and result.step < 0 and parts.len >= 1:
        try:
          let num = parseInt(stripQuotes(parts[0]))
          if toolName.toLowerAscii().contains("step_to_event"):
            result.step = num
          else:
            result.row = num
        except ValueError:
          discard
    of adaShowEvidence:
      if parts.len >= 1 and (result.path.len == 0 or result.line <= 0):
        let (p, l) = parseFileLineSpec(parts[0])
        if result.path.len == 0 and p.len > 0:
          result.path = p
        if result.line <= 0 and l > 0:
          result.line = l
    of adaReRecordTrace, adaNone:
      discard

proc formatToolCallDisplayName*(toolName: string; rawInputJson: string = ""): string =
  ## Format a tool call title for the `.agent-tc-row` pill. If `toolName`
  ## already includes an argument list (e.g. from a playback scenario), keep it
  ## verbatim; otherwise append a concise summary extracted from `rawInputJson`.
  result = toolName.strip()
  if result.len == 0 or result.contains('('):
    return
  let cmd = parseAgentDebuggerCommand(result, rawInputJson)
  case cmd.kind
  of adaJumpToValueOrigin:
    if cmd.variable.len > 0:
      result = result & "(\"" & cmd.variable & "\")"
    elif cmd.path.len > 0 and cmd.line > 0:
      result = result & "(" & cmd.path & ":" & $cmd.line & ")"
  of adaAddTracepoint:
    var args: seq[string] = @[]
    if cmd.path.len > 0:
      let loc = if cmd.line > 0: cmd.path & ":" & $cmd.line else: cmd.path
      args.add(loc)
    elif cmd.line > 0:
      args.add("line " & $cmd.line)
    if cmd.expression.len > 0:
      args.add("\"" & cmd.expression & "\"")
    if args.len > 0:
      result = result & "(" & args.join(", ") & ")"
  of adaStepToTracepointRow:
    if cmd.row >= 0:
      result = result & "(" & $cmd.row & ")"
    elif cmd.step >= 0:
      result = result & "(" & $cmd.step & ")"
  of adaReRecordTrace:
    result = result & "()"
  of adaShowEvidence:
    if cmd.path.len > 0 and cmd.line > 0:
      result = result & "(" & cmd.path & ":" & $cmd.line & ")"
    elif cmd.path.len > 0:
      result = result & "(" & cmd.path & ")"
    elif cmd.line > 0:
      result = result & "(line " & $cmd.line & ")"
  of adaNone:
    let trimmed = rawInputJson.strip()
    if trimmed.len > 0:
      try:
        let node = parseJson(trimmed)
        if node.kind == JObject:
          let summary = jsonFirstStr(node, ["path", "file", "filePath", "command", "query", "pattern"])
          if summary.len > 0:
            result = result & "(" & summary & ")"
      except CatchableError:
        discard

proc commandFingerprint*(cmd: AgentDebuggerCommand): string =
  ## Canonical deduplication fingerprint for a debugger command, used to match
  ## a real MCP `tools/call` execution against the corresponding ACP
  ## `tool_call` / `tool_call_update` notification.
  case cmd.kind
  of adaJumpToValueOrigin:
    if cmd.variable.len > 0:
      return cmd.variable.strip().toLowerAscii()
    if cmd.path.len > 0 and cmd.line > 0:
      let norm = cmd.path.replace('\\', '/').strip()
      let slash = norm.rfind('/')
      let base = if slash >= 0: norm[slash + 1 .. ^1] else: norm
      return base.toLowerAscii() & ":" & $cmd.line
    ""
  of adaAddTracepoint:
    let norm = cmd.path.replace('\\', '/').strip()
    let slash = norm.rfind('/')
    let base = if slash >= 0: norm[slash + 1 .. ^1] else: norm
    if base.len > 0 and cmd.line > 0:
      base.toLowerAscii() & ":" & $cmd.line
    elif cmd.line > 0:
      ":" & $cmd.line
    else:
      ""
  of adaStepToTracepointRow:
    if cmd.row >= 0:
      "row:" & $cmd.row
    elif cmd.step >= 0:
      "step:" & $cmd.step
    else:
      ""
  of adaReRecordTrace:
    if cmd.projectOnly: "project" else: "full"
  of adaShowEvidence:
    let norm = cmd.path.replace('\\', '/').strip()
    let slash = norm.rfind('/')
    let base = if slash >= 0: norm[slash + 1 .. ^1] else: norm
    if base.len > 0 and cmd.line > 0:
      base.toLowerAscii() & ":" & $cmd.line
    elif cmd.line > 0:
      ":" & $cmd.line
    else:
      ""
  of adaNone:
    ""

proc dispatchAgentDebuggerCommand*(cmd: AgentDebuggerCommand;
                                   hooks: AgentTraceSyncHooks): bool =
  ## Dispatch a parsed `AgentDebuggerCommand` through `hooks`.
  ## Degrades gracefully (returns `false`) when `cmd.kind == adaNone`, when
  ## `hooks.shouldSkip` indicates the call was already executed via the real
  ## UI MCP bridge, or when no active trace is loaded. Honors `cmd.delayMs`
  ## (default 400ms visual beat) via `hooks.schedule` and triggers
  ## `hooks.onPulseLine` when a target line is resolved.
  if cmd.kind == adaNone:
    return false
  if hooks.shouldSkip != nil and hooks.shouldSkip(cmd):
    return false
  if hooks.hasActiveTrace != nil and not hooks.hasActiveTrace():
    return false

  let runAction = proc() =
    # Re-check deduplication at fire time in case the real MCP `tools/call`
    # arrived during the 400ms visual-beat delay after the ACP notification.
    if hooks.shouldSkip != nil and hooks.shouldSkip(cmd):
      return
    case cmd.kind
    of adaJumpToValueOrigin:
      var ok = false
      if hooks.onJumpToValueOrigin != nil:
        ok = hooks.onJumpToValueOrigin(cmd)
      if ok and cmd.line > 0 and hooks.onPulseLine != nil:
        hooks.onPulseLine(cmd.path, cmd.line, AgentFocusPulseDurationMs)
    of adaAddTracepoint:
      var ok = false
      if hooks.onAddTracepoint != nil:
        ok = hooks.onAddTracepoint(cmd)
      if ok and cmd.line > 0 and hooks.onPulseLine != nil:
        hooks.onPulseLine(cmd.path, cmd.line, AgentFocusPulseDurationMs)
    of adaStepToTracepointRow:
      var ok = false
      if hooks.onStepToTracepointRow != nil:
        ok = hooks.onStepToTracepointRow(cmd)
      if ok and cmd.line > 0 and hooks.onPulseLine != nil:
        hooks.onPulseLine(cmd.path, cmd.line, AgentFocusPulseDurationMs)
    of adaReRecordTrace:
      if hooks.onReRecordTrace != nil:
        discard hooks.onReRecordTrace(cmd)
    of adaShowEvidence:
      var ok = false
      if hooks.onShowEvidence != nil:
        ok = hooks.onShowEvidence(cmd)
      if ok and cmd.line > 0 and hooks.onPulseLine != nil:
        hooks.onPulseLine(cmd.path, cmd.line, AgentFocusPulseDurationMs)
    of adaNone:
      discard

  if cmd.delayMs > 0 and hooks.schedule != nil:
    hooks.schedule(cmd.delayMs, runAction)
  else:
    runAction()
  true

proc normalizeTracepointExpression*(rawExpr: string): string =
  ## Normalize an agent-supplied tracepoint expression (e.g.
  ## `"i, note.amount, remaining_vault, remaining_vault as u64"`) into valid
  ## CodeTracer tracepoint DSL (`"log(i, note, remaining_vault)"`). Expressions
  ## that already start with `log(` or `if ` are kept verbatim.
  var tpExpr = rawExpr.strip()
  if tpExpr.len == 0:
    return ""
  let tpLower = tpExpr.toLowerAscii()
  if not tpLower.startsWith("log(") and not tpLower.startsWith("if "):
    var parts: seq[string] = @[]
    for rawPart in splitTopLevelArgs(tpExpr):
      var item = rawPart.strip()
      let asIdx = item.toLowerAscii().rfind(" as ")
      if asIdx > 0:
        item = item[0 ..< asIdx].strip()
      let dotIdx = item.find('.')
      if dotIdx > 0 and dotIdx == item.rfind('.'):
        item = item[0 ..< dotIdx].strip()
      if item.len > 0 and item notin parts:
        parts.add(item)
    if parts.len > 0:
      tpExpr = "log(" & parts.join(", ") & ")"
  tpExpr

proc shouldRevealInEditor*(cmd: AgentDebuggerCommand; followUi = followAgentUi): bool =
  ## Calm headless-first policy: intermediate debugging tool calls
  ## (`jump_to_value_origin`, `add_tracepoint`, `step_to_tracepoint_row`) do
  ## NOT yank the user's open editor tab/viewport unless `cmd.revealUi` was
  ## explicitly requested (including `codetracer_show_evidence`) or `followUi`
  ## is enabled.
  cmd.kind == adaShowEvidence or cmd.revealUi or followUi

proc shouldAutoSyncAcpTool*(cmd: AgentDebuggerCommand; followUi = followAgentUi): bool =
  ## Whether an incoming ACP `tool_call` notification should proactively drive
  ## the visible desktop UI. Always true for intentional `show_evidence` and
  ## `re_record_trace`, otherwise gated by `shouldRevealInEditor`.
  cmd.kind in {adaShowEvidence, adaReRecordTrace} or shouldRevealInEditor(cmd, followUi)

proc shouldQueryOriginChain*(cmd: AgentDebuggerCommand): bool =
  ## Query `CtOriginChain` only when no explicit target line was supplied
  ## (`cmd.line <= 0`). When `cmd.line > 0`, reveal and pulse that line directly
  ## without firing an extra origin-chain query whose async response could
  ## steal focus.
  cmd.line <= 0 and cmd.variable.len > 0

proc resolveJumpTargetPath*(targetPath, workdir: string): string =
  ## Resolve a relative source file path against the active trace's `workdir`
  ## for `CtSourceLineJump`, leaving absolute paths unchanged.
  let cleaned = targetPath.strip()
  if cleaned.len == 0:
    return ""
  if cleaned.startsWith("/") or
     (cleaned.len >= 3 and cleaned[1] == ':' and cleaned[2] in {'/', '\\'}):
    return cleaned
  let wd = workdir.strip().strip(leading = false, chars = {'/', '\\'})
  var rel = cleaned
  while rel.startsWith("./") or rel.startsWith(".\\"):
    rel = rel[2 .. ^1]
  if wd.len > 0:
    wd & "/" & rel
  else:
    rel

proc pathsMatchSuffix*(candidate, target: string): bool =
  ## Compare a workspace/editor path `candidate` against a relative or full
  ## `target` path (normalizing path separators).
  let a = candidate.replace('\\', '/').strip()
  let b = target.replace('\\', '/').strip()
  if a.len == 0 or b.len == 0:
    return false
  if a == b:
    return true
  if a.endsWith("/" & b) or b.endsWith("/" & a):
    return true
  let aSlash = a.rfind('/')
  let bSlash = b.rfind('/')
  let aBase = if aSlash >= 0: a[aSlash + 1 .. ^1] else: a
  let bBase = if bSlash >= 0: b[bSlash + 1 .. ^1] else: b
  if not b.contains('/') and aBase == bBase:
    return true
  false

const
  ReRecordTraceTimeoutMs* = 90_000
    ## Upper bound for `codetracer_re_record_trace` to rebuild, re-record, and
    ## settle on the updated trace (slow toolchains like Noir/Rust/C++ need
    ## well beyond 24s).

var headlessOriginQueryInFlight* = false
  ## True synchronously while a headless MCP `codetracer_jump_to_value_origin`
  ## request is dispatched so `trackCtRequests(CtOriginChain)` does not
  ## register it as a user-initiated side-panel query and pop open
  ## `#ct-origin-chain-side-panel` on top of Agent Activity.

template withHeadlessOriginQueryGuard*(headless: bool; body: untyped) =
  let prevHeadless = headlessOriginQueryInFlight
  if headless:
    headlessOriginQueryInFlight = true
  try:
    body
  finally:
    headlessOriginQueryInFlight = prevHeadless

type
  CalltraceCalleeInput* = object
    name*: string
    depth*: int
    rrTicks*: uint64
    path*: string
    line*: int
    args*: string

  CalltraceCalleeEntry* = object
    name*: string
    depth*: int
    path*: string
    line*: int
    args*: string

proc collectCalleeChainFromCalltrace*(
    lines: openArray[CalltraceCalleeInput];
    hopSrc: string;
    hopTicks: uint64): seq[CalltraceCalleeEntry] =
  ## Locate the latest call matching the origin hop's source expression at or
  ## before `hopTicks`, then return that call and its nested callee subtree
  ## with depths re-based to 0.
  var matchIdx = -1
  for idx, cl in lines:
    if cl.name.len > 0 and hopSrc.contains(cl.name):
      if hopTicks == 0 or cl.rrTicks <= hopTicks:
        matchIdx = idx
  if matchIdx < 0:
    return @[]
  let baseDepth = lines[matchIdx].depth
  for idx in matchIdx ..< lines.len:
    let cl = lines[idx]
    if idx > matchIdx and cl.depth <= baseDepth:
      break
    result.add(CalltraceCalleeEntry(
      name: cl.name,
      depth: cl.depth - baseDepth,
      path: cl.path,
      line: cl.line,
      args: cl.args,
    ))

proc extractTraceLogLinesFromEventLoad*(evJson: JsonNode; traceKindId: int): seq[string] =
  ## Extract evaluated tracepoint log strings from a `ct/event-load` JSON
  ## response (accepting either top-level `events` or DAP-wrapped `body.events`).
  if evJson.isNil or evJson.kind != JObject:
    return @[]
  let evArr =
    if evJson.hasKey("events") and evJson["events"].kind == JArray:
      evJson["events"]
    elif evJson.hasKey("body") and evJson["body"].kind == JObject and
         evJson["body"].hasKey("events") and evJson["body"]["events"].kind == JArray:
      evJson["body"]["events"]
    else:
      nil
  if evArr.isNil:
    return @[]
  for item in evArr:
    if item.kind != JObject:
      continue
    let kId = if item.hasKey("kind") and item["kind"].kind == JInt: item["kind"].getInt() else: -1
    let kStr = if item.hasKey("kind") and item["kind"].kind == JString: item["kind"].getStr().toLowerAscii() else: ""
    if kId == traceKindId or kStr.contains("trace"):
      var txt = ""
      if item.hasKey("content") and item["content"].kind == JString:
        txt = item["content"].getStr().strip()
      elif item.hasKey("value") and item["value"].kind == JString:
        txt = item["value"].getStr().strip()
      if txt.len > 0:
        result.add(txt)

# ---------------------------------------------------------------------------
# Desktop JS runtime integration
# ---------------------------------------------------------------------------

when defined(js) and not defined(ctAgentTraceSyncPureTest):
  import std/[asyncjs, sets, tables]
  import ./ui_imports
  import ../[communication, dap]
  from ../recording_runs import reRecordRefusal
  import ../../common/ct_event
  import ./trace
  import ./presented_value
  import ./panel_host
  import isonim/core/signals
  from isonim/core/async_compat import onComplete
  from ../viewmodel/backend/backend_service import send
  from ../viewmodel/viewmodels/event_log_vm import TraceLogEventKindId, eventLogText

  var dispatchedToolCallIds = initHashSet[string]()
  var mcpCallDedup = initUiMcpCallDeduplicator()
  var activePulseDecorations = initTable[string, seq[cstring]]()
  var activePulseTimers = initTable[string, int]()
  var installedDapApiRef: JsObject = jsNull
  var pendingOriginPulse = false
  var originChainWaiters: seq[proc(payload: JsObject)] = @[]
  var traceUpdateWaiters: seq[proc()] = @[]
  var completeMoveWaiters: seq[proc()] = @[]

  proc jsNowMs*(): int64 {.importjs: "BigInt(Date.now())".}
  proc jsNowNumber(): float {.importjs: "Date.now()".}
  proc jsHasKeySync(obj: JsObject; key: cstring): bool {.
    importjs: "((o, k) => o != null && Object.prototype.hasOwnProperty.call(o, k))(#, #)".}
  proc jsStringifySync(obj: JsObject): cstring {.importjs: """
((v) => {
  if (v === undefined || v === null) return '';
  if (typeof v === 'string') return v;
  try { return JSON.stringify(v); } catch (e) { return ''; }
})(#)""".}
  proc stopLocationRRTicksSafe(stop: Stop): int {.importjs: """
((s) => (s && s.location && typeof s.location.rrTicks === 'number') ? s.location.rrTicks : 0)(#)
""".}
  proc activateEditorLayoutTab(editor: EditorViewComponent) {.importjs: """
((ed) => {
  try {
    if (ed && ed.layoutItem && ed.layoutItem.parent &&
        typeof ed.layoutItem.parent.setActiveContentItem === 'function') {
      ed.layoutItem.parent.setActiveContentItem(ed.layoutItem);
    }
  } catch (e) {}
})(#)""".}
  proc isSessionStatusBusy(d: Data): bool {.importjs: """
((d) => {
  try {
    const sess = d && d.sessions && d.sessions[d.activeSessionIndex];
    const st = sess && sess.status;
    return !!(st && (st.stableBusy || st.busy));
  } catch (e) { return false; }
})(#)""".}
  proc hasRenderedTracepointRowsDom(): bool {.importjs: """
(() => {
  try {
    if (typeof document === 'undefined' || !document.querySelectorAll) return false;
    const rows = document.querySelectorAll("[id^='trace-'] .trace-table tbody tr td.direct-location-rr-ticks");
    const loading = Array.from(document.querySelectorAll("[id^='trace-']")).some((el) => ((el && el.innerText) || '').includes('Loading...'));
    return rows.length > 0 && !loading;
  } catch (e) { return false; }
})()""".}
  proc setMonacoCursorPosition(editor: MonacoEditor; line, col: int) {.
    importjs: "((ed, l, c) => { try { if (ed && ed.setPosition) ed.setPosition({ lineNumber: l, column: c }); } catch (e) {} })(#, #, #)".}
  proc setTraceEditorValue(editor: MonacoEditor; text: cstring) {.
    importjs: "((ed, t) => { try { if (ed && ed.setValue) ed.setValue(t); } catch (e) {} })(#, #)".}
  proc revealLineCenterSafe(editor: MonacoEditor; line: int) {.
    importjs: "((ed, l) => { try { if (ed && ed.revealLineInCenter) ed.revealLineInCenter(l, 1); } catch (e) {} })(#, #)".}
  proc jsSleepMs(ms: int): Future[void] =
    newPromise(proc(resolve: proc()) =
      discard windowSetTimeout(resolve, ms)
    )

  proc resolveEditorForPath*(targetPath: string): EditorViewComponent =
    if data.isNil or data.ui.isNil:
      return nil
    if targetPath.len > 0:
      if data.ui.editors.hasKey(cstring(targetPath)):
        return data.ui.editors[cstring(targetPath)]
      for key, ed in data.ui.editors:
        if ed.isNil:
          continue
        if pathsMatchSuffix($key, targetPath) or
           (not ed.path.isNil and pathsMatchSuffix($ed.path, targetPath)):
          return ed
    if not data.services.isNil and not data.services.editor.isNil:
      let active = data.services.editor.active
      if not active.isNil and active.len > 0 and data.ui.editors.hasKey(active):
        return data.ui.editors[active]
    for _, ed in data.ui.editors:
      if not ed.isNil:
        return ed
    nil

  proc applyEditorLinePulse*(editor: EditorViewComponent;
                             line: int;
                             durationMs: int = AgentFocusPulseDurationMs) =
    ## Apply a subtle whole-line `.ct-agent-focus-pulse` decoration to `line`
    ## in `editor` and clear it cleanly after `durationMs`.
    if editor.isNil or editor.monacoEditor.isNil or line <= 0:
      return
    let key = if not editor.path.isNil and editor.path.len > 0: $editor.path
              elif not editor.name.isNil and editor.name.len > 0: $editor.name
              else: "editor-" & $editor.id
    if activePulseTimers.hasKey(key):
      let prevTimer = activePulseTimers[key]
      if prevTimer >= 0:
        windowClearTimeout(prevTimer)
      activePulseTimers.del(key)

    let prevIds = activePulseDecorations.getOrDefault(key, @[])
    let pulseDec = @[
      DeltaDecoration(
        `range`: newMonacoRange(line, 1, line, 1),
        options: js{
          isWholeLine: true,
          className: cstring(AgentFocusPulseClass),
          linesDecorationsClassName: cstring(AgentFocusPulseClass & "-gutter")
        })
    ]
    let nextIds = editor.monacoEditor.deltaDecorations(prevIds, pulseDec)
    activePulseDecorations[key] = nextIds

    let capturedEditor = editor
    let capturedKey = key
    let timerId = windowSetTimeout(proc() =
      activePulseTimers.del(capturedKey)
      let currentIds = activePulseDecorations.getOrDefault(capturedKey, @[])
      if currentIds.len > 0 and not capturedEditor.isNil and
         not capturedEditor.monacoEditor.isNil:
        discard capturedEditor.monacoEditor.deltaDecorations(currentIds, @[])
      activePulseDecorations.del(capturedKey)
    , max(200, durationMs))
    activePulseTimers[key] = timerId

  proc revealAndPulseLine*(targetPath: string; line: int;
                           durationMs: int = AgentFocusPulseDurationMs) =
    if line <= 0:
      return
    let editor = resolveEditorForPath(targetPath)
    if editor.isNil:
      return
    let edPath =
      if not editor.path.isNil and editor.path.len > 0: $editor.path
      elif not editor.name.isNil and editor.name.len > 0: $editor.name
      else: ""
    let edMatches = targetPath.len == 0 or pathsMatchSuffix(edPath, targetPath)
    if edMatches:
      if not data.isNil and not data.services.isNil and not data.services.editor.isNil and
         not editor.name.isNil and editor.name.len > 0:
        data.services.editor.active = editor.name
      activateEditorLayoutTab(editor)
      if not editor.monacoEditor.isNil:
        revealLineCenterSafe(editor.monacoEditor, line)
      applyEditorLinePulse(editor, line, durationMs)

    var curPath = ""
    if not data.isNil and not data.services.isNil and not data.services.debugger.isNil:
      let curLoc = data.services.debugger.location
      if not curLoc.highLevelPath.isNil and curLoc.highLevelPath.len > 0:
        curPath = $curLoc.highLevelPath
      elif not curLoc.path.isNil and curLoc.path.len > 0:
        curPath = $curLoc.path

    if targetPath.len > 0 and (not edMatches or not pathsMatchSuffix(curPath, targetPath)):
      let workdir =
        if not data.isNil and not data.trace.isNil and not data.trace.workdir.isNil:
          $data.trace.workdir
        else:
          ""
      let fullPath = resolveJumpTargetPath(targetPath, workdir)
      if fullPath.len > 0 and not editor.api.isNil:
        editor.api.emit(
          CtSourceLineJump,
          SourceLineJumpTarget(
            path: cstring(fullPath),
            line: line,
            behaviour: BackwardJump,
          ),
        )
        editor.api.emit(
          InternalNewOperation,
          NewOperation(
            name: "Source line jump - " & $line,
            stableBusy: true,
          ),
        )
        let capturedTarget = targetPath
        let capturedLine = line
        let capturedDur = max(durationMs, 1800)
        discard windowSetTimeout(proc() =
          let ed2 = resolveEditorForPath(capturedTarget)
          if not ed2.isNil:
            if not data.isNil and not data.services.isNil and not data.services.editor.isNil and
               not ed2.name.isNil and ed2.name.len > 0:
              data.services.editor.active = ed2.name
            activateEditorLayoutTab(ed2)
            if not ed2.monacoEditor.isNil:
              revealLineCenterSafe(ed2.monacoEditor, capturedLine)
            applyEditorLinePulse(ed2, capturedLine, capturedDur)
        , 520)

  proc extractOriginTarget(payload: JsObject): tuple[path: string, line: int] =
    result = ("", 0)
    if payload.isNil or payload.isUndefined:
      return
    try:
      if jsHasKeySync(payload, cstring"hops"):
        let hops = payload[cstring"hops"]
        let hopCount = hops.length.to(int)
        if hopCount > 0:
          let targetHop = hops[hopCount - 1]
          if jsHasKeySync(targetHop, cstring"location"):
            let loc = targetHop[cstring"location"]
            if jsHasKeySync(loc, cstring"path"):
              result.path = $loc[cstring"path"].to(cstring)
            if jsHasKeySync(loc, cstring"line"):
              result.line = loc[cstring"line"].to(int)
          else:
            if jsHasKeySync(targetHop, cstring"path"):
              result.path = $targetHop[cstring"path"].to(cstring)
            if jsHasKeySync(targetHop, cstring"line"):
              result.line = targetHop[cstring"line"].to(int)
    except CatchableError:
      discard

  proc notifyTraceUpdateWaiters() =
    if traceUpdateWaiters.len == 0:
      return
    let current = traceUpdateWaiters
    traceUpdateWaiters = @[]
    for cb in current:
      if not cb.isNil:
        try: cb()
        except CatchableError: discard

  proc notifyCompleteMoveWaiters() =
    if completeMoveWaiters.len == 0:
      return
    let current = completeMoveWaiters
    completeMoveWaiters = @[]
    for cb in current:
      if not cb.isNil:
        try: cb()
        except CatchableError: discard

  proc ensureOriginPulseListener() =
    ## Subscribe directly on `data.dapApi` (the live DAP event emitter), NOT on
    ## publisher-side `data.viewsApi.subscribe` (which only queues local handlers
    ## that `viewsApi.emit` does not dispatch). Re-installs cleanly if a new
    ## session/re-record replaces `data.dapApi`.
    if data.isNil or data.dapApi.isNil:
      return
    let apiJs = cast[JsObject](data.dapApi)
    if installedDapApiRef == apiJs:
      return
    installedDapApiRef = apiJs
    data.dapApi.on(CtUpdatedOriginChain,
      proc(kind: CtEventKind, payload: JsObject) =
        if originChainWaiters.len > 0:
          let waiters = originChainWaiters
          originChainWaiters = @[]
          for cb in waiters:
            if not cb.isNil:
              try: cb(payload)
              except CatchableError: discard
        if not pendingOriginPulse or payload.isNil:
          return
        pendingOriginPulse = false
        let (hopPath, hopLine) = extractOriginTarget(payload)
        if hopLine > 0:
          revealAndPulseLine(hopPath, hopLine, AgentFocusPulseDurationMs)
    )
    data.dapApi.on(CtUpdatedTrace,
      proc(kind: CtEventKind, payload: TraceUpdate) =
        if payload.count > 0 or not payload.firstUpdate:
          notifyTraceUpdateWaiters()
    )
    data.dapApi.on(CtTracepointResults,
      proc(kind: CtEventKind, payload: TracepointResultsAggregate) =
        notifyTraceUpdateWaiters()
    )
    data.dapApi.on(CtCompleteMove,
      proc(kind: CtEventKind, payload: MoveState) =
        notifyCompleteMoveWaiters()
    )

  proc hasActiveDesktopTrace*(): bool =
    not data.isNil and not data.trace.isNil and
      data.sessions.len > 0 and data.activeSessionIndex >= 0

  proc safeCstr(s: cstring): cstring =
    if s.isNil: cstring"" else: s

  proc serializeCurrentLocation(): JsObject =
    if data.isNil or data.services.isNil or data.services.debugger.isNil:
      return jsNull
    let loc = data.services.debugger.location
    let resolvedPath =
      if not loc.highLevelPath.isNil and loc.highLevelPath.len > 0: loc.highLevelPath
      else: safeCstr(loc.path)
    let resolvedLine =
      if loc.highLevelLine > 0: loc.highLevelLine
      else: loc.line
    let resolvedFunc =
      if not loc.highLevelFunctionName.isNil and loc.highLevelFunctionName.len > 0:
        loc.highLevelFunctionName
      else:
        safeCstr(loc.functionName)
    js{
      "path": safeCstr(resolvedPath),
      "line": resolvedLine,
      "column": loc.column,
      "functionName": safeCstr(resolvedFunc),
      "event": loc.event,
      "rrTicks": loc.rrTicks
    }

  proc serializeCurrentLocals(): seq[JsObject] =
    result = @[]
    if data.isNil or data.services.isNil or data.services.debugger.isNil:
      return
    # A copy of each element, not the iterator's `lent` one: on the JS
    # backend the loop body captures it, and a `lent` cannot be captured
    # (without `-d:nimNoLentIterators` this was a compile error).
    for element in data.services.debugger.locals:
      let v = element
      if v.isNil:
        continue
      var presentedText = ""
      if not v.value.isNil:
        try:
          presentedText = statePanelValue(v.value).root.text
        except CatchableError:
          presentedText = ""
      result.add(js{
        "name": safeCstr(v.expression),
        "value": cstring(presentedText)
      })

  proc serializeTracepointStop(rowIdx: int; stop: Stop): JsObject =
    let valuesObj = js{}
    if not stop.isNil:
      for pair in stop.locals:
        let varName = safeCstr(pair[0])
        var textVal = ""
        if not pair[1].isNil:
          try:
            textVal = tracepointValue(pair[1]).root.text
          except CatchableError:
            textVal = ""
        if varName.len > 0:
          valuesObj[varName] = cstring(textVal)
    let locTicks = stopLocationRRTicksSafe(stop)
    let ticks =
      if locTicks > 0: locTicks
      elif not stop.isNil: stop.rrTicks
      else: 0
    js{
      "row": rowIdx,
      "tracepointId": (if stop.isNil: -1 else: stop.tracepointId),
      "path": (if stop.isNil: cstring"" else: safeCstr(stop.path)),
      "line": (if stop.isNil: 0 else: stop.line),
      "iteration": (if stop.isNil: 0 else: stop.iteration),
      "resultIndex": (if stop.isNil: 0 else: stop.resultIndex),
      "event": (if stop.isNil: 0 else: stop.event),
      "rrTicks": ticks,
      "functionName": (if stop.isNil: cstring"" else: safeCstr(stop.functionName)),
      "errorMessage": (if stop.isNil: cstring"" else: safeCstr(stop.errorMessage)),
      "values": valuesObj
    }

  proc serializeTraceComponent(tc: TraceComponent): JsObject =
    var rows: seq[JsObject] = @[]
    var expr = cstring""
    var errMsg = cstring""
    if not tc.tracepoint.isNil:
      expr = safeCstr(tc.tracepoint.expression)
      errMsg = safeCstr(tc.tracepoint.tracepointError)
      for i, stop in tc.tracepoint.results:
        rows.add(serializeTracepointStop(i, stop))
    elif not tc.source.isNil:
      expr = tc.source
    js{
      "id": tc.id,
      "path": safeCstr(tc.name),
      "line": tc.line,
      "expression": expr,
      "disabled": tc.isDisabled,
      "isLoading": tc.isLoading,
      "error": errMsg,
      "resultCount": rows.len,
      "rows": rows
    }

  proc collectDesktopUiState*(): JsObject =
    ## Collect live CodeTracer renderer state for `codetracer_get_state`.
    let activeTrace = hasActiveDesktopTrace()
    var traceObj: JsObject = jsNull
    if not data.isNil and not data.trace.isNil:
      traceObj = js{
        "recordingId": safeCstr(data.trace.recordingId),
        "program": safeCstr(data.trace.program),
        "lang": cstring($data.trace.lang),
        "workdir": safeCstr(data.trace.workdir)
      }

    var activeEditorKey = cstring""
    var activeFilePath = cstring""
    if not data.isNil and not data.services.isNil and not data.services.editor.isNil:
      activeEditorKey = safeCstr(data.services.editor.active)

    var openEditors: seq[JsObject] = @[]
    if not data.isNil and not data.ui.isNil:
      for key, ed in data.ui.editors:
        if ed.isNil:
          continue
        let edPath =
          if not ed.path.isNil and ed.path.len > 0: ed.path
          else: safeCstr(ed.name)
        let isActive = activeEditorKey.len > 0 and (key == activeEditorKey or ed.name == activeEditorKey)
        if isActive and activeFilePath.len == 0:
          activeFilePath = edPath
        openEditors.add(js{
          "name": safeCstr(ed.name),
          "path": safeCstr(edPath),
          "active": isActive
        })

    if activeFilePath.len == 0:
      activeFilePath = activeEditorKey

    var tracepoints: seq[JsObject] = @[]
    if not data.isNil and not data.ui.isNil:
      for _, comp in data.ui.componentMapping[Content.Trace]:
        let tc = TraceComponent(comp)
        if tc.isNil:
          continue
        tracepoints.add(serializeTraceComponent(tc))

    let eventCount =
      if not data.isNil and not data.services.isNil and not data.services.eventLog.isNil:
        data.services.eventLog.events.len
      else:
        0

    js{
      "hasActiveTrace": activeTrace,
      "trace": traceObj,
      "activeFile": activeFilePath,
      "currentLocation": serializeCurrentLocation(),
      "openEditors": openEditors,
      "locals": serializeCurrentLocals(),
      "tracepoints": tracepoints,
      "eventCount": eventCount
    }

  proc executeDesktopJumpToValueOrigin*(cmd: AgentDebuggerCommand): bool =
    if not hasActiveDesktopTrace():
      return false
    ensureOriginPulseListener()
    let reveal = shouldRevealInEditor(cmd)
    var acted = false
    if shouldQueryOriginChain(cmd) and not data.dapApi.isNil:
      pendingOriginPulse = reveal
      let args = js{
        variableName: cstring(cmd.variable),
        variablePath: [],
        frameId: -1,
        stepId: -1,
        threadId: 0,
        maxHops: 16,
        lazy: false,
        sessionId: cstring"",
        classifySource: true,
      }
      data.dapApi.sendCtRequest(CtOriginChain, args)
      acted = true
    if cmd.line > 0 and reveal:
      revealAndPulseLine(cmd.path, cmd.line, AgentFocusPulseDurationMs)
      acted = true
    acted

  proc executeDesktopAddTracepoint*(cmd: AgentDebuggerCommand): bool =
    if not hasActiveDesktopTrace() or cmd.line <= 0:
      return false
    let editorUI = resolveEditorForPath(cmd.path)
    if editorUI.isNil or editorUI.monacoEditor.isNil:
      return false
    let reveal = shouldRevealInEditor(cmd)
    if reveal:
      if not data.services.isNil and not data.services.editor.isNil and
         not editorUI.name.isNil and editorUI.name.len > 0:
        data.services.editor.active = editorUI.name
      revealLineCenterSafe(editorUI.monacoEditor, cmd.line)
      setMonacoCursorPosition(editorUI.monacoEditor, cmd.line, 1)
    editorUI.lastTraceToggleTime = 0
    if not editorUI.traces.hasKey(cmd.line):
      editorUI.toggleTrace(editorUI.name, cmd.line)
    if not editorUI.traces.hasKey(cmd.line):
      return false
    let traceComp = editorUI.traces[cmd.line]
    if traceComp.isNil:
      return false
    if cmd.expression.len > 0:
      let tpExpr = normalizeTracepointExpression(cmd.expression)
      traceComp.source = cstring(tpExpr)
      traceComp.tracepoint.expression = cstring(tpExpr)
      traceComp.isChanged = true
      traceComp.forceReload = true
      if not traceComp.monacoEditor.isNil:
        setTraceEditorValue(traceComp.monacoEditor, cstring(tpExpr))
    runTracepoints(data)
    true

  proc findTraceComponentForStep(cmd: AgentDebuggerCommand): TraceComponent =
    if data.isNil or data.ui.isNil:
      return nil
    var fallback: TraceComponent = nil
    for _, comp in data.ui.componentMapping[Content.Trace]:
      let tc = TraceComponent(comp)
      if tc.isNil or tc.tracepoint.isNil:
        continue
      if cmd.line > 0 and tc.line != cmd.line:
        continue
      if cmd.path.len > 0 and not tc.name.isNil and
         not pathsMatchSuffix($tc.name, cmd.path):
        continue
      if tc.tracepoint.results.len > 0:
        return tc
      if fallback.isNil:
        fallback = tc
    fallback

  proc executeDesktopStepToTracepointRow*(cmd: AgentDebuggerCommand): bool =
    if not hasActiveDesktopTrace():
      return false
    if cmd.row >= 0:
      let tc = findTraceComponentForStep(cmd)
      if not tc.isNil and not tc.tracepoint.isNil and
         cmd.row < tc.tracepoint.results.len:
        let stop = tc.tracepoint.results[cmd.row]
        let locTicks = stopLocationRRTicksSafe(stop)
        let ticks =
          if locTicks > 0:
            locTicks
          elif stop.rrTicks > 0:
            stop.rrTicks
          else:
            stop.event
        let targetPath =
          if not stop.path.isNil and stop.path.len > 0: stop.path
          else: tc.name
        let targetLine = if stop.line > 0: stop.line else: tc.line
        let traceValue = ProgramEvent(
          kind: TraceLogEvent,
          semanticKind: cstring"",
          highLevelPath: targetPath,
          highLevelLine: targetLine,
          directLocationRRTicks: ticks,
          rrEventId: stop.event,
          tracepointResultIndex: stop.resultIndex,
          eventIndex: stop.iteration,
          content: cstring"",
          metadata: cstring"",
          maxRRTicks: data.maxRRTicks,
          sourceDigest: cstring"",
        )
        if not tc.api.isNil:
          tc.api.emit(CtTraceJump, traceValue)
          tc.api.emit(InternalNewOperation,
                      NewOperation(name: "agent trace jump", stableBusy: true))
        elif not data.viewsApi.isNil:
          data.viewsApi.emit(CtTraceJump, traceValue)
        if targetLine > 0 and shouldRevealInEditor(cmd):
          revealAndPulseLine($targetPath, targetLine, AgentFocusPulseDurationMs)
        return true
    if cmd.step >= 0:
      if not data.services.isNil and not data.services.eventLog.isNil:
        let events = data.services.eventLog.events
        for ev in events:
          if ev.rrEventId == cmd.step or ev.eventIndex == cmd.step:
            if not data.viewsApi.isNil:
              data.viewsApi.emit(CtEventJump, ev)
              if ev.highLevelLine > 0 and shouldRevealInEditor(cmd):
                revealAndPulseLine($ev.highLevelPath, ev.highLevelLine,
                                   AgentFocusPulseDurationMs)
              return true
        if cmd.step < events.len and not data.viewsApi.isNil:
          let ev = events[cmd.step]
          data.viewsApi.emit(CtEventJump, ev)
          if ev.highLevelLine > 0 and shouldRevealInEditor(cmd):
            revealAndPulseLine($ev.highLevelPath, ev.highLevelLine,
                               AgentFocusPulseDurationMs)
          return true
      if not data.dapApi.isNil:
        data.dapApi.sendCtRequest(CtGotoTicks, js{"ticks": cmd.step})
        return true
    false

  proc showToolEvidenceInEditor*(path: string; line: int;
                                 row: int = -1; step: int = -1): bool =
    ## Calm, intentional navigation to a specific evidence screen — invoked
    ## either by the agent's explicit `codetracer_show_evidence` tool call or
    ## by the user clicking "Show in editor" inside an expanded tool-call row.
    if not hasActiveDesktopTrace():
      if line > 0:
        revealAndPulseLine(path, line, AgentFocusPulseDurationMs)
        return true
      return false
    var acted = false
    if row >= 0 or step >= 0:
      let stepCmd = AgentDebuggerCommand(
        kind: adaStepToTracepointRow,
        path: path,
        line: line,
        row: row,
        step: step,
        revealUi: true,
      )
      acted = executeDesktopStepToTracepointRow(stepCmd)
    if line > 0:
      revealAndPulseLine(path, line, AgentFocusPulseDurationMs)
      acted = true
    acted

  proc executeDesktopShowEvidence*(cmd: AgentDebuggerCommand): bool =
    showToolEvidenceInEditor(cmd.path, cmd.line, cmd.row, cmd.step)

  var lastMcpOutputs = JsAssoc[cstring, cstring]{}

  proc recordMcpOutputText(canonical, fingerprint: string; payload: JsObject) =
    let key = cstring(canonical & "|" & fingerprint.strip().toLowerAscii())
    let serialized = jsStringifySync(payload)
    if not serialized.isNil and serialized.len > 0:
      lastMcpOutputs[key] = serialized
      lastMcpOutputs[cstring(canonical)] = serialized

  proc lookupLastMcpOutput*(toolName, rawInputJson: string): string =
    let canonical = canonicalUiMcpToolName(toolName)
    if canonical.len == 0:
      return ""
    let cmd = parseAgentDebuggerCommand(canonical, rawInputJson)
    let key = cstring(canonical & "|" & commandFingerprint(cmd).strip().toLowerAscii())
    if lastMcpOutputs.hasKey(key):
      return $lastMcpOutputs[key]
    if lastMcpOutputs.hasKey(cstring(canonical)):
      return $lastMcpOutputs[cstring(canonical)]
    ""

  proc executeDesktopReRecordTrace*(cmd: AgentDebuggerCommand): bool =
    if not hasActiveDesktopTrace():
      return false
    # Only an own recording is re-recorded (`reRecordRefusal`); for any other
    # the agent is told it failed, and nothing is closed or started.
    if data.trace.isNil or reRecordRefusal(data.trace.ownRecording).len > 0:
      return false
    # Clear pre-refactor tracepoints so removed variable names do not spam EVENT LOG after re-record.
    if not data.ui.isNil:
      for _, ed in data.ui.editors:
        if ed.isNil: continue
        for _, tc in ed.traces:
          if not tc.isNil:
            try: tc.closeTrace()
            except CatchableError: discard
    reRecordCurrent(data, projectOnly = cmd.projectOnly)
    true

  proc waitForOriginChain(timeoutMs: int): Future[JsObject] =
    newPromise(proc(resolve: proc(val: JsObject)) =
      var settled = false
      var timerId = -1
      let cb = proc(payload: JsObject) =
        if not settled:
          settled = true
          if timerId >= 0:
            windowClearTimeout(timerId)
          resolve(payload)
      originChainWaiters.add(cb)
      timerId = windowSetTimeout(proc() =
        if not settled:
          settled = true
          resolve(jsNull)
      , min(timeoutMs, 2_500))
    )

  proc waitForTraceUpdate(timeoutMs: int; targetPath: string = "";
                          targetLine: int = 0): Future[bool] =
    newPromise(proc(resolve: proc(val: bool)) =
      var settled = false
      var pollTimerId = -1
      let deadline = jsNowNumber() + float(min(timeoutMs, 10_000))
      proc finish(ok: bool) =
        if not settled:
          settled = true
          if pollTimerId >= 0:
            windowClearTimeout(pollTimerId)
          resolve(ok)

      let cb = proc() =
        finish(true)
      traceUpdateWaiters.add(cb)

      proc poll() =
        if settled:
          return
        var ready = false
        if targetLine > 0:
          let ed = resolveEditorForPath(targetPath)
          if not ed.isNil and ed.traces.hasKey(targetLine):
            let tc = ed.traces[targetLine]
            if not tc.isNil and not tc.tracepoint.isNil and not tc.isLoading and
               (tc.tracepoint.results.len > 0 or
                (not tc.tracepoint.tracepointError.isNil and tc.tracepoint.tracepointError.len > 0)):
              ready = true
        if not ready and hasRenderedTracepointRowsDom():
          ready = true
        if ready:
          finish(true)
          return
        if jsNowNumber() >= deadline:
          finish(false)
          return
        pollTimerId = windowSetTimeout(poll, 60)

      pollTimerId = windowSetTimeout(poll, 120)
    )

  proc waitForCompleteMove(timeoutMs: int): Future[bool] =
    let startTicks =
      if not data.isNil and not data.services.isNil and not data.services.debugger.isNil:
        data.services.debugger.location.rrTicks
      else:
        -1
    newPromise(proc(resolve: proc(val: bool)) =
      var settled = false
      var pollTimerId = -1
      let deadline = jsNowNumber() + float(min(timeoutMs, 6_000))
      proc finish(ok: bool) =
        if not settled:
          settled = true
          if pollTimerId >= 0:
            windowClearTimeout(pollTimerId)
          resolve(ok)

      let cb = proc() =
        finish(true)
      completeMoveWaiters.add(cb)

      proc poll() =
        if settled:
          return
        if not data.isNil and not data.services.isNil and not data.services.debugger.isNil:
          let curTicks = data.services.debugger.location.rrTicks
          if curTicks != startTicks and not isSessionStatusBusy(data):
            finish(true)
            return
        if jsNowNumber() >= deadline:
          finish(false)
          return
        pollTimerId = windowSetTimeout(poll, 60)

      pollTimerId = windowSetTimeout(poll, 150)
    )

  proc executeDesktopUiMcpTool*(toolName: cstring;
                                argsObj: JsObject;
                                sessionId: cstring = cstring""): Future[JsObject] {.async.} =
    ## Execute one of the 5 real CodeTracer UI-control MCP tools directly
    ## against the live desktop renderer and return `{ ok, result }` or `{ ok: false, error }`.
    let rawTool = if toolName.isNil: "" else: $toolName
    let canonical = canonicalUiMcpToolName(rawTool)
    if canonical.len == 0:
      return js{ "ok": false, "error": cstring("Unknown CodeTracer UI MCP tool: " & rawTool) }

    let argsJsonStr = $jsStringifySync(argsObj)

    if canonical == ToolGetState:
      return js{ "ok": true, "result": collectDesktopUiState() }

    if not hasActiveDesktopTrace():
      return js{ "ok": false, "error": cstring"No active trace is loaded in CodeTracer." }

    ensureOriginPulseListener()
    var cmd = parseAgentDebuggerCommand(canonical, argsJsonStr)
    cmd.delayMs = 0
    let reveal = shouldRevealInEditor(cmd)
    let fp = commandFingerprint(cmd)
    recordMcpExecution(mcpCallDedup, canonical, fp, jsNowMs())

    case canonical
    of ToolJumpToValueOrigin:
      if cmd.variable.len == 0 and cmd.line <= 0:
        return js{ "ok": false, "error": cstring"codetracer_jump_to_value_origin requires a variable name or line number." }
      var originPayload: JsObject = jsNull
      var timedOut = false
      if shouldQueryOriginChain(cmd) and not data.dapApi.isNil:
        let waitFut = waitForOriginChain(2_500)
        let reqArgs = js{
          variableName: cstring(cmd.variable),
          variablePath: [],
          frameId: -1,
          stepId: -1,
          threadId: 0,
          maxHops: 16,
          lazy: false,
          sessionId: cstring"",
          classifySource: true,
        }
        withHeadlessOriginQueryGuard(not reveal):
          data.dapApi.sendCtRequest(CtOriginChain, reqArgs)
        originPayload = await waitFut
        timedOut = originPayload.isNull or originPayload.isUndefined
      let (hopPath, hopLine) = extractOriginTarget(originPayload)
      let targetPath = if hopPath.len > 0: hopPath else: cmd.path
      let targetLine = if hopLine > 0: hopLine else: cmd.line
      if targetLine > 0 and reveal:
        revealAndPulseLine(targetPath, targetLine, AgentFocusPulseDurationMs)
      let hopsVal =
        if not originPayload.isNull and not originPayload.isUndefined and
           jsHasKeySync(originPayload, cstring"hops"):
          originPayload[cstring"hops"]
        else:
          toJs(newSeq[JsObject]())
      var calleeChain: seq[JsObject] = @[]
      try:
        let session = panelSession()
        if not session.isNil and not session.store.isNil:
          let lines = session.store.calltrace.lines.val
          let argsMap = session.store.calltrace.args.val
          # Locate the latest call matching the origin hop's source expression at or before hopTicks.
          var hopTicks: uint64 = 0
          var hopSrc = ""
          if not originPayload.isNull and not originPayload.isUndefined and
             jsHasKeySync(originPayload, cstring"hops") and originPayload[cstring"hops"].length.to(int) > 0:
            let h0 = originPayload[cstring"hops"][0]
            if jsHasKeySync(h0, cstring"sourceExpr"):
              hopSrc = $h0[cstring"sourceExpr"].to(cstring)
            if jsHasKeySync(h0, cstring"location") and jsHasKeySync(h0[cstring"location"], cstring"rrTicks"):
              hopTicks = uint64(h0[cstring"location"][cstring"rrTicks"].to(int))
          var callInputs: seq[CalltraceCalleeInput] = @[]
          for cl in lines:
            var argParts: seq[string] = @[]
            if argsMap.hasKey(cl.callKey):
              for a in argsMap[cl.callKey]:
                if a.name.len > 0:
                  argParts.add(a.name & "=" & a.text)
                elif a.text.len > 0:
                  argParts.add(a.text)
            callInputs.add(CalltraceCalleeInput(
              name: cl.name,
              depth: cl.depth,
              rrTicks: cl.rrTicks,
              path: cl.location.file,
              line: cl.location.line,
              args: argParts.join(", "),
            ))
          # A copy of each element, not the iterator's `lent` one: on the JS
          # backend the `js{...}` literal captures it, and a `lent` cannot be
          # captured (without `-d:nimNoLentIterators` this is a compile error).
          for element in collectCalleeChainFromCalltrace(callInputs, hopSrc, hopTicks):
            let entry = element
            calleeChain.add(js{
              "name": cstring(entry.name),
              "depth": entry.depth,
              "path": cstring(entry.path),
              "line": entry.line,
              "args": cstring(entry.args)
            })
      except CatchableError:
        discard
      let resObj = js{
        "variable": cstring(cmd.variable),
        "targetPath": cstring(targetPath),
        "targetLine": targetLine,
        "headless": not reveal,
        "timedOutWaitingForOriginChain": timedOut,
        "hops": hopsVal,
        "calleeChain": calleeChain,
        "originChain": originPayload,
        "currentLocation": serializeCurrentLocation()
      }
      recordMcpOutputText(canonical, fp, resObj)
      return js{ "ok": true, "result": resObj }

    of ToolAddTracepoint:
      if cmd.line <= 0:
        return js{ "ok": false, "error": cstring"codetracer_add_tracepoint requires a positive 1-based line number." }
      let waitFut = waitForTraceUpdate(10_000, cmd.path, cmd.line)
      let ok = executeDesktopAddTracepoint(cmd)
      if not ok:
        return js{ "ok": false, "error": cstring("Failed to create tracepoint at " & cmd.path & ":" & $cmd.line) }
      if reveal:
        revealAndPulseLine(cmd.path, cmd.line, AgentFocusPulseDurationMs)
      let updated = await waitFut
      # Brief settle so TraceComponent & EventLog finish receiving tracepoint log rows.
      if updated:
        await jsSleepMs(120)
      let editorUI = resolveEditorForPath(cmd.path)
      var tc: TraceComponent = nil
      if not editorUI.isNil and editorUI.traces.hasKey(cmd.line):
        tc = editorUI.traces[cmd.line]
      if tc.isNil:
        tc = findTraceComponentForStep(cmd)
      let normalizedExpr = normalizeTracepointExpression(cmd.expression)
      if tc.isNil:
        let emptyRes = js{
          "path": cstring(cmd.path),
          "line": cmd.line,
          "expression": cstring(cmd.expression),
          "normalizedExpression": cstring(normalizedExpr),
          "headless": not reveal,
          "timedOutWaitingForResults": not updated,
          "resultCount": 0,
          "rows": newSeq[JsObject]()
        }
        recordMcpOutputText(canonical, fp, emptyRes)
        return js{ "ok": true, "result": emptyRes }
      # Collect evaluated tracepoint log strings from EventLog store — or fetch directly
      # via `ct/event-load` when the Event Log tab is hidden in the background.
      var logLines: seq[cstring] = @[]
      try:
        let session = panelSession()
        if not session.isNil and not session.store.isNil:
          for evRow in session.store.eventLog.rows.val:
            if evRow.kindId == TraceLogEventKindId or evRow.kind == "trace":
              let txt = eventLogText(evRow).strip()
              if txt.len > 0:
                logLines.add(cstring(txt))
          if logLines.len < tc.tracepoint.results.len and not session.store.backend.isNil:
            let evJson = await newPromise(proc(resolve: proc(v: JsonNode)) =
              var done = false
              let fut = session.store.backend.send("ct/event-load", %*{
                "start": 0,
                "count": 64,
                "sortAscending": true
              })
              onComplete(fut, proc(resp: JsonNode) =
                if not done:
                  done = true
                  resolve(resp),
                proc(errMsg: string) =
                  if not done:
                    done = true
                    resolve(nil))
              discard setTimeout(proc() =
                if not done:
                  done = true
                  resolve(nil), 1500)
            )
            let fetchedStrs = extractTraceLogLinesFromEventLoad(evJson, TraceLogEventKindId)
            if fetchedStrs.len > logLines.len:
              logLines = @[]
              for txt in fetchedStrs:
                logLines.add(cstring(txt))
      except CatchableError:
        discard
      let serialized = serializeTraceComponent(tc)
      serialized[cstring"logLines"] = toJs(logLines)
      serialized[cstring"normalizedExpression"] = cstring(normalizedExpr)
      serialized[cstring"headless"] = not reveal
      serialized[cstring"timedOutWaitingForResults"] = not updated
      recordMcpOutputText(canonical, fp, serialized)
      return js{ "ok": true, "result": serialized }

    of ToolStepToTracepointRow:
      if cmd.row < 0 and cmd.step < 0:
        return js{ "ok": false, "error": cstring"codetracer_step_to_tracepoint_row requires a non-negative row or step." }
      # Calm headless-first inspection: when not explicitly revealing, read the
      # target tracepoint stop directly without jumping the user's open editor.
      if not reveal and cmd.row >= 0:
        let tc = findTraceComponentForStep(cmd)
        if not tc.isNil and not tc.tracepoint.isNil and
           cmd.row < tc.tracepoint.results.len:
          let stop = tc.tracepoint.results[cmd.row]
          let stopJson = serializeTracepointStop(cmd.row, stop)
          let resObj = js{
            "jumped": false,
            "headless": true,
            "row": cmd.row,
            "step": cmd.step,
            "stop": stopJson,
            "currentLocation": js{
              "path": stopJson[cstring"path"],
              "line": stopJson[cstring"line"],
              "functionName": stopJson[cstring"functionName"],
              "event": stopJson[cstring"event"],
              "rrTicks": stopJson[cstring"rrTicks"]
            },
            "locals": stopJson[cstring"values"]
          }
          recordMcpOutputText(canonical, fp, resObj)
          return js{ "ok": true, "result": resObj }
      let waitFut = waitForCompleteMove(8_000)
      let ok = executeDesktopStepToTracepointRow(cmd)
      if not ok:
        return js{ "ok": false, "error": cstring"Could not jump to the requested tracepoint row or execution step." }
      let moved = await waitFut
      if moved:
        await jsSleepMs(120)
      let resObj = js{
        "jumped": true,
        "headless": not reveal,
        "row": cmd.row,
        "step": cmd.step,
        "timedOutWaitingForStop": not moved,
        "currentLocation": serializeCurrentLocation(),
        "locals": serializeCurrentLocals()
      }
      recordMcpOutputText(canonical, fp, resObj)
      return js{ "ok": true, "result": resObj }

    of ToolShowEvidence:
      if cmd.line <= 0 and cmd.row < 0 and cmd.step < 0:
        return js{ "ok": false, "error": cstring"codetracer_show_evidence requires a target line, row, or step." }
      let ok = executeDesktopShowEvidence(cmd)
      let resObj = js{
        "revealed": ok,
        "path": cstring(cmd.path),
        "line": cmd.line,
        "row": cmd.row,
        "step": cmd.step,
        "currentLocation": serializeCurrentLocation()
      }
      recordMcpOutputText(canonical, fp, resObj)
      return js{ "ok": ok, "result": resObj }

    of ToolReRecordTrace:
      let prevRecordingId =
        if not data.isNil and not data.trace.isNil: $safeCstr(data.trace.recordingId)
        else: ""
      let waitFut = waitForCompleteMove(ReRecordTraceTimeoutMs)
      let ok = executeDesktopReRecordTrace(cmd)
      if not ok:
        return js{ "ok": false, "error": cstring"Failed to start re-record for the active trace." }
      var settled = false
      let deadline = jsNowNumber() + float(ReRecordTraceTimeoutMs)
      while jsNowNumber() < deadline:
        ensureOriginPulseListener()
        let curRecordingId =
          if not data.isNil and not data.trace.isNil: $safeCstr(data.trace.recordingId)
          else: ""
        if curRecordingId.len > 0 and curRecordingId != prevRecordingId and
           not data.services.isNil and not data.services.debugger.isNil and
           data.services.debugger.location.line > 0:
          settled = true
          break
        await jsSleepMs(250)
      if not settled:
        # Also accept a same-recording reload if CtCompleteMove already settled.
        discard waitFut
      await jsSleepMs(120)
      let stateSnap = collectDesktopUiState()
      stateSnap[cstring"triggered"] = true
      stateSnap[cstring"reloadSettled"] = settled
      stateSnap[cstring"previousRecordingId"] = cstring(prevRecordingId)
      return js{ "ok": true, "result": stateSnap }

    else:
      return js{ "ok": false, "error": cstring("Unsupported CodeTracer UI MCP tool: " & canonical) }

  proc onUiMcpRequest*(sender: js, request: JsObject) {.async.} =
    ## Renderer IPC handler for `CODETRACER::ui-mcp-request` sent by
    ## `index/ipc_subsystems/ui_mcp_bridge.nim`.
    if request.isNil or request.isUndefined:
      return
    let requestId =
      if jsHasKeySync(request, cstring"requestId"):
        request[cstring"requestId"].to(cstring)
      else:
        cstring""
    if requestId.len == 0:
      return
    let toolName =
      if jsHasKeySync(request, cstring"tool"):
        request[cstring"tool"].to(cstring)
      else:
        cstring""
    let argsObj =
      if jsHasKeySync(request, cstring"arguments"):
        request[cstring"arguments"]
      else:
        js{}
    let sessionId =
      if jsHasKeySync(request, cstring"sessionId"):
        request[cstring"sessionId"].to(cstring)
      else:
        cstring""
    try:
      let outcome = await executeDesktopUiMcpTool(toolName, argsObj, sessionId)
      outcome[cstring"requestId"] = requestId
      if not data.isNil and not data.ipc.isNil:
        data.ipc.send("CODETRACER::ui-mcp-response", outcome)
    except CatchableError as e:
      if not data.isNil and not data.ipc.isNil:
        data.ipc.send("CODETRACER::ui-mcp-response", js{
          "requestId": requestId,
          "ok": false,
          "error": cstring(e.msg)
        })

  proc buildDesktopAgentTraceSyncHooks*(): AgentTraceSyncHooks =
    AgentTraceSyncHooks(
      hasActiveTrace: hasActiveDesktopTrace,
      shouldSkip: proc(cmd: AgentDebuggerCommand): bool =
        wasRecentlyExecutedByMcp(mcpCallDedup, $cmd.kind, commandFingerprint(cmd), jsNowMs()),
      schedule: proc(delayMs: int; action: proc()) =
        discard windowSetTimeout(action, delayMs),
      onJumpToValueOrigin: executeDesktopJumpToValueOrigin,
      onAddTracepoint: executeDesktopAddTracepoint,
      onStepToTracepointRow: executeDesktopStepToTracepointRow,
      onReRecordTrace: executeDesktopReRecordTrace,
      onShowEvidence: executeDesktopShowEvidence,
      onPulseLine: revealAndPulseLine,
    )

  proc handleAcpToolCallSync*(toolName: cstring;
                              rawInputJson: cstring = cstring"";
                              toolCallId: cstring = cstring""): bool =
    ## Entry point called by `ui/agent_activity.nim` when an ACP tool call
    ## arrives. Deduplicates by `toolCallId` (across `tool_call` and
    ## `tool_call_update`), skips calls already executed through the real
    ## `ui_mcp_bridge` MCP path, and enforces calm headless-first execution
    ## (only driving the editor automatically for explicit `show_evidence`,
    ## `re_record_trace`, or when `followAgentUi` is enabled).
    let idStr = if toolCallId.isNil: "" else: $toolCallId
    if idStr.len > 0 and idStr in dispatchedToolCallIds:
      return false
    let cmd = parseAgentDebuggerCommand(
      if toolName.isNil: "" else: $toolName,
      if rawInputJson.isNil: "" else: $rawInputJson,
      idStr)
    if cmd.kind == adaNone:
      return false
    if not shouldAutoSyncAcpTool(cmd):
      return false
    if wasRecentlyExecutedByMcp(mcpCallDedup, $cmd.kind, commandFingerprint(cmd), jsNowMs()):
      return false
    if idStr.len > 0:
      dispatchedToolCallIds.incl(idStr)
    dispatchAgentDebuggerCommand(cmd, buildDesktopAgentTraceSyncHooks())
