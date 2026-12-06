## CTF-M13, the window: a live Agent Harbor session that plays a scenario in
## which the agent asks the human a question, opened in its tab through the
## window's Agent Harbor glue (`host/agent_harbor_window`) and drawn as the
## window draws it (`main.nim`'s `drawAgentHarborTab`: the tab, with the
## session's activity, in the dark palette) into a real isonim-gpui shadow
## tree (the shim loaded in process; no window), read back through its
## `data-ah-*` facts.
##
## The Agent Harbor side is a private, real `ah server` (nim-agent-harbor's
## `testing/real_server`) whose session is a `mockAgentTask`
## (`testing/server_launch`: no sandbox, repo mode `none`, an `in_place`
## working copy, an empty model): Agent Harbor's own `mock-agent` plays Agent
## Harbor's own scenario `tests/scenarios/e2e/agent_question_confirm.yaml`,
## in which the agent asks the human to confirm a deletion ("Delete
## temp/scratch.tmp?") through an ACP `session/request_permission`. No mocks.
##
## What is asserted, live:
##
## 1. The session's events show with their presentations from nim-agents'
##    `session_event_types` table: every event the server sent is a type the
##    table names, no drawn text of the activity is a type's bare name (the
##    fallback for a type with no words), and the operator's prompt is drawn
##    as the turn's label (`data-ah-part=label`, in the label ink).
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
##    above; the window's live mount has no inbox (the inbox panel is drawn
##    in stories only); and `ah` 0.6.17 answers the inbox's stream and cursor
##    routes with 404. `CT_PENDING_LIVE_INBOX_HELD=1` runs it.
## 4. An answer typed for the question reaches the server and the session
##    moves on past it. Pending: the hold above, and typing into a held
##    question's answer field (the window does not yet apply keystrokes to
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
##
## Trap 13 / §29 (`Verification-Harness-Traps.md`): the helpers only
## collect; every `check` is in a test body.

import std/[json, monotimes, os, strutils, times, unittest]

import nim_agent_harbor
import nim_agent_harbor/testing/[real_server, server_launch]
import nim_agents/agent_harbor/session_event_types
import codetracer_embed
import nim_agents_isonim_viewmodels
import isonim_gpui/renderer
from isonim_gpui/bindings import gpui_reset_tree
import headless_app/welcome_tabs
import headless_app/agent_harbor_host
import ../host/agent_harbor_window
import ../agent_harbor/ah_agent_session_tab
import ../../viewmodel/views/agent_harbor_palette

const
  apiKey = "codetracer-gpui-question-key"
  ScenarioFile = "agent_question_confirm.yaml"
  Prompt = "Delete the scratch file in the temp directory"
    ## The scenario's user input: mock-agent answers the prompt it expects.
  QuestionPrompt = "Delete temp/scratch.tmp?"
  BodyWidthPx = 1600
  BodyHeightPx = 20000
    ## The body drawn this tall holds every line of the session at once.

let r = GpuiRenderer()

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

proc tickUntil(w: AgentHarborWindow; tabs: var WelcomeTabs;
               done: proc(): bool; seconds = 60): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard w.tick(tabs)
    if done(): return true
    sleep(20)
  false

proc windowOver(server: RealServer): AgentHarborWindow =
  newAgentHarborWindow(newAgentHarborSource(AgentHarborServerChoice(
    found: true, baseUrl: server.baseUrl, apiKey: apiKey,
    origin: soConfiguration)))

proc collect(node: GpuiElement; name: string; into: var seq[GpuiElement]) =
  if node.isNil: return
  if getAttribute(node, name).len > 0: into.add node
  for i in 0 ..< childCount(node): collect(nthChild(node, i), name, into)

proc all(root: GpuiElement; fact: string): seq[GpuiElement] =
  collect(root, "data-ah-" & fact, result)

proc attr(e: GpuiElement; name: string): string = getAttribute(e, "data-ah-" & name)

type Part = tuple[role, ink, text: string]

