## views/isonim_ci_panel_view.nim
##
## Front-end-agnostic IsoNim view for the CodeTracer CI sidebar panel
## (`Content.CI`, `CIP-AREQ2`, `CIP-AREQ3`, `CIP-AREQ4`).
##
## Parameterized over `[R, N]` so it renders identically on `MockRenderer`
## (headless tests) and `WebRenderer` (Desktop Electron & Web).
## Designed explicitly for narrow left-sidebar placement alongside
## `Files / VCS / Tests / CI` (verified at 240 px and 300 px with zero
## horizontal clipping or overflow).

import std/[options, strutils]

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/ci_panel_vm

export signals, computation, components

const CiPanelContainerClass* = "component-container ci-panel"

proc statusBadgeClass*(role: string): string =
  "ci-status-badge ci-status--" & role

proc rowClass*(row: CiSidebarRow): string =
  var cls = "ci-row ci-row--" & $row.kind & " ci-indent-" & $row.indentLevel
  if row.selected:
    cls.add(" selected")
  if row.expanded:
    cls.add(" expanded")
  cls

proc renderCiSidebarRow[R, N](r: R; vm: CiPanelVM; row: CiSidebarRow): N =
  mixin setAttribute
  case row.kind
  of csrkRun:
    let runId = row.runId
    let chev = if row.expanded: "▾" else: "▸"
    let traceIdOpt = row.traceId
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = vm.toggleRunExpanded(runId)):
        tdiv(class = "ci-row-line1"):
          span(class = "ci-row-chevron"):
            text chev
          span(class = statusBadgeClass(row.statusRole)):
            text row.statusGlyph
          span(class = "ci-row-title"):
            text row.primaryLabel
          span(class = "ci-row-duration"):
            text row.durationText
        tdiv(class = "ci-row-line2"):
          span(class = "ci-row-meta"):
            text row.secondaryMeta
          if row.badgeText.len > 0:
            span(class = "ci-trace-pill"):
              text row.badgeText
          span(class = "ci-row-actions"):
            button(class = "ci-action-btn ci-open-log-btn",
                   onclick = proc() = discard vm.openRunLog(runId)):
              text "Log"
            if row.hasTrace and traceIdOpt.isSome:
              let tid = traceIdOpt.get()
              button(class = "ci-action-btn ci-open-trace-btn",
                     onclick = proc() = vm.triggerOpenTrace(runId, tid)):
                text "Trace"
            if row.canCancel:
              button(class = "ci-action-btn ci-cancel-btn",
                     onclick = proc() = vm.triggerCancelRun(runId)):
                text "×"
            elif row.canRetry:
              button(class = "ci-action-btn ci-retry-btn",
                     onclick = proc() = vm.triggerRetryRun(runId)):
                text "⟳"
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "data-ct-ci-run-id", row.runId)
    r.setAttribute(node, "data-ct-ci-status", $row.statusKind)
    return node

  of csrkOpenLogAction:
    let runId = row.runId
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = discard vm.openRunLog(runId)):
        tdiv(class = "ci-row-line1"):
          span(class = "ci-status-badge ci-status--muted"):
            text row.statusGlyph
          span(class = "ci-row-title"):
            text row.primaryLabel
          span(class = "ci-row-duration ci-pill-ro"):
            text row.durationText
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "data-ct-ci-open-log", row.runId)
    return node

  of csrkProcess:
    let runId = row.runId
    let pid = row.pid.get(0)
    let traceIdOpt = row.traceId
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = discard vm.openProcessLog(runId, pid)):
        tdiv(class = "ci-row-line1"):
          span(class = statusBadgeClass(row.statusRole)):
            text row.statusGlyph
          span(class = "ci-row-title ci-mono"):
            text row.primaryLabel
          span(class = "ci-row-duration"):
            text row.durationText
        if row.hasTrace and traceIdOpt.isSome:
          let tid = traceIdOpt.get()
          tdiv(class = "ci-row-line2"):
            span(class = "ci-row-meta ci-mono"):
              text row.secondaryMeta
            button(class = "ci-action-btn ci-open-trace-btn",
                   onclick = proc() = vm.triggerOpenTrace(runId, tid)):
              text "Trace"
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "data-ct-ci-pid", $pid)
    return node

  of csrkTrace:
    let runId = row.runId
    let tid = row.traceId.get("")
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = vm.triggerOpenTrace(runId, tid)):
        tdiv(class = "ci-row-line1"):
          span(class = statusBadgeClass(row.statusRole)):
            text row.statusGlyph
          span(class = "ci-row-title ci-mono"):
            text row.primaryLabel
          span(class = "ci-row-duration"):
            text row.durationText
        tdiv(class = "ci-row-line2"):
          span(class = "ci-row-meta"):
            text row.secondaryMeta
          span(class = "ci-row-actions"):
            button(class = "ci-action-btn ci-open-trace-btn",
                   onclick = proc() = vm.triggerOpenTrace(runId, tid)):
              text "Open"
            button(class = "ci-action-btn ci-download-trace-btn",
                   onclick = proc() = vm.triggerDownloadTrace(runId, tid)):
              text "↓"
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "data-ct-ci-trace-id", tid)
    return node

