## views/isonim_trace_log_view.nim
##
## IsoNim DOM-rendering view for the Trace Log panel.
##
## Renders a live, reactive DOM tree driven by ``TraceLogVM`` signals.
## Replaces the legacy Karax ``method render`` in
## ``frontend/ui/trace_log.nim`` (the IsoNim view is the single source
## of truth for the panel's DOM).
##
## ONE generic view (Shared-DOM-Front-Ends D3), ``renderTraceLogPanel[R, N]``,
## rendered under ``MockRenderer`` in the headless tests and ``WebRenderer`` on
## the desktop and the web page, where the panel host (``ui/panel_host``)
## mounts it and reports the rows it shows to ``TraceLogVM.setViewport``. The
## structure is the Event Log's table (D-129: the two logs are one kind of
## table, each with its own columns)::
##
##   div.component-container.traceLog
##     div.ct-flex.ct-panel-toolbar.traceLog-toolbar
##       div.ct-chronology-search-wrap   Find field, its count, its clear ×
##     div.trace-log-table
##       div.trace-log-table-header
##         div.trace-col-rr-ticks    span.trace-log-column-label "Tick"
##         div.trace-col-location    … "Location"
##         div.trace-col-function    … "Function"
##         div.trace-col-locals      … "Locals"
##       div.trace-log-table-body          the scroller
##         div.trace-log-row[.selected]    (one per row shown)
##           div.trace-col-rr-ticks
##             span.trace-log-tick         text "<rrTicks>"
##             span.trace-log-tick-track   the recording, as a 2px bar
##               span.event-rr-ticks-line  how far into it (inline width:%)
##           div.trace-col-location  text "<filename>:<line>"
##           div.trace-col-function  text "<functionName>"
##           div.trace-col-locals    text "<localsText>"
##       div.trace-log-empty[.hidden]      over the body, under the headings
##     div.data-tables-footer             Rows <start> to <end> of <shown>
##
## Reactive surface:
## - One ``createRenderEffect`` rebuilds the table body whenever
##   ``shownRows`` (the rows a search leaves) or ``selectedIndex`` changes.  Mirrors the
##   ``request_panel`` view's pattern (DSL builds the static shell,
##   imperative renderer ops inside the effect handle the row list).
## - The empty-state placeholder is toggled inside the same effect
##   based on ``vm.isEmpty``.

import isonim/core/[signals, computation]
when defined(ctWasmCore):
  # The command-frame renderer the WebAssembly core draws through
  # (`src/frontend/web_core`), imported before the generic procs below.
  import isonim/web/frame_renderer
  import ./frame_mock_events
when defined(js):
  # Enter and Space on a `role="button"` row are its click.
  import ./isonim_activation
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom
  from std/jsffi import JsObject
  from std/strutils import parseInt
  import ./field_keys

import ../store/types
import ../viewmodels/trace_log_vm

# The generic procs expand the DSL at their instantiation site.
export signals, computation, components

const TraceLogContainerClass* = "component-container traceLog"
  ## Verbatim string the legacy ``componentContainerClass(
  ## "traceLog")`` template produced.  Exposed for headless tests so
  ## they assert against the exact class string.

const EmptyStateText* = "No trace results"
  ## Placeholder copy rendered when no tracepoint stops have been
  ## captured yet.  Kept as a constant so the view, the headless tests,
  ## and any future fixture builder share a single source of truth.

const NoMatchText* = "Nothing matches the search."
  ## What the list says when there are results but the Find text hides
  ## them all (D-128: what happened, in plain words).

const FindPlaceholder* = "Find result"
  ## The Find field's placeholder, the Event Log's "Find event" for this log.

const TraceLogColumnTitles* = ["Tick", "Location", "Function", "Locals"]
  ## The headings, in column order. Upper case comes from the style, as the
  ## Event Log's do (D-129); the time column is "Tick" there and here.

# ---------------------------------------------------------------------------
# Reactive helpers used inside DSL expressions
# ---------------------------------------------------------------------------

proc rowClass*(selected: bool): string =
  ## Outer ``.trace-log-row`` modifier for the selected row.  Mirrors
  ## the ``"<row> selected"`` concatenation pattern used by other
  ## migrated panels (request_panel / step_list).
  if selected:
    "trace-log-row selected"
  else:
    "trace-log-row"

proc tickFillStyle*(vm: TraceLogVM; entry: TraceLogEntry): string =
  ## ``style`` of the tick bar's fill: how far into the recording the stop
  ## is, as the Event Log's bar shows it (`TraceLogVM.tickPercent`).
  "width: " & $vm.tickPercent(entry) & "%"

proc displayIf(cond: bool): string =
  if cond: "inline-flex" else: "none"

