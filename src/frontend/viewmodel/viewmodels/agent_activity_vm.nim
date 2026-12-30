## viewmodels/agent_activity_vm.nim
##
## AgentActivityVM — ViewModel for the ACP Agent Activity panel.
##
## The viewmodel itself now lives in nim-agents-isonim-viewmodels
## (`agent_panels/agent_activity_vm`, CTF-M1 D87 (a)). This module keeps the
## old import path and the old surface for CodeTracer's panels, hosts, stories
## and tests, and holds what is CodeTracer's own:
##
##   * `createAgentActivityVM`, which gives the viewmodel CodeTracer's
##     `ReplayDataStore` and CodeTracer's `ct test` recogniser
##     (`projectTestRuns`, over `test_run_summary_vm.parseTestRun`; D90:
##     `ct_test/contracts` is the `ct test` CLI's wire contract and stays
##     CodeTracer's);
##   * the projection of a live agent session (`AgentServiceSessionEntry`, a
##     store type) into the feed.
##
## The legacy ``AgentActivityComponent`` keeps owning ACP IPC/session
## state, but its Karax ``render`` path is bypassed.  The viewmodel carries
## the platform-neutral snapshot that the IsoNim view renders: ordered
## conversation messages, terminal shell placeholders, prompt flags,
## input value, loading state, and re-record button state.

import std/options

import isonim/core/signals

import ../store/[replay_data_store, types]
import evidence_call_vm, review_open, test_run_summary_vm, trace_open
import nim_agents_isonim_viewmodels/agent_panels/agent_activity_vm as
  moved_agent_activity_vm

export evidence_call_vm, review_open, test_run_summary_vm, trace_open
export moved_agent_activity_vm

# ---------------------------------------------------------------------------
# Diff resolution state (M4.1b / GAP-3: Accept Changes & Discard)
# ---------------------------------------------------------------------------

type
  AgentDiffResolution* = enum
    adrPending = "pending"
    adrAccepted = "accepted"
    adrDiscarded = "discarded"

  AgentDiffStatusEntry* = object
    messageId*: string
    status*: AgentDiffResolution

  VmDiffSignalSlot = object
    vm: AgentActivityVM
    sig: Signal[seq[AgentDiffStatusEntry]]

proc `==`*(a, b: AgentDiffStatusEntry): bool {.noSideEffect.} =
  a.messageId == b.messageId and a.status == b.status

var vmDiffSignals: seq[VmDiffSignalSlot] = @[]

proc diffStatusSignal(vm: AgentActivityVM): Signal[seq[AgentDiffStatusEntry]] =
  if vm.isNil:
    return nil
  for i in 0 ..< vmDiffSignals.len:
    if vmDiffSignals[i].vm == vm:
      return vmDiffSignals[i].sig
  let sig = createSignal[seq[AgentDiffStatusEntry]](@[])
  vmDiffSignals.add(VmDiffSignalSlot(vm: vm, sig: sig))
  sig

proc diffResolution*(vm: AgentActivityVM; messageId: string): AgentDiffResolution =
  ## Reactive read of the Accept / Discard resolution state for `messageId`'s
  ## `.agent-diff-section`. Defaults to `adrPending`.
  if vm.isNil or messageId.len == 0:
    return adrPending
  let sig = diffStatusSignal(vm)
  if sig.isNil:
    return adrPending
  for entry in sig.val:
    if entry.messageId == messageId:
      return entry.status
  adrPending

proc setDiffResolution*(vm: AgentActivityVM; messageId: string;
                        status: AgentDiffResolution) =
  if vm.isNil or messageId.len == 0:
    return
  let sig = diffStatusSignal(vm)
  if sig.isNil:
    return
  var entries = sig.val
  for i in 0 ..< entries.len:
    if entries[i].messageId == messageId:
      if status == adrPending:
        entries.delete(i)
      else:
        entries[i].status = status
      sig.val = entries
      return
  if status != adrPending:
    entries.add(AgentDiffStatusEntry(messageId: messageId, status: status))
    sig.val = entries

proc acceptMessageDiffs*(vm: AgentActivityVM; messageId: string) =
  ## Mark the diff section for `messageId` as accepted.
  vm.setDiffResolution(messageId, adrAccepted)

proc discardMessageDiffs*(vm: AgentActivityVM; messageId: string) =
  ## Mark the diff section for `messageId` as discarded.
  vm.setDiffResolution(messageId, adrDiscarded)

proc resetMessageDiffs*(vm: AgentActivityVM; messageId: string) =
  ## Reset the diff section for `messageId` back to pending.
  vm.setDiffResolution(messageId, adrPending)

# ---------------------------------------------------------------------------
# Per-tool-call expandable details (inputs, structured output, evidence target)
# ---------------------------------------------------------------------------

type
  AgentToolCallDetail* = object
    toolCallId*: string
    rawInput*: string
    rawOutput*: string
    evidencePath*: string
    evidenceLine*: int
    evidenceRow*: int
    evidenceStep*: int

  VmToolDetailSlot = object
    vm: AgentActivityVM
    sig: Signal[seq[AgentToolCallDetail]]

proc `==`*(a, b: AgentToolCallDetail): bool {.noSideEffect.} =
  a.toolCallId == b.toolCallId and
    a.rawInput == b.rawInput and
    a.rawOutput == b.rawOutput and
    a.evidencePath == b.evidencePath and
    a.evidenceLine == b.evidenceLine and
    a.evidenceRow == b.evidenceRow and
    a.evidenceStep == b.evidenceStep

var vmToolDetailSignals: seq[VmToolDetailSlot] = @[]

