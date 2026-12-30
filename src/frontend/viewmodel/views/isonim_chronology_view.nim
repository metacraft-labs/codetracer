## views/isonim_chronology_view.nim
##
## ONE shared IsoNim view component for CodeTracer's unified Chronology / Event
## Log and its specialized lean presets:
##
## - `cpEventLog`: full controls (`High-level | All` segmented toggle, category
##   filter chips, search, uniform mixed row chrome with optional `Process`
##   column + `Kind` badge + compact structured summary / sanitized `BlessedHtml`
##   body + right-aligned `Status / Duration` slot + expandable detail drawer).
##   Automatically morphs into typed sortable columns when narrowed to a single
##   schema that has a typed table (`http`, or a registered one).
## - `cpHttpRequests`: lean preset narrowed to `http`, projecting typed sortable
##   columns (`# | Method | URL | Status | Duration | Size`).
## - a registered `ChronologyTypedTable`'s preset: the columns, filters and
##   texts that table describes. This view knows no such domain itself.
##
## Static-row dimming invariant (`Event-Log-Pane.md`):
## - The row list effect NEVER reads `vm.store.debugger`.
## - Each row attaches a lightweight attribute effect that updates ONLY its
##   `past` / `active` / `future` class when `vm.store.debugger.val.rrTicks`
##   moves. Stepping never re-fetches and never tears down rows.

import std/[options, strutils]

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../store/types
import ../viewmodels/event_log_vm
import ./blessed_html
import ./tab_list_a11y

export signals, computation, components

const
  ChronologyContainerClass* = "component-container ct-chronology"

# ---------------------------------------------------------------------------
# Closure factories (safe inside loops on JS backend)
# ---------------------------------------------------------------------------

proc makeImportanceHandler(vm: EventLogVM; imp: ImportanceFilter): proc() =
  let captured = imp
  result = proc() = vm.setImportanceFilter(captured)

proc makeCategoryHandler(vm: EventLogVM; cat: ChronologyCategory): proc() =
  let captured = cat
  result = proc() = vm.toggleCategoryFilter(captured)

proc makeSortHandler(vm: EventLogVM; col: ChronologySortCol): proc() =
  let captured = col
  result = proc() = vm.sortTypedColumn(captured)

proc makeMethodFilterHandler(vm: EventLogVM; m: string): proc() =
  let captured = m
  result = proc() = vm.setHttpMethodFilter(captured)

proc makeStatusFilterHandler(vm: EventLogVM; s: string): proc() =
  let captured = s
  result = proc() = vm.setStatusBucketFilter(captured)

proc makeRowActivateHandler(vm: EventLogVM; row: EventLogRow; idx: int): proc() =
  let capturedRow = row
  let capturedIdx = idx
  result = proc() =
    vm.selectRow(some(capturedIdx))
    vm.activateChronologyRow(capturedRow)

proc makeRowExpandHandler(vm: EventLogVM; key: string): proc() =
  let capturedKey = key
  result = proc() =
    vm.toggleChronologyRowExpanded(capturedKey)

# ---------------------------------------------------------------------------
# Pure formatting helpers
# ---------------------------------------------------------------------------

func formatChronId*(row: EventLogRow; idx: int): string =
  let n =
    if row.spanId > 0'u64: int(row.spanId)
    elif row.eventId > 0'u64: int(row.eventId)
    else: idx + 1
  if n < 10: "0" & $n else: $n

func sortHeaderLabel(title: string; activeCol, col: ChronologySortCol; asc: bool): string =
  if activeCol == col:
    title & (if asc: " ▲" else: " ▼")
  else:
    title

proc chronologyRowClass*(vm: EventLogVM; row: EventLogRow; idx: int;
                         expanded: bool): string =
  let timing = chronologyTimingClass(row, vm.store.debugger.val.rrTicks)
  result = "ct-chron-row " & timing
  let sel = vm.selectedRow.val
  if sel.isSome and sel.get == idx:
    result.add " selected"
  if expanded:
    result.add " expanded"
  if row.isOpen:
    result.add " ct-chron-row--open"

proc searchPlaceholderFor*(preset: ChronologyPreset): string =
  let table = typedTableOf(preset)
  if not table.isNil: table.searchPlaceholder
  elif preset == cpHttpRequests: "Find by URL..."
  else: "Filter events..."

