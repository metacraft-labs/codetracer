## Event Log pane — what the desktop adds around its generic view.
##
## ---------------------------------------------------------------------------
## The pane is the generic view (``viewmodel/views/isonim_event_log_view.nim``)
## over the session's ``EventLogVM``, mounted by the panel host
## (``ui/panel_host``) into the container GoldenLayout creates. The host
## measures the rows the pane shows and the ViewModel asks the engine for
## them (``ct/event-load``), with the search, the order and the kind filter;
## the ViewModel follows the debugger, so a move marks the current event.
##
## This module is the desktop's half of the pane, installed as the panel
## host's decorator for ``Content.EventLog``:
##
## * the Filter drop-down (``#category-image``): the event kinds by tag, with
##   the "Trace events" and "Recorded events" presets — a selection the
##   ViewModel carries (``EventLogVM.selectedKinds``);
## * a right click on an event opens its text in an editor view;
## * a tracepoint run's results reach the log: the engine merges their
##   trace-log rows into it, and the pane asks for its window again.
##
## The ``EventLogComponent`` keeps its identity for the layout, the focus
## routing and the keyboard.
## ---------------------------------------------------------------------------

import
  ui_imports,
  ../[ types, communication ]

import std/options
from ../viewmodel/store/types as vmtypes import EventLogRow
from ../viewmodel/viewmodels/event_log_vm import EventLogVM,
  setSelectedKinds, selectRow, doubleClickRow, reload, resetLog, eventLogText,
  EventLogColumn, setColumnWidth, resizeColumn, columnWidthEntries,
  withColumnWidths, EventLogTableName, columnResizeTarget, parseEventLogColumn,
  placeColumn, placeColumnLower,
  encodeEventLogColumns, decodeEventLogColumns
from ../viewmodel/viewmodels/omnibar_sources import parseColumnWidthLine
from ../viewmodel/session_vm import SessionViewModel
from isonim/core/signals import val, `val=`
from ./keep_in_window import keepInWindow
# Horizontal-Overflow.md §5: the cut cells, their hover and detail, and the
# column widths, through the shared model.
import ../viewmodel/views/table_overflow_dom
from ../viewmodel/views/isonim_event_log_view import columnClass,
  EventLogColumnGripAttribute, EventLogColumnOptionClass,
  EventLogColumnMoveDownOperation,
  EventLogColumnDraggingClass,
  EventLogColumnDropBeforeClass, EventLogColumnDropAfterClass
from isonim/web/dom_api import nil
from ../viewmodel/views/isonim_event_log_filter_dropdown_view import
  FilterTabRecord, FilterTagRow, FilterKindRecord, FilterDropdownCallbacks,
  FilterDropdownContainerId, mountFilterDropdownInto
import ../viewmodel/views/isonim_chronology_view
# Imported for what it registers: the desktop's Event Log has the Transactions
# table, which the embeddable SDK does not carry.
import ../viewmodel/viewmodels/transactions_chronology
when defined(js):
  import isonim/web/web_renderer
  from isonim/core/owner import createRoot
import ./panel_host
when defined(ctWasmPanes):
  import ./wasm_pane_split
import ../viewmodel/input/dom_pointer
from ./trace import onTraceResultsChanged

var sessionEventLogVM: EventLogVM
  ## The session's ``EventLogVM`` (``initEventLogVMFromSession``).

proc installEventLogSwitchProcessBridge*(onSwitch: proc(recordingId: string)) =
  ## §5.3 — give the Event Log a way to rotate the session's active
  ## recording when a boundary chip's counterpart lives in a sibling
  ## trace. Called by the renderer bootstrap right after
  ## `initEventLogVMFromSession`, mirroring how the State Pane's
  ## "Switch process" menu is wired.
  if sessionEventLogVM.isNil:
    return
  sessionEventLogVM.onSwitchProcessProc = onSwitch

proc initEventLogVMFromSession*(vm: EventLogVM) =
  ## The session's `EventLogVM` is installed: the one the panel host renders.
  sessionEventLogVM = vm