proc emptyClass(vm: TraceLogVM): string =
  ## The message shows when no row is shown: no results, or none left by
  ## the search.
  if vm.shownRows.val.len == 0: "trace-log-empty"
  else: "trace-log-empty hidden"

proc emptyText(vm: TraceLogVM): string =
  if vm.entries.val.len > 0 and vm.shownRows.val.len == 0: NoMatchText
  else: EmptyStateText

proc footerStart*(vm: TraceLogVM): int =
  ## The footer's first row on screen, 1-based; 0 when none is shown.
  let total = vm.shownRows.val.len
  if total <= 0: 0
  else: min(total, max(0, vm.viewport.val.firstRow) + 1)

proc footerEnd*(vm: TraceLogVM): int =
  ## The footer's last row on screen (all of them before the pane is
  ## measured).
  let total = vm.shownRows.val.len
  let v = vm.viewport.val
  if not v.measured: total
  else: min(total, max(0, v.firstRow) + max(0, v.rows))

proc onRowClick(vm: TraceLogVM; index: int): proc() =
  ## Closure factory that captures the row's index so each row's
  ## click handler refers to its own value.  Without the per-row
  ## capture every row's closure would observe the loop variable's
  ## final value (same closure-capture concern as the
  ## ``request_panel`` / ``step_list`` views).
  let captured = index
  result = proc() = vm.jumpToEntry(captured)

# ---------------------------------------------------------------------------
# The panel
# ---------------------------------------------------------------------------

proc renderTraceLogRow[R, N](r: R; vm: TraceLogVM; entry: TraceLogEntry;
                             index: int; selected: bool): N =
  ## One trace-log row. A click goes to the stop (``vm.jumpToEntry``,
  ## ``ct/event-jump``). The tick cell is the Event Log's: the number, and
  ## under it a 2px bar of the recording filled up to the stop.
  let fillStyle = tickFillStyle(vm, entry)
  ui(r):
    tdiv(role = "button", tabindex = "0", class = rowClass(selected),
         onclick = onRowClick(vm, index)):
      tdiv(class = "trace-col-rr-ticks"):
        span(class = "trace-log-tick"):
          text $entry.rrTicks
        span(class = "trace-log-tick-track"):
          span(class = "event-rr-ticks-line", style = fillStyle):
            discard
      tdiv(class = "trace-col-location"):
        text fileLineText(entry)
      tdiv(class = "trace-col-function"):
        text entry.functionName
      tdiv(class = "trace-col-locals"):
        text entry.localsText

when defined(js):
  proc inputValueOf(el: isonim_dom.Element): cstring
    {.importjs: "(#.value || '')".}
  proc setInputValue(el: isonim_dom.Element; v: cstring)
    {.importjs: "#.value = #".}
  proc isFocused(el: isonim_dom.Element): bool
    {.importjs: "(document.activeElement === #)".}
  proc traceLogSetTimeout(cb: proc(); ms: int): int
    {.importjs: "setTimeout(#, #)".}
  proc traceLogClearTimeout(id: int) {.importjs: "clearTimeout(#)".}
  proc onDomEvent(el: isonim_dom.Element; name: cstring;
                  cb: proc(ev: JsObject); capture: bool)
    {.importjs: "#.addEventListener(#, #, #)".}
  proc keyOf(ev: JsObject): cstring {.importjs: "(#.key || '')".}
  proc rowPitchOf(body: isonim_dom.Element): float {.importjs:
    "((b) => { var r = b.querySelector('.trace-log-row'); return r ? r.getBoundingClientRect().height : 26; })(#)".}
  proc setScrollTop(el: isonim_dom.Element; v: float)
    {.importjs: "#.scrollTop = #".}

  proc focusField(el: isonim_dom.Element) {.importjs: "#.focus()".}

  proc decorateTraceLogPanel(vm: TraceLogVM;
                             searchInput, clearButton, footerInput,
                             body: isonim_dom.Element) =
    ## The browser half, as the Event Log's (`decorateEventLogPanel`): the
    ## Find field searches as the user types, and the footer's row field
    ## follows the scroll and scrolls to a row typed into it. The clear ×
    ## empties the field itself and hands it the focus back, wherever the
    ## focus was (the field's text is otherwise rewritten only while it is
    ## not focused, so a × pressed without moving the focus left the text).
    onDomEvent(clearButton, cstring"click", proc(ev: JsObject) =
      searchInput.setInputValue(cstring"")
      searchInput.focusField(), false)
    var debounce = 0
    onDomEvent(searchInput, cstring"input", proc(ev: JsObject) =
      if debounce != 0:
        traceLogClearTimeout(debounce)
        debounce = 0
      let q = $inputValueOf(searchInput)
      if q.len == 0:
        vm.setSearchQuery("")
      else:
        debounce = traceLogSetTimeout(proc() =
          debounce = 0
          vm.setSearchQuery(q)
        , 120), false)
    createEffect proc() =
      let q = vm.searchQuery.val
      if not searchInput.isFocused and $inputValueOf(searchInput) != q:
        searchInput.setInputValue(cstring(q))
    createEffect proc() =
      let shown = $vm.footerStart
      if not footerInput.isFocused:
        footerInput.setInputValue(cstring(shown))
    onDomEvent(footerInput, cstring KeyDownEvent, proc(ev: JsObject) =
      if fieldKeyOf($ev.keyOf) == fkCommit:
        try:
          let row = max(1, parseInt($inputValueOf(footerInput)))
          body.setScrollTop(float(row - 1) * body.rowPitchOf())
        except ValueError:
          discard, false)

