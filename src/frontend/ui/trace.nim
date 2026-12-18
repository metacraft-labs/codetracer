import
  ui_imports, value, datatable, session_viewmodels,
  ../[ types, lang, utils, renderer, communication, dap, event_helpers ],
  ../lib/isonim_styles,
  ../../common/ct_event

# ---------------------------------------------------------------------------
# ViewModel layer — wired in parallel with the legacy event-bus code.
# The TimelineVM is fed replay-position updates by the legacy handlers. (It
# owned the IsoNim Timeline pane's DOM until the panel was removed,
# 2026-10-05.)
# ---------------------------------------------------------------------------
import std/json
from ../viewmodel/backend/backend_service import BackendService, BackendFuture
from ./editor_points import gutterMarkFor, breakpointsInFile, EditorMark, emNone, emBreakpoint,
  emBreakpointTracepoint,
  emBreakpointDisabled, emTracepoint
import ./presented_value
from ./plugin_hooks import pluginEditorMarks, PluginEditorMark
import ./editor_surface
import ./editor_chrome
import ./editor_gutter_bridge
import ../view_vocabulary/editor_replay_classes
from ../view_vocabulary/markdown_text import markdownText
import ../viewmodel/input/element_operations
from ../lib/monaco_appearance import editorGutterLineHtml
import ../viewmodel/store/replay_data_store
from ../viewmodel/store/types as store_types import TracepointSweepSpec,
  TracepointSweepHit
import ../viewmodel/sdk/tracepoints
from ../viewmodel/viewmodels/timeline_vm import
  TimelineVM, createTimelineVM
from ./mode_layouts import isEditingMode
from isonim/web/dom_api import nil

# Module-level TimelineVM instance. Created once and fed data whenever
# the legacy event-bus handlers fire.
var timelineVMInstance: TimelineVM
var timelineVMStore: ReplayDataStore

# ---------------------------------------------------------------------------
# ViewModel bridge procs — sync legacy event data into the parallel store.
# ---------------------------------------------------------------------------

var traceResultsListeners: seq[proc()]
  ## Called whenever the trace service's sessions or their results change —
  ## a new run, a run's results arriving, a tracepoint toggled or deleted.
  ## The Trace Log (``ui/trace_log``) keeps the session's ``TraceLogVM`` rows
  ## current; the Event Log (``ui/event_log``) asks for its window again,
  ## which the engine merges the trace-log rows into.

proc onTraceResultsChanged*(listener: proc()) =
  ## Call `listener` whenever the trace results change.
  traceResultsListeners.add listener

proc traceResultsChanged() =
  for listener in traceResultsListeners:
    listener()

proc initTimelineVMFromSession*(vm: TimelineVM) =
  ## Hand the pane the session's `TimelineVM` — the one
  ## `initializePanelViewModels` built on the session's store, so every
  ## reader of the session sees the same instance (Shared-DOM-Front-Ends D1).
  ##
  ## If a stub-backed instance already exists (created before the session
  ## was available), it is replaced so the panel uses the real backend.
  let store = vm.store
  if timelineVMInstance != nil:
    clog "TimelineVM: replacing existing instance with shared-store version"
    # No flag to reset — `timelinePanelIsLive` compares `mountedTimelineVM`
    # against `timelineVMInstance`, so the assignment below IS the
    # invalidation.
  timelineVMStore = store
  timelineVMInstance = vm
  clog "TimelineVM: parallel ViewModel instance created (shared store)"
  # No pane mounts it: the Timeline panel is removed (2026-10-05). The VM
  # stays as the shared extent arithmetic the scrubbers and seeks read.

proc initTimelineVM() =
  ## Lazily create the parallel TimelineVM backed by a stub
  ## BackendService.  Fallback when no shared store has been provided
  ## via `initTimelineVMFromSession`.
  if timelineVMInstance != nil:
    return

  let stubSend = proc(command: string, args: JsonNode): BackendFuture[JsonNode] =
    when defined(js):
      result = newPromise proc(resolve: proc(resp: JsonNode)) =
        resolve(%*{})
    else:
      var fut = newFuture[JsonNode]("stub-backend")
      fut.complete(%*{})
      result = fut

  let stubBackend = BackendService(
    sendProc: stubSend,
    onEventProc: proc(handler: proc(event: JsonNode)) = discard,
    disconnectProc: proc() = discard,
  )

  timelineVMStore = createReplayDataStore(stubBackend)
  timelineVMInstance = createTimelineVM(timelineVMStore)
  clog "TimelineVM: parallel ViewModel instance created (stub backend)"

proc ownPaneStore(self: TraceComponent): ReplayDataStore =
  ## The store of the tab that holds `self` (`session_viewmodels.ownPaneVM`).
  let vm = ownPaneVM(self, timelineVMInstance, timelineVM)
  if vm.isNil: nil else: vm.store

# ---------------------------------------------------------------------------
# The tracepoint's row of the Breakpoints & Tracepoints pane (codetracer#886)
#
# The pane draws its tab's `store.pointList.rows` (`PointListVM.points`). A
# tracepoint this editor holds is one of those rows from the moment its editor
# opens under a line, run or not (`sdk/tracepoints.declareTracepoint`). A run's
# answer annotates the rows (`applyTracepointResults`), disabling flips the
# row's enabled flag, and closing removes it. The store is the tab's own
# (`ownPaneStore`), the one its point-list pane and its debugger service's
# breakpoints share (`ui_js.configureSessionMiddleware`).
# ---------------------------------------------------------------------------

proc sweptHits(stops: seq[Stop]): seq[TracepointSweepHit] =
  ## A `ct/tracepoint-results` answer's stops, as the store holds a sweep's
  ## hits. The locals are not carried: the results grid reads them from the
  ## legacy session, and the point list needs only where and how often.
  for stop in stops:
    if stop.isNil:
      continue
    result.add TracepointSweepHit(
      tracepointId: stop.tracepointId,
      rrTicks: uint64(max(0, stop.rrTicks)),
      path: $stop.path,
      line: stop.line,
      errorMessage: $stop.errorMessage)

proc sweepSpecs(tracepoints: seq[Tracepoint]): seq[TracepointSweepSpec] =
  ## The tracepoints a run sent (`TraceSession.tracepoints`), as the store
  ## matches an answer's hits back to them: by the id the engine echoes.
  for tp in tracepoints:
    if tp.isNil:
      continue
    result.add TracepointSweepSpec(tracepointId: tp.tracepointId,
                                   path: $tp.name, line: tp.line,
                                   expression: $tp.expression)

proc declarePointRow(self: TraceComponent; expression: cstring) =
  ## Hold this tracepoint as a row of its tab's point list, with `expression`
  ## and its enabled state. The hits its last run reported let the store find
  ## a row that run moved (`sdk/tracepoints.heldTracepointLocation`).
  let store = self.ownPaneStore()
  if store.isNil or self.tracepoint.isNil:
    return
  store.declareTracepoint($self.name, self.line, $expression,
                          enabled = not self.isDisabled,
                          swept = sweptHits(self.tracepoint.results))

var lastPointListAnswer: TracepointResultsAggregate
  ## The last `ct/tracepoint-results` answer written into a point list. Every
  ## TraceComponent subscribes to the answer and receives the SAME object, but
  ## the answer is the whole sweep's: it is written once, with every
  ## tracepoint the run sent. A second write of it would not be a no-op when
  ## the sweep moved a row (the second pass would find no row at the line it
  ## sent and add one).

proc ownTraceSession(self: TraceComponent; sessionId: int): TraceSession =
  ## The run `sessionId` of the tab that holds `self`, or nil. A run is kept
  ## in the trace service of the tab it was started in (`runTracepoints`), and
  ## an answer can arrive after another tab was brought to the front, so the
  ## shown tab's `data.services` may hold a different run under the same id.
  let owner = data.sessionOfComponent(self)
  let services =
    if owner.isNil or owner.services.isNil: data.services else: owner.services
  if services.isNil or services.trace.isNil or sessionId < 0 or
     sessionId >= services.trace.traceSessions.len:
    return nil
  services.trace.traceSessions[sessionId]

proc applySweepToPointList(self: TraceComponent;
                           response: TracepointResultsAggregate) =
  ## Write one sweep's answer into the tab's point list, once per answer.
  ## The specs are the run's own: the tracepoints of the tab whose store is
  ## written, never another tab's.
  if response == lastPointListAnswer:
    return
  lastPointListAnswer = response
  let store = self.ownPaneStore()
  let session = self.ownTraceSession(response.sessionId)
  if store.isNil or session.isNil:
    return
  store.applyTracepointResults(sweepSpecs(session.tracepoints),
                               sweptHits(response.results))

proc syncTimelineDebuggerPosition(store: ReplayDataStore;
                                  rrTicks: int, path: cstring, line: int;
                                  sourceGeneration: int = 0;
                                  sourceDigest: cstring = cstring"") =
  ## Mirror the legacy debugger position into the ViewModel store so
  ## the TimelineVM's currentPosition memo sees the updated rrTicks.
  ##
  ## `store` is the store of the tab whose component received the move —
  ## that tab's, shown or not (`ownPaneStore`), never the shown tab's for
  ## another tab's move.
  if store.isNil:
    return
  let ticks = cast[uint64](rrTicks)
  store.updateDebuggerPosition(
    ticks, $path, line,
    sourceGeneration = sourceGeneration,
    sourceDigest = $sourceDigest)
  clog fmt"TimelineVM: synced debugger rrTicks={ticks}"

proc setTimeoutWithArg[T](cb: proc(x: T) {.cdecl.}, delay: int, arg: T) {.importjs: "setTimeout(#, #, #)".}

let
  MIN_EDITOR_WIDTH: float = 20 #%
  MAX_EDITOR_WIDTH: float = 70 #%
# LINE_NUMBERS_COLUMN_WIDTH: int = 81 #px
  RUN_TRACE_MESSAGE: cstring = "Press Ctrl+Enter to run the trace."
  NO_RESULTS_MESSAGE: cstring = "No results. Line was not reached (or errors while evaluating logs)."

const
  TRACE_EDITOR_EXTRA_HEIGHT_PX = 6
  TRACE_VIEWZONE_EXTRA_HEIGHT_PX = 8
  TRACE_COLLAPSED_RESULTS_EXTRA_PX = 15
  TRACE_MIN_RESULTS_HEIGHT_PX = 36
  TRACE_MENU_MIN_HEIGHT_PX = 36
  TRACE_FOOTER_MIN_HEIGHT_PX = 32
  TRACE_RESULTS_VISIBLE_ROWS = 10

proc traceInEditState(editorUI: EditorViewComponent): bool =
  not editorUI.isNil and not editorUI.data.isNil and not editorUI.data.ui.isNil and
    (isEditingMode(editorUI.data.ui.mode) or not editorUI.data.ui.readOnly)

proc hideTraceViewZoneForEditMode*(self: TraceComponent)
proc restoreTraceViewZoneAfterEditMode*(self: TraceComponent)

proc getCurrentMonacoTheme(editor: MonacoEditor): cstring {.importjs:
  "((e) => (e && e._themeService && e._themeService._theme && e._themeService._theme.themeName) || '')(#)".}
  ## The theme a Monaco editor wears; "" for the shared editor, which has no
  ## theme service (the page's configured theme is used then).
proc toggleTrace*(editorUI: EditorViewComponent, name: cstring, line: int)
proc closeTrace*(self: TraceComponent)
proc resizeTraceHandler*(self: TraceComponent)
proc refreshTraceTableLayout*(self: TraceComponent)
proc refreshTraceComponentLayout*(self: TraceComponent)
proc ensureMonacoEditor(self: TraceComponent)
proc getConfiguration*(editor: MonacoEditor): MonacoEditorConfig
proc traceBoundingClientRect(node: js): HTMLBoundingRect {.importjs:"#.getBoundingClientRect()".}

proc traceResultsDomMounted*(self: TraceComponent): bool =
  ## Is this tracepoint's results DOM — specifically the ``<table>`` element the
  ## live jQuery-DataTables instance was constructed against — still mounted in
  ## the document?
  ##
  ## ``renderTableResults`` binds the DataTable to ``#trace-table-{id}`` and
  ## then refuses to build another one while ``dataTable.context`` is non-nil,
  ## so that element's presence is the only reliable signal that the grid is
  ## still alive. Callers use it to decide between refreshing the results in
  ## place and rebuilding the whole view zone (see ``ui/trace_redraw_policy.nim``
  ## and issue #566).
  if self.viewZone.isNil:
    return false
  let table = document.getElementById(cstring(fmt"trace-table-{self.id}"))
  not table.isNil

proc releaseDataTable*(self: TraceComponent) =
  ## Tear the jQuery-DataTables instance down and forget everything that points
  ## into the DOM subtree it owns.
  ##
  ## This MUST run before anything replaces the tracepoint's view-zone DOM.
  ## Otherwise the instance survives with its table element detached, and since
  ## ``renderTableResults`` only builds a table when ``context`` is nil, the
  ## freshly created ``#trace-table-{id}`` is never populated and its
  ## ``.chart-table`` container is never un-hidden — the grid simply vanishes
  ## (#566).
  if self.dataTable.isNil:
    return

  if not self.dataTable.context.isNil:
    try:
      # `clear()` drops the rows before `destroy()` restores the original
      # markup; both can throw if the table node is already detached, which is
      # precisely the situation we are cleaning up after.
      self.dataTable.context.clear().destroy()
    except:
      cerror "trace: releaseDataTable: " & getCurrentExceptionMsg()

  self.dataTable.context = nil
  self.dataTable.footerDom = nil
  self.dataTable.rowsCount = 0
  # An `ajax` response for the table we just destroyed may still be in flight;
  # dropping the callback makes `onUpdatedTable` discard it instead of feeding
  # a dead instance.
  self.tableCallback = nil