proc renderFilterChip[R, N](r: R; vm: CiPanelVM; chipStatus, label: string; chosen: bool): N =
  ## Helper proc so each status chip captures its own `chipStatus` value across
  ## loop iterations (avoids shared-env closure capture in Nim JS/C).
  mixin setAttribute
  let chip = ui(r):
    button(class = (if chosen: "ci-filter-chip active" else: "ci-filter-chip"),
           onclick = proc() = vm.setStatusFilter(chipStatus)):
      text label
  r.setAttribute(chip, "data-ct-ci-filter-status", label)
  chip

proc renderCiPanel*[R, N](r: R; vm: CiPanelVM): N =
  ## Renders the narrow-column CodeTracer CI sidebar panel into `r`.
  mixin clearChildren, appendChild, setAttribute, createTextNode

  var headlineNode, liveBadgeNode, filtersHost, authCardNode, emptyNode, listHost: N

  let root = ui(r):
    tdiv(class = CiPanelContainerClass):
      tdiv(class = "ci-panel-header"):
        tdiv(ref = headlineNode, class = "ci-panel-headline"):
          text ""
        span(ref = liveBadgeNode, class = "ci-live-indicator hidden"):
          text "LIVE"
        # Design-system icon (extended-icon-set: arrows-synchronize), not a
        # typed ⟳ (D-38).  The label gives it a name and a tooltip.
        button(class = "ci-refresh-btn",
               `aria-label` = "Refresh", title = "Refresh",
               onclick = proc() = vm.triggerRefresh()):
          span(class = "ci-refresh-icon", `aria-hidden` = "true"):
            discard
      tdiv(ref = filtersHost, class = "ci-panel-filters"):
        discard
      tdiv(ref = authCardNode, class = "ci-auth-card hidden"):
        discard
      tdiv(ref = emptyNode, class = "ci-empty-state hidden"):
        text "No CI runs match the current filter."
      tdiv(ref = listHost, class = "ci-panel-list"):
        discard

  r.setAttribute(root, "data-ct-pane", "ci")
  r.setAttribute(root, "tabindex", "0")
  createEffect proc() =
    r.setAttribute(root, "data-width-px", $vm.panelWidthPx.val)

  # Header & live indicator effect
  createEffect proc() =
    r.clearChildren(headlineNode)
    r.appendChild(headlineNode, r.createTextNode(vm.headline.val))
    r.setAttribute(headlineNode, "title", vm.headline.val)
    r.setAttribute(liveBadgeNode, "class",
      if vm.isStreaming.val: "ci-live-indicator" else: "ci-live-indicator hidden")

  # Compact status filter chips (narrow-safe wrapping at 240px / 300px)
  createEffect proc() =
    r.clearChildren(filtersHost)
    if vm.authState.val != casAuthenticated:
      r.setAttribute(filtersHost, "class", "ci-panel-filters hidden")
      return
    r.setAttribute(filtersHost, "class", "ci-panel-filters")
    let activeStatus = vm.statusFilter.val
    for st in ["", "Running", "Failed", "Succeeded"]:
      let label = if st.len == 0: "All" else: st
      let chosen = cmpIgnoreCase(activeStatus, st) == 0
      r.appendChild(filtersHost, renderFilterChip[R, N](r, vm, st, label, chosen))

  # Unauthenticated / error prompt (`mcl auth login`)
  createEffect proc() =
    let state = vm.authState.val
    r.clearChildren(authCardNode)
    if state in {casUnauthenticated, casError}:
      r.setAttribute(authCardNode, "class", "ci-auth-card")
      let msg = if vm.authError.val.len > 0: vm.authError.val
                else: "Sign in to connect CodeTracer CI."
      let remedy = vm.authRemedy.val
      let card = ui(r):
        tdiv(class = "ci-auth-card-inner"):
          tdiv(class = "ci-auth-title"):
            text "CodeTracer CI Sign-In"
          tdiv(class = "ci-auth-message"):
            text msg
          tdiv(class = "ci-auth-cmd ci-mono"):
            text "mcl auth login"
          tdiv(class = "ci-auth-hint"):
            text remedy
          button(class = "ci-auth-recheck-btn",
                 onclick = proc() =
                   let cb = vm.onCheckAuth.val
                   if cb != nil: cb()):
            text "Recheck mcl session"
      r.appendChild(authCardNode, card)
    else:
      r.setAttribute(authCardNode, "class", "ci-auth-card hidden")

  # Rows & empty state
  createEffect proc() =
    r.clearChildren(listHost)
    let auth = vm.authState.val
    if auth != casAuthenticated:
      r.setAttribute(emptyNode, "class", "ci-empty-state hidden")
      return
    let rows = vm.displayRows.val
    r.setAttribute(emptyNode, "class",
      if rows.len == 0 and not vm.isLoading.val: "ci-empty-state" else: "ci-empty-state hidden")
    for row in rows:
      r.appendChild(listHost, renderCiSidebarRow[R, N](r, vm, row))

  root
