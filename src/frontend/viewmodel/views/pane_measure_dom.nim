## views/pane_measure_dom.nim — the DOM host reports what each pane shows.
##
## HSF-V2 (Viewport-Driven-Loading V3): a pane's view measures nothing for its
## ViewModel; whoever MOUNTS the pane in a browser does. One ResizeObserver and
## one scroll listener per mounted pane: the pane's body height over the rows'
## measured advance is its rows, the scroll offset over the advance is the
## first row shown, and the width over a depth level's indent is the levels
## that fit (`pane_viewport.pixelPaneViewport`, the conversion every front-end
## shares). The ViewModel's `setViewport` then asks the replay for that
## window.
##
## Two hosts mount DOM panes and both use this module, so a pane pages the
## same way wherever it is shown:
##
##   * the desktop and web IDE's `ui/panel_host` (GoldenLayout containers);
##   * the VS Code webviews' `entries/vscode_panel`, whose ViewModels are
##     mirrors: a mirror's `setViewport` is relayed to the extension host's
##     primary (`sync/action_relay` `viewport/set`), which asks the replay.
##     Without a measurement there the panes never asked for a window, so the
##     Call Trace kept its first rows and the Event Log stayed empty
##     (codetracer-vscode-extension#37, #40).
##
## It imports no desktop module (`types.Data`, `ui_js`, the renderer), so the
## VS Code panel bundle can use it.

when not defined(js):
  {.error: "views/pane_measure_dom measures panes in a browser DOM (JS).".}

import isonim/core/[signals, computation]
from isonim/web/dom_api import nil

import ../session_vm
import ../pane_viewport
import ../viewport
from ../viewmodels/calltrace_vm import setViewport, setRowHeightPx
from ../viewmodels/state_vm import setViewport
from ../viewmodels/request_panel_vm import setViewport
from ../viewmodels/event_log_vm import reportMeasure, listTotal
from ../viewmodels/terminal_output_vm import nil
from ../viewmodels/trace_log_vm import setViewport
from ./isonim_calltrace_view import CallDepthIndentPx
from ./isonim_event_log_view import projectEventLogScrollExtent

const
  RequestRowFallbackPx = 24.0
    ## The Request panel's row pitch until a row is rendered to measure.
  StateRowFallbackPx = 22.0
    ## The State pane's row pitch until a row is rendered to measure.
  TraceRowFallbackPx = 22.0
    ## The Trace Log's row pitch until a row is rendered to measure.
  TerminalLineFallbackPx = 18.0
    ## A terminal line's height until one is drawn to measure.
  EventRowFallbackPx = 24.0
    ## An Event Log row's pitch until a row is rendered to measure.

type
  MeasuredPane* = enum
    ## The panes whose host measures them.
    mpCalltrace, mpState, mpTraceLog, mpTerminalOutput, mpEventLog,
    mpRequestPanel

  StopMeasuring* = proc()
    ## Disconnects a pane's resize observer and scroll listener.

  PaneMeasure = object
    ## How a pane is measured: the element that scrolls, a row's selector
    ## (the rows' measured advance), the pixels one depth level indents, and
    ## where the result goes. `fallbackRowPx` is the row pitch to use before
    ## a row exists.
    scroller: cstring
    fallbackSizer: cstring
      ## Optional sibling element (e.g. `.request-panel-empty`) that occupies
      ## the list's viewport while the empty state collapses `scroller` via
      ## `display: none` (`empty_states.styl`), so initial measurement still
      ## reports the pane's visible height and triggers the first window fetch.
    row: cstring
    pxPerLevel: float
    countPartialRow: bool
      ## A row any of which shows counts (the State pane: it sizes how many
      ## values a stop and a "Load More" fetch).
    reportHidden: bool
      ## A hidden pane reports no rows, so the ViewModel falls back to its
      ## defaults, rather than keeping the last size it was told.
    fallbackRowPx: proc(): float
    report: proc(v: Viewport; rowPx: float)
    project: proc(scroller: dom_api.Element)
      ## Optional DOM geometry projection after the measured row pitch lands.
    changed: proc()
      ## Read inside an effect: the pane's rows changed, measure again.

proc qsIn(el: dom_api.Element; sel: cstring): dom_api.Element
  {.importjs: "(#.querySelector(#) || null)".}
proc paneClientHeight(el: dom_api.Element): float
  {.importjs: "(#.clientHeight || 0)".}
proc paneClientWidth(el: dom_api.Element): float
  {.importjs: "(#.clientWidth || 0)".}