proc removeMonacoViewZone(editor: MonacoEditor, zoneId: int) {.importjs: """
  #.changeViewZones(function(accessor) {
    accessor.removeZone(#);
  })
""".}

proc addMonacoViewZone(editor: MonacoEditor, zone: js): int {.importjs: """
  (function() {
    let zoneId = 0;
    #.changeViewZones(function(accessor) {
      zoneId = accessor.addZone(#);
    });
    return zoneId;
  })()
""".}

proc layoutMonacoViewZone(editor: MonacoEditor, zoneId: int) {.importjs: """
  #.changeViewZones(function(accessor) {
    accessor.layoutZone(#);
  })
""".}



proc usesExpandedTraceResults(self: TraceComponent): bool

proc calcTraceWidth(self: TraceComponent) =
  let editor = self.editorUI.monacoEditor
  let editorLayout = editor.config.layoutInfo
  let editorWidth = editorLayout.width
  let minimapWidth = editorLayout.minimapWidth
  # Always span the full editor width (x=0 to right edge before scrollbar) in
  # both pre-run and post-run states so pressing Ctrl+Enter never jumps the
  # tracepoint editor horizontally and the tracepoint gutter stays pixel-aligned
  # with the main editor gutter.
  self.traceWidth = max(200, editorWidth - minimapWidth - 10)

proc syncTraceFullWidthAttr(self: TraceComponent): bool {.discardable.} =
  ## Keep `data-ct-full-width="1"` on the tracepoint view zone and
  ## `.trace-full-width` on `.trace-main` in both pre-run and post-run states.
  result = false
  if not self.viewZone.isNil and not self.viewZone.domNode.isNil:
    let zoneNode = cast[Element](self.viewZone.domNode)
    let curAttr = zoneNode.getAttribute(cstring"data-ct-full-width")
    let isFull = not curAttr.isNil and curAttr == cstring"1"
    if not isFull:
      zoneNode.setAttribute(cstring"data-ct-full-width", cstring"1")
      result = true
  let traceRoot = document.getElementById(cstring(fmt"trace-{self.id}"))
  if not traceRoot.isNil:
    let mainEl = cast[Element](traceRoot.findNodeInElement(cstring".trace-main"))
    if not mainEl.isNil:
      mainEl.classList.add(cstring"trace-full-width")

proc traceMeasuredNodeHeight(node: Node): int =
  if node.isNil:
    return 0

  let rect = traceBoundingClientRect(node.toJs)
  result = cast[int](rect.height)

  if result == 0:
    result = node.toJs.clientHeight.to(int)

proc traceEditorLineHeight(self: TraceComponent): int =
  if not self.monacoEditor.isNil:
    result = cast[int](self.monacoEditor.getOption(LINE_HEIGHT))
  else:
    result = self.data.ui.fontSize + 5

proc traceEditorContentHeight(self: TraceComponent): int =
  self.lineCount * self.traceEditorLineHeight()

proc traceEditorHeight(self: TraceComponent): int =
  self.traceEditorContentHeight() + TRACE_EDITOR_EXTRA_HEIGHT_PX

proc collapsedTraceResultsHeight(self: TraceComponent): int =
  max(self.traceEditorLineHeight() + TRACE_COLLAPSED_RESULTS_EXTRA_PX, TRACE_MIN_RESULTS_HEIGHT_PX)

proc expandedTraceResultsHeight(self: TraceComponent): int =
  let rowH = max(self.traceEditorLineHeight(), 24)
  max(rowH * TRACE_RESULTS_VISIBLE_ROWS, self.collapsedTraceResultsHeight())

proc traceMenuHeight(self: TraceComponent): int =
  let traceMain = document.getElementById(cstring(fmt"trace-{self.id}"))
  if traceMain.isNil:
    return TRACE_MENU_MIN_HEIGHT_PX

  let traceMenu = cast[Node](traceMain.findNodeInElement(".trace-menu"))
  if traceMenu.isNil:
    return TRACE_MENU_MIN_HEIGHT_PX

  result = max(traceMeasuredNodeHeight(traceMenu), TRACE_MENU_MIN_HEIGHT_PX)

proc traceFooterHeight(self: TraceComponent): int =
  if self.chart.isNil or self.chart.viewKind != ViewTable:
    return 0

  if self.dataTable.isNil or self.dataTable.footerDom.isNil:
    return TRACE_FOOTER_MIN_HEIGHT_PX

  result = max(traceMeasuredNodeHeight(cast[Node](self.dataTable.footerDom)), TRACE_FOOTER_MIN_HEIGHT_PX)

proc traceResultsPanelHeight(self: TraceComponent): int =
  self.resultsHeight + self.traceMenuHeight() + self.traceFooterHeight()

proc usesExpandedTraceResults(self: TraceComponent): bool =
  let collapsedHeight = self.collapsedTraceResultsHeight()
  self.isRan or self.isLoading or
    not self.dataTable.context.isNil or
    self.tracepoint.tracepointError != cstring"" or
    self.resultsHeight > collapsedHeight

proc syncTraceResultsHeight(self: TraceComponent) =
  if self.usesExpandedTraceResults():
    self.resultsHeight = self.expandedTraceResultsHeight()
  else:
    self.resultsHeight = self.collapsedTraceResultsHeight()

proc traceViewZoneHeight(self: TraceComponent): int =
  self.traceEditorHeight() + self.traceResultsPanelHeight() + TRACE_VIEWZONE_EXTRA_HEIGHT_PX

proc focusTraceEditor(self: TraceComponent) =
  ## Puts the caret in the tracepoint editor's input, so that typing writes
  ## the tracepoint (Editor-Pane.md *Editor.TracepointCreation*). Monaco's
  ## own `focus()` is the whole of it: it focuses the instance's input
  ## element, as a click on the text does. Do not also focus a `textarea`
  ## found under the editor's DOM node — the first one there is Monaco's
  ## read-only IME helper, which takes no typing.
  if self.monacoEditor.isNil:
    return

  setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
    if not self.monacoEditor.isNil:
      self.monacoEditor.focus()
  , 1, self)

proc focusTraceEditorAfterLayout(self: TraceComponent, delay: int = 0) =
  setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
    self.data.ui.activeFocus = self
    self.focusTraceEditor()
  , delay, self)

proc applyTraceDomLayout(self: TraceComponent) =
  let traceMain = document.getElementById(cstring(fmt"trace-{self.id}"))
  if traceMain.isNil:
    return

  let fullChanged = self.syncTraceFullWidthAttr()
  if not self.editorUI.isNil and not self.editorUI.monacoEditor.isNil:
    self.editorUI.monacoEditor.config = getConfiguration(self.editorUI.monacoEditor)
    self.calcTraceWidth()
    traceMain.style.width = cstring(fmt"{self.traceWidth}px")
    if fullChanged and not self.viewZone.isNil and self.zoneId != 0:
      layoutMonacoViewZone(self.editorUI.monacoEditor, self.zoneId)

  let editorTextarea = jq(cstring(fmt"#trace-{self.id} .editor-textarea"))
  if not editorTextarea.isNil:
    editorTextarea.style.height = cstring(fmt"{self.traceEditorHeight()}px")

  let editorTraces = jq(cstring(fmt"#trace-{self.id} .editor-traces"))
  if not editorTraces.isNil:
    editorTraces.style.height = cstring(fmt"{self.traceResultsPanelHeight()}px")

# proc traceMainStyle(self: TraceComponent): VStyle =
#   self.editorUI.monacoEditor.config = getConfiguration(self.editorUI.monacoEditor)
#   self.calcTraceWidth()

#   style(
#     (StyleAttr.height, cstring($self.traceHeight & "px")),
#     (StyleAttr.width, cstring(fmt"{self.traceWidth}px"))
#   )

proc showExpandValue*(self: TraceComponent, traceValue: (cstring, Value), line: int) =
  let id = cstring(fmt"modal-content-{line}")
  let traceMain = document.getElementById(id)
  let expandedWindow = document.getElementById(cstring(fmt"trace-modal-window-{line}"))

  if traceMain.isNil or expandedWindow.isNil:
    return

  proc redrawModalValue(value: ValueComponent) =
    let modalContent = document.getElementById(id)
    if modalContent.isNil:
      return

    modalContent.innerHTML = cstring""
    modalContent.appendChild(value.renderValueDom())

  traceMain.innerHTML = ""
  traceMain.style.display = "block"
  expandedWindow.style.display = "block"

  let value = ValueComponent(
    expanded: JSAssoc[cstring, bool]{traceValue[0]: true},
    charts: JSAssoc[cstring, ChartComponent]{},
    showInLine: JsAssoc[cstring, bool]{},
    baseExpression: traceValue[0],
    baseValue: traceValue[1],
    stateID: -1,
    nameWidth: VALUE_COMPONENT_NAME_WIDTH,
    valueWidth: VALUE_COMPONENT_VALUE_WIDTH,
    data: data,
    customRedraw: redrawModalValue
  )

  self.modalValueComponent = value
  redrawModalValue(value)

type
  TraceLayoutData = ref object
    self: TraceComponent

proc doRefreshTraceTableLayout(data: TraceLayoutData) {.cdecl.} =
  if not data.self.isNil:
    data.self.refreshTraceTableLayout()

proc applyTraceRowTooltips(self: TraceComponent) =
  ## Stamp full hover tooltips (including 64-digit BN254 hex for Noir `Field`
  ## witnesses) onto rendered `.trace-values` cells in the inline table.
  let rows = document.querySelectorAll(cstring(fmt"#trace-table-{self.id} tbody tr"))
  if rows.len == 0:
    return
  for idx in 0 ..< rows.len:
    let tr = rows[idx]
    let cells = tr.querySelectorAll(cstring".trace-values")
    if cells.len == 0:
      continue
    let cell = cells[0]
    var parts: seq[string] = @[]
    if idx < self.locals.len:
      for (name, val) in self.locals[idx]:
        let tip = valueHoverTooltip(val)
        if tip.len > 0:
          parts.add($name & "=" & tip)
        else:
          parts.add($name & "=" & tracepointValue(val).root.text)
    if parts.len > 0:
      cell.setAttribute(cstring"title", cstring(parts.join("  ")))
    else:
      let text = cell.textContent
      if not text.isNil and text.len > 0:
        cell.setAttribute(cstring"title", text)

method onUpdatedTable*(self: TraceComponent, response: CtUpdatedTableResponseBody) {.async.} =
  # The DataTable that issued this request may have been torn down while the
  # response was in flight (`releaseDataTable` nils the callback, #566).
  # Feeding a dead instance throws inside jQuery-DataTables and aborts the rest
  # of the update, so drop the stale response instead.
  # Only the callback is checked: `dataTable.context` is still nil while
  # DataTables is running the very first `ajax` call from inside its own
  # constructor, and that first response must not be dropped.
  if self.tableCallback.isNil:
    return
  if response.tableUpdate.isTrace and response.tableUpdate.data.draw == self.drawId and response.tableUpdate.eventSlot == self.id:
    self.tableCallback(response.tableUpdate.data.toJs)
    self.dataTable.rowsCount = response.tableUpdate.data.recordsTotal
    self.dataTable.updateTableRows()
    self.dataTable.updateTableFooter()
    self.applyTraceRowTooltips()
    self.redraw()

proc findTracepoint(self: TraceComponent, session: TraceSession, id: int): Tracepoint =
  for trace in session.tracepoints:
    if trace.tracepointId == id:
      return trace

proc shouldUpdate(self: TraceComponent, response: TraceUpdate): bool =
  return not self.isDisabled and response.firstUpdate or
    (not self.dataTable.context.isNil and cast[string](self.dataTable.context.search()) != "") or
    (self.dataTable.rowsCount == 0 or self.isLoading)

const OLD_SESSION_RESULTS_KEY = -1

proc removeTraceLogsFromEventLog() =
  var eventLogService = data.services.eventLog
  var newEvents = eventLogService.events.filterIt(it.kind != TraceLogEvent)
  for i, event in newEvents.mpairs():
    event.eventIndex = i
  data.services.eventLog.events = newEvents
  for i, component in data.ui.componentMapping[Content.EventLog]:
    var eventLogComponent = EventLogComponent(component)
    data.ui.componentMapping[Content.EventLog][i] = eventLogComponent
  data.redraw()

proc getConfiguration*(editor: MonacoEditor): MonacoEditorConfig =
  domwindow.editor = editor
  let layoutInfo = editor.getOption(LAYOUT_INFO)
  let lineHeight = cast[int](editor.getOption(LINE_HEIGHT))

  MonacoEditorConfig(
    lineHeight: lineHeight,
    layoutInfo: MonacoEditorLayoutInfo(
      contentLeft: layoutInfo.contentLeft,
      contentWidth: layoutInfo.contentWidth,
      height: layoutInfo.height,
      width: layoutInfo.width,
      minimapWidth: layoutInfo.minimap.minimapWidth,
      minimapLeft: layoutInfo.minimap.minimapLeft))

proc updateViewZoneHeight(self: TraceComponent, newHeight: int) =
  if self.viewZone.isNil:
    return

  # Resize the existing zone without detaching its DOM. Removing and adding
  # it clears the nested editor's focused input during Monaco's content-change
  # event; delayed focus repair then races the user's next key.
  self.viewZone.heightInPx = newHeight
  layoutMonacoViewZone(self.editorUI.monacoEditor, self.zoneId)
  self.applyTraceDomLayout()

