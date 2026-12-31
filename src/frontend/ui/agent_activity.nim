import ../utils, ../communication, ../../common/ct_event, value, ui_imports, shell, editor, times, std/[strformat, jsconsole]
import ../viewmodel/page_lifetime
import ./session_viewmodels
from unified_diff import registerAgentDiffEntry
from git_cli import gitWorkingDirectory, gitReadAllLater,
  startOptionsHaveNoProjectFolder
from vcs_reload import insideWorkTreeArgs, currentBranchArgs, branchListArgs,
  branchesOf

import std/json
from ../viewmodel/backend/backend_service import BackendService, BackendFuture
import ../viewmodel/store/replay_data_store
from ../viewmodel/agent_harbor_task import taskFromAgentPrompt
from ../viewmodel/store/types as vmtypes import
  AgentActivityMessageEntry, AgentActivityMessageRole,
  AgentActivityDiffEntry, AgentActivityTerminalEntry,
  AgentActivityToolCallEntry, AgentActivitySegment,
  aamrAgent, aamrUser, AgentServiceSessionEntry
from ../viewmodel/viewmodels/agent_activity_vm import
  AgentActivityVM, createAgentActivityVM, setMessages, setTerminals,
  setInputValue, setLoading, setReRecordInProgress, setPromptFlags,
  setPermissionInfo, setSessionKey, setBranchState, traceOpen, reviewOpen,
  applyEvidenceDataset, retryPendingEvidenceInspections,
  clearPastedImages, getPastedImages, toggleSettingsOpen,
  addContextPath, removeContextPath, clearContextPaths, getContextPaths,
  harborDrivesPane, applyAgentSession,
  acceptMessageDiffs, discardMessageDiffs, resetMessageDiffs,
  AgentToolCallDetail, setToolCallDetail
import ./agent_trace_sync
when defined(js) and not defined(ctAgentTraceSyncPureTest):
  export agent_trace_sync.onUiMcpRequest, agent_trace_sync.headlessOriginQueryInFlight
from ../viewmodel/viewmodels/trace_open import
  TraceOpenService, TraceOpenRequest, TraceOpenPolicy, topCurrentTab, topNewTab
from ../viewmodel/viewmodels/review_open import ReviewOpenService
from ../viewmodel/viewmodels/evidence_call_vm import EvidenceDataset
from ../viewmodel/viewmodels/review_session import
  ReviewSession, ReviewSessionState, rssAbsent, applyReviewSession
from ../viewmodel/viewmodels/agent_prompt_context import
  editorSelectionContext, AgentNoEditorSelectionReason, EditorRange,
  selectedLinesOf
when defined(js):
  from isonim/web/dom_api as isonim_dom_api import nil
  from ../event_helpers import warnMessage
  import ../viewmodel/views/isonim_agent_activity_view
  import isonim/web/web_renderer
  import ./panel_host
  from ../viewmodel/session_vm import SessionViewModel
  import ../viewmodel/input/dom_pointer

const AGENT_MSG_DIV = "msg-content"
const DIFF_EDITOR_DIV = "diff-editor"
const PLACEHOLDER_MSG = "placeholder-msg"
const TERMINAL_PREFIX = "acp-term-"

proc jsHasKey(obj: JsObject; key: cstring): bool {.importjs: "#.hasOwnProperty(#)".}
proc cstringSlice(s: cstring; fromIdx: int): cstring {.importjs: "#.slice(#)".}
proc safeStringifyJs(obj: JsObject): cstring {.importjs: """
(function(v) {
  if (v === undefined || v === null) return '';
  if (typeof v === 'string') return v;
  try { return JSON.stringify(v); } catch (e) { return ''; }
})(#)""".}
proc setEditorModelValueSafe(editor: MonacoEditor; text: cstring) {.importjs: """
(function(ed, txt) {
  try {
    if (ed && ed.getModel && ed.getModel()) {
      ed.getModel().setValue(txt);
    } else if (ed && ed.setValue) {
      ed.setValue(txt);
    }
  } catch (e) {}
})(#, #)""".}

proc extractRawInputJson(response: JsObject): cstring =
  if jsHasKey(response, cstring"rawInputJson"):
    let rawStr = response[cstring"rawInputJson"].to(cstring)
    if not rawStr.isNil and rawStr.len > 0:
      return rawStr
  if jsHasKey(response, cstring"rawInput"):
    return safeStringifyJs(response[cstring"rawInput"])
  cstring""

proc extractRawOutputJson(response: JsObject): cstring =
  if jsHasKey(response, cstring"rawOutputJson"):
    let rawStr = response[cstring"rawOutputJson"].to(cstring)
    if not rawStr.isNil and rawStr.len > 0:
      return rawStr
  if jsHasKey(response, cstring"rawOutput"):
    let s = safeStringifyJs(response[cstring"rawOutput"])
    if not s.isNil and s.len > 0:
      return s
  if jsHasKey(response, cstring"output"):
    let s = safeStringifyJs(response[cstring"output"])
    if not s.isNil and s.len > 0:
      return s
  if jsHasKey(response, cstring"content"):
    let s = safeStringifyJs(response[cstring"content"])
    if not s.isNil and s.len > 0:
      return s
  cstring""

proc createModel*(value, language: cstring): js
  {.importjs: "monaco.editor.createModel(#, #)".}

proc setDiffModel*(editor: DiffEditor, original, modified: js)
  {.importjs: "#.setModel({ original: #, modified: # })".}

proc setValue*(model: js, value: cstring)
  {.importjs: "#.setValue(#)".}

var originalModel = createModel("".cstring, "plaintext".cstring)
var modifiedModel = createModel("".cstring, "plaintext".cstring)

var agentActivityVMStore: ReplayDataStore
var agentActivityVMInstances*: JsAssoc[int, AgentActivityVM] =
  JsAssoc[int, AgentActivityVM]{}
var agentActivityComponentRefs: JsAssoc[int, AgentActivityComponent] =
  JsAssoc[int, AgentActivityComponent]{}
var msgSegmentStartOffset = JsAssoc[cstring, int]{}

const AgentHarborWorktreeRuntime* = "Agent Harbor worktree"
  ## The Runtime choice that sends the prompt to Agent Harbor as a worktree
  ## session (codetracer-pm DeepReview/Agentic-Coding-Integration.md §6.8).

var startWorktreeSessionHook*: proc(prompt: cstring): bool = nil
  ## Set by `agentic_session_launcher` (which imports this module): start a
  ## worktree session with `prompt`; false when it could not (it says why).
var stopWorktreeSessionHook*: proc(): bool = nil
  ## Set by `agentic_session_launcher`: stop the running worktree session;
  ## false when none is running.
var worktreeRuntimeAvailable*: proc(): bool = nil
  ## Set by `agentic_session_launcher`: whether a Harbor server is configured.
  ## Buffer byte offset where the current text segment began.
  ## Updated each time a tool call arrives so subsequent text chunks show only
  ## post-tool content rather than the full accumulated message buffer.
var agentActivityTraceOpenService: TraceOpenService = nil
  ## AA-2 — how this panel opens the recording of a `ct test` test.
  ##
  ## Latched at the host level for the same reason `reviewSessionForPanels`
  ## is: a panel's VM can be created either side of the moment `ui_js`
  ## installs the service, and both orders have to end up wired.
  ##
  ## The service itself is supplied by `ui_js`, because that is where the tab
  ## model lives — the current-tab / new-tab distinction is `createNewSession`
  ## plus the *existing* `CODETRACER::load-trace-file` IPC, not a second
  ## trace-opening path (DeepReview-GUI.md §2.1.2).

var agentActivityReviewOpenService: ReviewOpenService = nil
  ## AA-3 — how this panel reads the review dataset an evidence tool call
  ## produced.  Latched for exactly the reason above, and supplied by `ui_js`
  ## for the matching reason: only the renderer's IPC can reach the process
  ## that reads files, and that read is the one `ct review <PATH>` performs
  ## (DeepReview-GUI.md §2.1.1).

proc installAgentActivityTraceOpenService*(service: TraceOpenService) =
  ## Install (or replace) the panel's trace-opening service, and back-fill
  ## every VM that already exists.
  agentActivityTraceOpenService = service
  for _, vm in agentActivityVMInstances:
    if not vm.isNil:
      vm.traceOpen = service

proc installAgentActivityReviewOpenService*(service: ReviewOpenService) =
  ## Install (or replace) the panel's review-dataset service, and back-fill
  ## every VM that already exists.
  agentActivityReviewOpenService = service
  for _, vm in agentActivityVMInstances:
    if not vm.isNil:
      vm.reviewOpen = service
      # A panel built before this call recorded its dataset reads and could
      # send none.  This is the only moment at which that can change, so it
      # is the moment they are re-issued — otherwise those cards would sit at
      # "Reading …" for the life of the window.
      vm.retryPendingEvidenceInspections()

