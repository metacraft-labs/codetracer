## viewmodel/host/native_agent_host.nim — PLAT-54. **The Agent Activity
## pane's host for the native front-ends** (the terminal and the GPUI
## window): it owns the desktop's own `AgentActivityVM` and answers every
## request that ViewModel makes of a host, the way the desktop's renderer and
## main process answer them.
##
## | The ViewModel asks                       | The desktop answers            | Here                                       |
## |------------------------------------------|--------------------------------|--------------------------------------------|
## | the session a review names (RV-6)        | `--review-session` → `applyReviewSession` | `loadReviewSession` → the same       |
## | a live session's events                  | `agent_service` → store → `AgenticSessionVM` | a real ACP agent on a worker thread → `agent_service.applyEvents` → the store → `applyAgentSession` |
## | a dataset's shape (AA-3 inspect)         | `index/review_dataset` read    | `agent_session_files.readDatasetShape`      |
## | enter a review over a dataset (AA-3 open)| `vcs.openReviewDataset` → `enterReview` | `readReviewDataset` → `resetReviewEntry` + `enterReview` over the host's VCS ViewModel |
## | open a test's recording (AA-2)           | `createNewSession` / `load-trace-file` | the front-end's own opener (`openRecording`) |
## | the prompt's attachments (the `+` menu)   | a system file dialog → `contextPaths` → `acp-prompt` | the omnibox or the editor → `attachContext` → `contextPaths` → `sendPrompt` |
##
## The live session's events land in the SESSION'S STORE
## (`ReplayDataStore.agentSessions`), which is also what the session tab's
## agent indicator reads (`headless_app/session_tabs.agentOf`), so the tab
## and the pane cannot disagree about whether the agent is working: both
## read the one entry.
##
## What the agent is: the desktop's ACP agent (`codex-acp`), overridable by
## the environment variables a review's session reference already uses —
## `CODETRACER_AGENT_ACP_COMMAND` and `CODETRACER_AGENT_ACP_ARGS`
## (`ct/review_session`).

import std/[json, os, strutils, times]

import isonim/core/[owner, signals]

import ../store/[replay_data_store, types]
import nim_agents
import ../agent_service
import ../agent_ui_mcp_config
import ../viewmodels/[agent_activity_vm, agent_activity_feed, review_entry,
                      review_session, trace_open, vcs_vm]
import ./agent_session_files
import ./agent_live_worker
import ../../../common/tool_lookup

export agent_activity_vm, agent_activity_feed

const
  AgentCommandEnvVar* = "CODETRACER_AGENT_ACP_COMMAND"
  AgentArgsEnvVar* = "CODETRACER_AGENT_ACP_ARGS"
  DefaultAgentCommand* = "codex-acp"
    ## The desktop's (`acp_ipc.defaultCmd`).
  NativeAgentTabPrefix* = "native-acp:"
  NewSessionTabNote* = "in a new session tab"
    ## Where `[Open in new tab]` opens a test's recording (§2.2.4).
  ThisTabNote* = "in this tab"
    ## Where `[Open recording]` opens it: the current tab's session replaced,
    ## as the desktop loads it in place (§2.2.4).
  EditingSessionKeptNote* = "an editing session is not replaced by a replay"
    ## Why `[Open recording]` opened a new tab after all: the current tab is
    ## an editing session (Multi-Window-Tab-Management.md, "Replacing the
    ## session in the current tab", rule 3).