proc paneVM(): EventLogVM =
  ## The ViewModel the pane renders, or nil before the session exists.
  let session = panelSession()
  if session.isNil: nil else: session.eventLogVM

# ---------------------------------------------------------------------------
# The kind filter: event kinds by tag
# ---------------------------------------------------------------------------

const
  EVENT_LOG_KIND_NAMES: array[EventLogKind, string] = [
    "write",
    "write file",
    "write(other)",
    "read",
    "read file",
    "read(other)",
    "read dir",
    "open dir",
    "close dir",
    "socket",
    "open",
    "error",

    "trace log event",
    "messages",
    "write(stderr)",
    "exec",
    "read env",
    "write env",
    "stat",
    "create dir",
    "remove dir",
    "remove file",
    "rename",
    "change dir",
  ]
    ## The kinds' names in the Filter drop-down.

  EVENT_LOG_TAG_NAMES: array[EventTag, string] = [
    "std streams",
    "read events",
    "write events",
    "network",
    "trace",
    "file",
    "errors",
    "evm events",
    "process"
  ]

  EVENT_LOG_BUTTON_NAMES: array[EventDropDownBox, string] = [
    "Filter",
    "Trace events",
    "Recorded events",
    "_"
  ]

let kindTags: array[EventLogKind, seq[EventTag]] = [
  @[EventWrites, EventStd],   #Write
  @[EventWrites, EventFiles], #WriteFile
  @[EventWrites],             #WriteOther
  @[EventReads, EventStd],    #Read
  @[EventReads, EventFiles],  #ReadFile
  @[EventReads],              #ReadOther
  @[],                        #ReadDir
  @[],                        #OpenDir
  @[],                        #CloseDir
  @[EventNetwork],            #Socket
  @[EventFiles],              #Open
  @[EventErrorEvents],        #Error

  @[EventTrace],              #TraceLogEvent
  @[EventEvm],                #EvmEvent
  @[EventWrites, EventStd],   #WriteStderr
  @[EventProcess],            #Exec
  @[EventReads, EventProcess],  #ReadEnv
  @[EventWrites, EventProcess], #WriteEnv
  @[EventReads, EventFiles],  #Stat
  @[EventWrites, EventFiles], #CreateDir
  @[EventWrites, EventFiles], #RemoveDir
  @[EventWrites, EventFiles], #RemoveFile
  @[EventWrites, EventFiles], #Rename
  @[EventProcess],            #ChangeDir
]

var tagKinds: array[EventTag, seq[EventLogKind]]

for kind, tags in kindTags:
  for tag in tags:
    tagKinds[tag].add(kind)

type KindSelection = array[EventLogKind, bool]
  ## One flag per kind, by ordinal — `EventLogVM.selectedKinds`, whose empty
  ## selection is every kind.

proc selectionOf(vm: EventLogVM): KindSelection =
  let kinds = vm.selectedKinds.val
  for kind in EventLogKind:
    result[kind] = kinds.len == 0 or (ord(kind) < kinds.len and kinds[ord(kind)])

proc select(vm: EventLogVM; selection: KindSelection) =
  var kinds = newSeq[bool](selection.len)
  for kind, selected in selection:
    kinds[ord(kind)] = selected
  vm.setSelectedKinds(kinds)

proc allTagged(selection: var KindSelection; value: bool) =
  for tag in EventTag:
    for kind in tagKinds[tag]:
      selection[kind] = value

proc isTagSelected(selection: KindSelection; tag: EventTag): bool =
  result = true
  for kind in tagKinds[tag]:
    result = selection[kind]
    if result:
      break

proc tagState(selection: KindSelection; tag: EventTag): string =
  ## A tag's check: all of its kinds, some, or none.
  var count = 0
  for kind in tagKinds[tag]:
    if selection[kind]:
      count += 1
  if count > 0 and count == tagKinds[tag].len: "checked"
  elif count != 0: "indeterminate"
  else: "unchecked"

proc anyDeselected(selection: KindSelection): bool =
  for tag in EventTag:
    for kind in tagKinds[tag]:
      if not selection[kind]:
        return true