proc convertTracepointEventToProgramEvent(tracepointEvent: Stop): ProgramEvent =
  # PLAT-2: the value half is the pipeline's, at the `tracepoint` budget. The
  # `<span class=error-trace>` wrapper stays here — it is DOM, and this is the
  # layer that has one — but it now wraps the presenter's `<error: msg>` and is
  # applied on `PresentationClass == pcError` rather than on a `TypeKind`
  # comparison this module made for itself.
  var res: cstring
  if tracepointEvent.errorMessage == "":
    for (name, value) in tracepointEvent.locals:
      let presentation = tracepointValue(value)
      if presentation.root.class == pcError:
        res.add(name & cstring"=" & cstring"<span class=error-trace>" &
                presentation.root.text.cstring & cstring"</span>")
        res.add(cstring" ")
      elif (not value.isNil) and value.isLiteral and value.kind == types.String:
        res.add(value.text & cstring" ")
      else:
        res.add(name & cstring"=" & presentation.root.text.cstring & cstring"; ")
  else:
    res.add(cstring"<span class=error-trace>" & tracepointEvent.errorMessage & cstring"</span>")

  return ProgramEvent(
    kind: TraceLogEvent,
    content: res,
    rrEventId: tracepointEvent.event,
    highLevelPath: tracepointEvent.path,
    highLevelLine: tracepointEvent.line,
    directLocationRRTicks: tracepointEvent.rrTicks,
    tracepointResultIndex: tracepointEvent.resultIndex,
    eventIndex: tracepointEvent.iteration,
    base64Encoded: false,
    maxRRTicks: data.maxRRTicks,
  )

proc runTracepoints*(data: Data) {.exportc.} =
  # Guard against early invocation before services are fully initialized.
  if data.sessions.len == 0 or data.services.isNil or data.services.trace.isNil:
    echo "runTracepoints: services not yet initialized, skipping"
    return

  tracepointStart = now()
  var tracepoints: seq[Tracepoint] = @[]
  var i = 0
  var unchangedList: seq[ProgramEvent] = data.services.trace.unchanged
  var unchangedTracepointLocations = JsAssoc[cstring, bool]{}

  for _, component in data.ui.componentMapping[Content.Trace]:
    let trace = TraceComponent(component)
    if not trace.isChanged and not trace.isDisabled and not trace.forceReload:
      unchangedTracepointLocations[&"{trace.tracepoint.name}_{trace.tracepoint.line}"] = true
    else:
      unchangedTracepointLocations[&"{trace.tracepoint.name}_{trace.tracepoint.line}"] = false

  for id, component in data.ui.componentMapping[Content.Trace]:
    let trace = TraceComponent(component)
    if trace.monacoEditor.isNil:
      trace.ensureMonacoEditor()
      data.viewsApi.warnMessage(cstring"Tracepoint editor is still loading.")
      return
    let code = trace.monacoEditor.getValue()

    if code != "" and not trace.isDisabled: # and trace.isChanged
      if trace.resultsHeight <= trace.collapsedTraceResultsHeight():
        trace.resultsHeight = trace.expandedTraceResultsHeight()
        trace.updateViewZoneHeight(trace.traceViewZoneHeight())
        data.ui.activeFocus = trace

      trace.isRan = true
      trace.isLoading = trace.isChanged
      trace.forceReload = false
      trace.indexInSession = i

      trace.tracepoint.expression = code
      trace.declarePointRow(code)
      trace.tracepoint.lastRender = 0
      trace.tracepoint.isChanged = trace.isChanged
      trace.tracepoint.results = @[]
      trace.tracepoint.tracepointError = cstring""

      # so we generate json-safe structure, it has problems with assigning null to other branch fields
      # trace.tracepoint.query = cast[QueryNode](js{kind: QNone, label: cstring"", code: js{sons: cast[seq[QueryNode]](@[])}})
      # QueryNode(kind: QNone, label: cstring"", code: QueryCode(sons: @[])) # placeholder
      tracepoints.add(trace.tracepoint)
      trace.loggedSource = code
      trace.isChanged = false
      trace.isUpdating = true
      trace.error = nil
      i += 1
      trace.refreshTrace()

  var oldResults: seq[Stop]
  if data.services.trace.traceSessions.len == 0:
    oldResults = @[]
  else:
    let lastSession = data.services.trace.traceSessions[^1]
    unchangedList = unchangedList.filterIt(unchangedTracepointLocations[&"{it.highLevelPath}_{it.highLevelLine}"])
    for _, sessionResults in lastSession.results:
      for traceResult in sessionResults:
        if unchangedTracepointLocations[&"{traceResult.path}_{traceResult.line}"]:
          let programEvent = convertTracepointEventToProgramEvent(traceResult)
          unchangedList.add(programEvent)

    data.services.trace.unchanged = unchangedList

  removeTraceLogsFromEventLog()
  let newEvents = data.services.eventLog.events.concat(unchangedList)
  data.services.eventLog.events = newEvents

  if tracepoints.len == 0:
    data.viewsApi.warnMessage("There are no changes in the tracepoints input.")

  let results = JsAssoc[int, seq[Stop]]{}
  results[OLD_SESSION_RESULTS_KEY] = oldResults

  data.services.trace.traceSessions.add(TraceSession(
    tracepoints: tracepoints,
    lastCount: 0,
    results: results,
    id: data.services.trace.traceSessions.len))
  data.pointList.lastTracepoint = 0
  data.pointList.redrawTracepoints = true
  # Wait for the backend sweep (`onUpdatedTrace` / `onTracepointResultsAggregate`)
  # before reloading the Event Log so we never race ahead of tracepoint registration.
  data.dapApi.sendCtRequest(
    CtRunTracepoints,
    RunTracepointsArg(
      session: data.services.trace.traceSessions[^1],
      stopAfter: NO_LIMIT
    ).toJs
  )

method onUpdatedTrace*(traceComponent: TraceComponent, response: TraceUpdate) {.async.} =
  # let timeInMs = now()
  # var traceSession = data.services.trace.traceSessions[response.sessionID]

  # for tracepoint in traceSession.tracepoints:
  if response.refreshEventLog:
    # A tracepoint toggled or deleted: its trace-log rows left the log.
    traceResultsChanged()
  if not response.refreshEventLog: # response.updateId <= traceSession.tracepoints[^1].tracepointId and
    let tracepoint = traceComponent.tracepoint # self.findTracepoint(traceSession, response.updateId)
    # let traceComponent =
    #   data.ui.editors[tracepoint.name].traces[tracepoint.line]

    if traceComponent.shouldUpdate(response):
      traceComponent.isLoading = false
      traceComponent.isReached = true
      if response.tracepointErrors.hasKey(tracepoint.tracepointId):
        let tracepointError = response.tracepointErrors[tracepoint.tracepointId]
        traceComponent.tracepoint.tracepointError = tracepointError
      traceComponent.refreshTrace()
      if not traceComponent.dataTable.context.isNil and traceComponent.dataTable.context != jsUndefined:
        traceComponent.dataTable.context.ajax.reload(nil, false)
    else:
      traceComponent.dataTable.rowsCount = response.count
      traceComponent.dataTable.updateTableFooter()

      if not traceComponent.dataTable.context.isNil and traceComponent.dataTable.context != jsUndefined:
        if cast[int](traceComponent.dataTable.context.scroller.page()["end"]) == traceComponent.dataTable.endRow - 1 and
            traceComponent.dataTable.endRow != traceComponent.dataTable.rowsCount:
          traceComponent.dataTable.context.ajax.reload(nil, false)

    if response.firstUpdate:
      # Sweep results are registered in the backend EventDb; refresh Event Log.
      traceResultsChanged()

    # let duration = timeInMs - tracepointStart

method onTracepointResultsAggregate*(
    traceComponent: TraceComponent,
    response: TracepointResultsAggregate) {.async.} =
  if response.isNil or response.sessionId < 0 or
      response.sessionId >= data.services.trace.traceSessions.len:
    return

  let session = data.services.trace.traceSessions[response.sessionId]
  session.results[response.sessionId] = response.results
  traceComponent.applySweepToPointList(response)
  traceResultsChanged()

  if traceComponent.tracepoint.isNil:
    return

  var matching: seq[Stop] = @[]
  for stop in response.results:
    if stop.tracepointId == traceComponent.tracepoint.tracepointId:
      matching.add(stop)

  traceComponent.tracepoint.results = matching
  traceComponent.isLoading = false
  traceComponent.isReached = matching.len > 0
  if response.errors.hasKey(traceComponent.tracepoint.tracepointId):
    traceComponent.tracepoint.tracepointError =
      response.errors[traceComponent.tracepoint.tracepointId]
  traceComponent.refreshTrace()
  if not traceComponent.dataTable.context.isNil:
    traceComponent.dataTable.rowsCount = matching.len
    traceComponent.dataTable.updateTableFooter()
    traceComponent.dataTable.context.ajax.reload(nil, false)

proc createContextMenuItems(self: TraceComponent, ev: js): seq[ContextMenuItem] =
  var addToScratchpad:     ContextMenuItem
  # var expandTraceValue:    ContextMenuItem
  var contextMenu:         seq[ContextMenuItem]

  let localValues = self.locals[max(cast[int](ev.currentTarget.rowIndex) - 1, 0)]
  let name = if localValues.len() > 1: "values" else: "value"
  addToScratchpad = ContextMenuItem(
    name: cstring(fmt"Add {name} to scratchpad"),
    hint: "",
    handler: proc(e: Event) =
      for local in localValues:
        self.api.emit(InternalAddToScratchpad, ValueWithExpression(expression: local[0], value: local[1]))
  )

  contextMenu &= addToScratchpad

  # TODO: For now remove this feature until stable
  # expandTraceValue = ContextMenuItem(
  #   name: &"Expand {localValues[0]} value",
  #   hint: "",
  #   handler: proc(e: Event) =
  #     self.showExpandValue(localValues, self.line)
  #     self.data.redraw()
  # )

  # contextMenu &= expandTraceValue

proc toProgramEvent*(self: TraceComponent, datatableRow: js): ProgramEvent =
  ProgramEvent(
    kind: TraceLogEvent,
    semanticKind: cstring"",
    highLevelPath: self.name,
    highLevelLine: self.line,
    directLocationRRTicks: cast[int](datatableRow.directLocationRRTicks),
    content: cstring"",
    metadata: cstring"",
    maxRRTicks: self.data.maxRRTicks,
    sourceDigest: cstring"",
  )

proc handleTraceTableClick*(self: TraceComponent, event: js, trNode: js) {.exportc.} =
  let datatable = self.dataTable.context
  if datatable.isNil:
    cerror "handleTraceTableClick: datatable is nil"
    return
  let datatableRow = datatable.row(trNode)
  let rowData = datatableRow.data()

  if not rowData.isNil:
    cerror "handleTraceTableClick: rowData content: " & cast[cstring](rowData.content)
    cerror "handleTraceTableClick: rowData directLocationRRTicks: " & $cast[int](rowData.directLocationRRTicks)
    let traceValue = self.toProgramEvent(rowData)
    let ctrlKey = if not event.ctrlKey.isNil: cast[bool](event.ctrlKey)
                  elif not event.originalEvent.isNil: cast[bool](event.originalEvent.ctrlKey)
                  else: false
    if ctrlKey:
      self.data.redraw()
    else:
      cerror "handleTraceTableClick: emitting CtTraceJump with ticks " & $traceValue.directLocationRRTicks
      self.api.emit(CtTraceJump, traceValue)
      self.api.emit(InternalNewOperation, NewOperation(name: "trace jump", stableBusy: true))
  else:
    cerror "handleTraceTableClick: rowData is nil"

proc handleTraceTableContextMenu*(self: TraceComponent, event: js) {.exportc.} =
  let contextMenu = createContextMenuItems(self, event)

  if contextMenu != @[]:
    showContextMenu(contextMenu, cast[int](event.clientX), cast[int](event.clientY))

proc registerTraceTableEvents(self: TraceComponent) {.importjs: """
  (function(self) {
    let table = jQuery(String.fromCharCode(35) + "trace-table-" + self.id + " tbody");
    table.off("click", "tr");
    table.on("click", "tr", function(event) {
      let target = event.target;
      let trNode = target;
      while (trNode && trNode.nodeName !== "TR") {
        trNode = trNode.parentNode;
      }
      if (trNode) {
        handleTraceTableClick(self, event, trNode);
      }
    });

    // A row's right press is the pointer row `context-menu.open`, which opens
    // the menu the table carries (`dom_pointer.setPressMenu`'s convention):
    // the row is the press's target.
    table.each(function() {
      this.__ctPressMenu = function(event) {
        handleTraceTableContextMenu(self, event);
        return true;
      };
      this.setAttribute("data-ct-press-menu", "");
    });
  })(#);
""".}