proc toolDetailSignal(vm: AgentActivityVM): Signal[seq[AgentToolCallDetail]] =
  if vm.isNil:
    return nil
  for i in 0 ..< vmToolDetailSignals.len:
    if vmToolDetailSignals[i].vm == vm:
      return vmToolDetailSignals[i].sig
  let sig = createSignal[seq[AgentToolCallDetail]](@[])
  vmToolDetailSignals.add(VmToolDetailSlot(vm: vm, sig: sig))
  sig

proc toolCallDetail*(vm: AgentActivityVM; toolCallId: string): AgentToolCallDetail =
  result = AgentToolCallDetail(toolCallId: toolCallId, evidenceRow: -1, evidenceStep: -1)
  if vm.isNil or toolCallId.len == 0:
    return
  let sig = toolDetailSignal(vm)
  if sig.isNil:
    return
  for entry in sig.val:
    if entry.toolCallId == toolCallId:
      return entry

proc setToolCallDetail*(vm: AgentActivityVM; detail: AgentToolCallDetail) =
  if vm.isNil or detail.toolCallId.len == 0:
    return
  let sig = toolDetailSignal(vm)
  if sig.isNil:
    return
  var entries = sig.val
  for i in 0 ..< entries.len:
    if entries[i].toolCallId == detail.toolCallId:
      var merged = entries[i]
      if detail.rawInput.len > 0: merged.rawInput = detail.rawInput
      if detail.rawOutput.len > 0: merged.rawOutput = detail.rawOutput
      if detail.evidencePath.len > 0: merged.evidencePath = detail.evidencePath
      if detail.evidenceLine > 0: merged.evidenceLine = detail.evidenceLine
      if detail.evidenceRow >= 0: merged.evidenceRow = detail.evidenceRow
      if detail.evidenceStep >= 0: merged.evidenceStep = detail.evidenceStep
      if merged != entries[i]:
        entries[i] = merged
        sig.val = entries
      return
  entries.add(detail)
  sig.val = entries

proc clearToolCallDetails*(vm: AgentActivityVM) =
  if vm.isNil:
    return
  let sig = toolDetailSignal(vm)
  if not sig.isNil and sig.val.len > 0:
    sig.val = @[]

proc projectTestRuns*(messages: openArray[AgentActivityMessageEntry]):
    seq[AgentTestRunEntry] =
  ## Find the `ct test` executions in a conversation.
  ##
  ## Pure, so the recognition rule is assertable without a VM at all.  A
  ## message becomes a run only when its content actually contains runner
  ## events (`parseTestRun` declines otherwise), which is what keeps a message
  ## that merely *mentions* `ct test` from turning into a summary card
  ## claiming a run happened — the fabricated-result failure mode this
  ## milestone family exists to prevent.
  result = @[]
  for message in messages:
    if message.content.len == 0:
      continue
    let summary = parseTestRun(message.content)
    if summary.isSome:
      result.add AgentTestRunEntry(
        anchorId: message.id, summary: summary.get)

# ---------------------------------------------------------------------------
# A live agent session (the store's `AgentServiceSessionEntry`) as the feed
# ---------------------------------------------------------------------------

proc eventToActivityMessage*(event: AgentServiceEventEntry):
    AgentActivityMessageEntry =
  ## One event of a live session as a feed row.
  ##
  ## Lives here, beside the panel's model, rather than in
  ## `agentic_session_vm`: the desktop's agentic coordinator and the native
  ## front-ends' agent host both project the same store entry, and two
  ## projections would be two answers to "what does this event read as".
  var content = event.text
  if content.len == 0:
    content = event.toolName
  if content.len == 0:
    content = event.filePath
  if content.len == 0:
    content = $event.kind
  AgentActivityMessageEntry(
    id: event.id,
    content: content,
    role: aamrAgent,
    canceled: event.kind == aseCancelled,
    isLoading: event.kind notin {aseCompleted, aseCancelled, aseError},
    # AA-3: the tool identity survives the projection instead of being
    # collapsed into `content` above.  `content` still falls back to the tool
    # name so nothing renders blank; these fields say *why* it reads that way.
    toolName: event.toolName,
    toolCallId: event.toolCallId,
    status: event.status)

proc activityMessagesOf*(session: AgentServiceSessionEntry):
    seq[AgentActivityMessageEntry] =
  for event in session.events:
    result.add event.eventToActivityMessage()

proc agentSessionRunning*(session: AgentServiceSessionEntry): bool =
  ## Whether the agent is still at work — what puts the panel's prompt into
  ## its "stop" state and what the session tab's indicator animates on
  ## (`headless_app/session_tabs.agentOf`, the same two lifecycles).
  session.lifecycle in {aslConnecting, aslRunning}

proc harborDrivesPane*(harbor: AgentServiceSessionEntry): bool =
  ## Whether an Agent Harbor worktree session (`harbor`, the launcher's active
  ## session; an entry with no session id when there is none) drives the Agent
  ## Activity pane. While it does it owns the pane's conversation, its busy
  ## state and its session key (`applyAgentSession`): the pane's own ACP flow
  ## wrote the same ViewModel fields in turn, for its own idle session, so a
  ## running worktree session never offered Stop and a stopped one never said
  ## it was cancelled.
  harbor.backend == asbHarbor and harbor.sessionId.len > 0

proc applyAgentSession*(vm: AgentActivityVM;
                        session: AgentServiceSessionEntry) =
  ## Put a live session into the panel.
  vm.setMessages(session.activityMessagesOf())
  vm.isLoading.val = session.agentSessionRunning()
  vm.sessionKey.val = session.tabId

proc createAgentActivityVM*(store: ReplayDataStore): AgentActivityVM =
  newAgentActivityVM(store, projectTestRuns)