proc isOnlyTrace(selection: KindSelection): bool =
  for tag in EventTag:
    for kind in tagKinds[tag]:
      if selection[kind] != (tag == EventTrace):
        return false
  true

const
  RecordedEventTags = [EventReads, EventFiles, EventNetwork, EventWrites,
                       EventErrorEvents, EventProcess]
    ## The "Recorded events" preset: the kinds a recording makes.
  NonRecordedEventTags = [EventTrace, EventEvm]

proc isOnlyRecorded(selection: KindSelection): bool =
  for tag in RecordedEventTags:
    for kind in tagKinds[tag]:
      if not selection[kind]:
        return false
  for tag in NonRecordedEventTags:
    for kind in tagKinds[tag]:
      if selection[kind]:
        return false
  true

proc onlyTrace(): KindSelection =
  result.allTagged(false)
  for kind in tagKinds[EventTrace]:
    result[kind] = true

proc onlyRecorded(): KindSelection =
  result.allTagged(false)
  for tag in RecordedEventTags:
    for kind in tagKinds[tag]:
      result[kind] = true

const FilterDropdownTriggerGap = 6.0
  ## Pixels between the filter button and the menu it opens.  Mirrors
  ## `DROPDOWN_TRIGGER_GAP` in styles/components/shared_widgets.styl, which
  ## every menu positioned by CSS uses; this menu is positioned from JavaScript,
  ## so it cannot read that value.

proc isPressedDown(el: Element): bool {.importjs: "#.matches(':active')".}
  ## Whether a press (mouse button or Space) is down on `el` right now.