proc footerSummaryText*(vm: EventLogVM): string =
  let shown = vm.chronologyRows.val.len
  let preset = vm.presetSignal.val
  let table = typedTableOf(preset)
  if not table.isNil:
    $shown & " " & (if shown == 1: table.countNouns.one else: table.countNouns.many)
  elif preset == cpHttpRequests:
    $shown & (if shown == 1: " request" else: " requests")
  else:
    let modeTag =
      if vm.importanceFilter.val == ifHighLevel: "high-level "
      else: ""
    $shown & " " & modeTag & (if shown == 1: "event" else: "events")

proc emptyTextFor(vm: EventLogVM): string =
  let preset = vm.presetSignal.val
  let table = typedTableOf(preset)
  if not table.isNil: table.emptyText
  elif preset == cpHttpRequests: "No HTTP requests match the current filter."
  elif vm.importanceFilter.val == ifHighLevel:
    "No high-level events recorded yet. Switch to All to inspect low-level I/O."
  else: "No events recorded."

# ---------------------------------------------------------------------------
# Expandable inline detail drawer
# ---------------------------------------------------------------------------

proc renderDetailDrawer[R, N](r: R; vm: EventLogVM; row: EventLogRow): N =
  mixin createElement, createTextNode, setAttribute, appendChild
  var fieldsHost, htmlHost: N
  let drawer = ui(r):
    tdiv(class = "ct-chron-detail-drawer"):
      tdiv(class = "ct-chron-detail-meta"):
        span(class = "ct-chron-detail-tick"):
          text "Tick " & $row.rrTicks
        if row.processName.len > 0:
          span(class = "ct-chron-detail-proc"):
            text row.processName
        if row.file.len > 0:
          span(class = "ct-chron-detail-loc"):
            text (if row.line > 0: row.file & ":" & $row.line else: row.file)
        button(class = "ct-button-sm-secondary ct-chron-jump-btn",
               onclick = proc() = vm.activateChronologyRow(row)):
          text "Jump to event"
      tdiv(ref = htmlHost, class = "ct-chron-detail-html-slot"):
        discard
      tdiv(ref = fieldsHost, class = "ct-chron-detail-fields"):
        discard

  if row.customHtml.len > 0:
    let rendered = renderBlessedHtml[R, N](r, row.customHtml, "ct-blessed-html ct-blessed-html--detail")
    r.appendChild(htmlHost, rendered)

  if row.fields.len > 0:
    for (k, v) in row.fields:
      let kvKey = k
      let kvVal = v
      let kvRow = ui(r):
        tdiv(class = "ct-chron-detail-kv"):
          span(class = "ct-chron-detail-key"):
            text kvKey
          span(class = "ct-chron-detail-val"):
            text kvVal
      r.appendChild(fieldsHost, kvRow)
  elif row.customHtml.len == 0 and row.value.len > 0:
    let rawBody = ui(r):
      tdiv(class = "ct-chron-detail-raw"):
        text chronologyBodySummary(row)
    r.appendChild(fieldsHost, rawBody)

  drawer

# ---------------------------------------------------------------------------
# Row renderers (Mixed Uniform Chrome, Typed HTTP, Typed Transactions)
# ---------------------------------------------------------------------------

proc attachRowDimmingEffect[R, N](r: R; rowEl: N; vm: EventLogVM;
                                  row: EventLogRow; idx: int; expanded: bool) =
  ## Reactive dimming-only effect: moving `store.debugger` updates ONLY the
  ## `class` attribute (`past` / `active` / `future`), never rebuilding the row.
  mixin setAttribute
  let capturedRow = row
  let capturedIdx = idx
  let capturedExpanded = expanded
  createRenderEffect proc() =
    r.setAttribute(rowEl, "class",
      chronologyRowClass(vm, capturedRow, capturedIdx, capturedExpanded))