type
  OpenRecordingProc* = proc(request: TraceOpenRequest): string {.closure.}
    ## Open a recording the front-end's way, where `request.policy` says —
    ## `topCurrentTab` replaces the current tab's session, `topNewTab` opens
    ## a new session tab; "" or the reason it could not. The host has already
    ## decided the policy (`agentRecordingPolicy`).

  AgentRecordingPlacement* = enum
    ## Where a test's recording went, for the status line.
    arpNewTab        ## a new session tab, as asked (`[Open in new tab]`)
    arpThisTab       ## the current tab's session replaced (`[Open recording]`)
    arpNewTabEditing ## a new tab although the current one was asked for: the
                     ## current tab is an editing session (rule 3)

  UserTurn = object
    beforeEvent: int
      ## How many of the session's events preceded it.
    message: AgentActivityMessageEntry

  NativeAgentHost* = ref object
    vm*: AgentActivityVM
    store*: ReplayDataStore
      ## The session's store, whose `agentSessions` the live agent writes and
      ## the session tab reads.
    service: CodeTracerAgentService
    vcs*: VCSVM
      ## The front-end's VCS pane's ViewModel, into which an evidence click
      ## enters a review; nil when the front-end has none.
    openRecording*: OpenRecordingProc
    currentTabReplaceable*: proc(): bool {.closure.}
      ## Whether the current tab's session may be replaced by a recording: a
      ## live replay (not an editing session, not a tab *Stop* ended). nil
      ## answers no, so a front-end that cannot replace opens a new tab.
    openFile*: proc(path: string) {.closure.}
      ## Opens a review's first file (§7 step 2); nil to open nothing.
    agentCommand*: string
    agentArgs*: seq[string]
    cwd*: string
    uiMcpConfig*: UiMcpServerConfig
      ## Optional CodeTracer UI-control stdio MCP server config shared with
      ## desktop `acp_ipc.nim` via `viewmodel/agent_ui_mcp_config.nim`.
      ## Zero-initialized by default (no MCP server injected unless configured).
    worker: AgentLiveWorker
    tabId: string
    pendingPrompts: seq[string]
    userTurns: seq[UserTurn]
    turnRunning: bool
    message*: string
      ## The last thing the host has to tell the user ("" for nothing).
    reviewsOpened*: int
      ## How many evidence clicks entered a review (a suite reads it).
    changed*: bool
      ## Something the pane shows changed since the front-end last painted.
    dispose: proc()

func agentRecordingPlacement*(asked: TraceOpenPolicy;
                              currentReplaceable: bool): AgentRecordingPlacement =
  ## Where a test's recording opens from Agent Activity
  ## (DeepReview-GUI.md §2.2.4): `[Open in new tab]` in a new session tab;
  ## `[Open recording]` in the current tab, replacing its session, as the
  ## desktop loads it in place — unless that session may not be replaced (an
  ## editing session, rule 3), when it opens in a new tab and says why.
  if asked == topNewTab: arpNewTab
  elif currentReplaceable: arpThisTab
  else: arpNewTabEditing

func placementPolicy*(p: AgentRecordingPlacement): TraceOpenPolicy =
  ## The policy the front-end's opener performs for a placement.
  if p == arpThisTab: topCurrentTab else: topNewTab

proc recordingOpenedNote*(request: TraceOpenRequest;
                          placement: AgentRecordingPlacement): string =
  ## The status line after a test's recording opened natively: which
  ## recording, and where — a new session tab, or this tab — and, when
  ## `[Open recording]` could not replace this tab, why.
  let name = extractFilename(request.tracePath.strip(leading = false,
                                                     chars = {'/'}))
  result = "Opened " & (if name.len > 0: name else: request.tracePath) & " " &
           (if placement == arpThisTab: ThisTabNote else: NewSessionTabNote)
  if placement == arpNewTabEditing:
    result.add ": " & EditingSessionKeptNote

proc splitArgs(value: string): seq[string] =
  for a in value.splitWhitespace():
    if a.len > 0: result.add a

proc wire(h: NativeAgentHost) =
  let host = h
  h.vm.traceOpen = TraceOpenService(openProc: proc(request: TraceOpenRequest) =
    if host.openRecording.isNil:
      host.message = "this front-end cannot open a recording from the " &
                     "agent's session"
    else:
      let replaceable = not host.currentTabReplaceable.isNil and
                        host.currentTabReplaceable()
      let placement = agentRecordingPlacement(request.policy, replaceable)
      var placed = request
      placed.policy = placement.placementPolicy
      let why = host.openRecording(placed)
      host.message = if why.len > 0: why
                     else: recordingOpenedNote(request, placement)
    host.changed = true)
  h.vm.reviewOpen = ReviewOpenService(requestProc:
    proc(request: ReviewDatasetRequest) =
      case request.kind
      of rdrInspect:
        host.vm.applyEvidenceDataset(request.datasetPath,
                                     readDatasetShape(request.datasetPath))
      of rdrOpen:
        let read = readReviewDataset(request.datasetPath)
        if not read.ok:
          # The card said it was readable; it is not any more. Say so on the
          # card rather than entering an empty review (§2.1.1).
          host.vm.applyEvidenceDataset(request.datasetPath, EvidenceDataset(
            state: edsUnavailable, message: read.message))
          host.message = read.message
        elif host.vcs.isNil:
          host.message = "this front-end has no VCS pane to review " &
                         request.datasetPath & " in"
        else:
          host.vcs.resetReviewEntry()
          let openFile = host.openFile
          discard host.vcs.enterReview(read.dataset,
            proc(action: VCSOpenAction) =
              if not openFile.isNil and action.path.len > 0:
                openFile(action.path))
          inc host.reviewsOpened
          host.message = "Review: " & read.dataset.title
      host.changed = true)

