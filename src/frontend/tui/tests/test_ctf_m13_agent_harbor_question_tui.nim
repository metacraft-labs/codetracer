## CTF-M13, the terminal: a live Agent Harbor session that plays a scenario
## in which the agent asks the human a question, opened in its tab and drawn
## by the terminal's activity renderer.
##
## Through the product's own entry points, as the CTF-M3 activity test
## (`test_ctf_m3_agent_harbor_activity_tui.nim`) does: the host source the
## terminal builds (`agent_harbor_source`), `tickAgentHarbor` as the
## terminal's loop calls it, the session opened from the top bar's item with
## an SGR press and the menu's keys, and the activity read through the hook
## the shell paints the tab with (`AgentHarborHooks.activity`), whose cells
## carry the ink and weight a terminal shows. The Agent Harbor side is a
## private, real `ah server` (nim-agent-harbor's `testing/real_server`)
## whose session is a `mockAgentTask` (`testing/server_launch`: no sandbox,
## repo mode `none`, an `in_place` working copy, an empty model): Agent
## Harbor's own `mock-agent` plays Agent Harbor's own scenario
## `tests/scenarios/e2e/agent_question_confirm.yaml`, in which the agent asks
## the human to confirm a deletion ("Delete temp/scratch.tmp?") through an
## ACP `session/request_permission`. No mocks.
##
## What is asserted, live:
##
## 1. The session's events show with their presentations from nim-agents'
##    `session_event_types` table: every event the server sent is a type the
##    table names, no row of the drawn activity is a type's bare name (the
##    fallback for a type with no words), and the operator's prompt is drawn
##    as the turn's label: in the label ink, bold.
##
## And, PENDING, each reported as a skip with its reason and run by its
## variable (it fails until its reason is gone):
##
## 2. While the server holds the question, the activity draws its prompt
##    once, in the warning ink. Pending: the session never holds. `ah`
##    0.6.17 approves an ACP agent's `session/request_permission`
##    automatically instead of holding it as a question, and `mock-agent`
##    plays the scenario's `agentQuestion` step as an `AskUserQuestion` tool
##    call that does not wait (measured against `ah` 0.6.17 and Agent
##    Harbor's `mock-agent` on 2026-12-02: the session ran on to its tool
##    call and result and sent no `agent_question`).
##    `CT_PENDING_LIVE_HELD_TIMELINE=1` runs it.
## 3. The inbox shows the held question as a held card. Pending: the hold
##    above; the terminal's live mount has no inbox (the inbox panel is drawn
##    in stories only); and `ah` 0.6.17 answers the inbox's stream and cursor
##    routes with 404. `CT_PENDING_LIVE_INBOX_HELD=1` runs it.
## 4. An answer typed for the question reaches the server and the session
##    moves on past it. Pending: the hold above, and typing into a held
##    question's answer field (the terminal does not yet apply keystrokes to
##    it). `CT_PENDING_LIVE_ANSWER=1` runs it.
##
## Cases 3 and 4 have no product entry point to drive yet, so their bodies
## say what they will assert and fail when run; they are written now so the
## reason, not a missing test, is what keeps them from passing.
##
## What it needs, and how it fails without it (a skipped suite would read as
## a pass): the server (`ah` on PATH, or `AH_SERVER_BIN`), `mock-agent`
## (`MOCK_AGENT_BIN`, or on PATH) and the scenario (`AH_SCENARIO_DIR`, or
## `ah/agent-harbor/tests/scenarios/e2e` in the workspace holding this
## checkout). Each case fails, naming what is missing.

import std/[json, monotimes, os, strutils, times, unittest]

import nim_agent_harbor
import nim_agent_harbor/testing/[real_server, server_launch]
import nim_agents/agent_harbor/session_event_types
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm

import ../app/runtime
import ../app/tui_app
import ../app/views/shell
import ../app/views/styled_row
import ../app/theme/capabilities
import ../../viewmodel/keymap/[editing_keymap, keymap_router]
import ../../viewmodel/views/agent_harbor_palette
import ../host/agent_harbor_source
import headless_app/welcome_tabs

const
  apiKey = "codetracer-tui-question-key"
  ScenarioFile = "agent_question_confirm.yaml"
  Prompt = "Delete the scratch file in the temp directory"
    ## The scenario's user input: mock-agent answers the prompt it expects.
  QuestionPrompt = "Delete temp/scratch.tmp?"
  Enter = "\r"
  Down = "\x1b[B"
  Cols = 200
  Rows = 50
  ActivityRows = 400
    ## The activity drawn this tall holds every line of the session at once.

proc caps(): TerminalCapabilities =
  resolveCapabilities(
    initTerminalEnv(term = "xterm-256color", colorterm = "truecolor",
                    lang = "en_US.UTF-8"),
    initCapabilityFlags())

proc newRuntime(): TuiRuntime =
  result = newTuiRuntime(newTuiApp(), caps(), Cols, Rows)
  discard result.enableLayoutBinding()
  result.selectBase(bkVim, ksFlag)
  result.refreshMenuForKeymap()