proc renderTableResults(
  self: TraceComponent,
  traceSession: TraceSession = nil
) =
  # check if there is dataTable context
  if self.dataTable.context.isNil:
    # there is not dataTabl context defined
    # we create a new one and load all the session results in it
    let element = jqFind(cstring(fmt"#trace-table-{self.id}"))

    if not element.isNil and element.toJs.length.to(int) > 0:
      # traceSession.tracepoints[self.indexInSession].lastRender += results.len
      var columns = @[
        js{
          className: cstring"direct-location-rr-ticks",
          data: cstring"directLocationRRTicks",
        },
        js{
          className: cstring"trace-values",
          data: cstring"content",
        }
      ]

      self.dataTable.context = element.DataTable(
        js{
          serverSide: true,
          deferRender: true,
          scrollY: 150,
          scrollX: true,
          autoWidth: false,
          scrollCollapse: true,
          processing: true,
          info: false,
          lengthChange: false,
          search: false,
          label: false,
          layout: js{
            top:        nil,
            topStart:   nil,
            topEnd:     nil,
            bottom:     nil,
            bottomStart:nil,
            bottomEnd:  nil
          },
          pageLength: -1,
          scroller: true,
          scrollerCollapse: true,
          bInfo: false,
          ajax: proc(data: TableArgs, callback: proc(data: js), settings: js) =
            var mutData = data
            self.tableCallback = callback
            self.service.drawId += 1
            mutData.draw = self.service.drawId
            self.drawId = mutData.draw
            let updateTableArgs =
              UpdateTableArgs(
                tableArgs: mutData,
                isTrace: true,
                eventSlot: self.id,
              )
            self.api.emit(CtUpdateTable, updateTableArgs),
          columns: columns,
        }
      )

      # add event handler for search input
      self.dataTable.context.on(cstring("search.dt"), proc(e: js, settings: js) =
        self.dataTable.updateTableRows()
        self.dataTable.updateTableFooter()
      )

      # resize data table to fit container
      self.refreshTraceTableLayout()
      let layoutData = TraceLayoutData(self: self)
      setTimeoutWithArg(doRefreshTraceTableLayout, 0, layoutData)

      # add event listener for scrolling to update table footer
      let scrollBodyDom = jq(cstring(fmt"#chart-table-{self.id} .dt-scroll-body"))

      # keep editor-level wheel handling from stealing nested table scrolling
      scrollBodyDom.toJs.addEventListener(cstring"wheel", proc(ev: Event) =
        ev.stopPropagation()
        self.dataTable.inputFieldChange = false
      )

      scrollBodyDom.toJs.addEventListener(cstring"scroll", proc(ev: Event) =
        self.dataTable.inputFieldChange = false
        self.dataTable.updateTableRows(redraw = false)
        self.dataTable.updateTableFooter()
      )
      self.registerTraceTableEvents()
    else:
      return

proc enableIcon(self: TraceComponent) =
  let iconDom =
    cast[Element](jq(cstring(&"#trace-{self.id} .trace-disable")))

  if not iconDom.isNil:
    iconDom.innerHtml = "Disable"


proc disableIcon(self: TraceComponent) =
  let iconDom =
    cast[Element](jq(cstring(&"#trace-{self.id} .trace-disable")))

  if not iconDom.isNil:
    iconDom.innerHtml = "Enable"


proc showSelectedChart(self: TraceComponent) =
  hideDomElement(self.chartTableDom)
  hideDomElement(self.chartLineDom)
  hideDomElement(self.chartPieDom)

  case self.chart.viewKind:
  of ViewTable:
    showDomElement(self.chartTableDom)

  of ViewLine:
    showDomElement(self.chartLineDom)

  of ViewPie:
    showDomElement(self.chartPieDom)

proc showEmptyResults(self: TraceComponent) =
  self.resultsOverlayDom.children[0].innerHTML = NO_RESULTS_MESSAGE
  showDomElement(self.resultsOverlayDom)

proc showErrorMessage(self: TraceComponent, tracepointError: cstring) =
  self.resultsOverlayDom.children[0].innerHTML = cstring""
  let traceErrorDom = document.createElement("span")
  traceErrorDom.setAttribute(cstring"class", cstring"trace-error")
  traceErrorDom.appendChild(document.createTextNode(tracepointError))
  self.resultsOverlayDom.children[0].appendChild(traceErrorDom)
  hideDomElement(self.searchInput)
  hideDomElement(self.traceViewDom)
  showDomElement(self.resultsOverlayDom)

method onTracepointLocals*(self: TraceComponent, response: TraceValues) {.async.} =
  if self.tracepoint.tracepointId == response.id:
    self.locals = response.locals
    self.applyTraceRowTooltips()

method refreshTrace*(self: TraceComponent) =
  if self.isDisabled:
    showDomElement(self.overlayDom)
    self.disableIcon()

    return
  else:
    hideDomElement(self.overlayDom)
    self.enableIcon()

  if self.tracepoint.tracepointError == cstring"":
    showDomElement(self.searchInput)
    showDomElement(self.traceViewDom)

  if self.isChanged: # self.editorUI.tabInfo.changed or
    # self.resultsOverlayDom.children[0].innerHTML = RUN_TRACE_MESSAGE
    showDomElement(self.resultsOverlayDom)

    return
  else:
    hideDomElement(self.resultsOverlayDom)

  if self.isLoading:
    self.resultsOverlayDom.children[0].innerHTML = "Loading..."
    showDomElement(self.resultsOverlayDom)

    return
  else:
    hideDomElement(self.resultsOverlayDom)

  if self.chart.changed:
    # show selected chart kind
    self.showSelectedChart()

    # reset result render counter if table chart is changed
    self.tracepoint.lastRender = 0
    self.chart.changed = false

  # add results
  if self.chart.viewKind == ViewTable:
    if self.chartTableDom.isHidden():
      showDomElement(self.chartTableDom)

    self.renderTableResults()
  else:
    self.chart.ensure()

  if self.tracepoint.tracepointError != cstring"":
    self.showErrorMessage(self.tracepoint.tracepointError)
  elif not self.isReached and self.isRan:
    self.showEmptyResults()

  # change button text if chart kind is changed
  # if self.chart.changed:
  #   self.kindSwitchButton.innerHTML =
  #     ($self.chart.viewKind)[4..^1].toLowerAscii().cstring

proc saveSource*(self: TraceComponent) =
  if self.monacoEditor.isNil:
    self.ensureMonacoEditor()
    return

  self.source = self.monacoEditor.getValue()

  if self.source != self.loggedSource:
    self.isChanged = true
    self.isRan = false
  else:
    self.isChanged = false

  self.refreshTrace()

proc ensureEdit*(self: TraceComponent) =
  if self.selectorId.len == 0:
    let ownerId =
      if self.editorUI.isNil:
        self.id
      else:
        self.editorUI.id
    self.selectorId = cstring(&"edit-trace-{ownerId}-{self.line}")
    self.isChanged = true

proc ensureChart(self: TraceComponent) =
  if self.chart.trace.isNil:
    self.chart.stateID = -1
    self.chart.trace = self
    self.chart.expression = cstring"trace"

proc refreshLine(self: TraceComponent) =
  self.viewZone.heightInLines = self.viewZone.heightInLines
  layoutMonacoViewZone(self.monacoEditor, self.zoneId)

# ---------------------------------------------------------------------------
# The gutter's RUN-TEST lane
#
# WHY IT IS A HOVER OVERLAY AND NOT A LANE OF ITS OWN.
#
# `components/text_editor.styl`'s header lists the strip's lanes and each one's
# owner, and every one of them is RESERVED on every line of every file — the
# widths are subtracted from `.gutter-line` unconditionally, because a lane that
# appeared only on some lines would make the line numbers jitter as a reader
# scrolled. A run control declared that way would cost ~1.1em of gutter on every
# file in the product, in every language, for a control that exists on the few
# lines carrying a `#[test]`.
#
# So it takes no lane. It sits in the POINTER lane — the leftmost, whose only
# occupant is the current-line arrow, which is on exactly one line — and it is
# invisible until the pointer is over that row. Nothing moves, nothing is
# reserved, and it is nowhere near the marker lane the breakpoint and tracepoint
# share or the folding lane Monaco owns.
#
# THE CLICK IS ROUTED BEFORE THE BREAKPOINT SWEEP. `ui/editor.nim`'s gutter
# `click` listener ends with `if ($element).contains("gutter")` -> toggle a
# breakpoint, and `gutter-runtest` contains "gutter", so without an explicit
# earlier arm clicking Run would set a breakpoint instead. That arm is the whole
# reason the marker lanes were given disjoint hit areas first: a strip where two
# controls answer one point cannot gain a third.
#
# `onmousedown='event.stopPropagation()'` for the reason `editorLineNumber`'s
# own doc block measures: without it Monaco selects the line on press and the
# click never reaches us.
# ---------------------------------------------------------------------------

var gutterTestLinesProvider*: proc(path: cstring): seq[int]
  ## Which lines of `path` declare a test, from the project's CATALOG.
  ##
  ## A `var` in THIS module rather than in `ui/editor.nim` because
  ## `editorLineNumber` is here and it is the thing that has to ask. `ui_js`
  ## installs it; `editor.nim` reads it too, so there is one answer and not two.

var gutterTestLines*: JsAssoc[cstring, seq[int]] =
  JsAssoc[cstring, seq[int]]{}
  ## A CACHE of what the provider said, keyed by the editor's own path.
  ##
  ## Filled lazily, on the first repaint that gets a NON-EMPTY answer, and
  ## never before — which is what makes the gutter self-healing rather than
  ## order-dependent. THAT MATTERS BECAUSE THE ORDERING IS GENUINELY
  ## UNSPECIFIED: a file can open before the test catalog arrives or after it,
  ## the hooks can be installed before the catalog is delivered or after, and
  ## the template path takes the unlucky branch of both. An eagerly-filled map
  ## would be empty in those cases and nothing would refill it, because
  ## `addTestActions` is not called again for a file already open.
  ##
  ## Refusing to cache an EMPTY answer is the load-bearing half. A nil provider
  ## and a provider whose catalog has not arrived yet both answer nothing, and
  ## caching either would freeze the unlucky ordering in place — which is the
  ## defect this replaces rather than a smaller version of it.

var gutterRunningTest*: JsAssoc[cstring, int] = JsAssoc[cstring, int]{}
  ## Which line, per path, has a run in flight.
  ##
  ## The gutter is re-rendered wholesale by Monaco whenever
  ## `updateLineNumbersOnly` runs, so a spinner held in the DOM would be wiped
  ## by the next repaint. The running state therefore lives HERE, where the
  ## renderer can read it, and a repaint is how it becomes visible.

proc invalidateGutterTestLines*(path: cstring) =
  ## Forget what the provider said about `path`, so the next repaint asks again.
  ## Called when the catalog changes.
  if gutterTestLines.hasKey(path):
    gutterTestLines.del(path)

proc gutterTestLinesFor*(path: cstring): seq[int] =
  ## The provider's answer, cached. Empty — and NOT cached — when no provider
  ## is installed; see `gutterTestLines`.
  ##
  ## A `seq[int]` and not a set keyed by line, deliberately: under `nim js` a
  ## `JsAssoc[int, _]`'s keys come back as JavaScript strings, so iterating one
  ## to rebuild the list is a coercion this does not need to think about. A file
  ## has a handful of tests, so the linear search below costs nothing.
  if gutterTestLines.hasKey(path):
    return gutterTestLines[path]
  if gutterTestLinesProvider.isNil:
    return @[]
  result = gutterTestLinesProvider(path)
  if result.len == 0:
    # AN EMPTY ANSWER IS NOT CACHED, and this is the last hole in the ordering
    # argument rather than an optimisation. A provider can be installed before
    # the catalog it reads has arrived — that is the template path's actual
    # order — so the first render after installation would otherwise freeze
    # `@[]` in place and no later catalog could dislodge it. A file with
    # genuinely no tests then re-asks on each render, which is a loop over a
    # handful of catalog items and costs nothing.
    return
  gutterTestLines[path] = result

proc gutterHasTest(path: cstring; line: int): bool =
  line in gutterTestLinesFor(path)

proc ensurePluginGlyphClass(glyph: string): cstring =
  ## A glyph-margin class drawing `glyph` (a plugin marker's), its rule added
  ## to the document once: Monaco takes a class, not the glyph itself.
  var hex = ""
  for c in glyph: hex.add toHex(ord(c), 2)
  result = cstring("ct-plugin-glyph-" & hex)
  let name = result
  let content = cstring(glyph.replace("\\", "\\\\").replace("\"", "\\\""))
  {.emit: """
  if (!document.getElementById('ct-plugin-glyph-style')) {
    var st = document.createElement('style');
    st.id = 'ct-plugin-glyph-style';
    document.head.appendChild(st);
  }
  var sheet = document.getElementById('ct-plugin-glyph-style').sheet;
  var sel = '.' + `name` + '::before';
  var have = false;
  for (var i = 0; i < sheet.cssRules.length; i++) {
    if (sheet.cssRules[i].selectorText === sel) { have = true; break; }
  }
  if (!have) {
    sheet.insertRule(sel + ' { content: "' + `content` + '"; }', sheet.cssRules.length);
  }
  """.}