proc newNativeAgentHost*(store: ReplayDataStore): NativeAgentHost =
  ## A host over `store` — the session's own, so its agent sessions are the
  ## ones the session tab reports.
  result = NativeAgentHost(
    store: store,
    agentCommand: getEnv(AgentCommandEnvVar, DefaultAgentCommand),
    agentArgs: splitArgs(getEnv(AgentArgsEnvVar)),
    cwd: getCurrentDir())
  let h = result
  createRoot proc(dispose: proc()) =
    h.vm = createAgentActivityVM(h.store)
    h.dispose = dispose
  # The service's client is the worker's; this one only names the backend.
  h.service = newCodeTracerAgentService(h.store, AgentClient(backend: abkAcp))
  h.wire()

proc feedRows*(h: NativeAgentHost): seq[AgentFeedRow] =
  if h.isNil: @[] else: h.vm.agentFeed()

proc configureUiMcp*(h: NativeAgentHost;
                     bridgeUrl, authToken, scriptPath: string;
                     nodeCommand: string = "node";
                     sessionId: string = "") =
  ## Optionally attach a CodeTracer UI-control loopback MCP bridge to this
  ## native host using the exact same ACP stdio server descriptor as the
  ## desktop main process (`viewmodel/agent_ui_mcp_config.buildUiMcpServerEntry`).
  if h.isNil:
    return
  h.uiMcpConfig = UiMcpServerConfig(
    serverName: CodetracerUiMcpServerName,
    nodeCommand: nodeCommand,
    scriptPath: scriptPath,
    bridgeUrl: bridgeUrl,
    authToken: authToken,
    sessionId: sessionId,
  )

proc uiMcpServersJson*(h: NativeAgentHost): JsonNode =
  ## Return the official ACP `mcpServers` JSON array for `session/new` /
  ## `session/load` (`[]` when UI MCP is not configured on this host).
  if h.isNil:
    return newJArray()
  buildUiMcpServersArray(h.uiMcpConfig)

# ---------------------------------------------------------------------------
# A recorded session (RV-6)
# ---------------------------------------------------------------------------

proc loadReviewSession*(h: NativeAgentHost; path: string): ReviewSession =
  ## The session `ct review` resolved, into the pane — `applyReviewSession`,
  ## the routine every desktop launch path lands a review's session through.
  result = readReviewSessionFile(path)
  applyReviewSession(h.vm, result)
  h.changed = true

proc loadReviewDataset*(h: NativeAgentHost; path: string): bool =
  ## `--deepreview <dataset>`: enter the review the window opens on.
  let read = readReviewDataset(path)
  if not read.ok:
    h.message = read.message
    return false
  if h.vcs.isNil:
    return false
  let openFile = h.openFile
  discard h.vcs.enterReview(read.dataset, proc(action: VCSOpenAction) =
    if not openFile.isNil and action.path.len > 0:
      openFile(action.path))
  h.changed = true
  true

# ---------------------------------------------------------------------------
# A live session
# ---------------------------------------------------------------------------

proc liveSession*(h: NativeAgentHost): AgentServiceSessionEntry =
  for s in h.store.agentSessions.val.sessions:
    if s.tabId == h.tabId:
      return s

proc project(h: NativeAgentHost) =
  ## The store's entry, with the user's own prompts in the places they were
  ## sent, into the pane.
  let session = h.liveSession()
  let agent = session.activityMessagesOf()
  var messages: seq[AgentActivityMessageEntry] = @[]
  var turn = 0
  for i, m in agent:
    while turn < h.userTurns.len and h.userTurns[turn].beforeEvent <= i:
      messages.add h.userTurns[turn].message
      inc turn
    messages.add m
  while turn < h.userTurns.len:
    messages.add h.userTurns[turn].message
    inc turn
  h.vm.setMessages(messages)
  # The session's lifecycle alone, as the desktop's `applyAgentSession`
  # reads it — and as the session tab's indicator does, so the two agree.
  h.vm.isLoading.val = session.agentSessionRunning()
  h.vm.sessionKey.val = session.tabId
  h.changed = true