proc applyAgentActivityEvidenceDataset*(datasetPath: string;
                                        dataset: EvidenceDataset) =
  ## Land the host's answer about one review dataset on every panel.
  ##
  ## Broadcast rather than routed to the panel that asked: the answer is a
  ## fact about a file, and a layout with two Agent Activity panels showing
  ## the same session must not disagree about whether that file exists.
  for _, vm in agentActivityVMInstances:
    if not vm.isNil:
      vm.applyEvidenceDataset(datasetPath, dataset)

proc syncLegacyAgentActivityIntoVM*(self: AgentActivityComponent)
proc requestAgentActivityPanelRefresh*(self: AgentActivityComponent)
proc clear(self: AgentActivityComponent)
  ## Declared ahead because `updateAgentUi` calls it before its body. Without
  ## this, `self.clear()` there bound to the base `method clear(Component)`
  ## in `types.nim`, which does nothing, so the host's own clear (empty the
  ## element, resize it, republish) never ran after a submit, and only the
  ## view's VM -> element sync emptied and resized the box.

proc scrollAgentCom() =
  let el = document.getElementsByClassName("agent-com")
  for e in el:
    e.toJs.scrollTop = e.toJs.scrollHeight

proc autoResizeTextarea(id: cstring) =
  ## The view owns the prompt's auto-resize, because its VM -> element sync
  ## needs it too; this only finds the element by id.
  let el = document.getElementById(id)
  if el.isNil: return
  resizeInputToContent(cast[isonim_dom_api.Element](el))

proc componentBySessionId(sessionId: cstring): AgentActivityComponent =
  ## Locate the AgentActivity component for a given sessionId. Match either the
  ## pending client-side id (init handshake) or the established ACP session id.
  if sessionId.len == 0:
    return nil
  for _, comp in data.ui.componentMapping[Content.AgentActivity]:
    let candidate = AgentActivityComponent(comp)
    if candidate.sessionId == sessionId or candidate.pendingSessionId == sessionId:
      return candidate
  nil

proc editorLineNumber(self: AgentActivityComponent, line: int): cstring =
  let trueLineNumber = toCString(line - 1)
  let lineHtml = cstring"<div class='gutter-line' onmousedown='event.stopPropagation()'>" & trueLineNumber & cstring"</div>"  # ir1-gate: propagation
  result = cstring"<div class='gutter " & "' data-line=" & trueLineNumber & cstring" onmousedown='event.stopPropagation()'>" & lineHtml & cstring"</div>"  # ir1-gate: propagation

proc currentSessionKey(self: AgentActivityComponent): cstring

proc ensureAgentMessage(self: AgentActivityComponent): seq[AgentMessage] =
  if self.sessionMessageIds.hasKey(self.sessionId) and self.sessionMessageIds[self.sessionId].len() > 0:
    return self.sessionMessageIds[self.sessionId]
  return @[]

proc addAgentMessage(self: AgentActivityComponent, messageId: cstring, initialContent: cstring = cstring"", role: AgentMessageRole = AgentMessageAgent, canceled: bool = false) =
  if messageId notin self.messageOrder:
    try:
      let message = AgentMessage(id: messageId, content: initialContent, role: role, canceled: canceled, isLoading: false, sessionDiffs: @[], toolCalls: @[], segments: @[], thinkingEndedAt: 0.0, createdAt: epochTime() * 1000.0)
      var list = self.ensureAgentMessage()
      list.add(message)
      self.sessionMessageIds[self.sessionId] = list
      self.messageOrder.add(messageId)
    except:
      discard

proc updateAgentMessageContent(self: AgentActivityComponent, messageId: cstring, content: cstring, append: bool, role: AgentMessageRole = AgentMessageAgent, canceled: bool = false) =
  self.addAgentMessage(messageId, content, role, canceled)
  var message = self.sessionMessageIds[self.sessionId][^1]
  if append and message.content.len > 0:
    message.content = message.content & content
  else:
    message.content = content
  if canceled:
    message.canceled = true

  # Track when the agent first produced output (end of "thinking" phase)
  if content.len > 0 and message.thinkingEndedAt == 0.0:
    message.thinkingEndedAt = epochTime() * 1000.0

  # Keep segments in sync: update or create the last text segment.
  # content is the full accumulated buffer; slice from segOffset so text that
  # arrived before the most recent tool call is not repeated in later segments.
  if content.len > 0 and role == AgentMessageAgent:
    let segOffset = if msgSegmentStartOffset.hasKey(messageId): msgSegmentStartOffset[messageId] else: 0
    let segContent = if segOffset > 0: cstringSlice(content, segOffset) else: content
    if message.segments.len > 0 and not message.segments[^1].isToolCall:
      message.segments[^1].content = segContent
    else:
      message.segments.add(AgentSegment(isToolCall: false, content: segContent))

  console.log cstring(fmt"[agent-activity] storing message sessionKey={self.currentSessionKey()} messageId={messageId} role={role} canceled={canceled} content={message.content} append={append}")
  self.requestAgentActivityPanelRefresh()

proc bufferMessageChunk(self: AgentActivityComponent, messageId: cstring, content: cstring) =
  ## Accumulate streamed content for a message id until the stop event.
  ## Chunks are concatenated directly; the LLM's token stream already carries
  ## correct whitespace at word/token boundaries, so inserting a separator would
  ## add spurious spaces inside words or between Unicode escape sequences.
  var existing = cstring""
  if self.messageBuffers.hasKey(messageId):
    existing = self.messageBuffers[messageId]
  self.messageBuffers[messageId] = existing & content

proc flushMessageBuffer(self: AgentActivityComponent, messageId: cstring, role: AgentMessageRole, canceled: bool) =
  ## Flush buffered content to the UI and clear the buffer.
  var content = cstring""
  if self.messageBuffers.hasKey(messageId):
    content = self.messageBuffers[messageId]
  self.messageBuffers.del(messageId)
  console.log cstring(fmt"[agent-activity] flush sessionKey={self.currentSessionKey()} componentId={self.id} messageId={messageId} len={content.len} canceled={canceled}")
  self.updateAgentMessageContent(messageId, content, false, role, canceled)
  msgSegmentStartOffset.del(messageId)

proc addTerminal(self: AgentActivityComponent, terminalId: cstring): AgentTerminal =
  if not self.terminals.hasKey(terminalId):
    try:
      let shellId = self.data.generateId(Content.Shell)
      let shellComp = ShellComponent(self.data.makeComponent(Content.Shell, shellId))
      shellComp.initialized = false
      let term = AgentTerminal(id: terminalId, shell: shellComp)
      self.terminals[terminalId] = term
      self.terminalOrder.add(terminalId)
    except:
      discard
  result = self.terminals[terminalId]
  self.requestAgentActivityPanelRefresh()

const INPUT_ID = cstring"agent-query-text"

proc setActiveAgent(self: AgentActivityComponent) =
  ## Mark this component as the active agent prompt sender.
  data.ui.activeAgentSessionId =
    if self.sessionId.len > 0: self.sessionId else: self.pendingSessionId

proc currentSessionKey(self: AgentActivityComponent): cstring =
  if self.sessionId.len > 0:
    self.sessionId
  else:
    self.pendingSessionId

proc safeStr(s: cstring): string =
  if s.isNil:
    ""
  else:
    $s

var reviewSessionForPanels = ReviewSession(state: rssAbsent)
  ## RV-6 — the agent session the current review is bound to, latched at the
  ## host level.
  ##
  ## The *decision* of what a review's session is, and what it means, belongs
  ## entirely to `review_entry.enterReview` / `viewmodels/review_session.nim`;
  ## this is only bookkeeping so a panel that mounts **after** the review was
  ## entered ends up in the state that routine already computed.  Two things
  ## make it necessary:
  ##
  ##   * the panel host mounts a panel when its container is created, so the
  ##     panel's VM can be created after `startDeepReviewNavigation` has run;
  ##   * `syncLegacyAgentActivityIntoVM` republishes the *legacy* conversation
  ##     over the VM on every sync, which would otherwise wipe a loaded
  ##     session moments after it was shown.
  ##
  ## Absent (the default) means no review, or a review whose dataset names no
  ## session — in which case nothing here touches the panel at all.

proc rememberReviewSessionForAgentActivity*(session: ReviewSession) =
  ## Record the review's session so late-mounting panels and legacy syncs
  ## converge on it.  Does not itself paint: `enterReview` does that for the
  ## panels that already exist.
  if session.state == rssAbsent:
    return
  reviewSessionForPanels = session

