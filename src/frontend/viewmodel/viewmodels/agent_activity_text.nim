## viewmodels/agent_activity_text.nim
##
## The Agent Activity panel's words and decisions live in
## `nim_agents/activity_text` (CTF-M1: the signal-free logic of the agent
## viewmodels moved into nim-agents), re-exported here under the old import
## path. What stays is the `ct test` run card's vocabulary, because it reads
## `TestRunSummary`, which is built from CodeTracer's own `ct test` event
## contract (`ct_test/contracts`).

import std/[json, strutils]
import nim_agents/activity_text
import test_run_summary_vm

export activity_text

const
  AgentAcceptChangesLabel* = "Accept Changes"
  AgentDiscardChangesLabel* = "Discard"
  AgentDiffAcceptedLabel* = "Changes accepted"
  AgentDiffDiscardedLabel* = "Changes discarded"
  AgentShowEvidenceLabel* = "Show in editor"

type
  AgentToolPillParts* = object
    name*: string
    argsSummary*: string
    isDebuggerTool*: bool

proc isDebuggerSyncToolName*(toolName: string): bool {.noSideEffect.} =
  let lower = toolName.toLowerAscii()
  lower.contains("jump_to_value_origin") or
    lower.contains("add_tracepoint") or
    lower.contains("step_to_tracepoint_row") or
    lower.contains("step_to_event") or
    lower.contains("re_record_trace") or
    lower.contains("show_evidence") or
    lower.contains("present_finding")

proc cleanToolDisplayName*(raw: string): string {.noSideEffect.} =
  ## Turn verbose MCP/ACP tool names (`Tool: codetracer-ui/codetracer_jump_to_value_origin`
  ## or temp-workspace shell commands) into concise, human-readable pill labels.
  var s = raw.strip()
  let lower = s.toLowerAscii()
  if lower.contains("codetracer_get_state"): return "Get State"
  if lower.contains("codetracer_jump_to_value_origin"): return "Value Origin"
  if lower.contains("codetracer_add_tracepoint"): return "Tracepoint"
  if lower.contains("codetracer_step_to_tracepoint_row"): return "Step to Tracepoint"
  if lower.contains("codetracer_show_evidence"): return "Show Evidence"
  if lower.contains("codetracer_re_record_trace"): return "Record Trace"
  # Strip ephemeral scenario workspace prefixes if present.
  let projIdx = s.find("/project/")
  if s.contains("/tmp/ct-scenario-") and projIdx >= 0:
    let prefixEnd = s.find("/tmp/ct-scenario-")
    s = s[0 ..< prefixEnd] & s[projIdx + 9 .. ^1]
  elif s.contains("/tmp/ct-scenario-"):
    let prefixEnd = s.find("/tmp/ct-scenario-")
    let projOnly = s.find("/project", prefixEnd)
    if projOnly >= 0:
      s = s[0 ..< prefixEnd] & "." & s[projOnly + 8 .. ^1]
  s

proc parseToolCallPill*(toolName: string): AgentToolPillParts {.noSideEffect.} =
  ## Split a tool call label (e.g. `🔍 jump_to_value_origin("can_settle_insolvent")`)
  ## into its readable tool name, concise arguments summary, and whether it is
  ## one of CodeTracer's synchronized debugger tools.
  let trimmed = toolName.strip()
  result.isDebuggerTool = isDebuggerSyncToolName(trimmed)
  let openIdx = trimmed.find('(')
  let closeIdx = trimmed.rfind(')')
  if openIdx > 0 and closeIdx > openIdx:
    result.name = cleanToolDisplayName(trimmed[0 ..< openIdx].strip())
    result.argsSummary = trimmed[openIdx + 1 ..< closeIdx].strip()
  else:
    result.name = cleanToolDisplayName(trimmed)
    result.argsSummary = ""

proc toolStatusLabel*(status: string): string {.noSideEffect.} =
  case toolState(status)
  of atsRunning: "Running"
  of atsDone: "Completed"
  of atsFailed: "Failed"

const Bn254PrimeStr = "21888242871839275222246405745257275088548364400416034343698204186575808495617"