proc setupFilterDropdown(host: Element; vm: EventLogVM) =
  ## Wire the pane's filter button (`#category-image`) to the event-kind
  ## drop-down. The drop-down's container is appended once to the document
  ## (hidden) and placed under the button each time it opens; its content is
  ## remounted from the ViewModel's selection on every change.
  let filterBtn = host.querySelector(cstring"#category-image")
  if filterBtn.isNil:
    cwarn "event_log: the filter button is not in the pane"
    return
  var focused = false
  var openedByPress = false
    ## The list was opened by the focus that a mouse press on the button
    ## gave it, so the click that ends that same press must leave it open.

  proc showDropdown()

  proc apply(selection: KindSelection) =
    vm.select(selection)
    showDropdown()

  proc callbacks(): FilterDropdownCallbacks =
    FilterDropdownCallbacks(
      onTabClick: proc(tabIndex: int) =
        case tabIndex
        of 0: apply(onlyTrace())
        of 1: apply(onlyRecorded())
        else: discard,
      onTagToggle: proc(tagIndex: int) =
        var selection = vm.selectionOf
        let tag = EventTag(tagIndex)
        let checked = not selection.isTagSelected(tag)
        for kind in tagKinds[tag]:
          selection[kind] = checked
        apply(selection),
      onKindToggle: proc(tagIndex, kindIndex: int) =
        var selection = vm.selectionOf
        let kind = tagKinds[EventTag(tagIndex)][kindIndex]
        selection[kind] = not selection[kind]
        apply(selection),
      onToggleEnabled: proc() =
        ## Every kind on when any is off; every kind off otherwise.
        var selection = vm.selectionOf
        selection.allTagged(selection.anyDeselected)
        apply(selection))

  proc showDropdown() =
    let selection = vm.selectionOf
    var container = document.getElementById(cstring FilterDropdownContainerId)
    if container.isNil:
      # Created once; a mousedown inside it does not blur the filter button,
      # which keeps the menu open while a box is checked.
      container = document.createElement(cstring"div")
      container.setAttribute(cstring"id", cstring FilterDropdownContainerId)
      container.setAttribute(cstring"class", cstring"dropdown-container")
      container.addEventListener(cstring"mousedown", proc(e: Event) =  # ir1-gate: propagation
        e.preventDefault())
      document.body.appendChild(container)
    var rows: seq[FilterTagRow] = @[]
    for tag in EventTag:
      var kinds: seq[FilterKindRecord] = @[]
      for kind in tagKinds[tag]:
        kinds.add FilterKindRecord(
          label: EVENT_LOG_KIND_NAMES[kind],
          checkState: if selection[kind]: "checked" else: "unchecked")
      rows.add FilterTagRow(label: EVENT_LOG_TAG_NAMES[tag],
                            checkState: selection.tagState(tag),
                            kinds: kinds)
    mountFilterDropdownInto(
      cast[dom_api.Element](container),
      @[FilterTabRecord(label: EVENT_LOG_BUTTON_NAMES[OnlyTrace],
                        isSelected: selection.isOnlyTrace),
        FilterTabRecord(label: EVENT_LOG_BUTTON_NAMES[OnlyRecordedEvent],
                        isSelected: selection.isOnlyRecorded)],
      rows,
      not selection.anyDeselected,
      callbacks())
    let rect = filterBtn.getBoundingClientRect()
    container.style.position = "absolute"
    container.style.top = &"{rect.bottom + FilterDropdownTriggerGap}px"
    container.style.zIndex = "1000".cstring
    container.style.display = "block"
    # Right edge on the button's right edge, as the Columns menu beside it:
    # the button sits at the toolbar's right end since 2026-12-14 (Find event,
    # Filter, Columns), and a menu hung from its LEFT edge ran off the window.
    # Measured once shown; never past the window's left edge.
    let menuWidth = cast[Element](container).getBoundingClientRect().width
    container.style.left = &"{max(0.0, rect.right - menuWidth)}px"
    # And inside the window, as every drop-down (D-63, ui/keep_in_window):
    # this list has no shared reveal, so it asks for the check itself.
    keepInWindow(container)
    filterBtn.classList.add(cstring"open")
    filterBtn.focus()

  proc hideDropdown() =
    let container = document.getElementById(cstring FilterDropdownContainerId)
    if not container.isNil:
      container.style.display = "none"
    filterBtn.classList.remove(cstring"open")

  # ONE CLICK FLIPS THE LIST, however it was opened (Nikolay, 2026-12-14).
  # The list shows while the button holds the focus.  A mouse press focuses
  # the button (that opens the list) and its click follows; the focus that
  # Tab gives opens it with no click at all.  So the click asks whether the
  # list was ALREADY open before its own press: if so it closes it, if this
  # press opened it, it leaves it open.  `:active` tells the two apart at the
  # moment of focus: it holds only while a press is down on the button.
  # (It used to count clicks, so a list opened by Tab took two clicks to close.)
  filterBtn.addEventListener(cstring"focus", proc(e: Event) =
    focused = true
    openedByPress = isPressedDown(filterBtn)
    showDropdown())
  filterBtn.addEventListener(cstring"blur", proc(e: Event) =
    if focused:
      focused = false
      openedByPress = false
      hideDropdown())
  filterBtn.addEventListener(cstring"click", proc(e: Event) =
    if openedByPress:
      # This press opened it: leave it open.
      openedByPress = false
    elif focused:
      # Open already (a press before, Tab, or Enter / Space on the focused
      # button): close it.  The BUTTON loses the focus, not `e.target`: the
      # button holds a word and an icon, and a click lands on one of those.
      filterBtn.blur()
    else:
      showDropdown())
  # Escape closes it with every other drop-down (`views/keyboard_focus`), by
  # blurring the button: the button holds the focus while the menu is open.

# ---------------------------------------------------------------------------
# A right click opens an event's text
# ---------------------------------------------------------------------------

proc rowAtPosition(vm: EventLogVM; position: int): Option[EventLogRow] =
  let at = position - vm.store.eventLog.loadedStart.val
  let rows = vm.eventRows.val
  if at >= 0 and at < rows.len: some(rows[at]) else: none(EventLogRow)

# Enter or Space on a Columns menu row's focused handle moves the row one
# lower (Nikolay, 2026-11-02): the handle carries
# `event-log.columns.move-down`, and this is its procedure, on the pane the
# nim js shell draws and on the one the WebAssembly core draws alike (that
# pane's columns are the tab's EventLogVM's, which the core mirrors).
# `isonim_activation` turns those keys into the handle's `click()`, whose
# `detail` is 0; a mouse click's is 1 or more, and the mouse reorders by
# dragging, so it moves nothing here. Moving the row drops the focus, so the
# handle takes it back and can be pressed again.
proc clickDetailOf(ev: JsObject): int {.importjs: "((e) => (e && e.detail) || 0)(#)".}
proc columnOptionOfElement(el: JsObject): Element {.importjs:
  "((e) => (e && e.closest && e.closest('.eventLog-column-option')) || null)(#)".}