proc drawnParts(w: AgentHarborWindow; tabs: WelcomeTabs): seq[Part] =
  ## The shown tab drawn as the window draws it, and every text part of its
  ## activity: its role, its ink and its text.
  gpui_reset_tree()
  let host = r.createElement("div")
  r.drawAgentSessionTab(host, w.shownView(tabs), ahPalette(dmDark),
                        timeline = w.shownTimeline(tabs),
                        bodyWidthPx = BodyWidthPx, bodyHeightPx = BodyHeightPx)
  for e in host.all("part"):
    result.add (e.attr("part"), e.attr("ink"), e.textContent)

proc partsWith(parts: seq[Part]; text: string): seq[Part] =
  for p in parts:
    if text in p.text: result.add p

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

suite "CTF-M13 GPUI: a scenario session's activity in the window":
  test "every event shows with its presentation; the prompt is the label":
    needsHarness:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.startScenarioSession(mockAgent, scenario)
      let w = server.windowOver()
      defer: w.close()
      var tabs = initWelcomeTabs()
      let listed = w.tickUntil(tabs, proc(): bool = w.source.listedCount == 1)
      let why = w.openSession(tabs, id)
      server.waitForQuiet(id)
      let ready = w.tickUntil(tabs, proc(): bool =
        let t = w.shownTimeline(tabs)
        not t.isNil and t.state.val == asReady and t.lines.len > 0)
      let types = server.history(id).typesOf
      let parts = w.drawnParts(tabs)
      let prompt = parts.partsWith(Prompt)
      let p = ahPalette(dmDark)
      checkpoint "event types the server sent: " & types.join(", ")
      check listed
      check why == ""
      check ready
      check tabs.shownTab.kind == wtkAgentSession
      check tabs.shownTab.agentSessionId == id
      check types.len > 0
      for t in types:
        checkpoint t
        check isSessionEventType(t)
      check parts.len > 0
      for part in parts:
        let text = part.text.strip()
        for entry in SessionEventTypes:
          if text == entry.wire.replace('_', ' '):
            checkpoint "a bare type name: " & text
            check entry.presentation == sepGenericRow
      check prompt.len >= 1
      for part in prompt:
        check part.role == "label"
        check part.ink == timelineInk(p, "label")

suite "PENDING: the held question in the window, the inbox, and the answer":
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
        let w = server.windowOver()
        defer: w.close()
        var tabs = initWelcomeTabs()
        discard w.tickUntil(tabs, proc(): bool = w.source.listedCount == 1)
        discard w.openSession(tabs, id)
        let held = w.tickUntil(tabs, proc(): bool =
          not heldQuestion(server.history(id)).isNil and
            w.drawnParts(tabs).partsWith(QuestionPrompt).len > 0)
        let question = w.drawnParts(tabs).partsWith(QuestionPrompt)
        checkpoint "event types the server sent: " &
          server.history(id).typesOf.join(", ")
        check held
        check question.len == 1
        if question.len == 1:
          check question[0].role == "warning"
          check question[0].ink == timelineInk(ahPalette(dmDark), "warning")

  test "the inbox shows the held question as a held card":
    if getEnv("CT_PENDING_LIVE_INBOX_HELD") != "1":
      echo "  SKIP: PENDING until a session holds its question (above), the " &
        "window's live mount shows the inbox, and Agent Harbor serves the " &
        "inbox's stream and cursor routes (`ah` 0.6.17 answers them 404). " &
        "CT_PENDING_LIVE_INBOX_HELD=1 runs it."
      skip()
    else:
      # To assert, once the live mount shows the inbox: the held session's
      # card in the inbox panel is a held question (`ikBlockedQuestion`)
      # showing the question's prompt in the warning ink.
      echo "the window's live mount has no inbox to read yet"
      fail()

  test "an answer typed for the question reaches the server and the session moves on":
    if getEnv("CT_PENDING_LIVE_ANSWER") != "1":
      echo "  SKIP: PENDING until a session holds its question (above) and " &
        "the window applies keystrokes to a held question's answer field. " &
        "CT_PENDING_LIVE_ANSWER=1 runs it."
      skip()
    else:
      # To assert, once typing is wired: focusing the held question's answer
      # field, typing an answer and pressing Enter sends it
      # (`answerQuestion`); the server's history then has `session_resumed`
      # after the `agent_question`, and the activity draws the question
      # answered (no longer in the warning ink).
      echo "the window does not apply keystrokes to an answer field yet"
      fail()