proc decimalSubSmall(a, b: string): int =
  ## Exact non-negative difference `a - b` for equal-length decimal strings,
  ## returning -1 if `a < b` or `a - b > 1_000_000`.
  if a.len != b.len: return -1
  var borrow = 0
  var place = 1
  var diff = 0
  for idx in countdown(a.len - 1, 0):
    let da = ord(a[idx]) - ord('0')
    let db = ord(b[idx]) - ord('0')
    var d = da - db - borrow
    if d < 0:
      d += 10
      borrow = 1
    else:
      borrow = 0
    if place <= 1_000_000:
      diff += d * place
      place *= 10
    elif d != 0:
      return -1
  if borrow != 0 or diff > 1_000_000: return -1
  diff

proc annotateWrappedBn254Fields*(s: string): string =
  ## Shorten huge near-modulus BN254 field elements in tool outputs while
  ## mathematically annotating the signed offset (e.g. `21888242...95367 (-250 mod p)`).
  result = ""
  var i = 0
  while i < s.len:
    if s[i] in {'0'..'9'}:
      var j = i
      while j < s.len and s[j] in {'0'..'9'}:
        inc j
      let num = s[i ..< j]
      if num.len == Bn254PrimeStr.len and num.startsWith("2188824287183927522224640"):
        let neg = decimalSubSmall(Bn254PrimeStr, num)
        if neg > 0:
          result.add(num[0..7] & "..." & num[^5..^1] & " (-" & $neg & " mod p)")
          i = j
          continue
      result.add(num)
      i = j
    else:
      result.add(s[i])
      inc i

proc unwrapMcpJsonString(raw: string): JsonNode =
  ## Parse raw JSON or MCP `[{"text":"{...}","type":"text"}]` wrapper cleanly.
  let trimmed = raw.strip()
  if trimmed.len == 0 or trimmed[0] notin {'{', '['}: return nil
  try:
    var node = parseJson(trimmed)
    if node.kind == JArray and node.len > 0 and node[0].kind == JObject:
      let inner = node[0].getOrDefault("text")
      if inner != nil and inner.kind == JString:
        let innerStr = inner.getStr().strip()
        if innerStr.len > 0 and innerStr[0] in {'{', '['}:
          try:
            return parseJson(innerStr)
          except:
            return inner
        return inner
    if node.kind == JObject and node.hasKey("content") and node["content"].kind == JArray and node["content"].len > 0:
      let c0 = node["content"][0]
      if c0.kind == JObject and c0.hasKey("text") and c0["text"].kind == JString:
        let c0Str = c0["text"].getStr().strip()
        if c0Str.len > 0 and c0Str[0] in {'{', '['}:
          try:
            return parseJson(c0Str)
          except:
            return c0["text"]
        return c0["text"]
    return node
  except:
    return nil

proc formatDiffDisplayPath*(path: string; workspaceRoot: string = ""): string {.noSideEffect.}

proc formatToolInputForDisplay*(toolName, rawInput: string): string =
  ## Concise, readable input summary for an expanded Agent Activity tool row.
  let trimmed = rawInput.strip()
  if trimmed.len == 0: return ""
  let j = unwrapMcpJsonString(trimmed)
  if j == nil or j.kind != JObject:
    return cleanToolDisplayName(trimmed)
  let args =
    if j.hasKey("arguments") and j["arguments"].kind == JObject: j["arguments"]
    else: j
  var parts: seq[string] = @[]
  if args.hasKey("variable") and args["variable"].kind == JString:
    parts.add("variable: " & args["variable"].getStr())
  if args.hasKey("path") and args["path"].kind == JString:
    var p = formatDiffDisplayPath(args["path"].getStr())
    if args.hasKey("line") and args["line"].kind == JInt:
      p.add(":" & $args["line"].getInt())
    parts.add("target: " & p)
  if args.hasKey("expression") and args["expression"].kind == JString:
    parts.add("expr: " & args["expression"].getStr())
  if args.hasKey("cmd") and args["cmd"].kind == JString:
    let cmdStr = args["cmd"].getStr()
    parts.add("cmd: " & cmdStr[0 ..< min(cmdStr.len, 80)])
  if parts.len > 0:
    return parts.join("  |  ")
  if args.len == 0:
    return "(active trace)"
  return cleanToolDisplayName(trimmed)