proc scenarioPath(): string =
  ## The scenario, from `AH_SCENARIO_DIR` or the workspace's agent-harbor
  ## checkout above this one; "" when neither has it.
  let fromEnv = getEnv("AH_SCENARIO_DIR")
  if fromEnv.len > 0:
    return (if fileExists(fromEnv / ScenarioFile): fromEnv / ScenarioFile else: "")
  var dir = currentSourcePath().parentDir
  while true:
    let candidate = dir / "ah" / "agent-harbor" / "tests" / "scenarios" /
                    "e2e" / ScenarioFile
    if fileExists(candidate): return candidate
    let parent = dir.parentDir
    if parent == dir or parent.len == 0: return ""
    dir = parent

proc tickUntil(rt: TuiRuntime; source: AgentHarborSource;
               done: proc(): bool; seconds = 60): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard rt.tickAgentHarbor(source)
    if done(): return true
    sleep(20)
  false

proc itemCol(rt: TuiRuntime): int =
  result = -1
  for seg in rt.shellScreenOf().topBarLayout.segments:
    if seg.part == tpAgentHarbor: result = seg.col

proc click(rt: TuiRuntime; row, col: int) =
  ## A left press and release at the 0-based cell (SGR mouse, 1-based).
  discard rt.handleToken("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "M", 0)
  discard rt.handleToken("\x1b[<0;" & $(col + 1) & ";" & $(row + 1) & "m", 0)

proc openFirstListed(rt: TuiRuntime; source: AgentHarborSource): string =
  ## Opens the session list from the top bar's item and chooses its first
  ## entry from the keyboard; returns the chosen session's id.
  rt.click(0, rt.itemCol())
  let id = rt.app.contextMenu.menu.entries[0].value
  if rt.app.contextMenu.selected < 0: discard rt.handleToken(Down, 0)
  discard rt.handleToken(Enter, 0)
  discard rt.tickAgentHarbor(source)
  id

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc startScenarioSession(server: RealServer; mockAgent, scenario: string): string =
  let work = server.root / "work"
  createDir(work)
  let created = server.creator.createTask(
    mockAgentTask(work, Prompt, mockAgent, scenario))
  doAssert created.sessionIds.len == 1
  created.sessionIds[0]

proc history(server: RealServer; id: string): seq[JsonNode] =
  ## The session's events, oldest first.
  for e in server.creator.readEventHistoryJson(id, limit = 500){"events"}:
    result.add e

proc typesOf(events: seq[JsonNode]): seq[string] =
  for e in events:
    let t = e{"type"}.getStr
    if t notin result: result.add t

proc heldQuestion(events: seq[JsonNode]): JsonNode =
  ## The last `agent_question` the session holds: one with no answer
  ## (`session_resumed`) after it, or nil.
  for e in events:
    case e{"type"}.getStr
    of "agent_question": result = e
    of "session_resumed": result = nil
    else: discard

proc waitForQuiet(server: RealServer; id: string) =
  ## Until the session's history stops growing for two seconds (a scenario
  ## session ends within seconds, and may add a last `status` after its
  ## lifecycle completes).
  var last = -1
  var still = 0
  let deadline = getMonoTime() + initDuration(seconds = 90)
  while getMonoTime() < deadline and still < 4:
    sleep(500)
    let now = server.creator.readEventHistoryJson(id, limit = 1)["total_count"].getInt()
    if now == last and now > 0: inc still else: still = 0
    last = now

type Drawn = object
  rows: seq[string]        ## the activity's rows as text
  grid: StyledGrid         ## the activity as the shell paints it

proc activityOf(rt: TuiRuntime; id: string): Drawn =
  ## The opened session's activity, through the hook the shell paints the
  ## tab with, tall enough to hold every line.
  result.grid = rt.app.agentHarbor.activity(id, Cols, ActivityRows)
  for r in 0 ..< result.grid.height:
    result.rows.add result.grid.rowText(r)

proc cellOf(d: Drawn; text: string): tuple[row, col: int] =
  ## The cell where `text` starts in the drawn activity, counted in cells (a
  ## wide glyph before it takes two), or (-1, -1).
  for r in 0 ..< d.grid.height:
    if text notin d.rows[r]: continue
    for c in 0 ..< d.grid.width:
      var s = ""
      var k = c
      while k < d.grid.width and s.len < text.len:
        s.add d.grid.runeAt(r, k)
        inc k
      if s.startsWith(text): return (r, c)
  (-1, -1)

proc countRows(d: Drawn; text: string): int =
  for row in d.rows:
    if text in row: inc result

let binary = serverBinary()
let mockAgent = mockAgentBinary()
let scenario = scenarioPath()

template needsHarness(body: untyped) =
  var missing: seq[string]
  if binary.len == 0:
    missing.add "the server: `ah` is not on PATH and AH_SERVER_BIN is unset"
  if mockAgent.len == 0:
    missing.add "mock-agent: MOCK_AGENT_BIN is unset and it is not on PATH"
  if scenario.len == 0:
    missing.add ScenarioFile & ": AH_SCENARIO_DIR is unset and no " &
      "ah/agent-harbor checkout holds it"
  if missing.len > 0:
    echo "cannot run: " & missing.join("; ")
    fail()
  else:
    body

suite "CTF-M13: a scenario session's activity in the terminal":
  test "every event shows with its presentation; the prompt is the bold label":
    needsHarness:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.startScenarioSession(mockAgent, scenario)
      let rt = newRuntime()
      let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
        baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
      defer: source.close()
      rt.wireAgentHarbor(source)
      let listed = rt.tickUntil(source, proc(): bool = source.listedCount == 1)
      let opened = rt.openFirstListed(source)
      server.waitForQuiet(id)
      let ready = rt.tickUntil(source, proc(): bool =
        let t = source.timelineOf(opened)
        not t.isNil and t.state.val == asReady and t.lines.len > 0)
      let types = server.history(id).typesOf
      let drawn = rt.activityOf(opened)
      let at = drawn.cellOf(Prompt)
      let p = ahPalette(rt.caps.mode)
      checkpoint "event types the server sent: " & types.join(", ")
      check listed
      check opened == id
      check ready
      check rt.app.welcomeTabs.shownTab.kind == wtkAgentSession
      check types.len > 0
      for t in types:
        checkpoint t
        check isSessionEventType(t)
      for row in drawn.rows:
        let text = row.strip()
        for entry in SessionEventTypes:
          if text == entry.wire.replace('_', ' '):
            checkpoint "a bare type name: " & text
            check entry.presentation == sepGenericRow
      check at.row >= 0
      if at.row >= 0:
        let style = drawn.grid.styleAt(at.row, at.col)
        check style.fg == timelineInk(p, "label")
        check style.bold

suite "PENDING: the held question in the terminal, the inbox, and the answer":
  test "the activity draws the held question once, in the warning ink":
    if getEnv("CT_PENDING_LIVE_HELD_TIMELINE") != "1":
      echo "  SKIP: PENDING until Agent Harbor holds an ACP agent's " &
        "permission request as a question (`ah` 0.6.17 approves it " &
        "automatically, and mock-agent's question step does not wait). " &
        "CT_PENDING_LIVE_HELD_TIMELINE=1 runs it."
      skip()
    else:
      needsHarness:
        let server = startServer(binary, apiKey)
        defer: server.stop()
        let id = server.startScenarioSession(mockAgent, scenario)
        let rt = newRuntime()
        let source = newAgentHarborSource(AgentHarborServerChoice(found: true,
          baseUrl: server.baseUrl, apiKey: apiKey, origin: soConfiguration))
        defer: source.close()
        rt.wireAgentHarbor(source)
        discard rt.tickUntil(source, proc(): bool = source.listedCount == 1)
        let opened = rt.openFirstListed(source)
        let held = rt.tickUntil(source, proc(): bool =
          not heldQuestion(server.history(id)).isNil and
            rt.activityOf(opened).countRows(QuestionPrompt) > 0)
        let drawn = rt.activityOf(opened)
        let at = drawn.cellOf(QuestionPrompt)
        let p = ahPalette(rt.caps.mode)
        checkpoint "event types the server sent: " &
          server.history(id).typesOf.join(", ")
        check held
        check drawn.countRows(QuestionPrompt) == 1
        check at.row >= 0
        if at.row >= 0:
          check drawn.grid.styleAt(at.row, at.col).fg ==
            timelineInk(p, "warning")

  test "the inbox shows the held question as a held card":
    if getEnv("CT_PENDING_LIVE_INBOX_HELD") != "1":
      echo "  SKIP: PENDING until a session holds its question (above), the " &
        "terminal's live mount shows the inbox, and Agent Harbor serves the " &
        "inbox's stream and cursor routes (`ah` 0.6.17 answers them 404). " &
        "CT_PENDING_LIVE_INBOX_HELD=1 runs it."
      skip()
    else:
      # To assert, once the live mount shows the inbox: the held session's
      # card in the inbox panel is a held question (`ikBlockedQuestion`)
      # showing the question's prompt in the warning ink.
      echo "the terminal's live mount has no inbox to read yet"
      fail()

  test "an answer typed for the question reaches the server and the session moves on":
    if getEnv("CT_PENDING_LIVE_ANSWER") != "1":
      echo "  SKIP: PENDING until a session holds its question (above) and " &
        "the terminal applies keystrokes to a held question's answer field. " &
        "CT_PENDING_LIVE_ANSWER=1 runs it."
      skip()
    else:
      # To assert, once typing is wired: focusing the held question's answer
      # field, typing an answer and pressing Enter sends it
      # (`answerQuestion`); the server's history then has `session_resumed`
      # after the `agent_question`, and the activity draws the question
      # answered (no longer in the warning ink).
      echo "the terminal does not apply keystrokes to an answer field yet"
      fail()