proc agentActivityConversationVM*(): AgentActivityVM =
  ## The conversation VM of whichever Agent Activity panel this window has,
  ## or nil when none has mounted yet.
  ##
  ## A layout declares at most one Agent Activity panel in practice (the
  ## review layout asserts exactly one), so "whichever" is "the".  Nil is a
  ## legitimate answer and callers must treat it as one: a host whose layout
  ## has no Agent Activity panel still gets a navigable review.
  for _, vm in agentActivityVMInstances:
    if not vm.isNil:
      return vm
  nil

proc replayReviewSessionInto(vm: AgentActivityVM) =
  ## Re-apply the latched review session over `vm`.  A no-op when there is
  ## none, which is every non-review session.
  applyReviewSession(vm, reviewSessionForPanels)

proc ensureAgentActivityVM(self: AgentActivityComponent;
                           mountStore: ReplayDataStore = nil): AgentActivityVM =
  ## `mountStore` is the store of the session the panel host mounts this pane
  ## with — the pane's own tab's (`panel_host.sessionFor`) — and is used when
  ## the component's tab has no ViewModels of its own to name yet.
  if self.isNil:
    return nil
  if agentActivityVMInstances.hasKey(data.tabScopedId(self)):
    return agentActivityVMInstances[data.tabScopedId(self)]

  # On the store of the tab that holds this pane — each tab's Agent Activity
  # pane has its own ViewModel over its own session's store, keyed by the tab
  # as well as the component id (`tabScopedId`: every tab's first pane has
  # id 0). The panel host mounts the pane only once its session exists.
  let ownTab = sessionVMOf(data.sessionOfComponent(self))
  let store =
    if not ownTab.isNil: ownTab.store
    elif not mountStore.isNil: mountStore
    elif not data.anySessionViewModels(): agentActivityVMStore
    else: nil
  if store.isNil:
    return nil
  result = createPageLived(proc(): AgentActivityVM = createAgentActivityVM(store))
  agentActivityVMInstances[data.tabScopedId(self)] = result
  # AA-2: a panel created after `ui_js` installed the service still opens
  # recordings; one created before is back-filled by the installer.
  result.traceOpen = agentActivityTraceOpenService
  # AA-3: the same, for the evidence cards' review datasets.
  result.reviewOpen = agentActivityReviewOpenService
  # §6.8: the Agent Harbor worktree runtime, when a Harbor server is
  # configured, and it is the runtime a new pane starts with: configuring a
  # Harbor server is the user's choice of where agent work runs.
  if not worktreeRuntimeAvailable.isNil and worktreeRuntimeAvailable():
    result.settingsExtraRuntimes.val = @[AgentHarborWorktreeRuntime]
    result.settingsRuntime.val = AgentHarborWorktreeRuntime
  # A panel that mounts into a review already in progress shows that review's
  # session, not an empty conversation.
  replayReviewSessionInto(result)

proc initAgentActivityVMWithStore*(store: ReplayDataStore) =
  ## Install the shown tab's store, and build the ViewModel of every pane that
  ## has none yet, each on its own tab's store (`ensureAgentActivityVM`).
  ## Called again on every tab switch, so a pane that already has its
  ## ViewModel keeps it: rebuilding them all, as this did while the window had
  ## one session, would drop every tab's conversation on each switch.
  agentActivityVMStore = store
  for key, component in agentActivityComponentRefs:
    if component.isNil or agentActivityVMInstances.hasKey(key):
      continue
    discard ensureAgentActivityVM(component)
    component.syncLegacyAgentActivityIntoVM()

proc initAgentActivityVM*(self: AgentActivityComponent) =
  discard ensureAgentActivityVM(self)

proc legacyRoleToVm(role: AgentMessageRole): AgentActivityMessageRole =
  case role
  of AgentMessageAgent: aamrAgent
  of AgentMessageUser: aamrUser

proc legacyDiffToVm(diff: DiffPreview; workspaceRoot: string = ""): AgentActivityDiffEntry =
  AgentActivityDiffEntry(
    id: diff.id,
    path: formatDiffDisplayPath(safeStr(diff.path), workspaceRoot),
    original: safeStr(diff.original),
    modified: safeStr(diff.modified),
  )

proc legacyToolCallToVm(tc: ToolCallEntry): AgentActivityToolCallEntry =
  AgentActivityToolCallEntry(
    toolCallId: safeStr(tc.toolCallId),
    name: safeStr(tc.name),
    status: safeStr(tc.status),
  )

proc legacySegmentToVm(seg: AgentSegment): AgentActivitySegment =
  AgentActivitySegment(
    isToolCall: seg.isToolCall,
    content: safeStr(seg.content),
    toolCallId: safeStr(seg.toolCallId),
    toolName: safeStr(seg.toolName),
    toolStatus: safeStr(seg.toolStatus),
  )

proc legacyMessageToVm(message: AgentMessage;
                       workspaceRoot: string = ""): AgentActivityMessageEntry =
  var diffs: seq[AgentActivityDiffEntry] = @[]
  for diff in message.sessionDiffs:
    diffs.add(legacyDiffToVm(diff, workspaceRoot))
  var toolCalls: seq[AgentActivityToolCallEntry] = @[]
  for tc in message.toolCalls:
    toolCalls.add(legacyToolCallToVm(tc))
  var segments: seq[AgentActivitySegment] = @[]
  for seg in message.segments:
    segments.add(legacySegmentToVm(seg))
  AgentActivityMessageEntry(
    id: safeStr(message.id),
    content: safeStr(message.content),
    role: legacyRoleToVm(message.role),
    canceled: message.canceled,
    isLoading: message.isLoading,
    diffs: diffs,
    toolCalls: toolCalls,
    segments: segments,
    thinkingEndedAt: message.thinkingEndedAt,
    createdAt: message.createdAt,
    duration: message.duration,
    images: message.images,
    failed: message.failed,
    errorMessage: safeStr(message.errorMessage),
  )

proc currentMessagesToVm(self: AgentActivityComponent):
    seq[AgentActivityMessageEntry] =
  let sessionKey = self.currentSessionKey()
  let workspaceRoot =
    if self.workspaceDir.len > 0: safeStr(self.workspaceDir)
    elif not self.data.isNil: safeStr(gitWorkingDirectory(self.data))
    else: ""
  if self.sessionMessageIds.hasKey(sessionKey):
    for message in self.sessionMessageIds[sessionKey]:
      if not message.isNil:
        result.add(legacyMessageToVm(message, workspaceRoot))

proc currentTerminalsToVm(self: AgentActivityComponent):
    seq[AgentActivityTerminalEntry] =
  for terminalId in self.terminalOrder:
    let terminal = self.terminals[terminalId]
    result.add(AgentActivityTerminalEntry(
      id: safeStr(terminal.id),
      shellId: terminal.shell.id,
    ))

proc ensureAgentActivityRuntime(self: AgentActivityComponent) =
  if self.isNil:
    return
  self.commandInputId = if self.inCommandPalette: "-command" else: ""
  if not data.ui.commandPalette.isNil:
    data.ui.commandPalette.agent = self
  # Only send the init once per component.  ``acpInitFailed`` blocks
  # auto-retry after the main process returned ``acp-session-load-error``
  # — without that guard the error handler's ``syncLegacyAgentActivityIntoVM``
  # call re-enters this proc, immediately emits another init, gets another
  # error back, and the loop floods the IPC channel until the renderer can
  # no longer make progress on layout init (observed on web/trace-import
  # boot when no ACP server is running).  Manual user retries clear the
  # failed flag explicitly.
  if not self.acpInitSent and not self.acpInitFailed:
    data.ipc.send("CODETRACER::acp-session-init", js{
      "clientSessionId": self.pendingSessionId
    })
    self.acpInitSent = true

var harborSessionHook*: proc(): AgentServiceSessionEntry = nil
  ## Installed by `ui/agentic_session_launcher`: the Agent Harbor worktree
  ## session it drives the pane with (no session id when none), which owns the
  ## pane's conversation, busy state and session key while it runs
  ## (`agent_activity_vm.harborDrivesPane`, `applyAgentSession`).

proc syncLegacyAgentActivityIntoVM*(self: AgentActivityComponent) =
  if self.isNil:
    return
  agentActivityComponentRefs[data.tabScopedId(self)] = self
  self.ensureAgentActivityRuntime()
  let vm = ensureAgentActivityVM(self)
  if vm.isNil:
    return
  let harbor =
    if harborSessionHook.isNil: AgentServiceSessionEntry() else: harborSessionHook()
  if harbor.harborDrivesPane:
    # The Harbor session owns the conversation, the busy state and the key.
    vm.applyAgentSession(harbor)
  else:
    vm.setSessionKey(safeStr(self.currentSessionKey()))
    vm.setMessages(self.currentMessagesToVm())
    vm.setLoading(self.isLoading)
  vm.setTerminals(self.currentTerminalsToVm())
  vm.setInputValue(safeStr(self.inputValue))
  vm.setReRecordInProgress(self.reRecordInProgress)
  vm.setPermissionInfo(safeStr(self.permissionDescription))
  vm.setPromptFlags(self.wantsPassword, self.wantsPermission)
  # RV-6 — last, so a review's loaded session survives this sync.
  #
  # The legacy carrier's conversation is the *live* ACP one, which on the
  # `ct review` path is empty (no agent was started, and CodeTracer must not
  # start one).  Publishing it over a review's session would replace the
  # thing the reviewer opened the review to read with nothing at all — and an
  # empty conversation reads as "the agent did nothing" (DeepReview-GUI.md
  # §2.1).  A non-review session leaves this a no-op.
  replayReviewSessionInto(vm)