proc updateGlyphMarks*(self: EditorViewComponent) =
  ## The glyph column (Editor-Pane.md MC.5): each line's mark, one per line, as
  ## Monaco glyph-margin decorations, from the session store (`gutterMarkFor`,
  ## the one the terminal and GPUI draw), and the hover hint on an unmarked
  ## line. Tracepoints come from the editor's own traces, which the store's
  ## rows do not hold until a sweep.
  let editorInstance = self.monacoEditor
  if editorInstance.isNil or editorInstance.getModel().isNil:
    return
  let firstLine = if self.isExpansion: self.tabInfo.location.expansionFirstLine else: 1
  let activeStyle = editorGutterStyle(self.id,
                                     if self.data.isNil: nil else: self.data.config)
  let nestedStyle = activeStyle in {gsNested, gsIdeFull, gsCompact}
  let execRealLine =
    if not traceInEditState(self) and self.path == self.location.path and self.location.line >= 1:
      self.location.line
    else: -1
  # CTFEAT-M5: the live gutter's execution pointer (its snapshot and overview
  # ruler) follows the replay's.
  notifyEditorGutterExecutionLine(self.id, execRealLine)
  var decorations: seq[DeltaDecoration] = @[]
  var seen: seq[int] = @[]
  let held = breakpointsInFile($self.path)
  proc mark(realLine: int) =
    if realLine in seen:
      return
    seen.add realLine
    let line = realLine - firstLine + 1
    let traced = self.traces.hasKey(realLine)
    var class = glyphMarginClassOf(gutterMarkFor($self.path, realLine), traced)
    if nestedStyle and realLine == execRealLine:
      if class.len > 0: class.add " ct-glyph-exec-active"
      else: class = "ct-glyph-exec-active"
    if class.len > 0:
      # A breakpoint with a condition says so, in the mark and on hover
      # (Breakpoints-And-Tracepoints.md § Conditional breakpoints).
      var condition = ""
      for sp in held:
        if sp.line == realLine and sp.condition.len > 0:
          condition = sp.condition
      let glyph = conditionalGlyphClass(class, condition)
      if glyph != class:
        decorations.add(DeltaDecoration(
          `range`: newMonacoRange(line, 1, line, 1),
          options: js{
            glyphMarginClassName: cstring(glyph),
            glyphMarginHoverMessage: js{value: cstring(markdownText(conditionHover(condition)))},
            stickiness: 1}))
      else:
        decorations.add(DeltaDecoration(
          `range`: newMonacoRange(line, 1, line, 1),
          options: js{glyphMarginClassName: cstring(class), stickiness: 1}))
  for sp in held:
    mark(sp.line)
  # A `JsAssoc[int, _]`'s keys come back as JavaScript strings.
  for key, _ in self.traces:
    mark(parseJSInt(cast[cstring](key)))
  if nestedStyle and execRealLine >= 1 and execRealLine notin seen:
    mark(execRealLine)
  # §11.4.4: THE PLUGINS' MARKS. A marker is a glyph in the glyph margin,
  # never over a breakpoint or tracepoint (a line already marked keeps its
  # mark); a decoration is drawn after the line's code. Read from what the
  # plugins pushed (`plugin_panes`), never by running plugin code.
  if not pluginEditorMarks.isNil:
    # Only the lines this editor's model has: an expansion editor shows one
    # function's lines of the file, and Monaco throws on a line past its
    # model's end — inside the effect that draws a stop, which then stopped
    # drawing (and the session stopped settling) at every later stop.
    let lineCount = editorInstance.getModel().getLineCount()
    for markItem in pluginEditorMarks($self.path):
      # A copy: the iterator yields `lent`, and the `js{...}` decoration
      # below captures `m`, which a `lent` cannot be (the Nix toolchain's
      # Nim 2.2 refuses it).
      let m = markItem
      let line = m.line - firstLine + 1
      if line < 1 or line > lineCount: continue
      if m.marker:
        if m.line in seen or m.glyph.len == 0: continue
        seen.add m.line
        decorations.add(DeltaDecoration(
          `range`: newMonacoRange(line, 1, line, 1),
          options: js{
            glyphMarginClassName: cstring"ct-plugin-marker " &
                                  ensurePluginGlyphClass(m.glyph),
            glyphMarginHoverMessage: js{value: cstring(markdownText(m.plugin & ": " & m.text))},
            stickiness: 1}))
      else:
        let endColumn = self.monacoEditor.getModel().getLineMaxColumn(line)
        decorations.add(DeltaDecoration(
          `range`: newMonacoRange(line, endColumn, line, endColumn),
          options: js{
            showIfCollapsed: true,
            after: js{content: cstring("  " & m.glyph & " " & m.text &
                                       " (" & m.plugin & ")"),
                      inlineClassName: cstring"ct-plugin-decoration"}}))
  # The hover hint, only where the line has no mark.
  if self.glyphHintLine > 0 and self.glyphHintLine + firstLine - 1 notin seen:
    decorations.add(DeltaDecoration(
      `range`: newMonacoRange(self.glyphHintLine, 1, self.glyphHintLine, 1),
      options: js{glyphMarginClassName: cstring"gutter-glyph-hint", stickiness: 1}))
  self.glyphDecorations = editorInstance.deltaDecorations(self.glyphDecorations,
                                                          decorations)

proc editorLineNumber*(self: EditorViewComponent, path: cstring, line: int, isDeleteChunk: bool = false, lineNumber: int = NO_LINE): cstring =
  ## The custom gutter, as HTML handed to Monaco's `lineNumbers` callback.
  ##
  ## THE BREAKPOINT AND TRACEPOINT MARKS ARE NOT HERE. They are Monaco's glyph
  ## margin, left of this band (`ui/editor.updateGlyphMarks`, Editor-Pane.md MC.5).
  ##
  ## 1. A PRESS ON THE NUMBER AND THE POINTER LANE REACHES MONACO, which selects
  ##    the line (`startedOnLineNumbers`, gestures 9 - 12). The run-test control
  ##    and the VCS lane keep `onmousedown='event.stopPropagation()'`: the control
  ##    has its own click, and the VCS lane lies where Monaco resolves an unguarded
  ##    press to `GUTTER_LINE_DECORATIONS`, which folds the function (measured,
  ##    `ci/test/menu-and-context-menu-in-browser.sh`).
  ##
  ## 2. `diffHtml` IS THE VCS BAND, and it was a dead slot until it was given
  ##    one.  Measured on `cloud` 402c1d35: `.diff-line` rendered at 73x0 px —
  ##    a box spanning the whole gutter, lying across the line number by 29px,
  ##    the breakpoint by 9px and the tracepoint by 10px at once, with no
  ##    height, no hit area and nothing drawn.  It now has a reserved band of
  ##    its own between the line number and the folding lane; `viewmodel/viewmodels/editor_gutter_lanes.nim` declares the order
  ##    and `ci/test/web-renderer-mounts.sh` asserts the painted boxes.
  let realLine =
    if isDeleteChunk:
      -1
    elif not self.isExpansion:
      line
    else:
      line + self.tabInfo.location.expansionFirstLine - 1

  # The slots' markup is `lib/monaco_appearance.editorGutterLineHtml`'s,
  # which the StoryBook editor builds its gutter with too. The marks are the
  # glyph margin's (`updateGlyphMarks`).
  let executionLine =
    not traceInEditState(self) and
    line == self.location.line and
    path == self.location.path and
    not isDeleteChunk

  var runTestHtml = cstring""
  if not isDeleteChunk and gutterHasTest(path, realLine):
    let running =
      gutterRunningTest.hasKey(path) and gutterRunningTest[path] == realLine
    let runClass =
      if running: cstring"gutter-runtest running" else: cstring"gutter-runtest"
    let runTitle =
      if running: cstring"Running this test" else: cstring"Run this test"
    runTestHtml =
      cstring"<div class='" & runClass & cstring"' data-runtest-line='" &
      toCString(realLine) & cstring"' title='" & runTitle &
      cstring"' onmousedown='event.stopPropagation()'></div>"  # ir1-gate: propagation

  let trueLineNumber = if not isDeleteChunk: toCString(realLine) else: toCString(line + lineNumber - 1)
  let klass = if isDeleteChunk: cstring"diff-deleted-gutter" elif line in self.diffAddedLines: cstring"diff-added-gutter" else: cstring""
  let activeStyle = editorGutterStyle(self.id,
                                     if self.data.isNil: nil else: self.data.config)
  let dark =
    if not self.data.isNil and not self.data.config.isNil:
      monacoThemeName(self.data.config.theme) != cstring"codetracerWhite"
    else: true
  let liveDiag = if not isDeleteChunk and realLine >= 1: liveDiagKindAt(self.id, realLine) else: ""
  let liveVcs =
    if isDeleteChunk: "deleted"
    elif line in self.diffAddedLines: "added"
    elif realLine >= 1: liveVcsKindAt(self.id, realLine)
    else: ""

  result = editorGutterLineHtml(
    trueLineNumber, klass, runTestHtml, executionLine,
    gutterStyle = cstring($activeStyle),
    diagKind = cstring(liveDiag),
    vcsKind = cstring(liveVcs),
    darkTheme = dark)

proc refreshGutterLineNumbers*(self: EditorViewComponent) =
  ## Redraw the line-number cells only (they carry the live gutter's git and
  ## diagnostic marks): no glyph decorations are rebuilt. The live gutter
  ## calls this at most once per animation frame, and only when the marks on
  ## the visible lines changed (`editor_gutter_bridge`).
  let editorInstance = self.monacoEditor
  if not editorInstance.isNil:
    var currentOptions = editorInstance.getOptions()
    currentOptions["lineNumbers"] = proc(line: int): cstring = self.editorLineNumber(self.path, line)
    editorInstance.updateOptions(cast[MonacoEditorOptions](currentOptions))

proc updateLineNumbersOnly*(self: EditorViewComponent) =
  self.refreshGutterLineNumbers()
  self.updateGlyphMarks()

proc toggleTraceState*(self: TraceComponent) =
  self.api.emit(CtTracepointToggle, TracepointId(id: self.id))

  self.isDisabled = not self.isDisabled
  self.forceReload = true
  self.tracepoint.isDisabled = not self.tracepoint.isDisabled
  self.error = nil

  # The point list's row follows: a disabled tracepoint stays a row, dimmed.
  let store = self.ownPaneStore()
  if not store.isNil and not store.setDeclaredTracepointEnabled(
      $self.name, self.line, not self.isDisabled,
      sweptHits(self.tracepoint.results)):
    self.declarePointRow(self.tracepoint.expression)

  self.refreshLine()
  self.refreshTrace()
  self.editorUI.updateLineNumbersOnly()

proc closeHamburger(self: TraceComponent) =
  # deactivateDomElement(self.hamburgerButton)
  self.toggleState = false
  hideDomElement(self.hamburgerDropdownList)
  self.hamburgerButton.blur()

proc openHamburger(self: TraceComponent) =
  # activateDomElement(self.hamburgerButton)
  self.toggleState = true
  showDomElement(self.hamburgerDropdownList)

proc toggleHamburger(self: TraceComponent) =
  if self.toggleState:
    self.closeHamburger()
  else:
    self.openHamburger()

proc getTracepointInfo(trace: TraceComponent): Tracepoint =
  if trace.monacoEditor.isNil:
    trace.ensureMonacoEditor()
    return

  let code = trace.monacoEditor.getValue()

  if code != "":
    trace.isRan = true
    trace.isLoading = trace.isChanged
    trace.forceReload = false
    # trace.indexInSession = i

    trace.tracepoint.expression = code
    trace.tracepoint.lastRender = 0
    trace.tracepoint.isChanged = trace.isChanged
    trace.tracepoint.results = @[]
    trace.tracepoint.tracepointError = cstring""

    trace.tracepoint.name = trace.name
    trace.tracepoint.line = trace.line

    result = trace.tracepoint

    trace.loggedSource = code
    trace.isChanged = false
    trace.isUpdating = true
    trace.error = nil
    trace.syncTraceResultsHeight()
    if trace.expanded and not trace.viewZone.isNil:
      trace.updateViewZoneHeight(trace.traceViewZoneHeight())
      trace.refreshTraceTableLayout()

  return result

proc tracepointSearchValue(self: TraceComponent): cstring =
  let searchInput = jqFind("#trace-input-" & $self.id)
  if searchInput.isNil or searchInput.toJs.length.to(int) == 0:
    return cstring""

  let inputNode = searchInput[0]
  if inputNode.toJs == jsUndefined:
    return cstring""

  result = inputNode.value.to(cstring)

proc traceTextNode(text: cstring): Node =
  document.createTextNode(text)

proc traceDiv(className: cstring = cstring""): Node =
  result = document.createElement(cstring"div")
  if className != cstring"":
    result.setAttribute(cstring"class", className)

proc appendTraceText(parent: Node, text: cstring) =
  parent.appendChild(traceTextNode(text))

proc traceChartTableDom(self: TraceComponent): Node =
  result = traceDiv(cstring"chart-table hidden")
  result.setAttribute(cstring"id", cstring(fmt"chart-table-{self.id}"))

  let dataTable = traceDiv(cstring"data-table")
  result.appendChild(dataTable)

  let table = document.createElement(cstring"table")
  table.setAttribute(cstring"id", cstring(fmt"trace-table-{self.id}"))
  table.setAttribute(cstring"class", cstring"trace-table")
  table.addEventListener(cstring"mouseover", proc(ev: Event) =
    self.mouseIsOverTable = true
  )
  table.addEventListener(cstring"mouseleave", proc(ev: Event) =
    self.mouseIsOverTable = false
  )
  dataTable.appendChild(table)

  result.appendChild(tableFooterDom(self.dataTable))

proc traceChartCanvasDom(self: TraceComponent, kind: cstring, hidden: bool): Node =
  let hiddenClass = if hidden: cstring" hidden" else: cstring""
  result = traceDiv(cstring(fmt"chart-{kind}{hiddenClass}"))
  result.setAttribute(cstring"id", cstring(fmt"chart-{kind}-{self.chart.chartId}"))

  let canvas = document.createElement(cstring"canvas")
  canvas.setAttribute(cstring"id", cstring(fmt"chart-{kind}-canvas-{self.chart.chartId}"))
  result.appendChild(canvas)

proc traceChartDom(self: TraceComponent): Node =
  result = traceDiv(cstring"chart-results-container")
  result.appendChild(self.traceChartTableDom())
  result.appendChild(self.traceChartCanvasDom(cstring"line", self.chart.viewKind != ViewLine))
  result.appendChild(self.traceChartCanvasDom(cstring"pie", self.chart.viewKind != ViewPie))

