## viewmodels/agent_activity_text.nim
##
## The Agent Activity panel's words and decisions live in
## `nim_agents/activity_text` (CTF-M1: the signal-free logic of the agent
## viewmodels moved into nim-agents), re-exported here under the old import
## path. What stays is the `ct test` run card's vocabulary, because it reads
## `TestRunSummary`, which is built from CodeTracer's own `ct test` event
## contract (`ct_test/contracts`).

import std/strutils
import nim_agents/activity_text
import test_run_summary_vm

export activity_text

const
  AgentAcceptChangesLabel* = "Accept Changes"
  AgentDiscardChangesLabel* = "Discard"
  AgentDiffAcceptedLabel* = "Changes accepted"
  AgentDiffDiscardedLabel* = "Changes discarded"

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
    lower.contains("re_record_trace")

proc parseToolCallPill*(toolName: string): AgentToolPillParts {.noSideEffect.} =
  ## Split a tool call label (e.g. `🔍 jump_to_value_origin("can_settle_insolvent")`)
  ## into its readable tool name, concise arguments summary, and whether it is
  ## one of CodeTracer's synchronized debugger tools.
  let trimmed = toolName.strip()
  result.isDebuggerTool = isDebuggerSyncToolName(trimmed)
  let openIdx = trimmed.find('(')
  let closeIdx = trimmed.rfind(')')
  if openIdx > 0 and closeIdx > openIdx:
    result.name = trimmed[0 ..< openIdx].strip()
    result.argsSummary = trimmed[openIdx + 1 ..< closeIdx].strip()
  else:
    result.name = trimmed
    result.argsSummary = ""

proc toolStatusLabel*(status: string): string {.noSideEffect.} =
  case toolState(status)
  of atsRunning: "Running"
  of atsDone: "Completed"
  of atsFailed: "Failed"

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