proc setLifecycle(h: NativeAgentHost; lifecycle: AgentServiceLifecycle) =
  var state = h.store.agentSessions.val
  for s in state.sessions.mitems:
    if s.tabId == h.tabId:
      s.lifecycle = lifecycle
  h.store.agentSessions.val = state

proc sendNext(h: NativeAgentHost) =
  if h.turnRunning or h.pendingPrompts.len == 0 or h.worker.isNil:
    return
  let text = h.pendingPrompts[0]
  h.pendingPrompts.delete(0)
  h.turnRunning = true
  h.setLifecycle(aslRunning)
  h.worker.command(%*{"t": "prompt", "text": text})
  h.project()

# ---------------------------------------------------------------------------
# The prompt's attachments (the `+` menu, DeepReview-GUI.md §2.2.7)
# ---------------------------------------------------------------------------

proc attachedPathOf(context: string): string =
  ## The file an attachment names: `path`, or the path of an editor
  ## selection's `path:first[-last]`.
  result = context
  let colon = context.rfind(':')
  if colon > 0:
    let tail = context[colon + 1 .. ^1]
    if tail.len > 0 and tail.allCharsInSet({'0' .. '9', '-'}) and
       tail[0] != '-':
      result = context[0 ..< colon]

proc attachContext*(h: NativeAgentHost; context: string;
                    mustExist = true): string =
  ## Attach `context` — a file or folder, a recording, or an editor
  ## selection (`path:first-last`) — to the next prompt, as the desktop's `+`
  ## items add to `contextPaths`. A path typed or chosen in the omnibox must
  ## exist on disk (a relative one is read from the agent's working
  ## directory); an editor selection names the file the editor shows, and is
  ## attached as it is (`mustExist = false`). "" when attached, else why not;
  ## either way the status line has the words (`message`).
  let c = context.strip()
  if c.len == 0:
    result = "type the path of a file or folder to attach"
  else:
    let path = c.attachedPathOf()
    let onDisk = if path.isAbsolute: path else: h.cwd / path
    if mustExist and not fileExists(onDisk) and not dirExists(onDisk):
      result = "cannot attach " & c & ": no such file or folder"
    elif c in h.vm.contextPaths.val:
      result = c & " is attached already"
    else:
      h.vm.contextPaths.val = withContextPath(h.vm.contextPaths.val, c)
      h.message = "Attached " & c & ": it goes with the next prompt"
      h.changed = true
      return ""
  h.message = result
  h.changed = true

proc sendPrompt*(h: NativeAgentHost; text: string): string =
  ## Send `text` to the agent, starting the session first when there is
  ## none — the desktop's `/ai <prompt>` and its prompt field's Enter.
  ## The prompt's attachments go with it, in the desktop's header
  ## (`contextPromptText`), and are cleared, as the desktop clears them.
  ## Returns "" or why nothing was sent.
  let prompt = text.strip()
  if prompt.len == 0:
    return "type a prompt for the agent"
  if h.worker.isNil:
    h.worker = startLiveWorker()
    if h.worker.isNil:
      return "too many agent sessions in this process"
    let session = AgentServiceSessionEntry(
      tabId: NativeAgentTabPrefix & $h.vm.messages.val.len & ":" &
             $int(epochTime()),
      backend: asbAcp, lifecycle: aslConnecting,
      title: (if prompt.len > 48: prompt[0 .. 47] else: prompt),
      prompt: prompt, milestonesTotal: 0)
    h.tabId = session.tabId
    var state = h.store.agentSessions.val
    state.sessions.add session
    state.activeTabId = session.tabId
    h.store.agentSessions.val = state
    # The absolute path, as every tool is started. Without one the worker
    # reports that the agent was not found.
    let agent = configuredTool(AgentCommandEnvVar, h.agentCommand,
                               batchFiles = true)
    var startCmd = %*{"t": "start", "command": agent,
                      "args": h.agentArgs, "cwd": h.cwd}
    if h.uiMcpConfig.isConfigured():
      # Forward the shared ACP stdio mcpServers descriptor to the worker
      # (ready for nim-acp structured mcpServers support).
      startCmd["mcpServers"] = h.uiMcpServersJson()
    h.worker.command(startCmd)
  h.pendingPrompts.add contextPromptText(prompt, h.vm.contextPaths.val)
  h.vm.clearContextPaths()
  # The user's turn shows at once, where it was sent — the desktop's
  # `updateAgentUi` adds it before the prompt goes out.
  h.userTurns.add UserTurn(
    beforeEvent: h.liveSession().events.len,
    message: AgentActivityMessageEntry(
      id: h.tabId & ":user:" & $h.userTurns.len, content: prompt,
      role: aamrUser, createdAt: epochTime() * 1000.0))
  h.vm.setInputValue("")
  h.project()
  ""