proc refreshTraceChartKindSwitch(self: TraceComponent) =
  ## Update the direct-DOM chart kind dropdown after its local open/blur state
  ## changes. The trace view-zone shell is already mounted, so this avoids a
  ## broad application redraw for a button/dropdown class toggle.
  if self.isNil or self.chart.isNil:
    return

  if self.kindSwitchButton.isNil:
    self.kindSwitchButton =
      cast[Element](jq(cstring(&"#trace-{self.id} .select-view-kind-button")))

  if self.kindSwitchDropDownList.isNil:
    self.kindSwitchDropDownList =
      cast[Element](jq(cstring(&"#trace-{self.id} .kind-dropdown-menu")))

  var kindSelectorClass = cstring"select-view-kind-button"
  var dropdownClass = cstring"kind-dropdown-menu"
  if self.chart.kindSelectorIsClicked:
    kindSelectorClass = kindSelectorClass & cstring" active"
  else:
    dropdownClass = dropdownClass & cstring" hidden"

  if not self.kindSwitchButton.isNil:
    self.kindSwitchButton.setAttribute(
      cstring"class",
      cstring(fmt"dropdown-toggle {kindSelectorClass}"))
    self.kindSwitchButton.innerHTML =
      ($self.chart.viewKind)[4..^1].toLowerAscii().cstring

  if not self.kindSwitchDropDownList.isNil:
    self.kindSwitchDropDownList.setAttribute(cstring"class", dropdownClass)

proc traceChartKindSwitchDom(self: TraceComponent): Node =
  let chart = self.chart
  var kindSelectorClass = cstring"select-view-kind-button"
  var dropdownClass = cstring"kind-dropdown-menu"

  if not chart.kindSelectorIsClicked:
    dropdownClass = dropdownClass & cstring" hidden"
  else:
    kindSelectorClass = kindSelectorClass & cstring" active"

  result = traceDiv(cstring"select-view-kind")
  result.setAttribute(cstring"tabindex", cstring"0")
  # A press on the selector or on one of its kinds is routed
  # (Input-Routing-And-Keymaps.md §5.1): each carries its operation and the
  # procedure that performs it there (`bindElementOperation`). A press on a
  # kind is the kind's, not also the selector's, so choosing one closes the
  # list itself.
  bindPressOperation(result.toJs, "trace-chart.toggle-kinds",
    proc(p: PressInfo) =
      chart.kindSelectorIsClicked = not chart.kindSelectorIsClicked
      self.refreshTraceChartKindSwitch())
  result.addEventListener(cstring"blur", proc(ev: Event) =
    chart.kindSelectorIsClicked = false
    self.refreshTraceChartKindSwitch()
  )

  let button = traceDiv(cstring(fmt"dropdown-toggle {kindSelectorClass}"))
  button.setAttribute(cstring"id", cstring"dropdownMenuButton")
  let kind = ($chart.viewKind)[4..^1].toLowerAscii().cstring
  button.appendTraceText(kind)
  result.appendChild(button)

  let dropdown = traceDiv(dropdownClass)
  dropdown.addEventListener(cstring"mousedown", proc(ev: Event) =  # ir1-gate: propagation
    ev.preventDefault()
  )
  result.appendChild(dropdown)

  proc chosen() =
    chart.kindSelectorIsClicked = false
    self.refreshTraceChartKindSwitch()

  let tableItem = traceDiv(cstring"dropdown-item")
  bindPressOperation(tableItem.toJs, "trace-chart.show-table",
    proc(p: PressInfo) =
      if chart.viewKind != ViewTable:
        chart.changed = true
        chart.viewKind = ViewTable
        chart.line = nil
        chart.pie = nil
      chosen()
      chart.redraw())
  tableItem.appendTraceText(cstring"table")
  dropdown.appendChild(tableItem)

  let lineItem = traceDiv(cstring"dropdown-item")
  bindPressOperation(lineItem.toJs, "trace-chart.show-line",
    proc(p: PressInfo) =
      if chart.viewKind != ViewLine:
        chart.viewKind = ViewLine
        chart.pie = nil
        chart.changed = true
      chosen()
      chart.redraw())
  lineItem.appendTraceText(cstring"line")
  dropdown.appendChild(lineItem)

  let pieItem = traceDiv(cstring"dropdown-item")
  bindPressOperation(pieItem.toJs, "trace-chart.show-pie",
    proc(p: PressInfo) =
      if chart.viewKind != ViewPie:
        chart.viewKind = ViewPie
        chart.line = nil
        chart.changed = true
      chosen()
      chart.redraw())
  pieItem.appendTraceText(cstring"pie")
  dropdown.appendChild(pieItem)

proc traceMenuDom(self: TraceComponent): Node =
  let search = proc =
    let value = self.tracepointSearchValue()
    if not self.dataTable.context.isNil:
      self.dataTable.context.search(value).draw()

  result = traceDiv(cstring"trace-menu")

  let searchContainer = traceDiv(cstring"trace-search")
  result.appendChild(searchContainer)

  let input = document.createElement(cstring"input")
  input.setAttribute(cstring"class", cstring"ct-input-panel ct-input-search-image")
  input.setAttribute(cstring"id", cstring(fmt"trace-input-{self.id}"))
  input.setAttribute(cstring"type", cstring"text")
  input.setAttribute(cstring"placeholder", cstring"Search")
  input.addEventListener(cstring"change", proc(ev: Event) = search())
  input.addEventListener(cstring"input", proc(ev: Event) = search())
  searchContainer.appendChild(input)

  let buttonsContainer = traceDiv(cstring"trace-buttons-container")
  result.appendChild(buttonsContainer)

  let runButton = document.createElement(cstring"button")
  runButton.setAttribute(cstring"class", cstring"ct-button-image-md-tertiary")
  runButton.setAttribute(cstring"id", cstring"trace-run-button")
  runButton.addEventListener(cstring"click", proc(ev: Event) =
    runTracepoints(self.data)
  )
  runButton.setAttribute(cstring"title", cstring"Run tracepoints (Ctrl+Enter)")
  buttonsContainer.appendChild(runButton)

  buttonsContainer.appendChild(self.traceChartKindSwitchDom())

  let hamburgerContainer = traceDiv(cstring"hamburger-dropdown-container")
  buttonsContainer.appendChild(hamburgerContainer)

  let hamburgerButton = document.createElement(cstring"button")
  hamburgerButton.setAttribute(cstring"class", cstring"ct-button-image-md-tertiary")
  hamburgerButton.setAttribute(cstring"id", cstring"hamburger-dropdown")
  hamburgerButton.setAttribute(cstring"title", cstring"Tracepoint options")
  hamburgerButton.setAttribute(cstring"tabindex", cstring"0")
  hamburgerButton.addEventListener(cstring"click", proc(ev: Event) =
    self.toggleHamburger()
  )
  hamburgerButton.addEventListener(cstring"blur", proc(ev: Event) =
    self.closeHamburger()
  )
  hamburgerContainer.appendChild(hamburgerButton)

  # Preserve hamburger dropdown visibility across trace DOM rebuilds.  The
  # `data.redraw()` path tears down and re-creates this subtree via
  # `refreshTraceViewZoneDom`; without honouring `self.toggleState` here the
  # menu would snap shut on every redraw, breaking interactions that depend
  # on it being open (e.g. the toggle button click in
  # `TraceLogPanel.clickToggleButton`).
  let dropdownClass =
    if self.toggleState:
      cstring"dropdown-list"
    else:
      cstring"dropdown-list hidden"
  let dropdown = traceDiv(dropdownClass)
  dropdown.addEventListener(cstring"mousedown", proc(ev: Event) =  # ir1-gate: propagation
    ev.preventDefault()
  )
  hamburgerContainer.appendChild(dropdown)

  let listContainer = traceDiv(cstring"trace-dropdown-list-container")
  dropdown.appendChild(listContainer)

  let disableItem = traceDiv(cstring"trace-disable dropdown-list-item")
  disableItem.addEventListener(cstring"click", proc(ev: Event) =
    self.toggleTraceState()
    self.data.redraw()
  )
  # Reflect current `isDisabled` state at render time so that DOM rebuilds
  # triggered by `refreshTraceViewZoneDom` after a `data.redraw()` do not
  # revert the button label to the wrong value.  The matching toggle path
  # (refreshTrace -> enable/disableIcon) updates the same node post-toggle.
  let disableItemLabel = if self.isDisabled: cstring"Enable" else: cstring"Disable"
  disableItem.appendTraceText(disableItemLabel)
  listContainer.appendChild(disableItem)

  let minimizeItem = traceDiv(cstring"trace-minimize dropdown-list-item")
  minimizeItem.addEventListener(cstring"click", proc(ev: Event) =
    self.editorUI.toggleTrace(self.name, self.line)
  )
  minimizeItem.appendTraceText(cstring"Hide")
  listContainer.appendChild(minimizeItem)

  let closeItem = traceDiv(cstring"trace-close dropdown-list-item")
  closeItem.addEventListener(cstring"click", proc(ev: Event) =
    self.closeTrace()
  )
  closeItem.appendTraceText(cstring"Delete")
  listContainer.appendChild(closeItem)

# proc doNotDoAnything(monacoEditor: MonacoEditor, editor: EditorViewComponent) =
#   discard

# proc insertNewLine(monacoEditor: MonacoEditor, editor: EditorViewComponent) =
#   monacoEditor.insertTextAtCurrentPosition("\n")

proc renderEditDom(self: TraceComponent): Node =
  result = traceDiv(cstring"edit")
  result.setAttribute(cstring"id", self.selectorId)
  result.appendTraceText(if self.source.isNil: cstring"" else: self.source)

func traceLine(line: int): cstring =
  cstring($line)

# const RESULT_HEIGHT = 10

proc expandWithEnter*(self: TraceComponent, newHeight: int) =
  self.updateViewZoneHeight(newHeight + TRACE_EDITOR_EXTRA_HEIGHT_PX + self.traceResultsPanelHeight() + TRACE_VIEWZONE_EXTRA_HEIGHT_PX)

const TraceMonacoMountMaxAttempts = 200
const TraceMonacoMountRetryMs = 25

proc nodeIsConnected(node: Node): bool {.importjs: "Boolean(#.isConnected)".}

proc traceSourceValue(self: TraceComponent): cstring =
  if self.source.isNil:
    self.source = cstring""
  self.source

proc traceEditorTheme(self: TraceComponent): cstring =

  if not self.editorUI.isNil and not self.editorUI.monacoEditor.isNil:
    result = self.editorUI.monacoEditor.getCurrentMonacoTheme()
    if result.len > 0: return
    return monacoThemeName(self.data.config.theme)

  let active = self.data.services.editor.active
  if not active.isNil and active.len > 0 and self.data.ui.editors.hasKey(active):
    let activeEditor = self.data.ui.editors[active]
    if not activeEditor.isNil and not activeEditor.monacoEditor.isNil:
      result = activeEditor.monacoEditor.getCurrentMonacoTheme()
      if result.len > 0: return
      return monacoThemeName(self.data.config.theme)

  cstring""

proc traceEditorHost(self: TraceComponent): Element =
  self.ensureEdit()

  if not self.viewZone.isNil:
    let root = cast[Node](self.viewZone.domNode)
    if not root.isNil:
      let host = cast[Node](root.findNodeInElement(cstring(&"#{self.selectorId}")))
      if not host.isNil and nodeIsConnected(host):
        return cast[Element](host)
    return nil

  let host = cast[Node](document.getElementById(self.selectorId))
  if not host.isNil and nodeIsConnected(host):
    return cast[Element](host)

proc hostHasMonacoDom(host: Element): bool =
  not host.isNil and not cast[Node](host).findNodeInElement(cstring".monaco-editor").isNil

proc traceEditorVirtualPath(self: TraceComponent): string =
  ## Derive a virtual file path carrying the host file's language extension so
  ## `SharedEditor` runs the real Monarch/lexical tokenizer and applies regular
  ## syntax highlighting inside the inline tracepoint editor.
  if not self.editorUI.isNil and not self.editorUI.name.isNil:
    let name = $self.editorUI.name
    let dot = name.rfind('.')
    let slash = max(name.rfind('/'), name.rfind('\\'))
    if dot > slash and dot < name.len - 1:
      return "tracepoint" & name[dot .. ^1].toLowerAscii()
  if not self.editorUI.isNil:
    let extName = $getExtension(self.editorUI.lang)
    if extName.len > 0:
      return "tracepoint." & extName.toLowerAscii()
    let cLang = toCLang(self.editorUI.lang)
    let ext = case cLang
      of "noir": ".nr"
      of "rust": ".rs"
      of "nim": ".nim"
      of "python": ".py"
      of "javascript": ".js"
      of "typescript": ".ts"
      of "ruby": ".rb"
      of "cpp": ".cpp"
      of "c": ".c"
      of "go": ".go"
      of "java": ".java"
      of "solidity": ".sol"
      else: ""
    if ext.len > 0:
      return "tracepoint" & ext
  ""

proc hostEditorLineText(editor: MonacoEditor; line1: int): string =
  var res: cstring = cstring""
  {.emit: """
  try {
    const m = `editor` && typeof `editor`.getModel === 'function' ? `editor`.getModel() : null;
    if (m && typeof m.getLineCount === 'function' && `line1` >= 1 && `line1` <= m.getLineCount()) {
      `res` = m.getLineContent(`line1`) || '';
    }
  } catch (_) {}
  """.}
  $res

proc leadingIndentCols(lineText: string): int =
  for ch in lineText:
    if ch == ' ':
      inc result
    elif ch == '\t':
      result += 4
    else:
      break