proc syncBranchesIntoVM*(self: AgentActivityComponent) =
  ## Read the branches of the folder this pane works in, and show them when
  ## git has answered. The window does not wait: the three commands go through
  ## `git_cli.gitReadAllLater`, and their answer sets the ViewModel itself, so
  ## it needs no redraw where it comes from another machine.
  ##
  ## Not part of `syncLegacyAgentActivityIntoVM`, which runs for every chunk of
  ## a streamed answer. It is called when the pane is mounted, when its session
  ## or folder changes, when a prompt is sent or ends, and by
  ## `syncBranchesOfTab`.
  ## Nothing else writes the branches of this pane.
  if self.isNil:
    return
  # Whatever this call finds, the answer to an earlier one is out of date.
  inc self.branchRead
  let thisRead = self.branchRead
  let vm = ensureAgentActivityVM(self)
  if vm.isNil:
    return
  # The pane's own tab, which is not always the one on screen.
  let owner = data.sessionOfComponent(self)
  let tab = if owner.isNil: data.sessions[data.activeSessionIndex] else: owner
  # A session with no project folder (New File) has no branch to show: an
  # empty directory would read the launch directory's repository instead (see
  # `git_cli.sessionHasNoProjectFolder`). A worktree session names its own
  # directory (`workspaceDir`) and is unaffected.
  if self.workspaceDir.len == 0 and
      startOptionsHaveNoProjectFolder(tab.startOptions):
    return
  let cwd = if self.workspaceDir.len > 0: self.workspaceDir
            elif tab.startOptions.folder.isNil: cstring""
            else: tab.startOptions.folder
  gitReadAllLater(
    @[insideWorkTreeArgs(), currentBranchArgs(), branchListArgs()], cwd,
    proc(answers: seq[cstring]) =
      if self.branchRead != thisRead or
          data.sessionOfComponent(self) != owner:
        return  # A later read has replaced this one, or the pane is closed.
      if answers[0] != cstring"true":
        return  # Not a repository.
      var branches: seq[string] = @[]
      for branch in branchesOf(answers[2]):
        branches.add $branch
      vm.setBranchState($answers[1], branches))

proc syncBranchesOfTab*(tab: ReplaySession) =
  ## Read the branches again in every agent pane of `tab`: its VCS panel has
  ## found another branch checked out, or the page has just been given the
  ## platform that runs git (`ui_js`, the container's handshake).
  if tab.isNil or tab.ui.isNil or
      tab.ui.componentMapping[Content.AgentActivity].isNil:
    return
  for _, pane in tab.ui.componentMapping[Content.AgentActivity]:
    AgentActivityComponent(pane).syncBranchesIntoVM()

proc adoptWorktreeSession*(self: AgentActivityComponent;
                           sessionId, tabId, workspaceDir: cstring;
                           running: bool): bool =
  ## Bind the pane to the Agent Harbor worktree session the launcher shows,
  ## which it does again at every poll. True when the branches must be read:
  ## the session or its folder is another one, or the session's run has ended.
  result = self.sessionId != sessionId or self.workspaceDir != workspaceDir or
    (self.isLoading and not running)
  self.sessionId = sessionId
  self.pendingSessionId = tabId
  self.workspaceDir = workspaceDir
  self.isLoading = running

proc requestAgentActivityPanelRefresh*(self: AgentActivityComponent) =
  ## Bring the pane's ViewModel up to the component's state; the mounted
  ## view follows its signals.
  if self.isNil:
    return
  self.syncLegacyAgentActivityIntoVM()

proc ensureSessionMessageList(self: AgentActivityComponent, sessionKey: cstring) =
  if not self.sessionMessageIds.hasKey(sessionKey):
    self.sessionMessageIds[sessionKey] = @[]

proc addDiffPreview(self: AgentMessage, path, original, modified: cstring) =
  for i in 0 ..< self.sessionDiffs.len:
    if self.sessionDiffs[i].path == path:
      self.sessionDiffs[i].modified = modified
      return
  self.sessionDiffs.add(DiffPreview(id: self.sessionDiffs.len, path: path, original: original, modified: modified))

proc addMessageToSession(self: AgentActivityComponent, sessionKey, messageId: cstring) =
  self.ensureSessionMessageList(sessionKey)
  var list = self.sessionMessageIds[sessionKey]
  if list.len == 0 or list[^1].id != messageId:
    list.add(AgentMessage(id: messageId, sessionDiffs: @[]))
  self.sessionMessageIds[sessionKey] = list

proc isActiveAgent(self: AgentActivityComponent): bool =
  let activeId = data.ui.activeAgentSessionId
  if activeId.len == 0:
    return true
  activeId == self.sessionId or activeId == self.pendingSessionId

proc flushPendingPrompts(self: AgentActivityComponent) =
  ## Send any queued prompts once the component has a session id.
  if self.sessionId.len == 0:
    return

  if self.pendingPrompts.len == 0:
    return

  for i in 0 ..< self.pendingPrompts.len:
    data.ipc.send("CODETRACER::acp-prompt", js{
      "sessionId": self.sessionId,
      "clientSessionId": self.pendingSessionId,
      "text": self.pendingPrompts[i]
    })
  self.pendingPrompts.setLen(0)

proc sendAcpPrompt(self: AgentActivityComponent, prompt: cstring) =
  if not self.isActiveAgent():
    return
  if self.sessionId.len == 0:
    self.pendingPrompts.add(prompt)
    return
  self.flushPendingPrompts()
  console.log cstring(fmt"[agent-activity] sending prompt sessionKey={self.currentSessionKey()} sessionId={self.sessionId} pending={self.pendingSessionId} prompt={prompt}")
  let vm = ensureAgentActivityVM(self)
  let images = if not vm.isNil: vm.getPastedImages() else: newSeq[string]()
  # The attachments as JavaScript strings: a Nim `string` crosses the IPC as
  # an array of byte values, which the main process cannot read as a path
  # (`acp_ipc.onAcpPrompt` turned it into a `TypeError` and sent no prompt).
  var ctxPaths: seq[cstring] = @[]
  if not vm.isNil:
    for p in vm.getContextPaths():
      ctxPaths.add cstring(p)
  data.ipc.send ("CODETRACER::acp-prompt"), js{
    "sessionId": self.sessionId,
    "clientSessionId": self.pendingSessionId,
    "text": prompt,
    "images": images.toJs,
    "contextPaths": ctxPaths.toJs
  }
  if not vm.isNil:
    vm.clearContextPaths()

proc updateAgentUi*(self: AgentActivityComponent, promptText: cstring) =
  self.setActiveAgent()
  if self.promptInFlight:
    return
  self.inputValue = cstring""
  let userMessageId = cstring(fmt"user-{self.id}-{self.messageOrder.len}{self.commandInputId}")
  # Capture images before clear() wipes the VM signal
  let vm = ensureAgentActivityVM(self)
  let msgImages = if not vm.isNil: vm.getPastedImages() else: newSeq[string]()
  self.updateAgentMessageContent(userMessageId, promptText, false, AgentMessageUser)
  # Attach images to the user message so renderMessage can display them
  if msgImages.len > 0 and self.sessionMessageIds.hasKey(self.sessionId):
    var msgs = self.sessionMessageIds[self.sessionId]
    for i in 0 ..< msgs.len:
      if msgs[i].id == userMessageId:
        msgs[i].images = msgImages
        self.sessionMessageIds[self.sessionId] = msgs
        break
  self.updateAgentMessageContent(PLACEHOLDER_MSG, "".cstring, false, AgentMessageAgent)
  # self.addMessageToSession(self.currentSessionKey(), userMessageId)
  # self.addMessageToSession(self.currentSessionKey(), PLACEHOLDER_MSG)
  discard kdom.setTimeout(proc() = scrollAgentCom(), 0)
  sendAcpPrompt(self, promptText)
  self.promptInFlight = true
  self.clear()
  self.syncBranchesIntoVM()