proc renderMixedRow[R, N](r: R; vm: EventLogVM; row: EventLogRow;
                          idx: int; showProcess: bool; expanded: bool): N =
  mixin appendChild
  let key = chronologyRowKey(row, idx)
  let slot = chronologyRightSlot(row)
  var rowEl, bodyHost: N
  let expChar = if expanded: "▾" else: "▸"

  let wrapper = ui(r):
    tdiv(class = "ct-chron-row-group", `data-row-key` = key):
      tdiv(ref = rowEl,
           class = chronologyRowClass(vm, row, idx, expanded),
           `data-row-index` = $idx,
           `data-rr-ticks` = $row.rrTicks,
           `data-category` = $row.category,
           `data-importance` = $row.importance,
           `data-schema` = row.schemaId):
        button(class = "ct-chron-expand-btn",
               title = (if expanded: "Collapse details" else: "Expand details"),
               `aria-expanded` = (if expanded: "true" else: "false"),
               onclick = makeRowExpandHandler(vm, key)):
          text expChar
        tdiv(class = "ct-chron-row-main",
             role = "button", tabindex = "0",
             onclick = makeRowActivateHandler(vm, row, idx)):
          span(class = "ct-chron-col-id"):
            text formatChronId(row, idx)
          if showProcess:
            span(class = "ct-chron-col-proc"):
              if row.processName.len > 0:
                span(class = "ct-chron-proc-pill"):
                  text row.processName
          span(class = "ct-chron-col-kind"):
            span(class = kindBadgeClass(row)):
              text kindBadgeLabel(row)
          tdiv(ref = bodyHost, class = "ct-chron-col-body"):
            if row.customHtml.len == 0:
              span(class = "ct-chron-body-text"):
                text chronologyBodySummary(row)
          tdiv(class = "ct-chron-col-right"):
            if slot.statusText.len > 0:
              span(class = "ct-chron-status " & statusToneClass(slot.statusTone)):
                text slot.statusText
            if slot.metricText.len > 0:
              span(class = "ct-chron-metric"):
                text slot.metricText

  if row.customHtml.len > 0:
    let bh = renderBlessedHtml[R, N](r, row.customHtml, "ct-blessed-html ct-blessed-html--inline")
    r.appendChild(bodyHost, bh)

  attachRowDimmingEffect[R, N](r, rowEl, vm, row, idx, expanded)

  if expanded:
    let drawer = renderDetailDrawer[R, N](r, vm, row)
    r.appendChild(wrapper, drawer)
  wrapper

proc renderHttpTypedRow[R, N](r: R; vm: EventLogVM; row: EventLogRow;
                              idx: int; expanded: bool): N =
  mixin appendChild
  let key = chronologyRowKey(row, idx)
  let httpMethod = httpMethodOf(row)
  let url = httpUrlOf(row)
  let statusTxt = httpStatusTextOf(row)
  let statusCls = statusToneClass(httpStatusToneOf(row))
  let durTxt = if row.isOpen: "—" else: formatChronologyDuration(row.durationMs)
  let sizeTxt = formatChronologySize(row.responseSize)
  let expChar = if expanded: "▾" else: "▸"
  var rowEl: N

  let wrapper = ui(r):
    tdiv(class = "ct-chron-row-group", `data-row-key` = key):
      tdiv(ref = rowEl,
           class = chronologyRowClass(vm, row, idx, expanded),
           `data-row-index` = $idx,
           `data-rr-ticks` = $row.rrTicks,
           `data-schema` = "http"):
        button(class = "ct-chron-expand-btn",
               title = (if expanded: "Collapse details" else: "Expand details"),
               `aria-expanded` = (if expanded: "true" else: "false"),
               onclick = makeRowExpandHandler(vm, key)):
          text expChar
        tdiv(class = "ct-chron-row-main",
             role = "button", tabindex = "0",
             onclick = makeRowActivateHandler(vm, row, idx)):
          span(class = "ct-chron-col-id"):
            text formatChronId(row, idx)
          span(class = "ct-chron-col-method"):
            span(class = httpMethodToneClass(httpMethod)):
              text httpMethod
          span(class = "ct-chron-col-url", title = url):
            text url
          span(class = "ct-chron-col-status"):
            span(class = "ct-chron-status " & statusCls):
              text statusTxt
          span(class = "ct-chron-col-duration"):
            text (if durTxt.len > 0: durTxt else: "—")
          span(class = "ct-chron-col-size"):
            text sizeTxt

  attachRowDimmingEffect[R, N](r, rowEl, vm, row, idx, expanded)
  if expanded:
    r.appendChild(wrapper, renderDetailDrawer[R, N](r, vm, row))
  wrapper