proc stopAgent*(h: NativeAgentHost) =
  ## The prompt's stop control: end the session after its current turn.
  if h.worker.isNil:
    return
  h.pendingPrompts.setLen 0
  h.worker.command(%*{"t": "stop"})

proc poll*(h: NativeAgentHost): bool =
  ## Apply whatever the agent sent since the last call; whether anything
  ## did. Called from the front-end's loop.
  if h.isNil or h.worker.isNil:
    return false
  let reports = h.worker.drain()
  if reports.len == 0:
    return false
  var events: seq[AgentEvent] = @[]
  for r in reports:
    case r{"t"}.getStr("")
    of "started":
      var state = h.store.agentSessions.val
      for s in state.sessions.mitems:
        if s.tabId == h.tabId:
          s.sessionId = r{"sessionId"}.getStr("")
          s.lifecycle = aslRunning
      h.store.agentSessions.val = state
      h.sendNext()
    of "event":
      events.add agentEventFromJson(r{"event"})
    of "turn-ended":
      if events.len > 0:
        h.service.applyEvents(h.tabId, events)
        events.setLen 0
      h.turnRunning = false
      if h.liveSession().lifecycle notin {aslCompleted, aslCancelled, aslError}:
        h.setLifecycle(if h.pendingPrompts.len > 0: aslRunning
                       else: aslCompleted)
      h.sendNext()
    of "error":
      h.message = "agent: " & r{"message"}.getStr("")
      h.turnRunning = false
      h.setLifecycle(aslError)
    of "stopped":
      if h.liveSession().lifecycle in {aslConnecting, aslRunning}:
        h.setLifecycle(aslCancelled)
      h.turnRunning = false
    else:
      discard
  if events.len > 0:
    h.service.applyEvents(h.tabId, events)
  h.project()
  true

proc runFeed*(h: NativeAgentHost; row: AgentFeedRow;
              action: AgentFeedAction): AgentFeedEffect =
  ## A press on a row or one of its buttons, routed through the ViewModel
  ## (`agent_activity_feed.runFeedAction`) and finished here for the two
  ## actions a host owns.
  result = runFeedAction(h.vm, row, action)
  case action.kind
  of faPermission:
    h.message = "the agent asked for no permission this front-end can answer"
  of faOpenDiff:
    h.message = "the agent's file diffs open on the desktop"
  else:
    discard
  h.changed = true

proc rehome*(h: NativeAgentHost; store: ReplayDataStore) =
  ## Move the host onto another session's store — the session that REPLACED
  ## the one it served (a recording opened in this tab). The agent is not the
  ## replay: its conversation, its live worker and its attachments go with
  ## the tab, as the desktop's panel keeps them when it loads a recording in
  ## place. The live session's store entry moves with it, so the session
  ## tab's indicator, which reads the shown session's store, still agrees
  ## with the pane.
  if h.isNil or store.isNil or h.store == store:
    return
  if h.tabId.len > 0:
    var moved = store.agentSessions.val
    var kept = h.store.agentSessions.val
    var i = 0
    while i < kept.sessions.len:
      if kept.sessions[i].tabId == h.tabId:
        moved.sessions.add kept.sessions[i]
        kept.sessions.delete(i)
      else:
        inc i
    if kept.activeTabId == h.tabId:
      moved.activeTabId = h.tabId
      kept.activeTabId = ""
    h.store.agentSessions.val = kept
    store.agentSessions.val = moved
  h.store = store
  h.vm.store = store
  h.service.store = store
  h.changed = true

proc close*(h: NativeAgentHost) =
  if h.isNil:
    return
  if not h.worker.isNil:
    h.worker.release(wait = not h.turnRunning)
    h.worker = nil
  if not h.dispose.isNil:
    h.dispose()
    h.dispose = nil