proc submitPrompt(self: AgentActivityComponent) =
  # Use the latest input value to avoid stale data.
  let inputEl = document.getElementById(INPUT_ID & fmt"-{self.id}{self.commandInputId}")
  let promptText =
    if not inputEl.isNil:
      inputEl.toJs.value.to(cstring)
    else:
      self.inputValue

  if promptText.len == 0:
    return

  # §6.8: with the Agent Harbor worktree runtime chosen, the prompt starts a
  # worktree session on Harbor instead of going to the ACP agent.
  let vm = ensureAgentActivityVM(self)
  if not vm.isNil and vm.settingsRuntime.val == AgentHarborWorktreeRuntime and
     not startWorktreeSessionHook.isNil:
    self.clear()
    discard startWorktreeSessionHook(promptText)
    return

  self.updateAgentUi(promptText)

proc clear(self: AgentActivityComponent) =
  self.inputValue = cstring""
  let inputEl = document.getElementById(INPUT_ID  & fmt"-{self.id}{self.commandInputId}")
  if not inputEl.isNil:
    inputEl.toJs.value = cstring""
    autoResizeTextarea(INPUT_ID & fmt"-{self.id}{self.commandInputId}")
  self.syncLegacyAgentActivityIntoVM()

proc parseUnifiedDiff(patch: string): (string, string) =
  ## Very simple unified diff parser:
  ## - skips headers: diff/index/---/+++/@@
  ## - '+' lines -> only in modified
  ## - '-' lines -> only in original
  ## - ' ' lines -> in both
  ## - others -> in both verbatim
  var origLines: seq[string] = @[]
  var modLines: seq[string] = @[]

  for line in patch.splitLines():
    if line.len == 0:
      origLines.add("")
      modLines.add("")
      continue

    if line.startsWith("diff ") or
       line.startsWith("index ") or
       line.startsWith("--- ") or
       line.startsWith("+++ ") or
       line.startsWith("@@"):
      continue

    let first = line[0]
    case first
    of '+':
      # added line in modified
      modLines.add(line.substr(1))
    of '-':
      # removed line in original
      origLines.add(line.substr(1))
    of ' ':
      let t = line.substr(1)
      origLines.add(t)
      modLines.add(t)
    else:
      # unknown prefix: mirror into both
      origLines.add(line)
      modLines.add(line)

  (origLines.join("\n"), modLines.join("\n"))

proc afterAgentActivityDynamicRender(self: AgentActivityComponent) =
  if self.isNil:
    return
  let inputId = INPUT_ID & fmt"-{self.id}{self.commandInputId}"
  self.inputField = cast[typeof(self.inputField)](jq(fmt"#{inputId}"))
  for termId in self.terminalOrder:
    let terminal = self.terminals[termId]
    if not terminal.shell.initialized:
      discard terminal.shell.createShell()
      terminal.shell.initialized = true

  if data.lastAgentPrompt != "" and not data.lastAgentPrompt.isNil:
    let prompt = data.lastAgentPrompt
    data.lastAgentPrompt = ""
    # The omnibox's `/ai <prompt>` (Agentic-Coding-Integration.md §8.1) goes
    # where the pane's own Send would: to Agent Harbor as a worktree session
    # when that is the runtime (§6.8).
    let vm = ensureAgentActivityVM(self)
    if not vm.isNil and vm.settingsRuntime.val == AgentHarborWorktreeRuntime and
       not startWorktreeSessionHook.isNil:
      discard startWorktreeSessionHook(cstring(taskFromAgentPrompt($prompt)))
    else:
      self.updateAgentUi(prompt)