proc paneScrollTop(el: dom_api.Element): float
  {.importjs: "(#.scrollTop || 0)".}
proc rowPitchIn(el: dom_api.Element; sel: cstring): float {.importjs:
  "((el, sel) => { var r = el.querySelectorAll(sel); if (r.length === 0) return 0; if (r.length === 1) return r[0].getBoundingClientRect().height; return (r[r.length - 1].getBoundingClientRect().top - r[0].getBoundingClientRect().top) / (r.length - 1); })(#, #)".}
  ## The rows' ADVANCE, top to top, averaged over the rendered rows: what
  ## positions them (a sub-pixel advance is recovered exactly), not a row box.
proc watchPane(el, extraEl: dom_api.Element; onChange: proc()): StopMeasuring {.importjs:
  """((el, extraEl, cb) => {
    var frame = 0;
    var ro = (typeof ResizeObserver !== 'undefined') ? new ResizeObserver(() => {
      if (frame) return;
      frame = requestAnimationFrame(() => { frame = 0; cb(); });
    }) : null;
    if (ro) {
      ro.observe(el);
      if (extraEl) ro.observe(extraEl);
    }
    el.addEventListener('scroll', cb, {passive: true});
    var resolution = null;
    function watchResolution() {
      if (resolution) resolution.removeEventListener('change', resolutionChanged);
      resolution = window.matchMedia ? window.matchMedia('(resolution: ' + (window.devicePixelRatio || 1) + 'dppx)') : null;
      if (resolution) resolution.addEventListener('change', resolutionChanged);
    }
    function resolutionChanged() { watchResolution(); cb(); }
    watchResolution();
    return () => {
      if (frame) { cancelAnimationFrame(frame); frame = 0; }
      if (ro) ro.disconnect();
      el.removeEventListener('scroll', cb);
      if (resolution) resolution.removeEventListener('change', resolutionChanged);
    };
  })(#, #, #)""".}
  ## Call `onChange` on every scroll of `el`, and once in the frame after any
  ## resize of it; the result stops both and drops a report still scheduled.
  ## A device-scale change also reprojects physical extents, even when the
  ## pane retains the same CSS dimensions. Its resolution listener is rearmed
  ## for the new display and disposed with the same host measurement.
  ##
  ## A resize is not reported from inside the observer's callback. The report
  ## reaches the ViewModel synchronously, and for the State pane it can change
  ## the value budget, start a locals load and show `.loading-indicator`,
  ## which makes `el` itself shorter. A callback that resizes what it observes
  ## leaves a notification the browser may not deliver in that frame, and it
  ## raises `ResizeObserver loop completed with undelivered notifications.` on
  ## `window` with a null `error`:
  ## https://drafts.csswg.org/resize-observer/#deliver-resize-loop-error
  ## `table_fit_dom` defers its table fits to a frame for the same reason.
proc paneSetTimeout(fn: proc(); ms: int) {.importjs: "setTimeout(#, #)".}