proc renderTypedCell[R, N](r: R; column: ChronologyColumn;
                           cell: ChronologyCell): N =
  let cssClass = column.cssClass
  let content = cell.text
  if cell.tone.isSome:
    let toneCls = "ct-chron-status " & statusToneClass(cell.tone.get)
    ui(r):
      span(class = cssClass):
        span(class = toneCls):
          text content
  elif cell.hover.isSome:
    let hover = cell.hover.get
    ui(r):
      span(class = cssClass, title = hover):
        text content
  else:
    ui(r):
      span(class = cssClass):
        text content

proc renderRegisteredRow[R, N](r: R; vm: EventLogVM; table: ChronologyTypedTable;
                               row: EventLogRow; idx: int; expanded: bool): N =
  ## One row of a registered typed table: its id, then the cells it describes.
  mixin appendChild
  let key = chronologyRowKey(row, idx)
  let expChar = if expanded: "▾" else: "▸"
  let schema = table.schema
  var rowEl, main: N

  let wrapper = ui(r):
    tdiv(class = "ct-chron-row-group", `data-row-key` = key):
      tdiv(ref = rowEl,
           class = chronologyRowClass(vm, row, idx, expanded),
           `data-row-index` = $idx,
           `data-rr-ticks` = $row.rrTicks,
           `data-schema` = schema):
        button(class = "ct-chron-expand-btn",
               title = (if expanded: "Collapse details" else: "Expand details"),
               `aria-expanded` = (if expanded: "true" else: "false"),
               onclick = makeRowExpandHandler(vm, key)):
          text expChar
        tdiv(ref = main, class = "ct-chron-row-main",
             role = "button", tabindex = "0",
             onclick = makeRowActivateHandler(vm, row, idx)):
          span(class = "ct-chron-col-id"):
            text formatChronId(row, idx)
  # `columns` starts with the id column, which every typed table shares.
  for i, cell in table.cells(row):
    r.appendChild(main, renderTypedCell[R, N](r, table.columns[i + 1], cell))

  attachRowDimmingEffect[R, N](r, rowEl, vm, row, idx, expanded)
  if expanded:
    r.appendChild(wrapper, renderDetailDrawer[R, N](r, vm, row))
  wrapper

# ---------------------------------------------------------------------------
# Toolbar & Header builders
# ---------------------------------------------------------------------------

proc renderToolbarControls[R, N](r: R; vm: EventLogVM; host: N) =
  mixin clearChildren, appendChild
  r.clearChildren(host)
  let preset = vm.presetSignal.val
  let table = typedTableOf(preset)
  if preset == cpEventLog:
    let imp = vm.importanceFilter.val
    let seg = ui(r):
      tdiv(class = "ct-chron-importance", role = "tablist",
           `aria-label` = "Event importance"):
        button(class = "ct-tab ct-chron-imp-tab",
               role = "tab",
               `aria-selected` = ariaSelected(imp == ifHighLevel),
               `data-importance` = "high_level",
               `data-selected` = (if imp == ifHighLevel: "true" else: "false"),
               onclick = makeImportanceHandler(vm, ifHighLevel)):
          text "High-level"
        button(class = "ct-tab ct-chron-imp-tab",
               role = "tab",
               `aria-selected` = ariaSelected(imp == ifAll),
               `data-importance` = "all",
               `data-selected` = (if imp == ifAll: "true" else: "false"),
               onclick = makeImportanceHandler(vm, ifAll)):
          text "All"
    r.appendChild(host, seg)
  elif preset == cpHttpRequests:
    let activeMethod = vm.httpMethodFilter.val
    let activeStatus = vm.statusBucketFilter.val
    var bar: N
    let wrap = ui(r):
      tdiv(ref = bar, class = "ct-chron-lean-filters")
    for m in ["", "GET", "POST", "PUT", "DELETE"]:
      let lbl = if m.len == 0: "All" else: m
      let isAct = activeMethod == m
      let pill = ui(r):
        button(class = (if isAct: "ct-chron-chip ct-chron-chip--active" else: "ct-chron-chip"),
               `data-method` = m,
               `data-active` = (if isAct: "true" else: "false"),
               onclick = makeMethodFilterHandler(vm, m)):
          text lbl
      r.appendChild(bar, pill)
    for st in ["", "2xx", "4xx", "5xx"]:
      let lbl = if st.len == 0: "Any status" else: st
      let isAct = activeStatus == st
      let pill = ui(r):
        button(class = (if isAct: "ct-chron-chip ct-chron-chip--active" else: "ct-chron-chip"),
               `data-status` = st,
               `data-active` = (if isAct: "true" else: "false"),
               onclick = makeStatusFilterHandler(vm, st)):
          text lbl
      r.appendChild(bar, pill)
    r.appendChild(host, wrap)
  elif not table.isNil:
    let activeStatus = vm.statusBucketFilter.val
    var bar: N
    let wrap = ui(r):
      tdiv(ref = bar, class = "ct-chron-lean-filters")
    for option in table.statusOptions:
      # Copied: the handler and the attributes below capture them.
      let val = option[0]
      let lbl = option[1]
      let isAct = activeStatus == val
      let pill = ui(r):
        button(class = (if isAct: "ct-chron-chip ct-chron-chip--active" else: "ct-chron-chip"),
               `data-status` = val,
               `data-active` = (if isAct: "true" else: "false"),
               onclick = makeStatusFilterHandler(vm, val)):
          text lbl
      r.appendChild(bar, pill)
    r.appendChild(host, wrap)

