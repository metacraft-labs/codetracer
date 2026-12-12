## Unit + Mock-DOM tests for M4.1b (GAP-2, GAP-3, GAP-4):
##   1. `agent_trace_sync`: parsing & dispatching all 4 debugger tool calls
##      (`jump_to_value_origin`, `add_tracepoint`, `step_to_tracepoint_row` /
##      `step_to_event`, `re_record_trace`), 400ms visual beat, line pulse,
##      and graceful no-trace degradation.
##   2. `agent_activity_text`: tool pill splitting & status labels.
##   3. `agent_activity_vm` + `isonim_agent_activity_view`: `Accept Changes`
##      and `Discard` state transitions & reactive DOM rendering.

import std/[strutils, tables, unittest]

import isonim/core/owner
import isonim/testing/mock_dom

import ../../store/types
import ../../viewmodels/[agent_activity_vm, agent_activity_text]
import ../../views/isonim_agent_activity_view
import ../../../ui/agent_trace_sync

proc findNodesByClass(root: MockNode; cls: string): seq[MockNode] =
  if root.isNil:
    return @[]
  let classAttr = root.attributes.getOrDefault("class", "")
  for token in classAttr.splitWhitespace():
    if token == cls:
      result.add(root)
      break
  for child in root.children:
    result.add(findNodesByClass(child, cls))

proc collectText(node: MockNode): string =
  if node.isNil:
    return ""
  if node.kind == mnkText:
    return node.text
  for child in node.children:
    result.add(collectText(child))