proc traceTargetIndentCols(self: TraceComponent): int =
  if self.editorUI.isNil or self.editorUI.monacoEditor.isNil:
    return 0
  let ed = self.editorUI.monacoEditor
  let curLine = hostEditorLineText(ed, self.line)
  let trimmed = curLine.strip()
  if trimmed.len > 0:
    result = leadingIndentCols(curLine)
    if trimmed.endsWith("{") or trimmed.endsWith(":"):
      let nextLine = hostEditorLineText(ed, self.line + 1)
      if nextLine.strip().len > 0:
        result = max(result, leadingIndentCols(nextLine))
      else:
        result += 4
  else:
    let nextLine = hostEditorLineText(ed, self.line + 1)
    if nextLine.strip().len > 0:
      result = leadingIndentCols(nextLine)
    elif self.line > 1:
      result = leadingIndentCols(hostEditorLineText(ed, self.line - 1))

proc traceHostGutterMetrics(self: TraceComponent): tuple[gutterPx, sepLeftPx, contentLeftPx: int] =
  result = (0, 0, 0)
  if self.editorUI.isNil or self.editorUI.monacoEditor.isNil:
    return
  let ed = self.editorUI.monacoEditor
  var gutterPx = 0
  var sepLeftPx = 0
  var baseContentLeft = 0
  var charW = 0.0
  {.emit: """
  try {
    const li = (typeof `ed`.getLayoutInfo === 'function')
      ? `ed`.getLayoutInfo()
      : (`ed`.config && `ed`.config.layoutInfo ? `ed`.config.layoutInfo : null);
    if (li) {
      `baseContentLeft` = Math.round(Number(li.contentLeft) || 0);
      `gutterPx` = Math.round(Number(li.gutterPx) || Math.max(0, `baseContentLeft` - 10));
      `sepLeftPx` = Math.round(Number(li.separatorLeftPx) || Math.max(0, `gutterPx` - 16));
      `charW` = Number(li.charWidth) || 0;
    }
  } catch (_) {}
  """.}
  if charW <= 0.0:
    charW = float(self.data.ui.fontSize) * 0.6
  let indentCols = self.traceTargetIndentCols()
  let indentPx = int(float(indentCols) * charW + 0.5)
  result = (
    gutterPx: gutterPx,
    sepLeftPx: sepLeftPx,
    contentLeftPx: (if baseContentLeft > 0: baseContentLeft + indentPx else: 0)
  )

proc mountMonacoEditor(self: TraceComponent): bool =
  if traceInEditState(self.editorUI):
    return false
  let editorHost = self.traceEditorHost()
  if editorHost.isNil:
    return false

  if not self.monacoEditor.isNil:
    if hostHasMonacoDom(editorHost):
      return true

    let currentValue = self.monacoEditor.getValue()
    if not currentValue.isNil:
      self.source = currentValue
    try:
      self.monacoEditor.dispose()
    except:
      discard
    self.monacoEditor = nil

  let theme = self.traceEditorTheme()
  if theme.len == 0:
    return false

  try:
    let documentTmp = domWindow.document
    let overflowHost = documentTmp.createElement("div")
    overflowHost.className = cstring("monaco-editor")
    documentTmp.body.appendChild(overflowHost)

    editorHost.innerHTML = cstring""
    let traceLang =
      if not self.editorUI.isNil: cstring(toCLang(self.editorUI.lang))
      else: cstring""
    let tracePath = self.traceEditorVirtualPath()
    let hostMetrics = self.traceHostGutterMetrics()
    let traceOpts = cast[JsObject](MonacoEditorOptions(
      value: self.traceSourceValue(),
      language: traceLang,
      theme: theme,
      readOnly: false,
      automaticLayout: true,
      lineNumbers: traceLine,
      folding: false,
      glyphMargin: false,
      fontSize: data.ui.fontSize,
      fontFamily: codeFontFamily(data.ui),
      minimap: js{ enabled: false },
      overflowWidgetsDomNode: overflowHost,
      fixedOverflowWidgets: true
    ))
    if hostMetrics.gutterPx > 0:
      traceOpts["ctFixedGutterPx"] = hostMetrics.gutterPx
    if hostMetrics.sepLeftPx > 0:
      traceOpts["ctFixedSeparatorLeftPx"] = hostMetrics.sepLeftPx
    if hostMetrics.contentLeftPx > 0:
      traceOpts["ctFixedContentLeftPx"] = hostMetrics.contentLeftPx
    # Monaco, or the shared editor under the developer setting
    # `sharedEditor` (`editor_surface`).
    let editor = cast[MonacoEditor](createEditorSurface(
      cast[JsObject](editorHost),
      traceOpts,
      data.config, tracePath, data.ui.fontSize, $codeFontFamily(data.ui),
      darkTheme = $theme != "codetracerWhite", embeddedField = true))
    self.monacoEditor = editor
  except:
    cerror "trace: create monaco editor: " & getCurrentExceptionMsg()
    self.monacoEditor = nil
    return false

  # focus trace monaco editor text area after delay
  self.focusTraceEditor()

  # add trace monaco editor to the register
  # TODO: Find a better way when using extension
  self.data.ui.traceMonacoEditors.add(self.monacoEditor)
  self.monacoEditor.onMouseWheel(proc(e: js) =
    e.preventDefault()
  )
  # subscribe to trace monaco editor change event
  self.monacoEditor.onDidChangeModelContent(proc (event: JsObject) =
    self.error = nil
    self.saveSource()

    let code = self.monacoEditor.getValue()
    let lineCount = code.split("\n").len()

    if self.lineCount != lineCount:
      self.lineCount = lineCount
      self.expandWithEnter(self.traceEditorContentHeight())

    setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
      if not self.monacoEditor.isNil and not self.monacoEditor.hasTextFocus():
        self.focusTraceEditor()
    , 0, self)
  )

  self.monacoMountScheduled = false
  self.monacoMountAttempts = 0
  true

proc retryMountTraceMonacoEditor(self: TraceComponent) {.cdecl.} =
  if self.mountMonacoEditor():
    return

  inc self.monacoMountAttempts
  if self.monacoMountAttempts <= TraceMonacoMountMaxAttempts:
    setTimeoutWithArg(retryMountTraceMonacoEditor, TraceMonacoMountRetryMs, self)
  else:
    self.monacoMountScheduled = false
    cerror cstring("trace: failed to mount monaco editor for " & $self.selectorId)

proc ensureMonacoEditor(self: TraceComponent) =
  # check if trace has a monaco editor
  if self.mountMonacoEditor():
    return

  if self.monacoMountScheduled:
    return

  self.monacoMountScheduled = true
  self.monacoMountAttempts = 0

  setTimeoutWithArg(retryMountTraceMonacoEditor, TraceMonacoMountRetryMs, self)

proc resizeEditorHandler(self: TraceComponent) =
  # get new monaco editor config
  self.editorUI.monacoEditor.config = getConfiguration(self.editorUI.monacoEditor)
  self.resizeTraceHandler()

proc setEditorResizeObserver(self: TraceComponent) =
  let activeEditor = "\"" & self.data.services.editor.active & "\""
  let editorDom = jq(cstring(fmt"[data-label={activeEditor}]"))
  # `jq` (document.querySelector) returns null when no element carries the
  # active editor's `data-label` — e.g. when a tracepoint is created before
  # the editor component DOM has been mounted/labelled, or when the active
  # editor path contains characters that do not round-trip through the
  # attribute selector.  Calling `ResizeObserver.observe(null)` throws a
  # `TypeError` ("parameter 1 is not of type 'Element'"), which aborts
  # `toggleTrace`/`finishTraceDomMount` and leaves the TRACEPOINT panel
  # unmounted.  Skip wiring the observer in that case — `finishTraceDomMount`
  # re-invokes this proc on later mounts (it is gated on `resizeObserver`
  # being nil), so the observer is installed once the editor DOM exists.
  if editorDom.isNil:
    return
  let resizeObserver = createResizeObserver(proc(entries: seq[Element]) =
    for entry in entries:
      setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
        resizeEditorHandler(self)
      , 100, self)
  )

  resizeObserver.observe(cast[Node](editorDom))

  self.resizeObserver = resizeObserver

proc traceViewZoneBaseDom(self: TraceComponent): Node =
  ## Direct DOM shell shared by Monaco trace view zones and extension hosts.
  ## `renderTraceDom` appends the direct tracepoint editor/results subtree
  ## below this shell.
  result = document.createElement(cstring"div")
  result.setAttribute(cstring"id", cstring(fmt"trace-{self.id}"))
  result.setAttribute(cstring"class", cstring"trace")
  result.setAttribute(cstring"data-ct-full-width", cstring"1")

  let editorHost = document.createElement(cstring"div")
  editorHost.setAttribute(cstring"id", cstring(fmt"trace-editor-{self.id}"))
  result.appendChild(editorHost)

proc renderTraceDom*(self: TraceComponent): Node =
  ## Render the inline tracepoint editor/results subtree directly for Monaco
  ## view zones and extension tracepoint hosts.
  self.ensureEdit()
  self.ensureChart()

  result = traceDiv()

  let traceMain = traceDiv(cstring"trace-main")
  traceMain.addEventListener(cstring"click", proc(ev: Event) =
    ev.stopPropagation()
    if self.data.ui.activeFocus != self:
      self.data.ui.activeFocus = self
  )
  result.appendChild(traceMain)

  let chevron = traceDiv(cstring"trace-chevron")
  chevron.appendChild(traceDiv(cstring"trace-chevron-arrow"))
  traceMain.appendChild(chevron)

  let editorInfo = traceDiv(cstring"editor-info")
  traceMain.appendChild(editorInfo)

  let editorTextarea = traceDiv(cstring(fmt"editor-textarea editor-textarea-width-{$self.editorWidth}"))
  editorTextarea.applyStyle(style(StyleAttr.height, cstring(fmt"{self.traceEditorHeight()}px")))
  editorInfo.appendChild(editorTextarea)

  # Preserve the disabled-overlay visibility across `refreshTraceViewZoneDom`
  # rebuilds: when the user toggles the tracepoint off, `toggleTraceState`
  # flips `self.isDisabled` and `refreshTrace` removes the `hidden` class,
  # but the subsequent `data.redraw()` re-runs `renderTraceDom`, recreating
  # this node from scratch.  Without the conditional class below the overlay
  # would always come back hidden after every redraw, defeating the toggle.
  let disabledOverlayClass =
    if self.isDisabled:
      cstring"trace-disabled-overlay tracepoint-overlay"
    else:
      cstring"trace-disabled-overlay tracepoint-overlay hidden"
  let disabledOverlay = traceDiv(disabledOverlayClass)
  let disabledOverlayContent = traceDiv(cstring"trace-overlay")
  disabledOverlayContent.appendTraceText(cstring"Tracepoint is disabled")
  disabledOverlay.appendChild(disabledOverlayContent)
  editorTextarea.appendChild(disabledOverlay)

  editorTextarea.appendChild(traceDiv(cstring"editor-textarea-empty-header"))
  editorTextarea.appendChild(self.renderEditDom())

  let editorTraces = traceDiv(cstring"editor-traces")
  editorInfo.appendChild(editorTraces)
  editorTraces.appendChild(self.traceMenuDom())

  let traceView = traceDiv(cstring"trace-view")
  traceView.appendChild(self.traceChartDom())
  editorTraces.appendChild(traceView)

  let resultsOverlay = traceDiv(cstring"trace-results-overlay tracepoint-overlay")
  let resultsOverlayContent = traceDiv(cstring"trace-overlay")
  resultsOverlayContent.appendTraceText(cstring"Press Ctrl+Enter to run the trace.")
  resultsOverlay.appendChild(resultsOverlayContent)
  editorTraces.appendChild(resultsOverlay)

  let traceModal = traceDiv(cstring"trace-modal")
  traceModal.setAttribute(cstring"id", cstring(fmt"trace-modal-window-{self.line}"))
  traceMain.appendChild(traceModal)

  let closeButton = document.createElement(cstring"button")
  # The panel close × (D-54): the shared icon-button size plus `ct-panel-close`.
  closeButton.setAttribute(cstring"class",
    cstring"ct-button-image-sm-secondary ct-panel-close modal-close-button")
  closeButton.setAttribute(cstring"title", cstring"Close")
  closeButton.addEventListener(cstring"click", proc(ev: Event) =
    document.getElementById(cstring(fmt"modal-content-{self.line}")).style.display = "none"
    document.getElementById(cstring(fmt"trace-modal-window-{self.line}")).style.display = "none"
  )
  traceModal.appendChild(closeButton)

  let modalContent = traceDiv()
  modalContent.setAttribute(cstring"id", cstring(fmt"modal-content-{self.line}"))
  traceModal.appendChild(modalContent)

proc finishTraceDomMount(self: TraceComponent)

proc appendTraceViewZoneDomContent(self: TraceComponent) =
  self.viewZone.domNode.appendChild(self.renderTraceDom())

proc refreshTraceViewZoneDom*(self: TraceComponent) =
  ## Rebuild the tracepoint's view-zone DOM from scratch.
  ##
  ## Destructive by design — only call it when there is nothing live to
  ## preserve (`traceResultsDomMounted() == false`); `editorAfterRedraw`
  ## dispatches on `traceRedrawAction` to make that choice (#566).
  if self.viewZone.isNil or self.viewZone.domNode.isNil or
      not self.viewZone.domNode.isConnected.to(bool):
    return
  # The old DataTables instance is about to lose its table element; tear it
  # down first so `renderTableResults` will build a new one afterwards.
  self.releaseDataTable()
  self.viewZone.domNode.innerHTML = cstring""
  self.appendTraceViewZoneDomContent()
  self.finishTraceDomMount()
  # `traceChartTableDom` creates the results container as `chart-table hidden`
  # and `finishTraceDomMount` never un-hides it — `refreshTrace` is the only
  # code that does, and it is also what re-creates the DataTable. Without this
  # a rebuilt tracepoint showed its editor and menu but no results grid.
  self.refreshTrace()