proc renderCategoryChipsBar[R, N](r: R; vm: EventLogVM; host: N) =
  mixin clearChildren, appendChild
  r.clearChildren(host)
  if not presetShowsFullControls(vm.presetSignal.val):
    return
  let chips = vm.chronologyCategoryChips.val
  for chip in chips:
    let chipCat = chip.category
    let chipActive = chip.active
    let cls =
      if chipActive: "ct-chron-chip ct-chron-chip--active"
      else: "ct-chron-chip"
    let labelText = chip.label
    let countText = $chip.count
    let chipEl = ui(r):
      button(class = cls,
             `data-category` = $chipCat,
             `data-active` = (if chipActive: "true" else: "false"),
             onclick = makeCategoryHandler(vm, chipCat)):
        span(class = "ct-chron-chip-label"):
          text labelText
        span(class = "ct-chron-chip-count"):
          text countText
    r.appendChild(host, chipEl)

proc renderHeaderBar[R, N](r: R; vm: EventLogVM; host: N) =
  mixin clearChildren, appendChild
  r.clearChildren(host)
  let mode = vm.chronologyDisplayMode.val
  let activeCol = vm.typedSortCol.val
  let asc = vm.typedSortAsc.val
  let showProc = vm.hasMultipleProcesses.val

  let spacer = ui(r):
    span(class = "ct-chron-expand-spacer"): discard
  r.appendChild(host, spacer)

  let table = typedTableOf(mode)
  if mode == cdmMixed:
    let hId = ui(r): span(class = "ct-chron-col-id"): text "#"
    r.appendChild(host, hId)
    if showProc:
      let hProc = ui(r): span(class = "ct-chron-col-proc"): text "Process"
      r.appendChild(host, hProc)
    let hKind = ui(r): span(class = "ct-chron-col-kind"): text "Kind"
    r.appendChild(host, hKind)
    let hBody = ui(r): span(class = "ct-chron-col-body"): text "Event"
    r.appendChild(host, hBody)
    let hRight = ui(r): span(class = "ct-chron-col-right"): text "Status / Time"
    r.appendChild(host, hRight)
  else:
    let columns: seq[ChronologyColumn] =
      if table.isNil: @HttpTypedColumns else: table.columns
    for spec in columns:
      let col = spec.col
      let cssClass = spec.cssClass
      let lbl = sortHeaderLabel(spec.title, activeCol, col, asc)
      let cell = ui(r):
        span(class = cssClass & " ct-chron-sortable",
             role = "button", tabindex = "0",
             `data-sort-col` = $col,
             onclick = makeSortHandler(vm, col)):
          text lbl
      r.appendChild(host, cell)