suite "GAP-2: agent_trace_sync parsing and dispatching":
  test "parses all 4 debugger tool calls from rawInput JSON and scenario titles":
    let c1 = parseAgentDebuggerCommand(
      "🔍 jump_to_value_origin(\"can_settle_insolvent\")",
      """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":40,"delayMs":400}""",
      "ct-origin-1")
    check c1.kind == adaJumpToValueOrigin
    check c1.variable == "can_settle_insolvent"
    check c1.path == "src/settlement.nr"
    check c1.line == 40
    check c1.delayMs == 400

    let c1Fallback = parseAgentDebuggerCommand(
      "🔍 jump_to_value_origin(\"can_settle_insolvent\")")
    check c1Fallback.kind == adaJumpToValueOrigin
    check c1Fallback.variable == "can_settle_insolvent"
    check c1Fallback.delayMs == DefaultAgentSyncDelayMs

    let c2 = parseAgentDebuggerCommand(
      "add_tracepoint",
      """{"file":"src/settlement.nr","line":21,"expression":"i, note.amount, remaining_vault, remaining_vault as u64"}""",
      "ct-tp-1")
    check c2.kind == adaAddTracepoint
    check c2.path == "src/settlement.nr"
    check c2.line == 21
    check c2.expression == "i, note.amount, remaining_vault, remaining_vault as u64"
    check c2.delayMs == 400

    let c2TitleOnly = parseAgentDebuggerCommand(
      "📍 add_tracepoint(settlement.nr:21, \"i, note.amount\")")
    check c2TitleOnly.kind == adaAddTracepoint
    check c2TitleOnly.path == "settlement.nr"
    check c2TitleOnly.line == 21
    check c2TitleOnly.expression == "i, note.amount"

    let c3 = parseAgentDebuggerCommand(
      "⏪ step_to_tracepoint_row(2)",
      """{"row":2,"delayMs":400}""",
      "ct-step-1")
    check c3.kind == adaStepToTracepointRow
    check c3.row == 2
    check c3.step == -1

    let c3Event = parseAgentDebuggerCommand(
      "mcp__codetracer__step_to_event",
      """{"step":17,"delayMs":250}""")
    check c3Event.kind == adaStepToTracepointRow
    check c3Event.step == 17
    check c3Event.delayMs == 250

    let c4 = parseAgentDebuggerCommand(
      "▶️ re_record_trace()",
      """{"delayMs":400}""",
      "ct-rerecord-1")
    check c4.kind == adaReRecordTrace
    check c4.delayMs == 400

    let nonDbg = parseAgentDebuggerCommand("writeFile", """{"path":"src/settlement.nr"}""")
    check nonDbg.kind == adaNone

  test "formats concise tool call display names when rawInput provides arguments":
    check formatToolCallDisplayName("jump_to_value_origin", """{"varName":"total_fees"}""") ==
      "jump_to_value_origin(\"total_fees\")"
    check formatToolCallDisplayName(
      "add_tracepoint",
      """{"path":"src/settlement.nr","line":21,"expression":"remaining_vault"}""") ==
      "add_tracepoint(src/settlement.nr:21, \"remaining_vault\")"
    check formatToolCallDisplayName("step_to_tracepoint_row", """{"row":2}""") ==
      "step_to_tracepoint_row(2)"
    check formatToolCallDisplayName("re_record_trace", "") ==
      "re_record_trace()"
    check formatToolCallDisplayName("🔍 jump_to_value_origin(\"can_settle_insolvent\")", """{"variable":"x"}""") ==
      "🔍 jump_to_value_origin(\"can_settle_insolvent\")"

  test "dispatches all 4 tool calls with 400ms beat and triggers line pulse":
    var scheduledDelays: seq[int] = @[]
    var scheduledFns: seq[proc()] = @[]
    var executed: seq[string] = @[]
    var pulsed: seq[(string, int, int)] = @[]
    var traceActive = true

    let hooks = AgentTraceSyncHooks(
      hasActiveTrace: proc(): bool = traceActive,
      schedule: proc(delayMs: int; action: proc()) =
        scheduledDelays.add(delayMs)
        scheduledFns.add(action),
      onJumpToValueOrigin: proc(cmd: AgentDebuggerCommand): bool =
        executed.add("origin:" & cmd.variable)
        true,
      onAddTracepoint: proc(cmd: AgentDebuggerCommand): bool =
        executed.add("tp:" & cmd.path & ":" & $cmd.line & ":" & cmd.expression)
        true,
      onStepToTracepointRow: proc(cmd: AgentDebuggerCommand): bool =
        executed.add("step:" & $cmd.row)
        true,
      onReRecordTrace: proc(cmd: AgentDebuggerCommand): bool =
        executed.add("rerecord")
        true,
      onPulseLine: proc(path: string; line: int; durationMs: int) =
        pulsed.add((path, line, durationMs))
    )

    check dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("jump_to_value_origin",
        """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":40}"""), hooks)
    check dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("add_tracepoint",
        """{"path":"src/settlement.nr","line":21,"expression":"i, note.amount"}"""), hooks)
    check dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("step_to_tracepoint_row",
        """{"row":2,"path":"src/settlement.nr","line":21}"""), hooks)
    check dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("re_record_trace", "{}"), hooks)

    # All 4 scheduled with the default 400ms visual beat; none executed synchronously yet.
    check scheduledDelays == @[400, 400, 400, 400]
    check executed.len == 0

    for fn in scheduledFns:
      fn()

    check executed == @[
      "origin:can_settle_insolvent",
      "tp:src/settlement.nr:21:i, note.amount",
      "step:2",
      "rerecord"
    ]
    check pulsed == @[
      ("src/settlement.nr", 40, AgentFocusPulseDurationMs),
      ("src/settlement.nr", 21, AgentFocusPulseDurationMs),
      ("src/settlement.nr", 21, AgentFocusPulseDurationMs)
    ]

    # Degrades gracefully when no trace is active.
    traceActive = false
    let prevCount = scheduledFns.len
    check not dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("jump_to_value_origin", """{"variable":"x"}"""), hooks)
    check scheduledFns.len == prevCount

  test "normalizeTracepointExpression wraps bare expressions in log(...) and strips casts/fields":
    check normalizeTracepointExpression(
      "i, note.amount, remaining_vault, remaining_vault as u64") ==
      "log(i, note, remaining_vault)"
    check normalizeTracepointExpression("remaining_vault as u64") ==
      "log(remaining_vault)"
    check normalizeTracepointExpression("note.amount, note.sender") ==
      "log(note)"
    check normalizeTracepointExpression("log(i, remaining_vault)") ==
      "log(i, remaining_vault)"
    check normalizeTracepointExpression("if i == 2: log(remaining_vault)") ==
      "if i == 2: log(remaining_vault)"
    check normalizeTracepointExpression("   ") == ""

  test "shouldQueryOriginChain skips CtOriginChain when cmd.line > 0":
    let withLine = parseAgentDebuggerCommand(
      "🔍 jump_to_value_origin(\"can_settle_insolvent\")",
      """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":40}""")
    check withLine.line == 40
    check not shouldQueryOriginChain(withLine)

    let withoutLine = parseAgentDebuggerCommand(
      "🔍 jump_to_value_origin(\"can_settle_insolvent\")",
      """{"variable":"can_settle_insolvent"}""")
    check withoutLine.line == 0
    check shouldQueryOriginChain(withoutLine)

    let emptyVar = parseAgentDebuggerCommand("jump_to_value_origin", "{}")
    check not shouldQueryOriginChain(emptyVar)

