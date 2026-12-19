## tui/host/ci_source.nim — CTFEAT-M4 (CIP-AREQ3).
##
## Projects the shared headless `CiPanelVM` into the plain `CiPaneModel` value
## painted by `app/views/ci_panel_pane.nim`, preserving the TUI app/host layer
## boundary (`test_tui_facade_boundary.nim`).

import std/options
import isonim/core/[signals, computation]

import ../../viewmodel/viewmodels/ci_panel_vm
import ../app/views/ci_panel_pane

proc toneOf(tone: string): CiPaneTone =
  case tone
  of "failed": cptFailed
  of "passed": cptPassed
  of "running": cptInfo
  of "muted", "canceled", "queued": cptMuted
  else: cptNormal

proc ciPaneModelOf*(vm: CiPanelVM; selected = -1; scrollTop = 0): CiPaneModel =
  ## Pure projection from headless `CiPanelVM` to TUI's `CiPaneModel`.
  if vm.isNil:
    return CiPaneModel(loaded: false)
  let auth = vm.authState.val
  let remedy = if vm.authRemedy.val.len > 0: vm.authRemedy.val else: MclLoginHintText
  result = CiPaneModel(
    loaded: true,
    authenticated: auth == casAuthenticated,
    authRemedy: remedy,
    headline: vm.headline.val,
    liveStreaming: vm.isStreaming.val,
    selected: selected,
    scrollTop: scrollTop,
  )
  let selRunId = vm.selectedRunId.val
  for i, r in vm.displayRows.val:
    if result.selected < 0 and (r.selected or (r.runId.len > 0 and r.runId == selRunId)):
      result.selected = i
    result.rows.add CiPaneRow(
      id: r.key,
      runId: r.runId,
      traceId: r.traceId.get(""),
      pid: r.pid.get(0),
      indent: r.indentLevel,
      glyph: r.statusGlyph,
      title: r.primaryLabel,
      meta: r.secondaryMeta,
      duration: r.durationText,
      tone: toneOf(r.statusRole),
      isTrace: r.kind == csrkTrace,
      isExpandable: r.kind == csrkRun,
      isExpanded: r.expanded,
    )