proc focusLater(el: JsObject) {.importjs:
  "((e) => setTimeout(() => { if (e && e.isConnected) e.focus(); }, 0))(#)".}

registerElementOperation(EventLogColumnMoveDownOperation, proc(p: ElementPress): bool =
  let vm = paneVM()
  if vm.isNil or clickDetailOf(p.event) != 0:
    return false
  let row = columnOptionOfElement(p.element)
  if row.isNil:
    return false
  let (known, col) = parseEventLogColumn($row.getAttribute(cstring"data-column"))
  if not known:
    return false
  discard vm.placeColumnLower(col)
  focusLater(p.element)
  true)

# A right press on a recorded event opens its text in an editor view: the
# pointer row `event-log.show-content` (K25), performed here on the row the
# key router's hit test found (`input/dom_pointer`).
registerElementOperation("event-log.show-content", proc(p: ElementPress): bool =
  let vm = paneVM()
  if vm.isNil:
    return false
  let row = vm.rowAtPosition(intAttributeOf(p.element, "data-position"))
  if row.isNone or row.get.kindId == ord(TraceLogEvent):
    return false
  data.makeEditorView(
    cstring(&"event: {row.get.kind} #{row.get.eventIndex}"),
    cstring(eventLogText(row.get)),
    ViewEventContent,
    LangUnknown)
  true)

# ---------------------------------------------------------------------------
# The panel host's decorator
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# The columns' widths and the cut cells (Horizontal-Overflow.md §5)
# ---------------------------------------------------------------------------
#
# The widths are the ViewModel's (`EventLogColumns.widths`, drawn by the view
# as each cell's style); this module only reads and writes the ONE remembered
# document through the main process (`index/table_columns`), drags a header
# grip, and runs `table.resize-column` / `:column-width`.

proc rememberEventLogWidths(vm: EventLogVM) =
  ## The widths into the one remembered document.
  if vm.isNil or data.isNil or data.ipc.isNil: return
  data.ipc.send(cstring"CODETRACER::table-columns-save", js{
    table: cstring(EventLogTableName),
    text: cstring(encodeColumnWidths(vm.columns.val.columnWidthEntries))})

var eventLogWidthsListening = false

proc requestEventLogWidths(vm: EventLogVM) =
  ## Ask the main process for the remembered widths, and apply them to the
  ## ViewModel when they arrive (HO-9: the terminal's and GPUI's too).
  if data.isNil or data.ipc.isNil: return
  if not eventLogWidthsListening:
    eventLogWidthsListening = true
    data.ipc.on(cstring"CODETRACER::table-columns", proc(event, payload: JsObject) =
      let decoded = decodeColumnWidths($payload.text.to(cstring))
      let current = paneVM()
      if decoded.ok and not current.isNil:
        current.columns.val = current.columns.val.withColumnWidths(decoded.entries))
  data.ipc.send(cstring"CODETRACER::table-columns-request", js{})

proc rememberEventLogLayout(vm: EventLogVM) =
  ## Save the current column order and hidden set to the main process.
  if vm.isNil or data.isNil or data.ipc.isNil: return
  data.ipc.send(cstring"CODETRACER::event-log-columns-save", js{
    text: cstring(encodeEventLogColumns(vm.columns.val))})

var eventLogLayoutListening = false

proc requestEventLogLayout(vm: EventLogVM) =
  ## Ask the main process for the persisted column layout (order + hidden),
  ## and apply it to the ViewModel when it arrives.
  if data.isNil or data.ipc.isNil: return
  if not eventLogLayoutListening:
    eventLogLayoutListening = true
    data.ipc.on(cstring"CODETRACER::event-log-columns", proc(event, payload: JsObject) =
      let text = $payload.text.to(cstring)
      if text.len == 0: return
      let decoded = decodeEventLogColumns(text)
      let current = paneVM()
      if decoded.ok and not current.isNil:
        var c = current.columns.val
        c.order = decoded.c.order
        c.hidden = decoded.c.hidden
        current.columns.val = c)
  data.ipc.send(cstring"CODETRACER::event-log-columns-request", js{})