proc renderTraceLogPanel*[R, N](r: R; vm: TraceLogVM): N =
  ## The Trace Log panel: the Event Log's table (D-129) with this log's
  ## columns. The static shell (toolbar, headings, body, footer) is built
  ## once; one render effect rebuilds the body whenever the rows shown or
  ## the selection change.
  mixin setAttribute, clearChildren, appendChild
  var bodyContainer, emptyContainer, searchInput, clearButton, footerInput: N

  let panel = ui(r):
    tdiv(class = TraceLogContainerClass, tabIndex = "-1"):
      # The shared panel toolbar row (D-121), with the Event Log's Find
      # field. This log has no kinds to filter and four columns that all
      # carry the stop, so it has no Filter or Columns button.
      tdiv(class = "ct-flex ct-panel-toolbar traceLog-toolbar"):
        tdiv(class = "ct-chronology-search-wrap"):
          input(ref = searchInput,
                class = "ct-input-panel ct-input-search-image traceLog-search-field ct-chronology-search",
                `type` = "text",
                placeholder = FindPlaceholder,
                `aria-label` = "Search trace log",
                value = vm.searchQuery.val)
          span(class = "ct-chronology-search-count",
               display = displayIf(vm.searchQuery.val.len > 0)):
            text vm.matchCountLabel()
          button(ref = clearButton, class = "ct-chronology-search-clear",
                 `type` = "button",
                 title = "Clear search",
                 `aria-label` = "Clear search",
                 display = displayIf(vm.searchQuery.val.len > 0),
                 onclick = proc() = vm.clearSearchQuery()):
            text "×"
      tdiv(class = "trace-log-table"):
        tdiv(class = "trace-log-table-header"):
          tdiv(class = "trace-col-rr-ticks"):
            span(class = "trace-log-column-label"):
              text TraceLogColumnTitles[0]
          tdiv(class = "trace-col-location"):
            span(class = "trace-log-column-label"):
              text TraceLogColumnTitles[1]
          tdiv(class = "trace-col-function"):
            span(class = "trace-log-column-label"):
              text TraceLogColumnTitles[2]
          tdiv(class = "trace-col-locals"):
            span(class = "trace-log-column-label"):
              text TraceLogColumnTitles[3]
        tdiv(ref = bodyContainer, class = "trace-log-table-body"):
          discard
        tdiv(ref = emptyContainer, class = "trace-log-empty"):
          text emptyText(vm)
      tdiv(class = "data-tables-footer"):
        tdiv(class = "data-tables-footer-info"):
          span:
            text "Rows"
          input(ref = footerInput,
                class = "ct-input-small mx-2 data-tables-footer-input",
                `aria-label` = "First row shown",
                value = "0")
          span:
            text "to"
          tdiv(class = "data-tables-footer-end-row"):
            text $vm.footerEnd
          span:
            text "of"
          tdiv(class = "data-tables-footer-rows-count"):
            text $vm.shownRows.val.len

  createRenderEffect proc() =
    let entries = vm.entries.val
    let shown = vm.shownRows.val
    let selected = vm.selectedIndex.val
    r.clearChildren(bodyContainer)
    for i in shown:
      r.appendChild(bodyContainer,
                    renderTraceLogRow[R, N](r, vm, entries[i], i, i == selected))
    # The placeholder is toggled by class, so the held reference stays
    # stable across updates.
    r.setAttribute(emptyContainer, "class", emptyClass(vm))

  when N is MockNode:
    let captureSearch = searchInput
    r.addEventListener(searchInput, "input", proc() =
      vm.setSearchQuery(captureSearch.attributes.getOrDefault("value", "")))

  when defined(js):
    when N is isonim_dom.Element:
      decorateTraceLogPanel(vm, searchInput, clearButton, footerInput,
                            bodyContainer)

  panel
