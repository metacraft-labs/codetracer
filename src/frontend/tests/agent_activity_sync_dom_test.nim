## JS-DOM test harness for M4.1b (GAP-2, GAP-3, GAP-4):
## Mounts the real `isonim_agent_activity_view.renderAgentActivityPanel` using
## `WebRenderer` beside a target code editor pane (`settlement.nr`), exercises
## `agent_trace_sync` (400ms beat + `.ct-agent-focus-pulse` line decoration +
## all 4 debugger commands), and verifies `Accept Changes` / `Discard` DOM
## transitions in a real browser (Playwright Chromium) with the compiled
## CodeTracer theme stylesheet.

import std/[jsffi, strutils]

import isonim/core/owner
import isonim/web/[dom_api, web_renderer]

import ../viewmodel/store/types
import ../viewmodel/viewmodels/[agent_activity_vm, agent_activity_text]
import ../viewmodel/views/isonim_agent_activity_view
import ../ui/agent_trace_sync

proc registerDemoGlobal(runFn: proc(delayMs: int): JsObject;
                        stateFn: proc(): JsObject;
                        resetFn: proc()) {.
  importjs: "window.__ctAgentSyncDemo = { runSyncScenario: #, getState: #, resetDiff: # }".}
proc jsSetTimeout(fn: proc(); ms: int) {.importjs: "setTimeout(#, #)".}
proc jsAddClass(el: Element; cls: cstring) {.importjs: "((e, c) => { if (e) e.classList.add(c); })(#, #)".}
proc jsRemoveClass(el: Element; cls: cstring) {.importjs: "((e, c) => { if (e) e.classList.remove(c); })(#, #)".}
proc jsQuery(sel: cstring): Element {.importjs: "document.querySelector(#)".}

var activeVm: AgentActivityVM = nil
var acceptedLog: seq[string] = @[]
var discardedLog: seq[string] = @[]
var syncLog: seq[string] = @[]
var pulsedLines: seq[int] = @[]

proc pulseEditorLineDom(path: string; line: int; durationMs: int) =
  pulsedLines.add(line)
  let lineEl = jsQuery(cstring("[data-editor-line='" & $line & "']"))
  if not lineEl.isNil:
    jsAddClass(lineEl, cstring(AgentFocusPulseClass))
    let capturedEl = lineEl
    # Keep pulse active long enough for visual verification when durationMs > 0
    if durationMs > 0 and durationMs < 60000:
      jsSetTimeout(proc() =
        jsRemoveClass(capturedEl, cstring(AgentFocusPulseClass))
      , durationMs)

proc buildDemoMessages(): seq[AgentActivityMessageEntry] =
  @[
    AgentActivityMessageEntry(
      id: "user-1",
      role: aamrUser,
      isLoading: false,
      content: "Investigate why `reject_insolvent_withdrawal` returns `true` when withdrawing 1,250 from a 1,000-unit vault, and fix the soundness bug.",
    ),
    AgentActivityMessageEntry(
      id: "agent-1",
      role: aamrAgent,
      isLoading: false,
      content: "Constrained the `unsafe` rebate hint, added 64-bit range checks before subtraction, and re-recorded the trace. Both assertions pass (`valid_batch_ok: true`, `can_settle_insolvent: false`).",
      segments: @[
        AgentActivitySegment(
          isToolCall: false,
          content: "Tracing `can_settle_insolvent == true` back to its originating expression in `check_solvency`."),
        AgentActivitySegment(
          isToolCall: true,
          toolCallId: "ct-origin-1",
          toolName: "🔍 jump_to_value_origin(\"can_settle_insolvent\")",
          toolStatus: "completed"),
        AgentActivitySegment(
          isToolCall: true,
          toolCallId: "ct-tp-1",
          toolName: "📍 add_tracepoint(settlement.nr:21, \"i, note.amount, remaining_vault, remaining_vault as u64\")",
          toolStatus: "completed"),
        AgentActivitySegment(
          isToolCall: true,
          toolCallId: "ct-step-1",
          toolName: "⏪ step_to_tracepoint_row(2)",
          toolStatus: "completed"),
        AgentActivitySegment(
          isToolCall: true,
          toolCallId: "ct-rerecord-1",
          toolName: "▶️ re_record_trace()",
          toolStatus: "in_progress"),
        AgentActivitySegment(
          isToolCall: false,
          content: "Constrained the `unsafe` rebate hint, added 64-bit range checks before subtraction, and re-recorded the trace. Both assertions pass (`valid_batch_ok: true`, `can_settle_insolvent: false`)."),
      ],
      diffs: @[
        AgentActivityDiffEntry(
          id: 0,
          path: "/tmp/ct-scenario-demo/project/src/settlement.nr",
          original: "let rebate = unsafe { preview_tier_rebate(total_fees) };\nlet is_solvent = (remaining_vault as u64) >= min_reserve;",
          modified: "let rebate = unsafe { preview_tier_rebate(total_fees) };\nassert(rebate <= total_fees);\nremaining_vault.assert_max_bit_size::<64>();\nlet is_solvent = (remaining_vault as u64) >= min_reserve;",
        )
      ]
    )
  ]