proc drawnColumnCells(col: EventLogColumn): int =
  ## The cells a column is drawn at: its header cell's width.
  let header = document.querySelector(cstring(".eventLog-column-header ." &
                                              ($columnClass(col)).split(' ')[0]))
  if header.isNil: 0
  else: cellsOfPx(int(header.getBoundingClientRect().width))

proc resizeEventLogColumn*(arg: string) =
  ## `table.resize-column([column,]delta)` (§5.2): the named column, else the
  ## focused one, by `delta` cells from the width it is drawn at.
  let vm = paneVM()
  if vm.isNil: return
  let target = vm.columns.val.columnResizeTarget(arg)
  if not target.ok:
    cwarn "event log: " & target.message
    return
  discard vm.resizeColumn(target.col, target.delta,
                          drawnColumnCells(target.col))
  rememberEventLogWidths(vm)

proc runColumnWidthCommand*(line: string): string =
  ## §5.2's `:column-width <column> <cells>` from the palette's command line:
  ## "" when it set the width, else why not.
  let parsed = parseColumnWidthLine(line.strip.splitWhitespace)
  if not parsed.ok: return parsed.message
  let vm = paneVM()
  if vm.isNil: return "there is no event log"
  discard vm.setColumnWidth(parsed.column, parsed.cells)
  rememberEventLogWidths(vm)
  ""

proc closestGrip(target: Element): Element {.importjs:
  "((e) => (e && e.closest && e.closest('.eventLog-column-grip')) || null)(#)".}
proc listenCapture(target: JsObject; name: cstring; f: proc(ev: Event))
  {.importjs: "#.addEventListener(#, #, true)".}
proc unlistenCapture(target: JsObject; name: cstring; f: proc(ev: Event))
  {.importjs: "#.removeEventListener(#, #, true)".}

proc setupColumnGrips(host: Element; vm: EventLogVM) =
  ## §5.2: a press on a header cell's grip (the view draws one per shown
  ## column) holds the separator — each move sets the column's width to the
  ## pointer's distance from the cell's left, in cells, never under the
  ## minimum; the release remembers the widths. Capture phase, so the header
  ## cell's own click (it orders the log) never sees the press.
  cast[JsObject](host).listenCapture(cstring"mousedown", proc(ev: Event) =  # ir1-gate: gesture (the column resize drag)
    let grip = closestGrip(cast[Element](cast[JsObject](ev).target))
    if grip.isNil: return
    let (known, col) = parseEventLogColumn(
      $grip.getAttribute(cstring(EventLogColumnGripAttribute)))
    if not known: return
    let left = cast[Element](grip.parentNode).getBoundingClientRect().left
    ev.preventDefault()
    ev.stopPropagation()
    var onMove: proc(e: Event)
    var onUp: proc(e: Event)
    onMove = proc(e: Event) =
      let x = cast[JsObject](e).clientX.to(float)
      discard vm.setColumnWidth(col, cellsOfPx(int(x - left)))
    onUp = proc(e: Event) =
      window.removeEventListener(cstring"mousemove", onMove)
      cast[JsObject](window).unlistenCapture(cstring"mouseup", onUp)
      rememberEventLogWidths(vm)
    window.addEventListener(cstring"mousemove", onMove)
    cast[JsObject](window).listenCapture(cstring"mouseup", onUp))
  cast[JsObject](host).listenCapture(cstring"click", proc(ev: Event) =
    if not closestGrip(cast[Element](cast[JsObject](ev).target)).isNil:
      ev.stopPropagation())