when defined(js):
  proc activeEditorSelectionContext(): string =
    ## Read at activation, rather than capturing the editor when the panel or
    ## menu was built: the active file can change while either stays mounted.
    if data.isNil or data.sessions.len == 0 or data.activeSessionIndex < 0 or
       data.activeSessionIndex >= data.sessions.len or data.services.isNil or
       data.services.editor.isNil or data.ui.isNil:
      return ""
    let active = data.services.editor.active
    if active.isNil or active.len == 0 or not data.ui.editors.hasKey(active):
      return ""
    let editor = data.ui.editors[active]
    if editor.isNil or editor.path.isNil or editor.path.len == 0 or
       editor.monacoEditor.isNil or
       (not editor.tabInfo.isNil and editor.tabInfo.untitled):
      return ""
    # Every one of Monaco's selections, its lines counted by the rule the
    # native selection follows (`selectedLinesOf`): a range that ends at
    # column 1 of a later line stops at the line break before it.
    let monacoEditor = editor.monacoEditor.toJs
    let selections = monacoEditor.getSelections()
    if selections.isNil:
      return ""
    var ranges: seq[EditorRange] = @[]
    for i in 0 ..< selections.length.to(int):
      let sel = selections[i]
      ranges.add((sel.startLineNumber.to(int), sel.startColumn.to(int),
                  sel.endLineNumber.to(int), sel.endColumn.to(int)))
    let position = monacoEditor.getPosition()
    let caretLine = if position.isNil: 1 else: position.lineNumber.to(int)
    let (first, last) = selectedLinesOf(ranges, caretLine)
    editorSelectionContext($editor.path, first, last)

  proc buildAgentActivityCallbacks(self: AgentActivityComponent):
      AgentActivityCallbacks =
    result.onFocusInput = proc() =
      self.setActiveAgent()
    result.onInputChange = proc(value: string) =
      self.inputValue = cstring(value)
      autoResizeTextarea(INPUT_ID & fmt"-{self.id}{self.commandInputId}")
      # No sync: the view has written the value into the ViewModel already
      # (`invokeInputChange`), and nothing else changed. A sync would convert
      # the whole conversation again at every key.
    result.onSubmitPrompt = proc() =
      self.setActiveAgent()
      self.submitPrompt()
      let inputEl = document.getElementById(
        INPUT_ID & fmt"-{self.id}{self.commandInputId}")
      if not inputEl.isNil:
        inputEl.toJs.value = "".cstring
      self.isLoading = true
      let key = self.currentSessionKey()
      if self.sessionMessageIds.hasKey(key) and
         self.sessionMessageIds[key].len > 0:
        self.sessionMessageIds[key][^1].isLoading = true
      self.syncLegacyAgentActivityIntoVM()
    result.onStopPrompt = proc() =
      # §6.8: a running worktree session is stopped on Harbor.
      if not stopWorktreeSessionHook.isNil and stopWorktreeSessionHook():
        self.isLoading = false
        self.promptInFlight = false
        self.syncLegacyAgentActivityIntoVM()
        return
      var cancelId = cstring""
      if self.activeAgentMessageId.len > 0:
        cancelId = self.activeAgentMessageId
      elif self.messageOrder.len > 0:
        cancelId = self.messageOrder[^1]

      if cancelId.len > 0:
        self.addAgentMessage(cancelId, cstring"", AgentMessageAgent, true)

      if self.activeAgentMessageId.len > 0:
        data.ipc.send("CODETRACER::acp-cancel-prompt", js{
          "sessionId": self.sessionId,
          "messageId": self.activeAgentMessageId
        })
      else:
        data.ipc.send("CODETRACER::acp-cancel-prompt", js{
          "sessionId": self.sessionId
        })
      self.isLoading = false
      self.promptInFlight = false
      self.inputValue = cstring""
      self.syncLegacyAgentActivityIntoVM()
    result.onNewAgentInstance = proc() =
      let options = RunTestOptions(
        newWindow: true,
        path: data.services.debugger.location.path,
        testName: "")
      let refusal = data.runTests(options)
      if refusal.len > 0:
        data.viewsApi.warnMessage(cstring(refusal))
        return
      self.reRecordInProgress = true
      self.syncLegacyAgentActivityIntoVM()
      discard kdom.setTimeout(proc() =
        self.reRecordInProgress = false
        self.syncLegacyAgentActivityIntoVM(),
        10000)
    result.onAddFiles = proc() =
      data.ipc.send("CODETRACER::acp-pick-files", js{"kind": cstring"files"})
    result.onAddFolders = proc() =
      data.ipc.send("CODETRACER::acp-pick-files", js{"kind": cstring"folders"})
    result.onAddEditorSelection = proc() =
      let path = activeEditorSelectionContext()
      let vm = ensureAgentActivityVM(self)
      if path.len > 0 and not vm.isNil:
        vm.addContextPath(path)
    result.editorSelectionUnavailableReason = proc(): string =
      if activeEditorSelectionContext().len == 0:
        AgentNoEditorSelectionReason
      else:
        ""
    result.onAddTrace = proc() =
      data.ipc.send("CODETRACER::acp-pick-files", js{"kind": cstring"trace"})
    result.onModelSelect = proc() =
      echo "#TODO: Open the model table"
    result.onSettingsSelect = proc() =
      let vm = ensureAgentActivityVM(self)
      if not vm.isNil:
        vm.toggleSettingsOpen()
    result.onPermissionResponse = proc(kind: string) =
      self.wantsPermission = false
      self.permissionDescription = cstring""
      self.isLoading = false
      data.ipc.send("CODETRACER::acp-permission-response", js{
        "sessionId": self.sessionId,
        "kind": cstring(kind)
      })
      self.syncLegacyAgentActivityIntoVM()
    result.afterDynamicRender = proc() =
      self.afterAgentActivityDynamicRender()
    result.onOpenFileDiff = proc(target: string) =
      ## Open agent diff content in a ``Content.UnifiedDiff`` editor tab.
      ## ``target`` is ``"file:<msgId>:<diffId>"`` or ``"unified:<msgId>"``.
      let sessionKey = self.currentSessionKey()
      if not self.sessionMessageIds.hasKey(sessionKey):
        return
      var paths: seq[string] = @[]
      var originals: seq[string] = @[]
      var modifieds: seq[string] = @[]
      if target.startsWith("file:"):
        # target = "file:<msgId>:<diffId>"
        let rest = target[5 .. ^1]
        let lastColon = rest.rfind(':')
        if lastColon < 0:
          return
        let msgId = rest[0 ..< lastColon]
        let diffIdStr = rest[lastColon + 1 .. ^1]
        var diffId = 0
        try: diffId = parseInt(diffIdStr) except: return
        for msg in self.sessionMessageIds[sessionKey]:
          if msg.id == cstring(msgId):
            for d in msg.sessionDiffs:
              if d.id == diffId:
                paths.add($d.path)
                originals.add($d.original)
                modifieds.add($d.modified)
                break
            break
      elif target.startsWith("unified:"):
        # target = "unified:<msgId>"
        let msgId = target[8 .. ^1]
        for msg in self.sessionMessageIds[sessionKey]:
          if msg.id == cstring(msgId):
            for d in msg.sessionDiffs:
              paths.add($d.path)
              originals.add($d.original)
              modifieds.add($d.modified)
            break
      if paths.len == 0:
        return
      registerAgentDiffEntry(target, paths, originals, modifieds)
      let newId = self.data.generateId(Content.UnifiedDiff)
      self.data.openLayoutTab(Content.UnifiedDiff, newId, isEditor = true,
                              path = cstring("diff:agent-diff:" & target))
    result.onAcceptChanges = proc(msgId: string) =
      let vm = ensureAgentActivityVM(self)
      if not vm.isNil:
        vm.acceptMessageDiffs(msgId)
    result.onDiscardChanges = proc(msgId: string) =
      let sessionKey = self.currentSessionKey()
      if self.sessionMessageIds.hasKey(sessionKey):
        for msg in self.sessionMessageIds[sessionKey]:
          if msg.id == cstring(msgId):
            for idx in 0 ..< msg.sessionDiffs.len:
              let diffPath = msg.sessionDiffs[idx].path
              let diffOriginal = msg.sessionDiffs[idx].original
              if not diffPath.isNil and diffPath.len > 0:
                data.ipc.send("CODETRACER::save-file", js{
                  "name": diffPath,
                  "raw": diffOriginal,
                  "saveAs": false
                })
                let ed = resolveEditorForPath($diffPath)
                if not ed.isNil and not ed.monacoEditor.isNil:
                  if not ed.flow.isNil:
                    try: ed.flow.clear()
                    except: discard
                  setEditorModelValueSafe(ed.monacoEditor, diffOriginal)
            break
      let vm = ensureAgentActivityVM(self)
      if not vm.isNil:
        vm.discardMessageDiffs(msgId)
    result.onShowToolEvidence = proc(path: string; line, row, step: int) =
      discard showToolEvidenceInEditor(path, line, row, step)

  proc hostComponentId(host: isonim_dom_api.Element): int {.importjs:
    "(function(e){var p=(e.id||'').split('-');var n=Number(p[p.length-1]);return isNaN(n)?0:n;})(#)".}
    ## The `<id>` of the host's `agentActivityComponent-<id>`.

  # The panel host mounts each Agent Activity pane into the container
  # GoldenLayout creates (`ui/panel_host`); the factory has created its
  # component by then.
  setPanelRenderer(Content.AgentActivity,
    proc(r: WebRenderer; host: isonim_dom_api.Element;
         session: SessionViewModel): isonim_dom_api.Element =
      if agentActivityVMStore.isNil and not session.isNil:
        agentActivityVMStore = session.store
      let componentId = hostComponentId(host)
      # The pane of the tab whose container holds `host`.
      let key = tabScopedKey(data.hostTab(host), componentId)
      let component =
        if agentActivityComponentRefs.hasKey(key):
          agentActivityComponentRefs[key]
        else: nil
      let vm = ensureAgentActivityVM(
        component, if session.isNil: nil else: session.store)
      if vm.isNil:
        return isonim_dom_api.createElement(isonim_dom_api.document,
                                            cstring"div")
      component.syncLegacyAgentActivityIntoVM()
      component.syncBranchesIntoVM()
      renderAgentActivityPanel[WebRenderer, isonim_dom_api.Element](
        r, vm, componentId, safeStr(component.commandInputId),
        component.buildAgentActivityCallbacks()))

  # A message's Accept Changes and Discard Changes buttons carry their
  # operation and the message (`data-ct-operation`, `data-message-id`): the
  # pointer router (`dom_pointer`) runs these procedures on the press, so a
  # user's pointer row can take the press over. Each finds the pane the
  # button is in — its `agentActivityComponent-<id>` host, in its tab — and
  # performs the decision through that pane's ViewModel and callbacks, as the
  # button's own handler did.
  proc agentActivityHostOf(el: JsObject): isonim_dom_api.Element {.importjs:
    "((e) => (e && e.closest) ? e.closest('[id^=\"agentActivityComponent-\"]') : null)(#)".}

  proc messageIdOf(el: JsObject): cstring {.importjs:
    "((e) => (e && e.getAttribute) ? (e.getAttribute('data-message-id') || '') : '')(#)".}

  proc agentActivityPress(press: ElementPress;
                          decide: proc(vm: AgentActivityVM;
                                       callbacks: AgentActivityCallbacks;
                                       messageId: string)): bool =
    let host = agentActivityHostOf(press.element)
    let messageId = $messageIdOf(press.element)
    if host.isNil or messageId.len == 0:
      return false
    let key = tabScopedKey(data.hostTab(host), hostComponentId(host))
    if not agentActivityComponentRefs.hasKey(key):
      return false
    let component = agentActivityComponentRefs[key]
    let vm = ensureAgentActivityVM(component)
    if vm.isNil:
      return false
    decide(vm, component.buildAgentActivityCallbacks(), messageId)
    true

  registerElementOperation(AgentAcceptChangesOperation,
    proc(press: ElementPress): bool = agentActivityPress(press, acceptChanges))
  registerElementOperation(AgentDiscardChangesOperation,
    proc(press: ElementPress): bool = agentActivityPress(press, discardChanges))

method register*(self: AgentActivityComponent, api: MediatorWithSubscribers) =
  self.api = api
  agentActivityComponentRefs[data.tabScopedId(self)] = self
  self.initAgentActivityVM()
  self.syncLegacyAgentActivityIntoVM()

proc asyncSleep(ms: int): Future[void] =
  newPromise(proc(resolve: proc(): void) =
    discard windowSetTimeout(resolve, ms)
  )