# ---------------------------------------------------------------------------
# Main shared view entry point
# ---------------------------------------------------------------------------

when defined(js):
  proc chronInputValue(node: isonim_dom.Node): cstring {.importjs: "(#.value || '')".}
  proc chronSetInputValue(node: isonim_dom.Node; v: cstring) {.importjs: "#.value = #".}
  proc chronSetTimeout(cb: proc(); ms: int): int {.importjs: "setTimeout(#, #)".}
  proc chronClearTimeout(id: int) {.importjs: "clearTimeout(#)".}
  proc chronScrollTop(el: isonim_dom.Element): int {.importjs: "Math.max(0, Math.floor(#.scrollTop || 0))".}
  proc chronSetScrollTop(el: isonim_dom.Element; v: int) {.importjs: "#.scrollTop = #".}
  proc chronClientHeight(el: isonim_dom.Element): int {.importjs: "Math.max(0, Math.floor(#.clientHeight || 0))".}
  proc chronAttachScroll(el: isonim_dom.Element; cb: proc()) {.importjs: "#.addEventListener('scroll', #, { passive: true })".}

proc chronSearchClearDisplay(vm: EventLogVM): string =
  if vm.searchQuery.val.len > 0: "inline-flex" else: "none"

proc chronSearchCountDisplay(vm: EventLogVM): string =
  if vm.searchQuery.val.len > 0: "inline-flex" else: "none"

proc chronSearchCountText(vm: EventLogVM): string =
  let shown = vm.chronologyRows.val.len
  let total = max(vm.eventRows.val.len, vm.totalEventCount.val)
  if total > 0 and shown != total:
    $shown & " / " & $total
  else:
    $shown & (if shown == 1: " match" else: " matches")

proc chronSyncScrollDisplay(vm: EventLogVM): string =
  if not vm.syncScrollAvailable.isNil and vm.syncScrollAvailable.val: "inline-flex"
  else: "none"

proc chronSyncScrollActive(vm: EventLogVM): string =
  if not vm.syncScrollEnabled.isNil and vm.syncScrollEnabled.val: "true"
  else: "false"