when defined(ctWasmPanes):
  proc whenFilterButton(host: Element; then: proc())
    {.importjs: """((h, cb) => {
      if (h.querySelector('[id="category-image"]')) { cb(); return; }
      const o = new MutationObserver(() => {
        if (h.querySelector('[id="category-image"]')) { o.disconnect(); cb(); }
      });
      o.observe(h, { childList: true, subtree: true });
    })(#, #)""".}
    ## `then` once the pane's filter button is in `host`: the WebAssembly
    ## core draws its pane after the panel host has mounted it.
  proc columnOptionOf(target: JsObject; cls: cstring): Element {.importjs:
    "((e, c) => (e && e.closest && e.closest('.' + c)) || null)(#, #)".}
  proc columnOptionOfTarget(ev: Event): Element =
    columnOptionOf(cast[JsObject](ev).target, cstring EventLogColumnOptionClass)
  proc startMoveDrag(ev: Event; payload: cstring) {.importjs:
    "(function(e, p){ if (e.dataTransfer) { e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', p); } })(#, #)".}
  proc showMoveCursor(ev: Event) {.importjs:
    "(function(e){ if (e.dataTransfer) { e.dataTransfer.dropEffect = 'move'; } })(#)".}
  proc insideWasmPane(el: Element): bool {.importjs:
    "((e) => !!(e && e.closest && e.closest('.ct-web-core-pane')))(#)".}

  proc setupColumnMenuDrag(host: Element; vm: proc(): EventLogVM) =
    ## The Columns menu of a pane the WebAssembly core draws: its rows are the
    ## core's nodes, so the drag that reorders them (`wireColumnDrag` in
    ## `isonim_event_log_view`, which a `nim js` pane runs on its own rows) is
    ## followed here, on the tab's EventLogVM, whose columns the core mirrors.
    var dragged = none(EventLogColumn)
    proc columnOf(row: Element): Option[EventLogColumn] =
      if row.isNil: return none(EventLogColumn)
      let (known, col) = parseEventLogColumn($row.getAttribute(cstring"data-column"))
      if known: some(col) else: none(EventLogColumn)
    proc clearMarks(row: Element) =
      row.classList.remove(cstring EventLogColumnDraggingClass)
      row.classList.remove(cstring EventLogColumnDropBeforeClass)
      row.classList.remove(cstring EventLogColumnDropAfterClass)
    host.addEventListener(cstring"dragstart", proc(ev: Event) =
      let row = ev.columnOptionOfTarget
      if row.isNil or not row.insideWasmPane: return
      dragged = columnOf(row)
      if dragged.isSome:
        ev.startMoveDrag(cstring($dragged.get))
        row.classList.add(cstring EventLogColumnDraggingClass))
    host.addEventListener(cstring"dragover", proc(ev: Event) =
      let row = ev.columnOptionOfTarget
      let over = columnOf(row)
      let model = vm()
      if dragged.isNone or over.isNone or over == dragged or model.isNil: return
      ev.preventDefault()
      ev.showMoveCursor()
      let order = model.columns.val.order
      let down = order.find(dragged.get) < order.find(over.get)
      row.classList.remove(cstring EventLogColumnDropBeforeClass)
      row.classList.remove(cstring EventLogColumnDropAfterClass)
      row.classList.add(cstring(if down: EventLogColumnDropAfterClass
                                else: EventLogColumnDropBeforeClass)))
    host.addEventListener(cstring"dragleave", proc(ev: Event) =
      let row = ev.columnOptionOfTarget
      if not row.isNil:
        row.classList.remove(cstring EventLogColumnDropBeforeClass)
        row.classList.remove(cstring EventLogColumnDropAfterClass))
    host.addEventListener(cstring"drop", proc(ev: Event) =
      let row = ev.columnOptionOfTarget
      let over = columnOf(row)
      if dragged.isNone or over.isNone: return
      ev.preventDefault()
      row.clearMarks()
      let model = vm()
      if not model.isNil:
        discard model.placeColumn(dragged.get, over.get)
      dragged = none(EventLogColumn))
    host.addEventListener(cstring"dragend", proc(ev: Event) =
      let row = ev.columnOptionOfTarget
      if not row.isNil: row.clearMarks()
      dragged = none(EventLogColumn))