proc onAcpReceiveResponse*(sender: js, response: JsObject) {.async.} =

  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  if sessionId.len == 0:
    return
  var self = componentBySessionId(sessionId)
  if self.isNil:
    return

  scrollAgentCom()

  let messageId =
    if jsHasKey(response, cstring"messageId"):
      cast[cstring](response[cstring"messageId"])
    elif jsHasKey(response, cstring"id"):
      cast[cstring](response[cstring"id"])
    else:
      PLACEHOLDER_MSG
  if messageId.len == 0 or messageId == PLACEHOLDER_MSG:
    return

  let hasContent = jsHasKey(response, cstring"content")
  let content =
    if hasContent:
      cast[cstring](response[cstring"content"])
    # TODO: Proper error handling
    else:
      cstring""

  let hasImage = jsHasKey(response, cstring"image")
  let imageSrc = if hasImage: cast[cstring](response[cstring"image"]) else: cstring""

  # #862: the main process ends a turn the agent refused with `error` (the
  # agent's reason) instead of `stopReason`.  It is just as final: the turn is
  # over, so the spinner must stop and the prompt must accept the next one.
  let failed = jsHasKey(response, cstring"error")
  let failureMessage =
    if failed: cast[cstring](response[cstring"error"]) else: cstring""
  let isFinal = failed or jsHasKey(response, cstring"stopReason")
  let stopReason =
    if jsHasKey(response, cstring"stopReason"):
      cast[cstring](response[cstring"stopReason"])
    else:
      cstring""

  let canceledFlag = isFinal and stopReason == cstring"cancelled"

  if messageId.len == 0 or messageId == PLACEHOLDER_MSG:
    if isFinal:
      # Filter the placeholder msg for the agent even if no message id was
      # provided, so the UI clears the spinner row.
      self.messageOrder = self.messageOrder.filterIt($it != PLACEHOLDER_MSG)
      self.sessionMessageIds[self.sessionId] = self.sessionMessageIds[self.sessionId].filterIt(it.id != PLACEHOLDER_MSG)
    return

  if hasContent and not isFinal:
    console.log cstring(fmt"[agent-activity] chunk sessionId={sessionId} componentId={self.id} messageId={messageId} len={content.len}")
    # Drop the placeholder immediately so only one "Thinking" block is shown
    if self.sessionMessageIds.hasKey(self.sessionId):
      self.messageOrder = self.messageOrder.filterIt($it != PLACEHOLDER_MSG)
      self.sessionMessageIds[self.sessionId] = self.sessionMessageIds[self.sessionId].filterIt(it.id != PLACEHOLDER_MSG)
    self.bufferMessageChunk(messageId, content)
    self.activeAgentMessageId = messageId
    # Show accumulated buffer in real-time so the user sees text as it streams in
    let buffered = self.messageBuffers[messageId]
    self.updateAgentMessageContent(messageId, buffered, false, AgentMessageAgent, false)
    # Ensure isLoading=true is propagated to the actual message (addAgentMessage
    # initialises it false; the placeholder carried it but is now gone)
    if self.sessionMessageIds.hasKey(self.sessionId):
      for msg in self.sessionMessageIds[self.sessionId]:
        if msg.id == messageId:
          msg.isLoading = true
          break
    return

  if hasImage and imageSrc.len > 0 and not isFinal:
    if self.sessionMessageIds.hasKey(self.sessionId):
      self.messageOrder = self.messageOrder.filterIt($it != PLACEHOLDER_MSG)
      self.sessionMessageIds[self.sessionId] = self.sessionMessageIds[self.sessionId].filterIt(it.id != PLACEHOLDER_MSG)
    self.activeAgentMessageId = messageId
    self.addAgentMessage(messageId)
    if self.sessionMessageIds.hasKey(self.sessionId):
      for msg in self.sessionMessageIds[self.sessionId]:
        if msg.id == messageId:
          msg.images.add($imageSrc)
          msg.isLoading = true
          break
    self.requestAgentActivityPanelRefresh()
    return

  let appendFlag = messageId in self.messageOrder and not isFinal and hasContent

  if isFinal:
    # Capture placeholder diffs before we drop it so we can migrate them.
    var placeholderDiffs: seq[DiffPreview] = @[]
    if self.sessionMessageIds.hasKey(self.sessionId):
      for msg in self.sessionMessageIds[self.sessionId]:
        if msg.id == PLACEHOLDER_MSG:
          placeholderDiffs = msg.sessionDiffs
          break

    # Filter the placeholder msg for the agent.
    self.messageOrder = self.messageOrder.filterIt($it != PLACEHOLDER_MSG)
    # self.messages.del(PLACEHOLDER_MSG)
    self.sessionMessageIds[self.sessionId] = self.sessionMessageIds[self.sessionId].filterIt(it.id != PLACEHOLDER_MSG)

    try:
      if self.messageBuffers.hasKey(messageId):
        self.flushMessageBuffer(messageId, AgentMessageAgent, canceledFlag)
      elif hasContent:
        self.updateAgentMessageContent(messageId, content, false, AgentMessageAgent, canceledFlag)
      # self.addMessageToSession(sessionId, messageId)
      self.activeAgentMessageId = cstring""
    except:
      discard
    if failed:
      # Mark the turn's own message failed (AgentFailed), creating it when the
      # agent refused before streaming anything — the usual case, since the
      # placeholder that stood in for it was dropped above.
      self.addAgentMessage(messageId)
      for msg in self.sessionMessageIds[self.sessionId]:
        if msg.id == messageId:
          msg.failed = true
          msg.errorMessage = failureMessage
          break
      console.log cstring(fmt"[agent-activity] turn failed sessionId={sessionId} messageId={messageId} error={failureMessage}")
    self.isLoading = false
    self.sessionMessageIds[self.sessionId][^1].isLoading = false
    self.promptInFlight = false
    # Record how long the agent spent generating this response.
    for msg in self.sessionMessageIds[self.sessionId]:
      if msg.id == messageId:
        msg.duration = (epochTime() * 1000.0 - msg.createdAt) / 1000.0
        break
    # Move any diffs captured on the placeholder onto the actual agent message.
    if placeholderDiffs.len > 0 and self.sessionMessageIds.hasKey(self.sessionId):
      var target: AgentMessage = nil
      for msg in self.sessionMessageIds[self.sessionId]:
        if msg.id == messageId:
          target = msg
          break
      if target.isNil:
        self.addAgentMessage(messageId)
        target = self.sessionMessageIds[self.sessionId][^1]
      for d in placeholderDiffs:
        target.addDiffPreview(d.path, d.original, d.modified)
  elif hasContent or messageId notin self.messageOrder:
    try:
      console.log cstring(fmt"[agent-activity] render update sessionKey={self.currentSessionKey()} componentId={self.id} messageId={messageId} append={appendFlag} canceled={canceledFlag} len={content.len}")
      self.updateAgentMessageContent(messageId, content, appendFlag, AgentMessageAgent, canceledFlag)
      self.activeAgentMessageId = messageId
    except:
      discard
  else:
    # No final stopReason yet: keep placeholder and collected diffs in place.
    discard
  self.requestAgentActivityPanelRefresh()
  if isFinal:
    # The turn is over, whether it finished, was stopped or failed: the agent
    # may have changed the branch.
    self.syncBranchesIntoVM()

proc onAcpCreateTerminal*(sender: js, response: JsObject) {.async.} =

  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  let self = componentBySessionId(sessionId)

  if self.isNil:
    return

  let terminalId =
    if jsHasKey(response, cstring"id"):
      cast[cstring](response[cstring"id"])
    else:
      cstring(fmt"{TERMINAL_PREFIX}{self.terminalOrder.len}")

  discard self.addTerminal(terminalId)

proc onAcpPromptStart*(sender: js, response: JsObject) {.async.} =

  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  let self = componentBySessionId(sessionId)

  if self.isNil:
    return

  if jsHasKey(response, cstring"id"):
    self.activeAgentMessageId = cast[cstring](response[cstring"id"])

proc onAcpToolCall*(sender: js, response: JsObject) {.async.} =
  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let self = componentBySessionId(sessionId)
  if self.isNil:
    return
  let toolName =
    if jsHasKey(response, cstring"toolName"):
      response[cstring"toolName"].to(cstring)
    else:
      cstring""
  if toolName.len == 0:
    return
  let toolCallId =
    if jsHasKey(response, cstring"toolCallId"):
      response[cstring"toolCallId"].to(cstring)
    else:
      cstring""
  let rawInputJson = extractRawInputJson(response)
  let displayToolName = cstring(formatToolCallDisplayName($toolName, $rawInputJson))
  # Record expandable inputs & evidence target on the ViewModel so every tool
  # call row can be expanded cleanly by the user.
  let vm = ensureAgentActivityVM(self)
  if not vm.isNil and toolCallId.len > 0:
    let parsedCmd = parseAgentDebuggerCommand($toolName, $rawInputJson, $toolCallId)
    vm.setToolCallDetail(AgentToolCallDetail(
      toolCallId: $toolCallId,
      rawInput: $rawInputJson,
      rawOutput: lookupLastMcpOutput($toolName, $rawInputJson),
      evidencePath: parsedCmd.path,
      evidenceLine: parsedCmd.line,
      evidenceRow: parsedCmd.row,
      evidenceStep: parsedCmd.step,
    ))
  # Add the tool call to the current active agent message (not as a new message)
  if self.sessionMessageIds.hasKey(self.sessionId) and
     self.sessionMessageIds[self.sessionId].len > 0:
    let msgs = self.sessionMessageIds[self.sessionId]
    # Find the last non-user message to attach this tool call to
    for i in countdown(msgs.len - 1, 0):
      if msgs[i].role == AgentMessageAgent:
        msgs[i].toolCalls.add(ToolCallEntry(toolCallId: toolCallId, name: displayToolName, status: cstring"in_progress"))
        # Also record a tool segment in chronological position
        msgs[i].segments.add(AgentSegment(
          isToolCall: true,
          toolCallId: toolCallId,
          toolName: displayToolName,
          toolStatus: cstring"in_progress"))
        # A tool call also marks the end of the "thinking" phase
        if msgs[i].thinkingEndedAt == 0.0:
          msgs[i].thinkingEndedAt = epochTime() * 1000.0
        break
  # Record where in the accumulated buffer the NEXT text segment will start,
  # so subsequent text chunks show only the post-tool content.
  let activeId = self.activeAgentMessageId
  if activeId.len > 0 and self.messageBuffers.hasKey(activeId):
    msgSegmentStartOffset[activeId] = self.messageBuffers[activeId].len
  self.requestAgentActivityPanelRefresh()
  discard kdom.setTimeout(proc() = scrollAgentCom(), 0)
  # Trigger synchronized frontend debugger action in lockstep (GAP-2).
  discard handleAcpToolCallSync(toolName, rawInputJson, toolCallId)