proc mountAgentSyncDemo() =
  let host = jsQuery(cstring"#agent-activity-host")
  if host.isNil:
    return
  createRoot proc(dispose: proc()) =
    activeVm = createAgentActivityVM(nil)
    activeVm.setMessages(buildDemoMessages())
    let r = WebRenderer()
    let callbacks = AgentActivityCallbacks(
      onAcceptChanges: proc(msgId: string) = acceptedLog.add(msgId),
      onDiscardChanges: proc(msgId: string) = discardedLog.add(msgId),
    )
    let panel = renderAgentActivityPanel[WebRenderer, Element](
      r, activeVm, 0, "", callbacks)
    r.appendChild(host, panel)

    # Expand the thought block for visual inspection; debugger tool-call
    # history (.agent-tc-history) MUST already default to expanded without any
    # manual class toggle (Polish A).
    let thoughtWrapper = jsQuery(cstring".agent-thought-wrapper")
    if not thoughtWrapper.isNil:
      jsRemoveClass(thoughtWrapper, cstring"agent-thought-collapsed")

  # Expose deterministic test hooks on window for Playwright assertions.
  let runSyncScenario = proc(delayMs: int): JsObject =
    syncLog = @[]
    pulsedLines = @[]
    let hooks = AgentTraceSyncHooks(
      hasActiveTrace: proc(): bool = true,
      schedule: proc(d: int; action: proc()) = jsSetTimeout(action, d),
      onJumpToValueOrigin: proc(cmd: AgentDebuggerCommand): bool =
        syncLog.add("jump_to_value_origin:" & cmd.variable & "@" & cmd.path & ":" & $cmd.line)
        true,
      onAddTracepoint: proc(cmd: AgentDebuggerCommand): bool =
        syncLog.add("add_tracepoint:" & cmd.path & ":" & $cmd.line & ":" & cmd.expression)
        true,
      onStepToTracepointRow: proc(cmd: AgentDebuggerCommand): bool =
        syncLog.add("step_to_tracepoint_row:" & $cmd.row)
        true,
      onReRecordTrace: proc(cmd: AgentDebuggerCommand): bool =
        syncLog.add("re_record_trace")
        true,
      onPulseLine: proc(path: string; line: int; dur: int) =
        # Keep pulse on line 40 visible for screenshot verification
        pulseEditorLineDom(path, line, 60000)
    )
    let dStr = $delayMs
    discard dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("🔍 jump_to_value_origin(\"can_settle_insolvent\")",
        """{"variable":"can_settle_insolvent","path":"src/settlement.nr","line":40,"delayMs":""" & dStr & "}"), hooks)
    discard dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("📍 add_tracepoint(settlement.nr:21, \"i, note.amount, remaining_vault, remaining_vault as u64\")",
        """{"path":"src/settlement.nr","line":21,"expression":"i, note.amount, remaining_vault, remaining_vault as u64","delayMs":""" & dStr & "}"), hooks)
    discard dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("⏪ step_to_tracepoint_row(2)",
        """{"row":2,"delayMs":""" & dStr & "}"), hooks)
    discard dispatchAgentDebuggerCommand(
      parseAgentDebuggerCommand("▶️ re_record_trace()",
        """{"delayMs":""" & dStr & "}"), hooks)
    js{ started: true }

  let getState = proc(): JsObject =
    var syncJs = newSeq[cstring]()
    for s in syncLog: syncJs.add(cstring(s))
    var accJs = newSeq[cstring]()
    for s in acceptedLog: accJs.add(cstring(s))
    var discJs = newSeq[cstring]()
    for s in discardedLog: discJs.add(cstring(s))
    let tcHistEl = jsQuery(cstring".agent-tc-history")
    var historyExpanded = false
    if not tcHistEl.isNil:
      {.emit: "`historyExpanded` = `tcHistEl`.classList.contains('agent-tc-history-expanded');".}
    let diffPathEl = jsQuery(cstring".agent-diff-file-path")
    var diffDisplayPath = cstring""
    if not diffPathEl.isNil:
      {.emit: "`diffDisplayPath` = `diffPathEl`.textContent || '';".}
    js{
      syncLog: syncJs,
      pulsedLines: pulsedLines,
      acceptedLog: accJs,
      discardedLog: discJs,
      diffStatus: cstring($activeVm.diffResolution("agent-1")),
      historyExpanded: historyExpanded,
      diffDisplayPath: diffDisplayPath
    }

  let resetDiff = proc() =
    if not activeVm.isNil:
      activeVm.resetMessageDiffs("agent-1")

  registerDemoGlobal(runSyncScenario, getState, resetDiff)

mountAgentSyncDemo()