proc formatToolOutputForDisplay*(toolName, rawOutput: string): string =
  ## Scannable, developer-friendly Output formatter for CodeTracer debugger MCP
  ## tools (`Value Origin`, `Tracepoint`, `Get State`, `Record Trace`).
  let trimmed = rawOutput.strip()
  if trimmed.len == 0: return ""
  let lower = toolName.toLowerAscii()
  let j = unwrapMcpJsonString(trimmed)
  if j == nil:
    return annotateWrappedBn254Fields(cleanToolDisplayName(trimmed))
  if j.kind == JString:
    return annotateWrappedBn254Fields(cleanToolDisplayName(j.getStr()))
  if j.kind != JObject:
    return annotateWrappedBn254Fields(cleanToolDisplayName(trimmed))

  # 1. Value Origin: show real origin hops + real callee chain (args & values)
  if lower.contains("value_origin") or lower.contains("value origin") or j.hasKey("originChain"):
    var lines: seq[string] = @[]
    let varName = if j.hasKey("variable"): j["variable"].getStr() else: ""
    let tPath = if j.hasKey("targetPath"): formatDiffDisplayPath(j["targetPath"].getStr()) else: ""
    let tLine = if j.hasKey("targetLine"): j["targetLine"].getInt() else: 0
    if varName.len > 0 and tPath.len > 0 and tLine > 0:
      lines.add(varName & "  <-  " & tPath & ":" & $tLine)
    if j.hasKey("hops") and j["hops"].kind == JArray:
      for h in j["hops"]:
        if h.kind == JObject:
          let srcExpr = if h.hasKey("sourceExpr"): h["sourceExpr"].getStr().strip() else: ""
          if srcExpr.len > 0:
            let cleanExpr = srcExpr.replace("( ", "(").replace(", )", ")").replace(" )", ")").replace("  ", " ")
            lines.add("  origin: " & cleanExpr)
    if j.hasKey("calleeChain") and j["calleeChain"].kind == JArray:
      for c in j["calleeChain"]:
        if c.kind == JObject:
          let fn = if c.hasKey("name"): c["name"].getStr() else: ""
          let depth = if c.hasKey("depth"): c["depth"].getInt() else: 0
          let cLine = if c.hasKey("line"): c["line"].getInt() else: 0
          let cPath = if c.hasKey("path"): formatDiffDisplayPath(c["path"].getStr()) else: ""
          let argsStr = if c.hasKey("args"): annotateWrappedBn254Fields(c["args"].getStr()) else: ""
          let indent = "  ".repeat(max(0, depth))
          var row = indent & "-> " & fn & "(" & argsStr & ")"
          if cPath.len > 0 and cLine > 0:
            row.add("  [" & cPath & ":" & $cLine & "]")
          lines.add(row)
    if lines.len > 0:
      return lines.join("\n")

  # 2. Tracepoint: show every real evaluated pass cleanly one-per-line
  if lower.contains("tracepoint") or j.hasKey("logLines") or j.hasKey("resultCount"):
    var lines: seq[string] = @[]
    let p = if j.hasKey("path"): formatDiffDisplayPath(j["path"].getStr()) else: ""
    let ln = if j.hasKey("line"): j["line"].getInt() else: 0
    let cnt = if j.hasKey("resultCount"): j["resultCount"].getInt() else: 0
    if p.len > 0 and ln > 0:
      lines.add($cnt & " passes at " & p & ":" & $ln)
    if j.hasKey("logLines") and j["logLines"].kind == JArray and j["logLines"].len > 0:
      var idx = 0
      for item in j["logLines"]:
        if item.kind == JString:
          var txt = item.getStr().strip()
          if txt.startsWith("trace: "):
            txt = txt[7 .. ^1].strip()
          lines.add("#" & $idx & "  " & annotateWrappedBn254Fields(txt))
          inc idx
    elif j.hasKey("rows") and j["rows"].kind == JArray:
      for r in j["rows"]:
        if r.kind == JObject:
          let ri = if r.hasKey("row"): r["row"].getInt() else: 0
          let ev = if r.hasKey("rrTicks"): r["rrTicks"].getInt() else: 0
          lines.add("#" & $ri & "  tick=" & $ev)
    if lines.len > 0:
      return lines.join("\n")

  # 3. Record Trace / Get State: concise status summary
  if j.hasKey("reloadSettled") or j.hasKey("hasActiveTrace"):
    var lines: seq[string] = @[]
    if j.hasKey("trace") and j["trace"].kind == JObject:
      let prog = j["trace"].getOrDefault("program")
      let lang = j["trace"].getOrDefault("lang")
      if prog != nil and prog.kind == JString:
        lines.add("trace: " & prog.getStr() & (if lang != nil and lang.kind == JString: " (" & lang.getStr() & ")" else: ""))
    if j.hasKey("currentLocation") and j["currentLocation"].kind == JObject:
      let loc = j["currentLocation"]
      let lp = if loc.hasKey("path"): formatDiffDisplayPath(loc["path"].getStr()) else: ""
      let ll = if loc.hasKey("line"): loc["line"].getInt() else: 0
      if lp.len > 0 and ll > 0:
        lines.add("location: " & lp & ":" & $ll)
    if j.hasKey("reloadSettled"):
      lines.add("reloadSettled: " & $j["reloadSettled"].getBool())
    if lines.len > 0:
      return lines.join("\n")

  annotateWrappedBn254Fields(cleanToolDisplayName(trimmed))