proc onAcpToolCallUpdate*(sender: js, response: JsObject) {.async.} =
  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let self = componentBySessionId(sessionId)
  if self.isNil:
    return
  let toolCallId =
    if jsHasKey(response, cstring"toolCallId"):
      response[cstring"toolCallId"].to(cstring)
    else:
      cstring""
  let status =
    if jsHasKey(response, cstring"status"):
      response[cstring"status"].to(cstring)
    else:
      cstring"completed"
  let rawInputJson = extractRawInputJson(response)
  let rawOutputJson = extractRawOutputJson(response)
  var matchedToolName =
    if jsHasKey(response, cstring"toolName"):
      response[cstring"toolName"].to(cstring)
    else:
      cstring""
  if toolCallId.len > 0 and self.sessionMessageIds.hasKey(self.sessionId):
    block found:
      for msg in self.sessionMessageIds[self.sessionId]:
        for tc in msg.toolCalls:
          if tc.toolCallId == toolCallId:
            tc.status = status
            if matchedToolName.len == 0:
              matchedToolName = tc.name
            break found
    # Also update the matching tool segment
    block foundSeg:
      for msg in self.sessionMessageIds[self.sessionId]:
        for seg in msg.segments:
          if seg.isToolCall and seg.toolCallId == toolCallId:
            seg.toolStatus = status
            if matchedToolName.len == 0:
              matchedToolName = seg.toolName
            break foundSeg
  let vm = ensureAgentActivityVM(self)
  if not vm.isNil and toolCallId.len > 0:
    let parsedCmd = parseAgentDebuggerCommand($matchedToolName, $rawInputJson, $toolCallId)
    let outText =
      if rawOutputJson.len > 0: $rawOutputJson
      else: lookupLastMcpOutput($matchedToolName, $rawInputJson)
    vm.setToolCallDetail(AgentToolCallDetail(
      toolCallId: $toolCallId,
      rawInput: $rawInputJson,
      rawOutput: outText,
      evidencePath: parsedCmd.path,
      evidenceLine: parsedCmd.line,
      evidenceRow: parsedCmd.row,
      evidenceStep: parsedCmd.step,
    ))
  self.requestAgentActivityPanelRefresh()
  discard kdom.setTimeout(proc() = scrollAgentCom(), 0)
  if matchedToolName.len > 0 and rawInputJson.len > 0:
    discard handleAcpToolCallSync(matchedToolName, rawInputJson, toolCallId)

proc onAcpClearDiffs*(sender: js, response: JsObject) {.async.} =
  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let targetId =
    if jsHasKey(response, cstring"id"):
      response[cstring"id"].to(cstring)
    else:
      cstring""
  let self = componentBySessionId(sessionId)
  if self.isNil:
    return
  self.ensureSessionMessageList(sessionId)
  let msgs = self.sessionMessageIds[sessionId]
  if msgs.len > 0:
    var cleared = false
    if targetId.len > 0:
      for msg in msgs:
        if msg.id == targetId:
          msg.sessionDiffs = @[]
          cleared = true
          break
    if not cleared:
      msgs[^1].sessionDiffs = @[]
  self.requestAgentActivityPanelRefresh()

proc onAcpRenderDiff*(sender: js, response: JsObject) {.async.} =
  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let targetId =
    if jsHasKey(response, cstring"id"):
      response[cstring"id"].to(cstring)
    else:
      cstring""
  let self = componentBySessionId(sessionId)
  if self.isNil:
    return
  let path =
    if jsHasKey(response, cstring"path"):
      response[cstring"path"].to(cstring)
    else:
      cstring""
  let original =
    if jsHasKey(response, cstring"original"):
      response[cstring"original"].to(cstring)
    else:
      cstring""
  let modified =
    if jsHasKey(response, cstring"modified"):
      response[cstring"modified"].to(cstring)
    else:
      cstring""
  if original.len == 0 and modified.len == 0:
    return
  self.ensureSessionMessageList(sessionId)
  if self.sessionMessageIds[sessionId].len == 0:
    var list = self.sessionMessageIds[sessionId]
    list.add(AgentMessage(id: cstring"diff-placeholder", sessionDiffs: @[], toolCalls: @[], segments: @[]))
    self.sessionMessageIds[sessionId] = list
  # Route to the specific message by id; fall back to the last message so the
  # placeholder-based path (no streaming chunks yet) still works correctly.
  var target: AgentMessage = nil
  if targetId.len > 0:
    for msg in self.sessionMessageIds[sessionId]:
      if msg.id == targetId:
        target = msg
        break
  if target.isNil:
    target = self.sessionMessageIds[sessionId][^1]
  target.addDiffPreview(path, original, modified)
  let vm = ensureAgentActivityVM(self)
  if not vm.isNil:
    vm.resetMessageDiffs($target.id)
  self.requestAgentActivityPanelRefresh()

proc onAcpSessionReady*(sender: js, response: JsObject) {.async.} =
  let clientSessionId =
    if jsHasKey(response, cstring"clientSessionId"):
      response[cstring"clientSessionId"].to(cstring)
    else:
      cstring""
  let acpSessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""

  let comp = componentBySessionId(clientSessionId)
  if comp.isNil:
    return
  if acpSessionId.len == 0:
    return
  if jsHasKey(response, cstring"response"):
    let resp = response[cstring"response"]
    if jsHasKey(resp, cstring"_ah"):
      let ahObj = resp[cstring"_ah"]
      if jsHasKey(ahObj, cstring"workspaceDir"):
        comp.workspaceDir = ahObj[cstring"workspaceDir"].to(cstring)
  # migrate any pending-session messages to the established acp session id
  if comp.sessionMessageIds.hasKey(clientSessionId):
    comp.sessionMessageIds[acpSessionId] = comp.sessionMessageIds[clientSessionId]
    comp.sessionMessageIds.del(clientSessionId)
  comp.sessionId = acpSessionId
  comp.acpInitSent = true
  # reset active message when binding a new session to avoid mixing prompts
  comp.activeAgentMessageId = cstring""
  comp.flushPendingPrompts()
  comp.syncLegacyAgentActivityIntoVM()
  comp.syncBranchesIntoVM()

proc onAcpSessionLoadError*(sender: js, response: JsObject) {.async.} =
  let clientSessionId =
    if jsHasKey(response, cstring"clientSessionId"):
      response[cstring"clientSessionId"].to(cstring)
    elif jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let comp = componentBySessionId(clientSessionId)
  if not comp.isNil:
    # Latch the failure so the next sync does not re-enter
    # ``ensureAgentActivityRuntime`` and immediately fire another
    # ``acp-session-init``.  Keep ``acpInitSent = true`` (the request
    # WAS sent — we just got an error back), and gate retries on the
    # explicit ``acpInitFailed`` flag instead.  syncLegacy below still
    # refreshes the VM (so the view can show a "session unavailable"
    # state if the panel exposes one) but no longer drives a retry.
    comp.acpInitFailed = true
    comp.promptInFlight = false
    comp.syncLegacyAgentActivityIntoVM()
  # session load failed; keep component idle
  discard

proc onAcpRequestPermission*(sender: js, response: JsObject) {.async.} =
  let sessionId =
    if jsHasKey(response, cstring"sessionId"):
      response[cstring"sessionId"].to(cstring)
    else:
      cstring""
  let self = componentBySessionId(sessionId)
  if self.isNil:
    return
  let description =
    if jsHasKey(response, cstring"description"):
      response[cstring"description"].to(cstring)
    else:
      cstring"The agent wants to perform an action"
  self.permissionDescription = description
  self.wantsPermission = true
  self.isLoading = true
  self.syncLegacyAgentActivityIntoVM()

proc onAcpFilesSelected*(sender: js, response: JsObject) =
  ## Receive file/folder paths from the native dialog opened by onAcpPickFiles.
  ## Routes to the active agent component and appends each path to its VM
  ## contextPaths signal so they appear as chips in the input area and get
  ## included in the next prompt.
  let activeId = data.ui.activeAgentSessionId
  let self =
    if activeId.len > 0:
      componentBySessionId(activeId)
    else:
      nil
  if self.isNil:
    return
  let vm = ensureAgentActivityVM(self)
  if vm.isNil:
    return
  if not jsHasKey(response, cstring"paths"):
    return
  let paths = cast[seq[cstring]](response[cstring"paths"])
  for p in paths:
    if p.len > 0:
      vm.addContextPath($p)