proc renderChronologyPanel*[R, N](r: R; vm: EventLogVM): N =
  ## Shared Chronology / Event Log / HTTP Requests / Transactions panel view.
  ## Instantiated over ONE `EventLogVM` configured via `cpEventLog`,
  ## `cpHttpRequests`, or a registered typed table's.
  mixin clearChildren, appendChild, addEventListener, setAttribute
  var searchInputEl, toolbarControlsHost, chipsHost, headerHost, bodyHost: N

  let panel = ui(r):
    tdiv(class = ChronologyContainerClass & " ct-chronology--" & $vm.presetSignal.val,
         `data-preset` = $vm.presetSignal.val,
         `data-display-mode` = $vm.chronologyDisplayMode.val,
         tabindex = "-1"):
      tdiv(class = "ct-chron-toolbar"):
        tdiv(class = "ct-chronology-search-wrap"):
          input(ref = searchInputEl,
                class = "ct-input-panel ct-input-search-image ct-chron-search ct-chronology-search",
                `type` = "text",
                placeholder = searchPlaceholderFor(vm.presetSignal.val),
                `aria-label` = "Search event log",
                value = vm.searchQuery.val)
          span(class = "ct-chronology-search-count",
               display = chronSearchCountDisplay(vm)):
            text chronSearchCountText(vm)
          button(class = "ct-chronology-search-clear",
                 `type` = "button",
                 title = "Clear search",
                 `aria-label` = "Clear search",
                 display = chronSearchClearDisplay(vm),
                 onclick = proc() = vm.clearSearchQuery()):
            text "×"
        # D-137: the shared checkbox with its words, as its Event Log twin,
        # before the toolbar's buttons ("arrange check box first").
        button(class = "ct-check-button ct-chron-sync-scroll-btn",
               `type` = "button", role = "checkbox",
               title = "Synchronize timeline scrolling between Event Log and Sequence Diagram",
               `aria-checked` = chronSyncScrollActive(vm),
               `data-active` = chronSyncScrollActive(vm),
               display = chronSyncScrollDisplay(vm),
               onclick = proc() = vm.toggleSyncScroll()):
          span(class = "ct-checkmark", `aria-hidden` = "true",
               `data-state` = (if chronSyncScrollActive(vm) == "true": "checked" else: "unchecked")):
            discard
          span(class = "ct-check-button-label"):
            text "Sync Scroll"
        tdiv(ref = toolbarControlsHost, class = "ct-chron-toolbar-controls"):
          discard
      tdiv(ref = chipsHost, class = "ct-chron-chips"):
        discard
      tdiv(ref = headerHost, class = "ct-chron-header"):
        discard
      tdiv(ref = bodyHost, class = "ct-chron-body"):
        discard
      tdiv(class = "ct-chron-footer"):
        span(class = "ct-chron-footer-summary"):
          text footerSummaryText(vm)

  when N is MockNode:
    let captureSearch = searchInputEl
    r.addEventListener(searchInputEl, "input", proc() =
      vm.setSearchQuery(captureSearch.attributes.getOrDefault("value", "")))
  when defined(js):
    when N is isonim_dom.Element:
      let searchNode = isonim_dom.Node(searchInputEl)
      var debounceTimer = 0
      isonim_dom.addEventListener(searchNode, cstring"input", proc(ev: isonim_dom.Event) =
        if debounceTimer != 0:
          chronClearTimeout(debounceTimer)
          debounceTimer = 0
        let q = $searchNode.chronInputValue()
        if q.len == 0:
          vm.setSearchQuery("")
        else:
          debounceTimer = chronSetTimeout(proc() =
            debounceTimer = 0
            vm.setSearchQuery(q)
          , 120))
      createEffect proc() =
        let q = vm.searchQuery.val
        if $searchNode.chronInputValue() != q:
          chronSetInputValue(searchNode, cstring(q))

      let bodyEl = bodyHost
      var programmaticScroll = false
      var lastSyncSerial = 0
      createEffect proc() =
        if vm.syncScrollRequest.isNil:
          return
        let req = vm.syncScrollRequest.val
        if req.serial == 0 or req.serial == lastSyncSerial:
          return
        lastSyncSerial = req.serial
        let rowPx = max(1, int(vm.rowHeightPx.val))
        programmaticScroll = true
        chronSetScrollTop(bodyEl, max(0, req.targetRow * rowPx))
        programmaticScroll = false
      chronAttachScroll(bodyEl, proc() =
        if programmaticScroll:
          return
        let rowPx = max(1, int(vm.rowHeightPx.val))
        let topRow = chronScrollTop(bodyEl) div rowPx
        let visRows = max(1, chronClientHeight(bodyEl) div rowPx)
        vm.emitVisibleAnchorForRow(topRow + (visRows div 2)))

  createRenderEffect proc() =
    renderToolbarControls[R, N](r, vm, toolbarControlsHost)

  createRenderEffect proc() =
    renderCategoryChipsBar[R, N](r, vm, chipsHost)

  createRenderEffect proc() =
    renderHeaderBar[R, N](r, vm, headerHost)

  # Body rows: NEVER reads `store.debugger` — stepping only runs each row's
  # lightweight `attachRowDimmingEffect` without rebuilding or refetching rows!
  createRenderEffect proc() =
    let rows = vm.chronologyRows.val
    let mode = vm.chronologyDisplayMode.val
    let showProc = vm.hasMultipleProcesses.val
    let expandedKey = vm.expandedRowKey.val
    r.clearChildren(bodyHost)
    if rows.len == 0:
      let emptyEl = ui(r):
        tdiv(class = "ct-chron-empty"):
          text emptyTextFor(vm)
      r.appendChild(bodyHost, emptyEl)
      return

    let table = typedTableOf(mode)
    for i, row in rows:
      let key = chronologyRowKey(row, i)
      let isExp = expandedKey == key
      let rowNode: N =
        if not table.isNil:
          renderRegisteredRow[R, N](r, vm, table, row, i, isExp)
        elif mode == cdmHttpTable:
          renderHttpTypedRow[R, N](r, vm, row, i, isExp)
        else:
          renderMixedRow[R, N](r, vm, row, i, showProc, isExp)
      r.appendChild(bodyHost, rowNode)

  panel
