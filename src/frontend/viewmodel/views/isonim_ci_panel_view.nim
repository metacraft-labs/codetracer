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
import ./tab_list_a11y

export signals, computation, components

const CiPanelContainerClass* = "component-container ci-panel"

proc statusBadgeClass*(role: string): string =
  ## The status mark: a Design System icon painted by CSS (`ci_panel.styl`,
  ## `.ci-status--<role>`), not the model's typed glyph (D-38, D-57). The
  ## glyph stays in the model for the terminal front-end.
  "ci-status-badge ci-status--" & role

proc rowClass*(row: CiSidebarRow): string =
  var cls = "ci-row ci-row--" & $row.kind & " ci-indent-" & $row.indentLevel
  if row.selected:
    cls.add(" selected")
  if row.expanded:
    cls.add(" expanded")
  cls

proc statusWord(role: string): string =
  ## The status in words, for the icon's accessible name and tooltip.
  case role
  of "running": "Running"
  of "passed": "Passed"
  of "failed": "Failed"
  of "canceled": "Cancelled"
  of "queued": "Queued"
  else: ""

proc badgeWords(text: string): string =
  ## The model writes "● 2 traces" for the terminal; the badge draws no dot.
  result = text
  if result.startsWith("● "):
    result = result[("● ").len .. ^1]

proc statusIcon[R, N](r: R; role: string): N =
  mixin setAttribute
  result = ui(r):
    span(class = statusBadgeClass(role)):
      discard
  let word = statusWord(role)
  if word.len > 0:
    r.setAttribute(result, "role", "img")
    r.setAttribute(result, "aria-label", word)
    r.setAttribute(result, "title", word)
  else:
    r.setAttribute(result, "aria-hidden", "true")

proc kindIcon[R, N](r: R; cls: string): N =
  ## A row's kind mark (log, recording): a Design System icon, no status.
  mixin setAttribute
  result = ui(r):
    span(class = "ci-kind-icon " & cls):
      discard
  r.setAttribute(result, "aria-hidden", "true")

proc renderCiSidebarRow[R, N](r: R; vm: CiPanelVM; row: CiSidebarRow): N =
  mixin setAttribute, appendChild
  case row.kind
  of csrkRun:
    let runId = row.runId
    let traceIdOpt = row.traceId
    var markHost: N
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = vm.toggleRunExpanded(runId)):
        tdiv(ref = markHost, class = "ci-row-line1"):
          # D-57: a chevron, right when folded, down when open.
          span(class = (if row.expanded: "ci-row-chevron open" else: "ci-row-chevron")):
            discard
        tdiv(class = "ci-row-line2"):
          span(class = "ci-row-meta"):
            text row.secondaryMeta
          if row.badgeText.len > 0:
            span(class = "ci-trace-pill"):
              text badgeWords(row.badgeText)
          span(class = "ci-row-actions"):
            button(class = "ct-button-xs-secondary ci-action-btn ci-open-log-btn",
                   onclick = proc() = discard vm.openRunLog(runId)):
              text "Log"
            if row.hasTrace and traceIdOpt.isSome:
              let tid = traceIdOpt.get()
              button(class = "ct-button-xs-secondary ci-action-btn ci-open-trace-btn",
                     onclick = proc() = vm.triggerOpenTrace(runId, tid)):
                text "Trace"
            if row.canCancel:
              button(class = "ct-button-xs-secondary ci-action-btn ci-cancel-btn",
                     onclick = proc() = vm.triggerCancelRun(runId)):
                text "Cancel"
            elif row.canRetry:
              button(class = "ct-button-xs-secondary ci-action-btn ci-retry-btn",
                     onclick = proc() = vm.triggerRetryRun(runId)):
                text "Retry"
    r.appendChild(markHost, statusIcon[R, N](r, row.statusRole))
    let rest = ui(r):
      span(class = "ci-row-title"):
        text row.primaryLabel
    r.appendChild(markHost, rest)
    let dur = ui(r):
      span(class = "ci-row-duration"):
        text row.durationText
    r.appendChild(markHost, dur)
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "aria-expanded", if row.expanded: "true" else: "false")
    r.setAttribute(node, "data-ct-ci-run-id", row.runId)
    r.setAttribute(node, "data-ct-ci-status", $row.statusKind)
    return node

  of csrkOpenLogAction:
    let runId = row.runId
    var line: N
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = discard vm.openRunLog(runId)):
        tdiv(ref = line, class = "ci-row-line1"):
          discard
    r.appendChild(line, kindIcon[R, N](r, "ci-kind--log"))
    let title = ui(r):
      span(class = "ci-row-title"):
        text row.primaryLabel
    r.appendChild(line, title)
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "role", "button")
    r.setAttribute(node, "data-ct-ci-open-log", row.runId)
    return node

  of csrkProcess:
    let runId = row.runId
    let pid = row.pid.get(0)
    let traceIdOpt = row.traceId
    var line: N
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = discard vm.openProcessLog(runId, pid)):
        tdiv(ref = line, class = "ci-row-line1"):
          discard
        if row.hasTrace and traceIdOpt.isSome:
          let tid = traceIdOpt.get()
          tdiv(class = "ci-row-line2"):
            span(class = "ci-row-meta ci-mono"):
              text row.secondaryMeta
            span(class = "ci-row-actions"):
              button(class = "ct-button-xs-secondary ci-action-btn ci-open-trace-btn",
                     onclick = proc() = vm.triggerOpenTrace(runId, tid)):
                text "Trace"
    r.appendChild(line, statusIcon[R, N](r, row.statusRole))
    let title = ui(r):
      span(class = "ci-row-title ci-mono"):
        text row.primaryLabel
    r.appendChild(line, title)
    let dur = ui(r):
      span(class = "ci-row-duration"):
        text row.durationText
    r.appendChild(line, dur)
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "data-ct-ci-pid", $pid)
    return node

  of csrkTrace:
    let runId = row.runId
    let tid = row.traceId.get("")
    var line: N
    let node = ui(r):
      tdiv(class = rowClass(row),
           onclick = proc() = vm.triggerOpenTrace(runId, tid)):
        tdiv(ref = line, class = "ci-row-line1"):
          discard
        tdiv(class = "ci-row-line2"):
          span(class = "ci-row-meta"):
            text row.secondaryMeta
          span(class = "ci-row-actions"):
            button(class = "ct-button-xs-secondary ci-action-btn ci-open-trace-btn",
                   onclick = proc() = vm.triggerOpenTrace(runId, tid)):
              text "Open"
            button(class = "ct-button-xs-secondary ci-action-btn ci-download-trace-btn",
                   onclick = proc() = vm.triggerDownloadTrace(runId, tid)):
              text "Download"
    r.appendChild(line, kindIcon[R, N](r, "ci-kind--trace"))
    let title = ui(r):
      span(class = "ci-row-title ci-mono"):
        text row.primaryLabel
    r.appendChild(line, title)
    let dur = ui(r):
      span(class = "ci-row-duration"):
        text row.durationText
    r.appendChild(line, dur)
    r.setAttribute(node, "title", row.fullTooltip)
    r.setAttribute(node, "data-ct-ci-trace-id", tid)
    return node