proc measureOf(pane: MeasuredPane; session: SessionViewModel): PaneMeasure =
  ## How `pane` is measured, reporting to `session`'s ViewModel; a pane whose
  ## ViewModel the session lacks reports nowhere (`report` nil).
  case pane
  of mpCalltrace:
    let vm = session.calltraceVM
    if vm.isNil: return PaneMeasure()
    PaneMeasure(
      scroller: cstring".local-calltrace-view",
      row: cstring".calltrace-call-line",
      pxPerLevel: CallDepthIndentPx,
      fallbackRowPx: proc(): float = vm.rowHeightPx.val,
      report: proc(v: Viewport; rowPx: float) =
        vm.setRowHeightPx(rowPx)
        vm.setViewport(v),
      changed: proc() = discard session.store.calltrace.lines.val)
  of mpState:
    let vm = session.stateVM
    if vm.isNil: return PaneMeasure()
    PaneMeasure(
      scroller: cstring".value-components-container",
      row: cstring".value-expanded",
      pxPerLevel: 0.0,
      countPartialRow: true,
      reportHidden: true,
      fallbackRowPx: proc(): float = StateRowFallbackPx,
      report: proc(v: Viewport; rowPx: float) = vm.setViewport(v),
      changed: proc() = discard session.store.locals.locals.val)
  of mpTraceLog:
    # The rows it shows (Viewport-Driven-Loading Q4): their locals are read
    # by window. A hidden pane reports none and reads nothing.
    let vm = session.traceLogVM
    if vm.isNil: return PaneMeasure()
    PaneMeasure(
      scroller: cstring".trace-log-table-body",
      row: cstring".trace-log-row",
      pxPerLevel: 0.0,
      countPartialRow: true,
      reportHidden: true,
      fallbackRowPx: proc(): float = TraceRowFallbackPx,
      report: proc(v: Viewport; rowPx: float) = vm.setViewport(v),
      changed: proc() = discard vm.entries.val)
  of mpTerminalOutput:
    # The line view asks for the lines it shows (Viewport-Driven-Loading
    # Q3): the `pre` holding the lines is the scroller. A hidden pane (no
    # height) reports none and asks nothing until it is shown.
    let vm = session.terminalOutputVM
    if vm.isNil: return PaneMeasure()
    PaneMeasure(
      scroller: cstring"pre",
      row: cstring".terminal-line",
      pxPerLevel: 0.0,
      countPartialRow: true,
      reportHidden: true,
      fallbackRowPx: proc(): float = TerminalLineFallbackPx,
      report: proc(v: Viewport; rowPx: float) =
        terminal_output_vm.setViewport(vm, v),
      changed: proc() = discard vm.lines.val)
  of mpEventLog:
    # The rows the list shows (Viewport-Driven-Loading V2): the engine is
    # asked for that window (`ct/event-load`), and the scroll area is as tall
    # as the whole list at the rows' measured pitch. A hidden pane reports
    # none and asks nothing until it is shown. `reportMeasure` applies the
    # first measured pitch at once, so the size the fallback pitch gave, which
    # is only what asked for the first rows, does not outlive it.
    let vm = session.eventLogVM
    if vm.isNil: return PaneMeasure()
    PaneMeasure(
      scroller: cstring".eventLog-scroll-body",
      row: cstring".eventLog-row",
      pxPerLevel: 0.0,
      countPartialRow: true,
      reportHidden: true,
      fallbackRowPx: proc(): float = EventRowFallbackPx,
      report: proc(v: Viewport; rowPx: float) = vm.reportMeasure(v, rowPx),
      project: proc(scroller: dom_api.Element) =
        vm.projectEventLogScrollExtent(scroller),
      changed: proc() =
        discard vm.eventRows.val
        discard vm.listTotal
        discard vm.rowHeightPx.val)
  of mpRequestPanel:
    # The rows the table body shows (Viewport-Driven-Loading V2): a partly
    # visible row counts; the window held is padded by the view. While the
    # empty-state message shows, `empty_states.styl` hides `.request-table-body`
    # (`display: none`), so `.request-panel-empty` stands in for the viewport
    # size until the first page of rows arrives.
    let vm = session.requestPanelVM
    if vm.isNil: return PaneMeasure()
    PaneMeasure(
      scroller: cstring".request-table-body",
      fallbackSizer: cstring".request-panel-empty",
      row: cstring".request-row",
      pxPerLevel: 0.0,
      countPartialRow: true,
      fallbackRowPx: proc(): float = RequestRowFallbackPx,
      report: proc(v: Viewport; rowPx: float) = vm.setViewport(v),
      changed: proc() =
        discard vm.filteredRequests.val
        if not vm.store.isNil:
          discard vm.store.requestSpans.recordedTotal.val)

proc startMeasuringPane*(host: dom_api.Element; pane: MeasuredPane;
                         session: SessionViewModel): StopMeasuring =
  ## Measure `pane`, rendered inside `host`, for `session`'s ViewModel:
  ## attach its one observer and one scroll listener, and report now (one
  ## tick later, so the view's elements are laid out) and whenever the pane
  ## is scrolled, or its rows change, or (one frame later, see `watchPane`) it
  ## is resized. Call it inside the reactive root the pane was rendered in: the
  ## row-change effect is disposed with it. The result disconnects the observer
  ## and the listener; nil when the pane has nothing to measure (no ViewModel,
  ## or its scroller is absent).
  let spec = measureOf(pane, session)
  if spec.report.isNil:
    return nil
  let scroller = qsIn(host, spec.scroller)
  if dom_api.isNodeNil(dom_api.Node(scroller)):
    return nil
  let fallbackEl =
    if not spec.fallbackSizer.isNil and spec.fallbackSizer.len > 0:
      qsIn(host, spec.fallbackSizer)
    else: nil
  let measure = proc() =
    var rowPx = rowPitchIn(scroller, spec.row)
    if rowPx <= 0.0:
      rowPx = spec.fallbackRowPx()
    var heightPx = scroller.paneClientHeight
    var widthPx = scroller.paneClientWidth
    if heightPx <= 0.0 and not dom_api.isNodeNil(dom_api.Node(fallbackEl)):
      heightPx = fallbackEl.paneClientHeight
      widthPx = fallbackEl.paneClientWidth
    let v = pixelPaneViewport(heightPx, widthPx, rowPx,
                              scroller.paneScrollTop, spec.pxPerLevel,
                              countPartialRow = spec.countPartialRow)
    if v.measured or spec.reportHidden:
      spec.report(v, rowPx)
    if not spec.project.isNil:
      spec.project(scroller)
  result = watchPane(scroller, fallbackEl, measure)
  createEffect proc() =
    spec.changed()
    paneSetTimeout(measure, 0)