suite "GAP-3 & GAP-4: Tool call pills and Accept Changes / Discard DOM":
  test "parseToolCallPill splits debugger tool name, args summary, and status":
    let p1 = parseToolCallPill("🔍 jump_to_value_origin(\"can_settle_insolvent\")")
    check p1.isDebuggerTool
    check p1.name == "🔍 jump_to_value_origin"
    check p1.argsSummary == "\"can_settle_insolvent\""

    let p2 = parseToolCallPill("▶️ re_record_trace()")
    check p2.isDebuggerTool
    check p2.name == "▶️ re_record_trace"
    check p2.argsSummary == ""

    check toolStatusLabel("in_progress") == "Running"
    check toolStatusLabel("completed") == "Completed"
    check toolStatusLabel("failed") == "Failed"

  test "Accept Changes and Discard transitions update VM and DOM reactively":
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = createAgentActivityVM(nil)
      let r = MockRenderer()

      var acceptedIds: seq[string] = @[]
      var discardedIds: seq[string] = @[]
      let callbacks = AgentActivityCallbacks(
        onAcceptChanges: proc(msgId: string) = acceptedIds.add(msgId),
        onDiscardChanges: proc(msgId: string) = discardedIds.add(msgId),
      )

      vm.setMessages(@[
        AgentActivityMessageEntry(
          id: "msg-1",
          role: aamrAgent,
          isLoading: false,
          content: "Constrained rebate and added 64-bit range checks.",
          segments: @[
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "tc-1",
              toolName: "🔍 jump_to_value_origin(\"can_settle_insolvent\")",
              toolStatus: "completed"),
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "tc-2",
              toolName: "📍 add_tracepoint(settlement.nr:21, \"i, note.amount, remaining_vault\")",
              toolStatus: "completed"),
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "tc-3",
              toolName: "⏪ step_to_tracepoint_row(2)",
              toolStatus: "completed"),
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "tc-4",
              toolName: "▶️ re_record_trace()",
              toolStatus: "in_progress"),
            AgentActivitySegment(
              isToolCall: false,
              content: "Constrained rebate and added 64-bit range checks."),
          ],
          diffs: @[
            AgentActivityDiffEntry(
              id: 0,
              path: "src/settlement.nr",
              original: "let is_solvent = (remaining_vault as u64) >= min_reserve;",
              modified: "remaining_vault.assert_max_bit_size::<64>();\nlet is_solvent = (remaining_vault as u64) >= min_reserve;",
            )
          ]
        ),
        AgentActivityMessageEntry(
          id: "msg-2",
          role: aamrAgent,
          isLoading: false,
          content: "Alternate patch.",
          diffs: @[
            AgentActivityDiffEntry(
              id: 0,
              path: "src/main.nr",
              original: "assert(can_settle_insolvent == false);",
              modified: "assert(!can_settle_insolvent);",
            )
          ]
        )
      ])

      let root = renderAgentActivityPanel[MockRenderer, MockNode](r, vm, 0, "", callbacks)

      # Verify GAP-4 tool call pills rendered with name, args chip, and status pill
      let pills = findNodesByClass(root, "agent-tc-pill-debugger")
      check pills.len == 4
      let argsChips = findNodesByClass(root, "agent-tc-args")
      check argsChips.len == 3 # re_record_trace() has empty args
      check collectText(argsChips[0]) == "\"can_settle_insolvent\""
      let statusLabels = findNodesByClass(root, "agent-tc-status-label")
      check statusLabels.len == 4
      check collectText(statusLabels[0]) == "Completed"
      check collectText(statusLabels[3]) == "Running"

      # Verify GAP-3 initial pending state renders Accept Changes & Discard buttons
      check vm.diffResolution("msg-1") == adrPending
      check vm.diffResolution("msg-2") == adrPending
      let acceptBtns = findNodesByClass(root, "agent-diff-accept-btn")
      let discardBtns = findNodesByClass(root, "agent-diff-discard-btn")
      check acceptBtns.len == 2
      check discardBtns.len == 2
      check collectText(acceptBtns[0]) == AgentAcceptChangesLabel
      check collectText(discardBtns[0]) == AgentDiscardChangesLabel

      # The buttons hold no handler of their own: each carries its operation
      # and its message, and the pointer router runs the host's procedure for
      # it (`ui/agent_activity`), which performs `acceptChanges` /
      # `discardChanges` on the pane's ViewModel and callbacks. A click on the
      # node alone does nothing.
      check acceptBtns[0].attributes.getOrDefault("data-ct-operation", "") ==
        AgentAcceptChangesOperation
      check acceptBtns[0].attributes.getOrDefault("data-message-id", "") == "msg-1"
      check discardBtns[1].attributes.getOrDefault("data-ct-operation", "") ==
        AgentDiscardChangesOperation
      check discardBtns[1].attributes.getOrDefault("data-message-id", "") == "msg-2"
      acceptBtns[0].fireEvent("click")
      check vm.diffResolution("msg-1") == adrPending
      check acceptedIds.len == 0

      # Accept Changes on msg-1, as the router's procedure performs it
      acceptChanges(vm, callbacks,
                    acceptBtns[0].attributes.getOrDefault("data-message-id", ""))
      check vm.diffResolution("msg-1") == adrAccepted
      check acceptedIds == @["msg-1"]
      check findNodesByClass(root, "agent-diff-section-accepted").len == 1
      let acceptedBadges = findNodesByClass(root, "agent-diff-decision-accepted")
      check acceptedBadges.len == 1
      check collectText(acceptedBadges[0]) == AgentDiffAcceptedLabel

      # Remaining pending diff (msg-2) still has its Discard button -> click Discard
      let remainingDiscard = findNodesByClass(root, "agent-diff-discard-btn")
      check remainingDiscard.len == 1
      discardChanges(vm, callbacks,
                     remainingDiscard[0].attributes.getOrDefault("data-message-id", ""))
      check vm.diffResolution("msg-2") == adrDiscarded
      check discardedIds == @["msg-2"]
      check findNodesByClass(root, "agent-diff-section-discarded").len == 1
      let discardedBadges = findNodesByClass(root, "agent-diff-decision-discarded")
      check discardedBadges.len == 1
      check collectText(discardedBadges[0]) == AgentDiffDiscardedLabel
      check findNodesByClass(root, "agent-diff-accept-btn").len == 0
      check findNodesByClass(root, "agent-diff-discard-btn").len == 0

      # Reset returns to pending
      vm.resetMessageDiffs("msg-1")
      check vm.diffResolution("msg-1") == adrPending
      check findNodesByClass(root, "agent-diff-accept-btn").len == 1

  test "debugger tool groups default expanded while regular tool groups stay collapsed":
    resetToolHistoryToggleState()
    defer: resetToolHistoryToggleState()
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = createAgentActivityVM(nil)
      let r = MockRenderer()
      vm.setMessages(@[
        AgentActivityMessageEntry(
          id: "msg-dbg",
          role: aamrAgent,
          isLoading: true,
          content: "",
          segments: @[
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "dbg-1",
              toolName: "📍 add_tracepoint(settlement.nr:21, \"i, remaining_vault\")",
              toolStatus: "completed"),
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "dbg-2",
              toolName: "⏪ step_to_tracepoint_row(2)",
              toolStatus: "completed"),
          ],
        ),
        AgentActivityMessageEntry(
          id: "msg-reg",
          role: aamrAgent,
          isLoading: true,
          content: "",
          segments: @[
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "reg-1",
              toolName: "read_file(src/settlement.nr)",
              toolStatus: "completed"),
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "reg-2",
              toolName: "grep(check_solvency)",
              toolStatus: "completed"),
          ],
        ),
      ])

      let root = renderAgentActivityPanel[MockRenderer, MockNode](r, vm, 0, "", AgentActivityCallbacks())
      let histories = findNodesByClass(root, "agent-tc-history")
      check histories.len == 2
      check "agent-tc-history-expanded" in histories[0].attributes.getOrDefault("class", "")
      check "agent-tc-history-expanded" notin histories[1].attributes.getOrDefault("class", "")

      # Clicking toggle on the debugger group records a user override to collapse it.
      let toggles = findNodesByClass(root, "agent-tc-toggle")
      check toggles.len == 2
      toggles[0].fireEvent("click")
      check not isToolHistoryExpanded("tool-history-msg-dbg-0", vm.messages.val[0].segments)
      toggles[1].fireEvent("click")
      check isToolHistoryExpanded("tool-history-msg-reg-0", vm.messages.val[1].segments)

  test "formatDiffDisplayPath and .agent-diff-file-path show workspace-relative paths":
    check formatDiffDisplayPath("/tmp/ct-scenario-1234/project/src/settlement.nr") ==
      "src/settlement.nr"
    check formatDiffDisplayPath("/tmp/ct-scenario-1234/project/Nargo.toml") ==
      "Nargo.toml"
    check formatDiffDisplayPath("/custom/ws/Nargo.toml", "/custom/ws") ==
      "Nargo.toml"
    check formatDiffDisplayPath("src/settlement.nr") == "src/settlement.nr"
    check formatDiffDisplayPath("/repo/a.nim") == "/repo/a.nim"

    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = createAgentActivityVM(nil)
      let r = MockRenderer()
      let absPath = "/tmp/ct-scenario-999/project/src/settlement.nr"
      vm.setMessages(@[
        AgentActivityMessageEntry(
          id: "msg-rel",
          role: aamrAgent,
          isLoading: false,
          content: "Fixed solvency check.",
          diffs: @[
            AgentActivityDiffEntry(
              id: 0,
              path: absPath,
              original: "let ok = true;",
              modified: "let ok = false;",
            )
          ]
        )
      ])
      let root = renderAgentActivityPanel[MockRenderer, MockNode](r, vm, 0, "", AgentActivityCallbacks())
      let pathNodes = findNodesByClass(root, "agent-diff-file-path")
      check pathNodes.len == 1
      check collectText(pathNodes[0]) == "src/settlement.nr"
      check pathNodes[0].attributes.getOrDefault("title", "") == absPath

  test "calm headless-first policy suppresses automatic UI jumps until show_evidence":
    let originCmd = parseAgentDebuggerCommand(
      "codetracer_jump_to_value_origin",
      """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":4}""")
    check originCmd.kind == adaJumpToValueOrigin
    check not originCmd.revealUi
    check not shouldRevealInEditor(originCmd, followUi = false)
    check not shouldAutoSyncAcpTool(originCmd, followUi = false)

    let tpCmd = parseAgentDebuggerCommand(
      "codetracer_add_tracepoint",
      """{"path":"src/settlement.nr","line":22,"expression":"log(i, remaining_vault)"}""")
    check tpCmd.kind == adaAddTracepoint
    check not shouldRevealInEditor(tpCmd, followUi = false)

    let explicitRevealCmd = parseAgentDebuggerCommand(
      "codetracer_jump_to_value_origin",
      """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":4,"reveal":true}""")
    check explicitRevealCmd.revealUi
    check shouldRevealInEditor(explicitRevealCmd, followUi = false)

    let evidenceCmd = parseAgentDebuggerCommand(
      "codetracer_show_evidence",
      """{"path":"src/settlement.nr","line":22,"row":6}""")
    check evidenceCmd.kind == adaShowEvidence
    check evidenceCmd.revealUi
    check shouldRevealInEditor(evidenceCmd, followUi = false)
    check shouldAutoSyncAcpTool(evidenceCmd, followUi = false)

  test "tool call rows render expandable Inputs/Output drawer and intentional Show in editor + Unified diff buttons":
    resetExpandedToolRows()
    defer: resetExpandedToolRows()
    createRoot proc(dispose: proc()) =
      defer: dispose()
      let vm = createAgentActivityVM(nil)
      let r = MockRenderer()
      var revealed: seq[(string, int, int, int)] = @[]
      var openedDiffs: seq[string] = @[]
      let callbacks = AgentActivityCallbacks(
        onShowToolEvidence: proc(path: string; line, row, step: int) =
          revealed.add((path, line, row, step)),
        onOpenFileDiff: proc(target: string) =
          openedDiffs.add(target),
      )
      vm.setToolCallDetail(AgentToolCallDetail(
        toolCallId: "tc-exp-1",
        rawInput: """{"path":"src/settlement.nr","line":22,"expression":"log(i, remaining_vault)"}""",
        rawOutput: """{"resultCount":8,"row6":{"remaining_vault":"p - 250"}}""",
        evidencePath: "src/settlement.nr",
        evidenceLine: 22,
        evidenceRow: 6,
        evidenceStep: -1,
      ))
      vm.setMessages(@[
        AgentActivityMessageEntry(
          id: "msg-exp",
          role: aamrAgent,
          isLoading: false,
          content: "Root cause verified.",
          segments: @[
            AgentActivitySegment(
              isToolCall: true,
              toolCallId: "tc-exp-1",
              toolName: "codetracer_add_tracepoint(src/settlement.nr:22, \"log(i, remaining_vault)\")",
              toolStatus: "completed"),
          ],
          diffs: @[
            AgentActivityDiffEntry(
              id: 0,
              path: "src/settlement.nr",
              original: "let ok = true;",
              modified: "let ok = false;",
            )
          ]
        )
      ])
      let root = renderAgentActivityPanel[MockRenderer, MockNode](r, vm, 0, "", callbacks)
      let inputs = findNodesByClass(root, "agent-tc-detail-input")
      let outputs = findNodesByClass(root, "agent-tc-detail-output")
      check inputs.len == 1
      check outputs.len == 1
      check "remaining_vault" in collectText(inputs[0])
      check "p - 250" in collectText(outputs[0])

      let showBtns = findNodesByClass(root, "agent-tc-show-evidence")
      check showBtns.len == 1
      showBtns[0].fireEvent("click")
      check revealed == @[("src/settlement.nr", 22, 6, -1)]

      let unifiedBtns = findNodesByClass(root, "agent-diff-unified-btn")
      check unifiedBtns.len == 1
      check collectText(unifiedBtns[0]) == AgentUnifiedDiffLabel
      unifiedBtns[0].fireEvent("click")
      check openedDiffs == @["unified:msg-exp"]