proc renderFilterChip[R, N](r: R; vm: CiPanelVM; chipStatus, label: string; chosen: bool): N =
  ## Helper proc so each status chip captures its own `chipStatus` value across
  ## loop iterations (avoids shared-env closure capture in Nim JS/C).
  mixin setAttribute
  let chip = ui(r):
    # D-134: a tab (`aria-selected`), not a pressed toggle (`aria-pressed`):
    # one of the run-status choices, in the filters' tab list.
    button(class = (if chosen: "ci-filter-chip active" else: "ci-filter-chip"),
           role = "tab", `aria-selected` = ariaSelected(chosen),
           onclick = proc() = vm.setStatusFilter(chipStatus)):
      text label
  r.setAttribute(chip, "data-ct-ci-filter-status", label)
  chip

const
  CiNoRunsText* = "No CI runs yet."
    ## The empty list when CI has no run at all.
  CiNoRunsMatchText* = "No CI runs match the current filter."
    ## The empty list when runs exist but the filters hide every one.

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
          text "Live"
        # Design-system icon (extended-icon-set: arrows-synchronize), not a
        # typed ⟳ (D-38).  The label gives it a name and a tooltip.
        button(class = "ci-refresh-btn",
               `aria-label` = "Refresh", title = "Refresh",
               onclick = proc() = vm.triggerRefresh()):
          span(class = "ci-refresh-icon", `aria-hidden` = "true"):
            discard
      tdiv(ref = filtersHost, class = "ci-panel-filters", role = "tablist",
           `aria-label` = "Run status"):
        discard
      tdiv(ref = authCardNode, class = "ci-auth-card hidden"):
        discard
      tdiv(ref = emptyNode, class = "ci-empty-state hidden"):
        discard
      tdiv(ref = listHost, class = "ci-panel-list"):
        discard

  r.setAttribute(root, "data-ct-pane", "ci")
  r.setAttribute(root, "tabindex", "0")
  createEffect proc() =
    r.setAttribute(root, "data-width-px", $vm.panelWidthPx.val)

  # Header & live indicator effect
  #
  # ONE MESSAGE IN AN EMPTY PANEL (D-78, part89). The headline is not drawn
  # while the panel's own message says it: signed out or an auth error (the
  # sign-in card says it, with the command), and no run to list (the centred
  # empty message). The refresh button keeps its place in the row.
  createEffect proc() =
    let auth = vm.authState.val
    let saidBelow =
      auth in {casUnauthenticated, casError} or
      (auth == casAuthenticated and vm.displayRows.val.len == 0 and
       not vm.isLoading.val)
    let words = if saidBelow: "" else: vm.headline.val
    r.clearChildren(headlineNode)
    if words.len > 0:
      r.appendChild(headlineNode, r.createTextNode(words))
    r.setAttribute(headlineNode, "title", words)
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
            text "Sign in to CodeTracer CI"
          tdiv(class = "ci-auth-message"):
            text msg
          tdiv(class = "ci-auth-cmd ci-mono"):
            text "mcl auth login"
          tdiv(class = "ci-auth-hint"):
            text remedy
          button(class = "ct-button-md-secondary ci-auth-recheck-btn",
                 onclick = proc() =
                   let cb = vm.onCheckAuth.val
                   if cb != nil: cb()):
            text "Check again"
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
    # With no run at all the filter is not why the list is empty, so the
    # message does not blame it (it said "No CI runs match the current
    # filter." under a headline saying "No CI runs").
    r.clearChildren(emptyNode)
    r.appendChild(emptyNode, r.createTextNode(
      if vm.runs.val.len == 0: CiNoRunsText else: CiNoRunsMatchText))
    r.setAttribute(emptyNode, "class",
      if rows.len == 0 and not vm.isLoading.val: "ci-empty-state" else: "ci-empty-state hidden")
    for row in rows:
      r.appendChild(listHost, renderCiSidebarRow[R, N](r, vm, row))

  root