proc decorateEventLog(host: dom_api.Element; session: SessionViewModel) =
  let vm = session.eventLogVM
  if vm.isNil:
    return
  let element = cast[Element](host)
  when defined(ctWasmPanes):
    if drawnByWasmCore(Content.EventLog):
      # The WebAssembly core's pane: its filter button appears when the core
      # has drawn it, and its Columns menu's drag is followed here. The
      # filter, the columns and the reloads below act on the tab's
      # EventLogVM, which the core's mirrors (`ui/panel_host`).
      whenFilterButton(element, proc() = setupFilterDropdown(element, vm))
      setupColumnMenuDrag(element, proc(): EventLogVM = session.eventLogVM)
    else:
      setupFilterDropdown(element, vm)
  else:
    setupFilterDropdown(element, vm)
  setupColumnGrips(element, vm)
  requestEventLogWidths(vm)
  requestEventLogLayout(vm)
  vm.onColumnsLayoutChanged = proc() = rememberEventLogLayout(vm)
  # The rows' cells are table cells (`table_overflow_dom`): fitted, hovered,
  # their `…` pressed; a detail opens under the row.
  discard attachTableOverflow(cast[JsObject](element), EventLogDetailPane,
                              cstring"tr")

setPanelDecorator(Content.EventLog, decorateEventLog)

var reloadQueued = false
  ## A reload is already scheduled for this turn: a tracepoint run reports
  ## once per tracepoint, and the log is asked for once.

onTraceResultsChanged(proc() =
  if reloadQueued:
    return
  reloadQueued = true
  discard setTimeout(proc() =
    reloadQueued = false
    let vm = paneVM()
    if not vm.isNil:
      vm.reload(), 0))

# ---------------------------------------------------------------------------
# The component: identity, focus and keys
# ---------------------------------------------------------------------------

proc moveSelection(delta: int; absolute = false) =
  ## Move the selected event within the rows the pane holds.
  let vm = paneVM()
  if vm.isNil or vm.eventRows.val.len == 0:
    return
  let last = vm.eventRows.val.len - 1
  let current = vm.selectedRow.val.get(0)
  let next = if absolute: delta else: current + delta
  vm.selectRow(some(clamp(next, 0, last)))

method onUp*(self: EventLogComponent) {.async.} =
  moveSelection(-1)

method onDown*(self: EventLogComponent) {.async.} =
  moveSelection(1)

method onGotoStart*(self: EventLogComponent) {.async.} =
  moveSelection(0, absolute = true)

method onGotoEnd*(self: EventLogComponent) {.async.} =
  moveSelection(high(int), absolute = true)

method onEnter*(self: EventLogComponent) {.async.} =
  let vm = paneVM()
  if not vm.isNil and vm.selectedRow.val.isSome:
    vm.doubleClickRow(vm.selectedRow.val.get)

method onFindOrFilter*(self: EventLogComponent) {.async.} =
  let field = document.querySelector(cstring".eventLog .eventLog-search-field")
  if not field.isNil:
    field.focus()

method restart*(self: EventLogComponent) =
  ## A new recording: its log replaces the previous one's.
  let vm = paneVM()
  if not vm.isNil:
    vm.resetLog()

method register*(self: EventLogComponent, api: MediatorWithSubscribers) =
  ## The pane subscribes to nothing: its rows are the session's
  ## `EventLogVM`'s, which asks the engine for them.
  self.api = api

proc mountChronologyPresetInto*(host: dom_api.Element; vm: EventLogVM): proc() =
  ## Mount the shared unified Chronology view (`cpEventLog`, `cpHttpRequests`,
  ## or a registered typed table's preset) into `host` and return its disposer.
  when defined(js):
    var disposeFn: proc() = proc() = discard
    createRoot proc(dispose: proc()) =
      disposeFn = dispose
      let r = WebRenderer()
      let panel = renderChronologyPanel[WebRenderer, dom_api.Element](r, vm)
      r.clearChildren(host)
      r.appendChild(host, panel)
    disposeFn
  else:
    proc() = discard

proc registerEventLogComponent*(component: EventLogComponent, api: MediatorWithSubscribers) {.exportc.} =
  component.register(api)