proc watchRows(el: dom_api.Element; onChange: proc()): StopMeasuring {.importjs:
  """((el, cb) => {
    var frame = 0;
    // A cut cell's detail (`table_overflow_dom`, `.ct-table-detail`) is not
    // a row: it is drawn under one after every refresh, and measuring it
    // would re-render the pane, refresh the detail and measure it again.
    var isDetail = (n) => n.nodeType === 1 && n.classList &&
      (n.classList.contains('ct-table-detail') || !!n.closest('.ct-table-detail'));
    var rowsChanged = (records) => records.some((r) =>
      !(Array.from(r.addedNodes).every(isDetail) &&
        Array.from(r.removedNodes).every(isDetail) &&
        (r.addedNodes.length + r.removedNodes.length) > 0));
    var mo = new MutationObserver((records) => {
      if (frame || !rowsChanged(records)) return;
      frame = requestAnimationFrame(() => { frame = 0; cb(); });
    });
    mo.observe(el, {childList: true, subtree: true});
    return () => { if (frame) { cancelAnimationFrame(frame); frame = 0; } mo.disconnect(); };
  })(#, #)""".}
  ## Call `onChange` once in the frame after the rows under `el` change (a
  ## cut cell's detail drawn or taken away is not a change of rows).

proc whenPresent(host: dom_api.Element; selector: cstring;
                 found: proc(el: dom_api.Element)): StopMeasuring {.importjs:
  """((host, sel, found) => {
    var el = host.querySelector(sel);
    if (el) { found(el); return () => {}; }
    var mo = new MutationObserver(() => {
      var e = host.querySelector(sel);
      if (e) { mo.disconnect(); mo = null; found(e); }
    });
    mo.observe(host, {childList: true, subtree: true});
    return () => { if (mo) mo.disconnect(); };
  })(#, #, #)""".}
  ## `found` with the first element under `host` matching `selector`, now or
  ## as soon as one is added; the result stops waiting.

proc startMeasuringPaneFor*(host: dom_api.Element; pane: MeasuredPane;
                            session: SessionViewModel;
                            report: proc(v: Viewport; rowPx: float);
                            project: proc(scroller: dom_api.Element) = nil):
    StopMeasuring =
  ## `startMeasuringPane`'s measurement of `pane` rendered inside `host`, the
  ## same scroller, rows, pitch and viewport, reported to `report` instead of
  ## `session`'s ViewModel: for a pane another core draws (the WebAssembly
  ## panes, `web_core/web_core_panels.js`), whose ViewModel this page cannot
  ## read. That pane arrives in `host` after its core boots, so the scroller
  ## is waited for; its rows are watched in the document (a DOM mutation)
  ## rather than through the ViewModel's signals. `session` gives the pane's
  ## fallback row pitch only. `project` replaces the pane's own projection.
  let spec = measureOf(pane, session)
  if spec.report.isNil:
    return nil
  var stops: seq[StopMeasuring] = @[]
  let start = proc(scroller: dom_api.Element) =
    let measure = proc() =
      var rowPx = rowPitchIn(scroller, spec.row)
      if rowPx <= 0.0:
        rowPx = spec.fallbackRowPx()
      let v = pixelPaneViewport(scroller.paneClientHeight,
                                scroller.paneClientWidth, rowPx,
                                scroller.paneScrollTop, spec.pxPerLevel,
                                countPartialRow = spec.countPartialRow)
      if v.measured or spec.reportHidden:
        report(v, rowPx)
      if not project.isNil:
        project(scroller)
    stops.add watchPane(scroller, nil, measure)
    stops.add watchRows(scroller, measure)
    paneSetTimeout(measure, 0)
  stops.add whenPresent(host, spec.scroller, start)
  result = proc() =
    for stop in stops: stop()