proc bindTraceDomRefs(self: TraceComponent) =
  self.searchInput =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .trace-search")
    ))
  self.traceViewDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .trace-view")
    ))
  self.hamburgerButton =
    cast[Element](jq(
      cstring(&"#trace-{self.id} #hamburger-dropdown")
    ))
  self.hamburgerDropdownList =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .hamburger-dropdown-container .dropdown-list")
    ))
  self.overlayDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .trace-disabled-overlay")
    ))
  self.resultsOverlayDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .trace-results-overlay")
    ))
  self.kindSwitchButton =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .select-view-kind-button")
    ))
  self.kindSwitchDropDownList =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .kind-dropdown-menu")
    ))
  self.chartTableDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .chart-table")
    ))

  if not self.chartTableDom.isNil:
    self.dataTable.footerDom =
      cast[Element](self.chartTableDom.findNodeInElement(".data-tables-footer"))

  self.chartLineDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .chart-line")
    ))

  self.chartPieDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} .chart-pie")
    ))

  self.runTraceButtonDom =
    cast[Element](jq(
      cstring(&"#trace-{self.id} #trace-run-button")
    ))

proc finishTraceDomMount(self: TraceComponent) =
  self.bindTraceDomRefs()

  setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
    self.refreshTraceComponentLayout()
    self.focusTraceEditorAfterLayout()
  , 0, self)

  if self.resizeObserver.isNil:
    self.setEditorResizeObserver()

  self.ensureMonacoEditor()
  self.expanded = true
  self.focusTraceEditorAfterLayout()



const TOGGLE_REPEAT_TIME_LIMIT = 100i64

proc resizeTraceHandler*(self: TraceComponent) =
  let traceMain = document.getElementById(cstring(fmt"trace-{self.id}"))
  if traceMain.isNil:
    return

  self.syncTraceResultsHeight()
  self.applyTraceDomLayout()

proc refreshTraceComponentLayout*(self: TraceComponent) =
  self.syncTraceResultsHeight()

  if self.expanded and not self.viewZone.isNil:
    self.updateViewZoneHeight(self.traceViewZoneHeight())
  else:
    self.applyTraceDomLayout()

  self.refreshTraceTableLayout()
  setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
    self.refreshTraceTableLayout()
  , 0, self)
  setTimeoutWithArg(proc(self: TraceComponent) {.cdecl.} =
    self.refreshTraceTableLayout()
  , 50, self)

proc refreshTraceTableLayout*(self: TraceComponent) =
  if self.dataTable.isNil or self.dataTable.context.isNil:
    return

  self.dataTable.resizeTable()
  self.dataTable.updateTableFooter()

proc togglePoint*(trace: TraceComponent) =
  if trace.viewZone.isNil:
    trace.syncTraceResultsHeight()
    # create trace base dom Node
    let traceNode = trace.traceViewZoneBaseDom()

    # config new view zone in monaco editor
    trace.viewZone = js{
      afterLineNumber: trace.line,
      heightInPx: trace.traceViewZoneHeight(),
      domNode: traceNode
    }

    # add configured zone
    # tabInfo.monacoEditor.changeViewZones do (view: js):
    #   trace.zoneId = cast[int](view.addZone(trace.viewZone))

    trace.finishTraceDomMount()

proc hideTraceViewZoneForEditMode*(self: TraceComponent) =
  ## Temporarily unmount the tracepoint's editor + results view zone while the
  ## user is in Edit mode, preserving `self.expanded`, `self.source`, and
  ## tracepoint metadata so returning to Debug mode restores it cleanly.
  if self.isNil or self.viewZone.isNil:
    return
  if not self.monacoEditor.isNil:
    let currentValue = self.monacoEditor.getValue()
    if not currentValue.isNil:
      self.source = currentValue
    try:
      self.monacoEditor.dispose()
    except:
      discard
    for i, me in self.data.ui.traceMonacoEditors:
      if me == self.monacoEditor:
        delete(self.data.ui.traceMonacoEditors, i..i)
        break
    self.monacoEditor = nil
  self.releaseDataTable()
  if not self.editorUI.isNil and not self.editorUI.tabInfo.isNil and
     not self.editorUI.tabInfo.monacoEditor.isNil and self.zoneId != 0:
    try:
      removeMonacoViewZone(self.editorUI.tabInfo.monacoEditor, self.zoneId)
    except:
      discard
  self.viewZone = nil
  self.zoneId = 0

proc restoreTraceViewZoneAfterEditMode*(self: TraceComponent) =
  ## Remount an expanded tracepoint's view zone after leaving Edit mode.
  if self.isNil or not self.expanded or not self.viewZone.isNil:
    return
  if self.editorUI.isNil or traceInEditState(self.editorUI):
    return
  if self.editorUI.tabInfo.isNil or self.editorUI.tabInfo.monacoEditor.isNil:
    return
  self.syncTraceResultsHeight()
  let traceNode = self.traceViewZoneBaseDom()
  if self.usesExpandedTraceResults():
    cast[Element](traceNode).setAttribute(cstring"data-ct-full-width", cstring"1")
  self.viewZone = js{
    afterLineNumber: self.line,
    heightInPx: self.traceViewZoneHeight(),
    domNode: traceNode
  }
  self.zoneId = addMonacoViewZone(self.editorUI.tabInfo.monacoEditor, self.viewZone)
  self.appendTraceViewZoneDomContent()
  self.finishTraceDomMount()
  self.refreshTrace()
  self.refreshTraceComponentLayout()

proc toggleTrace*(editorUI: EditorViewComponent, name: cstring, line: int) =
  if traceInEditState(editorUI):
    return
  let newTime = now()

  if editorUI.lastTraceToggleTime > 0 and
      newTime - editorUI.lastTraceToggleTime <= TOGGLE_REPEAT_TIME_LIMIT:
    editorUI.api.warnMessage(cstring(&"no toggleTrace on line {line}: happens before limit"))
    return

  editorUI.lastTraceToggleTime = newTime

  if line == -1:
    return

  # create trace component if there is not any
  if not editorUI.traces.hasKey(line):
    discard makeTraceComponent(editorUI.data, editorUI, name, line)

  # get the trace ui component
  var trace = editorUI.traces[line]

  # get the position of monaco's cursor
  let tracePosition = editorUI.monacoEditor.getPosition()

  # set the chevron position at the location that user opens the trace
  trace.chevronPosition =
    editorUI.monacoEditor.getOffsetForColumn(
      tracePosition.lineNumber,
      tracePosition.column
    )

  var tabInfo = editorUI.tabInfo

  if tabInfo.isNil:
    return

  # Ensure the line is visible in the editor before creating the view zone
  # This is critical because Monaco hides view zones for lines outside the visible viewport
  editorUI.monacoEditor.revealLineInCenterIfOutsideViewport(line, Immediate)

  if trace.viewZone.isNil:
    trace.syncTraceResultsHeight()
    # create trace base dom Node
    let traceNode = trace.traceViewZoneBaseDom()

    # config new view zone in monaco editor
    trace.viewZone = js{
      afterLineNumber: line,
      heightInPx: trace.traceViewZoneHeight(),
      domNode: traceNode
    }

    trace.zoneId = addMonacoViewZone(tabInfo.monacoEditor, trace.viewZone)

    # The tracepoint is held from here on, so it is a row of the
    # Breakpoints & Tracepoints pane before anything is run (codetracer#886).
    trace.declarePointRow(trace.tracepoint.expression)

    # render current trace component
    trace.appendTraceViewZoneDomContent()
    trace.finishTraceDomMount()

    return

  # check if trace is expanded
  if not trace.expanded:
    # expand the trace
    trace.expanded = true
    trace.syncTraceResultsHeight()
    trace.viewZone.heightInPx = trace.traceViewZoneHeight()

    trace.zoneId = addMonacoViewZone(tabInfo.monacoEditor, trace.viewZone)

    setTimeoutWithArg(proc(trace: TraceComponent) {.cdecl.} =
      resizeEditorHandler(trace)
      trace.focusTraceEditorAfterLayout()
    , 100, trace)
  else:
    # shrink the trace and sace its source
    trace.expanded = false
    # trace.hamburgerIsClicked = false
    trace.saveSource()

    # remove trace view zone from monaco editor
    removeMonacoViewZone(tabInfo.monacoEditor, trace.zoneId)

  editorUI.data.redraw()
  data.ui.activeFocus = trace

method onCompleteMove*(self: TraceComponent, response: MoveState) {.async.} =
  # Feed the same position into the parallel ViewModel store.
  initTimelineVM()
  syncTimelineDebuggerPosition(self.ownPaneStore(),
    response.location.rrTicks,
    response.location.path,
    response.location.line,
    response.location.sourceGeneration,
    response.location.sourceDigest)

  self.location = response.location
  # TODO: For now find a better way when in extension
  # self.editorUI.updateLineNumbersOnly()

method onError*(self: TraceComponent, error: DebuggerError) {.async.} =
  if error.kind == ErrorTracepoint:
    if self.name == error.path and self.line == error.line:
      self.error = error
      self.data.redraw()

method register*(self: TraceComponent, api: MediatorWithSubscribers) =
  self.api = api
  api.subscribe(CtCompleteMove, proc(kind: CtEventKind, response: MoveState, sub: Subscriber) =
    if not traceInEditState(self.editorUI):
      self.ensureMonacoEditor()
    discard self.onCompleteMove(response)
  )
  api.subscribe(CtUpdatedTable, proc(kind: CtEventKind, response: CtUpdatedTableResponseBody, sub: Subscriber) =
    discard self.onUpdatedTable(response)
  )
  api.subscribe(CtUpdatedTrace, proc(kind: CtEventKind, response: TraceUpdate, sub: Subscriber) =
    discard self.onUpdatedTrace(response)
  )
  api.subscribe(CtTracepointResults, proc(kind: CtEventKind, response: TracepointResultsAggregate, sub: Subscriber) =
    discard self.onTracepointResultsAggregate(response)
  )
  api.subscribe(CtEventKind.TracepointLocals, proc(kind: CtEventKind, response: TraceValues, sub: Subscriber) =
    discard self.onTracepointLocals(response)
  )
  api.emit(InternalLastCompleteMove, EmptyArg())

proc closeTrace*(self: TraceComponent) =
  if self.isRan:
    self.api.emit(CtTracepointDelete, TracepointId(id: self.id))

  if self.editorUI.tabInfo.isNil:
    return

  # remove editor view zone
  removeMonacoViewZone(self.editorUI.tabInfo.monacoEditor, self.zoneId)

  # Every caller of `closeTrace` deletes the tracepoint (the line's "Delete
  # tracepoint", the editor's own "Delete", `editor.delete-tracepoint`, a
  # re-record's clean-up), so its row and its hits go, run or not
  # (codetracer#886; point-list/tracepoint-rows-beside-breakpoints). Dismissing
  # the editor without deleting is "Hide" (`toggleTrace`), which keeps the row
  # and what a run found.
  let store = self.ownPaneStore()
  if not store.isNil:
    discard store.deleteDeclaredTracepoint($self.name, self.line,
                                           sweptHits(self.tracepoint.results))

  # remove trace component from the editor register
  discard jsDelete(self.editorUI.traces[self.line])

  # remove monaco editor
  for i, me in self.data.ui.traceMonacoEditors:
    if me == self.monacoEditor:
      delete(data.ui.traceMonacoEditors, i..i)
      break

  #remove trace component from componentMapping register
  if self.data.ui.componentMapping[Content.Trace].hasKey(self.id):
    discard jsDelete(
      self.data.ui.componentMapping[Content.Trace][self.id]
    )

  self.data.redraw()


# ---------------------------------------------------------------------------
# A REFUSED RUN MUST STOP THE PANE CLAIMING IT IS LOADING
#
# `runTracepoints` sets `isLoading` before sending `ct/run-tracepoints` and
# clears it in exactly two places: `onUpdatedTrace` and
# `onTracepointResultsAggregate`. A run the backend REFUSES emits neither —
# it answers `success: false` and stops — so `isLoading` stayed true and
# `refreshTrace` painted "Loading..." over the results panel forever. The
# user saw a spinner for a request that was over before it started.
#
# ## THIS IS NOT A TIMEOUT, and it must not become one
#
# A pane that gave up after N seconds would show the same thing whether the
# backend refused instantly or is still working — the exact ambiguity this
# change removes, at a smaller scale. Nothing here counts time. The arm
# fires on the REFUSAL ITSELF, so a slow-but-live run is untouched and keeps
# its spinner for as long as it genuinely takes.
#
# `tracepointError` is reused rather than a new field added: it is already
# the pane's channel for "this tracepoint has something to say instead of
# results", already rendered by `showErrorMessage` as `.trace-error`, and
# already cleared on the next run by `runTracepoints`. A second, parallel
# error field would have needed its own clearing rule and would eventually
# have disagreed with this one.
proc reportTracepointRunFailure(outcome: DapRequestOutcome) =
  if outcome.command != cstring"ct/run-tracepoints" and
     outcome.command != cstring"ct/setup-trace-session":
    return
  if data.isNil or data.ui.componentMapping[Content.Trace].isNil:
    return
  let text = requestFailureText(outcome)
  for id, component in data.ui.componentMapping[Content.Trace]:
    let trace = TraceComponent(component)
    # ONLY THE PANES THAT WERE ACTUALLY WAITING. A tracepoint that was not
    # part of this run has nothing to correct, and overwriting its results
    # with someone else's failure would be a new way of lying.
    if trace.isNil or not trace.isLoading:
      continue
    trace.isLoading = false
    if not trace.tracepoint.isNil:
      trace.tracepoint.tracepointError = text
    trace.refreshTrace()

onCtRequestFailed(reportTracepointRunFailure)