proc formatDiffDisplayPath*(path: string; workspaceRoot: string = ""): string {.noSideEffect.} =
  ## Format a file path for `.agent-diff-file-path` as a workspace-relative
  ## path (e.g. `src/settlement.nr` instead of
  ## `/tmp/ct-scenario-.../project/src/settlement.nr`). Already-relative paths
  ## and short synthetic paths like `/repo/a.nim` are preserved verbatim when
  ## no workspace root matches.
  let normPath = path.replace('\\', '/').strip()
  if normPath.len == 0:
    return ""
  if workspaceRoot.len > 0:
    var normRoot = workspaceRoot.replace('\\', '/').strip()
    while normRoot.len > 1 and normRoot.endsWith("/"):
      normRoot.setLen(normRoot.len - 1)
    if normRoot.len > 0 and normPath.startsWith(normRoot & "/"):
      return normPath[normRoot.len + 1 .. ^1]
  if not normPath.startsWith("/") and
     not (normPath.len >= 3 and normPath[1] == ':' and normPath[2] == '/'):
    return normPath
  const projectMarkers = [
    "/src/", "/tests/", "/test/", "/lib/", "/crates/", "/packages/",
    "/app/", "/include/", "/cmd/", "/pkg/", "/scripts/", "/demos/"
  ]
  for marker in projectMarkers:
    let idx = normPath.rfind(marker)
    if idx >= 0:
      return normPath[idx + 1 .. ^1]
  if normPath.startsWith("/tmp/") or normPath.startsWith("/var/folders/"):
    let projIdx = normPath.rfind("/project/")
    if projIdx >= 0 and projIdx + 9 < normPath.len:
      return normPath[projIdx + 9 .. ^1]
  normPath

# ---------------------------------------------------------------------------
# AA-2 — a `ct test` run's card
# ---------------------------------------------------------------------------

type
  TestRunState* = enum
    ## Three-valued rather than boolean: "running" is not a kind of failure,
    ## and an empty run is not a kind of success.
    trsRunning = "running"
    trsFailed = "failed"
    trsPassed = "passed"

proc testRunState*(summary: TestRunSummary): TestRunState =
  if summary.inProgress: trsRunning
  elif summary.failed > 0 or summary.errored > 0: trsFailed
  else: trsPassed

proc testRunTitle*(summary: TestRunSummary): string =
  ## What the card calls itself.
  ##
  ## The runner's own reported command when there is one, because that is the
  ## thing the reviewer actually asked for; otherwise the provider's id.  Never
  ## a reconstructed command line — a command CodeTracer invented would read as
  ## one that ran.
  if summary.commandLine.len > 0:
    summary.commandLine
  elif summary.providerId.len > 0:
    summary.providerId
  else:
    "ct test"

proc testRowDetailText*(row: TestRunRow): string =
  ## The line an expanded test shows: its status and how long it took.
  ## §2.1.2: "an individual test can be expanded to its status, duration and
  ## captured output."  A duration of zero is omitted rather than printed,
  ## for the same reason a zero count is: it is not a measurement.
  result = "Status: " & $row.outcome
  if row.durationMs > 0:
    result.add " · Duration: " & formatDurationMs(row.durationMs)

proc testRowDurationText*(row: TestRunRow): string =
  if row.durationMs > 0: formatDurationMs(row.durationMs) else: ""
