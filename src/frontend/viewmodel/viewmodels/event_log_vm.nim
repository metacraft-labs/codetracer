## viewmodels/event_log_vm.nim
##
## EventLogVM — ViewModel for the Event Log panel.
##
## Holds reactive state for:
## - Which row is selected
## - Pagination (current page, page size)
## - Search query for filtering events
## - Sort column and direction
##
## Derives:
## - `totalPages`: computed from the store's event log data and page size
## - `isLoading`: whether a data-fetch is currently in flight
##
## Also creates an async value (`rowsLoad`) that calls the backend to request
## event log data whenever the page, sort, or search parameters change.
##
## ## M25b — Correlation-marker Event-Log surface
##
## Extended with reactive signals for the correlation-marker rendering
## defined in `codetracer-specs/GUI/Debugging-Features/Correlation-Markers.md`
## §5:
##
## - `markerRows: Signal[seq[MarkerEventRow]]` — the cached marker
##   projection returned by `ct/event-load.markers`. Populated by
##   `EventLogVM.applyMarkerRowsResponse` from a DAP JSON node so the
##   view layer can render `↑ Send` / `↓ Recv` icons, boundary-ID
##   chips, and `show_value` formatted per `MarkerEventRow.format`.
## - `counterpartCache: Signal[Table[CounterpartKey, seq[CounterpartRef]]]`
##   — per-marker counterpart set keyed by `(boundary_id, direction,
##   key_value)`. Resolved against the cached pair index returned by
##   `ct/pairIndexLookup`. Single-load cache; reads serve locally.
## - `loadingBanner: Signal[MarkerLoadingBanner]` — tracks the §5.4.1
##   "loading correlation markers… X / Y firings" banner state. Emits
##   `mlbDone` once all firings have arrived. The banner is fed by
##   `ct/markerLoadStarted` / `ct/markerLoadProgress` /
##   `ct/markerLoadCompleted` events (decoded with
##   `applyMarkerLoadEvent`).
## - `filterBar: Signal[MarkerFilterBar]` — recognises the `boundary:`
##   and `unmatched` shorthands per spec §5.4 + the free-text input;
##   `visibleMarkerRows` is the reactive intersection.
## - `emptyState: Signal[MarkerEmptyState]` — surfaces the §5.5
##   "N markers declared in source; none fired" banner.
## - `toastState: Signal[MarkerToastState]` — drives the §7 one-time
##   workspace-scoped discovery toast; `dismissToast` flips the
##   workspace flag through the store.
##
## Degraded state (Page-Descriptions.md §14):
## - `degradedState`: resolved against `EventLogPaneDegradations`; the last
##   row of a truncated log is not the last event of the execution
##
## Usage:
##   let vm = createEventLogVM(store)
##   echo vm.currentPage.val      # 0
##   vm.nextPage()
##   echo vm.totalPages.val       # derived from store data

import std/[json, options, sequtils, strutils, tables, unicode]
import ./action_sink

import isonim/core/[signals, computation, owner, batch]
import isonim/core/async_compat
import isonim/services/async_value
import isonim/viewmodel

import ../backend/backend_service
import ../store/[replay_data_store, types, row_address]
import ../viewport
export viewport
export row_address
import ./table_overflow
import ./table_fit
import ./nim_display
import ./chronology_presets
export chronology_presets
from ../keymap/operation_catalogue import parseColumnResize

const
  ## Default `format` hint applied when a marker omits the field
  ## (spec §5.2). Read by `formatShowValue` to truncate values with a
  ## middle ellipsis for compact display.
  DEFAULT_MARKER_FORMAT* = "summary:80"
  ## The §5.4 filter input recognises these shorthands as a leading
  ## token. They compose with the residual free-text input.
  MARKER_BOUNDARY_PREFIX* = "boundary:"
  MARKER_UNMATCHED_TOKEN* = "unmatched"

type
  MarkerDirection* = enum
    ## Per spec §2 — Send / Recv cross boundaries; Milestone marks a
    ## project-configured horizontal chronological divider.
    ## `mdUnknown` covers wire-shape regressions (legacy backend, bad
    ## JSON) so the renderer can degrade gracefully without throwing.
    mdSend
    mdRecv
    mdMilestone
    mdUnknown

  EventLogScrollRequest* = object
    ## Programmatic scroll command sent to the Event Log view when synced
    ## scrolling follows another timeline pane (e.g. Sequence Diagram).
    serial*: int
    targetRow*: int
    targetTick*: uint64

  EventRowsAsk = object
    ## One `ct/event-load` request: the question of `EventLogVM.rowsLoad`.
    args: string        ## the request's arguments, as JSON
    token: int          ## `reloadToken`: an equal request asked anew
    start: int          ## the first row of the window
    searched: bool      ## a search or a kind filter is in effect
    followsStop: bool   ## the answer says which row the stop is at

  EventLogVisibleAnchor* = object
    ## Chronological anchor describing the top/center visible Event Log row
    ## emitted during user scroll so synced timeline panes follow smoothly.
    rowIndex*: int
    tick*: uint64
    eventId*: uint64
    markerId*: int
    processName*: string

  MarkerEventRow* = object
    ## §5.1 row metadata returned by `ct/event-load`. Mirrors the
    ## `MarkerEventRow` struct on the db-backend side; field order
    ## matches the JSON wire shape.
    eventIndex*: int
    markerId*: int
    boundaryId*: string
    direction*: MarkerDirection
    keyText*: string
    keyValue*: string
    showText*: string
    showValue*: string
    description*: string
    format*: string
    sourcePath*: string
    sourceLine*: int
    stepId*: int64
    recordingId*: string
      ## Populated by `ct/pairIndexLookup` responses (each
      ## counterpart carries its originating recording id so the §5.3
      ## jump button can render `→ recv (be:thread-1)` correctly).
      ## Empty for rows that come from the local event-load response.
    role*: string
      ## Optional manifest role populated by session-wide
      ## `ct/pairIndexLookup` responses (e.g. `"lighthouse-cl"`,
      ## `"prysm-cl"`) so 1-to-many multicast pickers label peer
      ## clients cleanly.

  CounterpartPickerState* = object
    ## Transient UI state of the 1-to-many multicast counterpart jump
    ## menu opened when clicking a boundary chip that resolves to more
    ## than one peer counterpart.
    open*: bool
    sourceMarkerId*: int
    sourceEventIndex*: int
    boundaryId*: string
    keyValue*: string
    counterparts*: seq[MarkerEventRow]

  CounterpartKey* = tuple
    ## Composite cache key used by `EventLogVM.counterpartCache`. The
    ## key matches the M25b `ct/pairIndexLookup` request signature so a
    ## single cache lookup serves every Event-Log render call.
    boundaryId: string
    direction: MarkerDirection
    keyValue: string

  MarkerLoadingPhase* = enum
    mlbIdle      ## No marker load has started.
    mlbLoading   ## §5.4.1 banner visible.
    mlbDone      ## Banner cleared; cache frozen.

  MarkerLoadingBanner* = object
    ## §5.4.1 banner state. `loaded` and `total` populate the
    ## "loaded X / Y marker firings" label; `phase` drives the
    ## visibility transition.
    phase*: MarkerLoadingPhase
    loaded*: int
    total*: int

  MarkerFilterBar* = object
    ## §5.4 filter-bar state, parsed from the filter input
    ## (`setFilterInput`); `freeText` is what goes to `searchQuery`.
    ## `boundaryFilter` and `unmatchedOnly` correspond to the two
    ## shorthands; `freeText` is the residual after shorthand
    ## extraction.
    raw*: string
    boundaryFilter*: string
    unmatchedOnly*: bool
    freeText*: string

  MarkerEmptyStateKind* = enum
    mesHidden            ## No banner.
    mesDeclaredNoneFired ## §5.5 banner.

  MarkerEmptyState* = object
    kind*: MarkerEmptyStateKind
    declaredCount*: int

  MarkerToastKind* = enum
    mtHidden
    mtVisible

  MarkerToastState* = object
    ## §7 one-time discovery toast. The toast is workspace-scoped —
    ## `workspaceId` identifies which workspace already dismissed it
    ## (so the same workspace on a future load doesn't re-trigger).
    kind*: MarkerToastKind
    discoveredCount*: int
    workspaceId*: string

type
  EventLogColumn* = enum
    ## PLAT-49 part B (finding 14): THE EVENT LOG'S COLUMNS, the desktop's
    ## dense table's own (`ui/event_log.nim`, `denseColumns`), in its order.
    elcTick = "tick"
      ## The event's tick (`directLocationRRTicks`).
    elcIndex = "#"
      ## The event's number in the recorded log (`rrEventId`).
    elcLocation = "location"
      ## The file and line the event came from (`fullPath`). HIDDEN BY
      ## DEFAULT, as on the desktop: `EventLogComponent.onCompleteMove` hides
      ## it (`column(2).visible(false)`), and Event-Log-Pane.md's column table
      ## lists the path column "Default Visible: No".
    elcKind = "kind"
      ## What kind of event it is: the event's category, shown on all front-ends.
    elcOutput = "output"
      ## The event's text.

  EventLogOrder* = object
    ## PLAT-50: how the event log is ordered — the column its header click
    ## chose and the direction (the desktop's DataTables `order`). The engine
    ## sorts (`ct/event-load`'s `sortKey` / `sortAscending`,
    ## `ct/update-table`'s `order`), so every front-end pages through one
    ## ordered log.
    column*: EventLogColumn
    ascending*: bool

  EventLogColumns* = object
    ## Which columns the event log shows, and in what order — the desktop's
    ## show/hide/reorder capability (Event-Log-Pane.md: "[+ Columns]",
    ## `EventLog.ColumnToggle`), modelled once for every front-end. A value:
    ## the ViewModel holds it in a signal, a front-end that pages its own
    ## rows (the terminal's) holds one beside its rows.
    order*: seq[EventLogColumn]
      ## EVERY column, in display order; hidden ones keep their place.
    hidden*: set[EventLogColumn]
    widths*: array[EventLogColumn, int]
      ## PLAT-70 Part B (Horizontal-Overflow.md §5.2): the width the user gave
      ## each column, in CELLS (`table_overflow.ColumnCellPx` pixels each on
      ## GPUI and the desktop); 0 is the front-end's own default. The model
      ## owns it, so a width dragged on one front-end is the width on the
      ## others (HO-9).
    focused*: EventLogColumn
      ## The column **Widen Column** / **Narrow Column** act on: the last one
      ## whose separator was dragged or that was resized by name.

const
  DesktopEventLogColumnOrder* = [elcTick, elcIndex, elcLocation, elcKind,
                                 elcOutput]
    ## The desktop's dense table, left to right.
  DefaultHiddenEventLogColumns* = {elcLocation}
    ## Hidden until the user shows them — the desktop's default.

const RecordedEventOrder* = EventLogOrder(column: elcTick, ascending: true)
  ## The recorded order, the desktop's initial `order: [[tick, "asc"]]`.

func clickedHeader*(o: EventLogOrder; column: EventLogColumn): EventLogOrder =
  ## A click on `column`'s header, as DataTables answers one: the column
  ## already ordering flips its direction; any other orders ascending.
  if o.column == column: EventLogOrder(column: column, ascending: not o.ascending)
  else: EventLogOrder(column: column, ascending: true)

func eventLogColumnTitle*(c: EventLogColumn): string =
  ## A column's header text: the desktop's `title` (`renderColumnHeader`),
  ## and the category's name where the desktop's kind column has none.
  case c
  of elcTick: "tick"
  of elcIndex: "#"
  of elcLocation: "location"
  of elcKind: "kind"
  of elcOutput: "output"

func defaultEventLogColumns*(): EventLogColumns =
  EventLogColumns(order: @DesktopEventLogColumnOrder,
                  hidden: DefaultHiddenEventLogColumns)

const EventLogColumnsFileName* = "event-log-columns"
  ## File name in the native state root for the persisted column layout
  ## (order and hidden set).  Widths are kept separately in `table-columns`.

func elcStorageName*(col: EventLogColumn): string =
  ## Storage-safe name for a column. `elcIndex`'s enum value is `"#"`,
  ## which is not safe in a plain-text format, so it maps to `"index"`.
  case col
  of elcIndex: "index"
  else: $col

func elcFromStorageName*(name: string): Option[EventLogColumn] =
  ## Reverse of `elcStorageName`.
  for col in EventLogColumn:
    if elcStorageName(col) == name:
      return some(col)
  none(EventLogColumn)

func encodeEventLogColumns*(c: EventLogColumns): string =
  ## `"order:tick,index,...\nhidden:location\n"` — the layout minus widths.
  ## An empty hidden set writes no `hidden:` line so absent == default.
  result = "order:" & c.order.mapIt(elcStorageName(it)).join(",") & "\n"
  if card(c.hidden) > 0:
    var names: seq[string]
    for col in c.order:        # iterate in order for determinism
      if col in c.hidden:
        names.add elcStorageName(col)
    result &= "hidden:" & names.join(",") & "\n"

func decodeEventLogColumns*(text: string):
    tuple[ok: bool; c: EventLogColumns; message: string] =
  ## Parse back what `encodeEventLogColumns` produced.
  ## Refuses if any column is unknown, duplicated or missing from `order`.
  var order: seq[EventLogColumn]
  var hidden: set[EventLogColumn]
  var hasOrder = false
  for raw in text.splitLines:
    let line = raw.strip
    if line.len == 0 or line.startsWith("#"):
      continue
    let colon = line.find(':')
    if colon < 0:
      return (false, defaultEventLogColumns(), "not a key:value line: `" & line & "`")
    let key = line[0 ..< colon]
    let value = line[colon + 1 .. ^1]
    case key
    of "order":
      for name in value.split(','):
        let n = name.strip
        if n.len == 0: continue
        let colOpt = elcFromStorageName(n)
        if colOpt.isNone:
          return (false, defaultEventLogColumns(), "unknown column: `" & n & "`")
        order.add colOpt.get
      hasOrder = true
    of "hidden":
      for name in value.split(','):
        let n = name.strip
        if n.len == 0: continue
        let colOpt = elcFromStorageName(n)
        if colOpt.isNone:
          return (false, defaultEventLogColumns(), "unknown hidden column: `" & n & "`")
        hidden.incl colOpt.get
    else:
      return (false, defaultEventLogColumns(), "unknown key: `" & key & "`")
  if not hasOrder:
    return (false, defaultEventLogColumns(), "missing order line")
  var seen: set[EventLogColumn]
  for col in order:
    if col in seen:
      return (false, defaultEventLogColumns(),
              "duplicate column in order: `" & elcStorageName(col) & "`")
    seen.incl col
  for col in EventLogColumn:
    if col notin seen:
      return (false, defaultEventLogColumns(),
              "missing column in order: `" & elcStorageName(col) & "`")
  (true, EventLogColumns(order: order, hidden: hidden), "")

func visibleColumns*(c: EventLogColumns): seq[EventLogColumn] =
  ## The columns shown, in display order.
  for col in c.order:
    if col notin c.hidden:
      result.add col

func isVisible*(c: EventLogColumns; col: EventLogColumn): bool =
  col notin c.hidden

func showColumn*(c: var EventLogColumns; col: EventLogColumn): bool =
  ## Show `col`. False when it was already shown.
  if col notin c.hidden:
    return false
  c.hidden.excl col
  true

func hideColumn*(c: var EventLogColumns; col: EventLogColumn): bool =
  ## Hide `col`. Refused (false) when it was already hidden or when it is the
  ## LAST visible column: a table with no column draws nothing a user could
  ## click to get one back.
  if col in c.hidden or c.visibleColumns.len <= 1:
    return false
  c.hidden.incl col
  true

func toggleColumn*(c: var EventLogColumns; col: EventLogColumn): bool =
  if col in c.hidden: c.showColumn(col) else: c.hideColumn(col)

func moveColumn*(c: var EventLogColumns; col: EventLogColumn;
                 delta: int): bool =
  ## Move `col` `delta` places along the VISIBLE order (negative: left),
  ## past hidden columns, which keep their own places. False when it cannot
  ## move (hidden, already at that end, `delta == 0`).
  if delta == 0 or col in c.hidden:
    return false
  let shown = c.visibleColumns
  let at = shown.find(col)
  let to = at + delta
  if at < 0 or to < 0 or to >= shown.len:
    return false
  var reordered = shown
  reordered.delete(at)
  reordered.insert(col, to)
  # Hidden columns stay where they were; the visible ones fill the visible
  # slots in their new order.
  var k = 0
  for i in 0 ..< c.order.len:
    if c.order[i] notin c.hidden:
      c.order[i] = reordered[k]
      inc k
  true

func placeColumn*(c: var EventLogColumns; col, target: EventLogColumn): bool =
  ## Put `col` where `target` is in the FULL order, hidden columns included —
  ## a row of the Columns menu dragged onto another row (Nikolay, 2026-10-20:
  ## dragging replaced the move-left / move-right arrows).  Dragged down, `col`
  ## lands after `target`; dragged up, before it — so it always ends up in the
  ## row it was dropped on.  Unlike `moveColumn` a hidden column can be placed:
  ## the menu lists every column, and its place is where it comes back.  False
  ## when nothing moves (`col == target`, or either is not in the order).
  let at = c.order.find(col)
  let to = c.order.find(target)
  if col == target or at < 0 or to < 0:
    return false
  c.order.delete(at)
  c.order.insert(col, to)
  true

func placeColumnLower*(c: var EventLogColumns; col: EventLogColumn): bool =
  ## Put `col` one row lower in the FULL order: the Columns menu's drag handle
  ## pressed from the keyboard (Nikolay, 2026-11-02).  False on the last row.
  let at = c.order.find(col)
  if at < 0 or at == c.order.high:
    return false
  c.placeColumn(col, c.order[at + 1])

const EventLogTableName* = EventLogTablePane
  ## The event log's name in the remembered widths
  ## (`table_overflow.encodeColumnWidths`).

func columnWidthOr*(c: EventLogColumns; col: EventLogColumn;
                    default: int): int =
  ## `col`'s width in cells: the one the user set, else `default` (the
  ## front-end's own).
  if c.widths[col] > 0: c.widths[col] else: default

func setColumnWidth*(c: var EventLogColumns; col: EventLogColumn;
                     cells: int): bool =
  ## §5.2: `col` is `cells` wide, never narrower than `MinColumnCells`.
  ## False when that is its width already.
  let w = clampColumnCells(cells)
  c.focused = col
  if c.widths[col] == w:
    return false
  c.widths[col] = w
  true

func resizeColumn*(c: var EventLogColumns; col: EventLogColumn;
                   delta, current: int): bool =
  ## §5.2's `table.resize-column(column, delta)`: `col`, which is drawn
  ## `current` cells wide, by `delta` cells.
  c.setColumnWidth(col, c.columnWidthOr(col, current) + delta)

func columnWidthEntries*(c: EventLogColumns): seq[ColumnWidthEntry] =
  ## The widths the user set, for the remembered document.
  for col in EventLogColumn:
    if c.widths[col] > 0:
      result.add (table: EventLogTableName, column: $col,
                  cells: c.widths[col])

func parseEventLogColumn*(name: string): (bool, EventLogColumn)

func withColumnWidths*(c: EventLogColumns;
                       entries: openArray[ColumnWidthEntry]): EventLogColumns =
  ## `c` with the event log's remembered widths applied (other tables' and
  ## unknown columns' entries are skipped).
  result = c
  for e in entries:
    if e.table != EventLogTableName:
      continue
    let (ok, col) = parseEventLogColumn(e.column)
    if ok:
      result.widths[col] = clampColumnCells(e.cells)

func columnResizeTarget*(c: EventLogColumns; arg: string):
    tuple[ok: bool; col: EventLogColumn; delta: int; message: string] =
  ## `table.resize-column([column,]delta)`'s target (§5.2): the named column,
  ## else the focused one, and by how many cells — or why not, for the
  ## front-end's status line.
  let parsed = parseColumnResize(arg)
  if not parsed.ok:
    return (false, c.focused, 0, "table.resize-column takes [column,]cells")
  var col = c.focused
  if parsed.column.len > 0:
    let (found, named) = parseEventLogColumn(parsed.column)
    if not found:
      return (false, col, 0, "no event log column '" & parsed.column & "'")
    col = named
  (true, col, parsed.delta, "")

const
  EventLogTickCells* = 8
    ## PLAT-70 Part I (Horizontal-Overflow.md §5.5.3): the tick column's
    ## default width — its preferred width is at least this.
  EventLogIndexCells* = 4
  EventLogKindCells* = 4
  EventLogLocationMinCells* = 10
  EventLogOutputMinCells* = 12

func eventLogDefaultCells*(): array[EventLogColumn, int] =
  ## The terminal's default field widths, in cells: what a column's
  ## preferred width is at least (a number column) or exactly (the kind).
  result[elcTick] = EventLogTickCells
  result[elcIndex] = EventLogIndexCells
  result[elcKind] = EventLogKindCells
  result[elcLocation] = 0
  result[elcOutput] = 0

func eventLogFitColumns*(c: EventLogColumns;
                         widest, defaults: array[EventLogColumn, int];
                         unit = 1; userUnit = unit): seq[FitColumn] =
  ## §5.5.3: the Event Log's visible columns, in display order, declared for
  ## `table_fit.fitTable` in the caller's units — `widest` is each column's
  ## widest cell over the rows shown and `defaults` its default field width
  ## (both in the caller's units), `unit` the caller's units per cell (the
  ## minimums are in cells) and `userUnit` its units per cell of a width the
  ## user set (`EventLogColumns.widths`, §5.2).
  ##
  ##   tick, `#` — never cut; preferred: the widest number, at least the
  ##               default;
  ##   kind      — never cut; the default;
  ##   location  — at least 10 cells; preferred: the widest location;
  ##   output    — at least 12 cells; preferred: the widest output; the one
  ##               flex column (the slack).
  for col in c.visibleColumns:
    var f = FitColumn(name: $col)
    case col
    of elcTick, elcIndex:
      f.neverCut = true
      f.preferredUnits = max(defaults[col], widest[col])
    of elcKind:
      f.neverCut = true
      f.preferredUnits = defaults[col]
    of elcLocation:
      f.minUnits = EventLogLocationMinCells * unit
      f.preferredUnits = max(widest[col], 1)
    of elcOutput:
      f.minUnits = EventLogOutputMinCells * unit
      f.preferredUnits = max(widest[col], 1)
      f.flex = 1
    if c.widths[col] > 0:
      f.userUnits = c.widths[col] * userUnit
    result.add f

func parseEventLogColumn*(name: string): (bool, EventLogColumn) =
  ## A column by its title or its enum name, case-insensitively — what a
  ## typed command names (`:column-hide location`).
  let n = name.toLowerAscii
  for col in EventLogColumn:
    if n == eventLogColumnTitle(col) or n == ($col).toLowerAscii or
       (col == elcIndex and n in ["index", "id", "number"]) or
       (col == elcLocation and n in ["file", "path", "filename"]):
      return (true, col)
  (false, elcTick)

type
  EventLogVM* = ref object of ViewModel
    ## Reactive state for the Event Log panel.
    ##
    ## Mutable signals:
    ##   selectedRow      — index of the selected row, or none
    ##   viewport         — the window request's viewport: the last report
    ##                      of a burst (debounced, `setViewport`)
    ##   shownViewport    — what the view shows now: every report, at once
    ##   currentPage      — zero-based page index, `firstRow div rows`
    ##   pageSize         — the viewport's rows (0 until measured)
    ##   searchQuery      — current search/filter text
    ##   sortColumn       — column index to sort by
    ##   sortAscending    — whether sort is ascending
    ##
    ## Derived memos:
    ##   totalPages       — total pages of the log, or of the search's matches
    ##   visibleRows      — the held rows the viewport shows
    ##   isLoading        — whether a request is in flight
    ##
    ## The store reference is kept for the rows' load and
    ## for navigation actions (double-click jump).
    actionSink*: ActionSink
      ## Set in a mirror session: user actions go to the primary
      ## (`action_sink`); nil on a primary.
    store*: ReplayDataStore

    # -- Mutable state --
    selectedRow*: Signal[Option[int]]
    viewport*: Signal[Viewport]
      ## The viewport the window REQUEST is cut from: the last of a burst of
      ## `setViewport` reports, written by `viewportGate` once the reports
      ## stop for `ViewportDebounceMs` (Viewport-Driven-Loading V2). The
      ## rows' load reads it; `currentPage`, `pageSize` and
      ## `totalPages` are derived from it, the settled page shared with
      ## collaboration. Nothing that acts on the position the user sees reads
      ## it: see `shownViewport`.
    shownViewport*: Signal[Viewport]
      ## What the view shows NOW: every `setViewport` report, written at once
      ## and never debounced. The footer's range reads it
      ## (`isonim_event_log_view.footerStart` / `footerEnd`), and so does
      ## every action that starts from the position the user sees: the page
      ## steps (`nextPage` / `prevPage`), the scroll to the top of a search,
      ## kind filter or filter input, and the relay's merge of a mirror's
      ## report (`action_relay.applyViewport`); each then reports through
      ## `setViewport`, so the request stays debounced. `visibleRows` is cut
      ## from it too. The footer follows each scroll event
      ## (Event-Log-Pane.md § Table Display); only the request waits for the
      ## scroll to stop (pxor #904: the footer read `viewport` and stood still
      ## until ~100 ms after the last scroll event).
    viewportGate: ViewportGate
    followsStop*: bool
      ## Whether each window request names the current stop (`atRRTicks`), so
      ## the answer also says which row is "now" (`store.eventLog
      ## .currentIndex`, the list scrubber's mark), and a move asks again
      ## (HSF-D6). The terminal and GPUI set it (`followStop`); the desktop's
      ## DataTables table does not, because a reload it did not ask for races
      ## its own draws (see `rowsLoad` in the constructor).
    currentPage*: Signal[int]
    pageSize*: Signal[int]
    searchQuery*: Signal[string]
    selectedKinds*: Signal[seq[bool]]
      ## The kind filter: one flag per `EventLogKind`, by ordinal (the
      ## desktop's Filter drop-down) — empty when every kind shows, which is
      ## the unfiltered log. Sent as `ct/event-load`'s `selectedKinds`, so the
      ## engine cuts the window, `total` and `indexAtTick` from the selected
      ## kinds only.
    sortColumn*: Signal[int]
    sortAscending*: Signal[bool]
    columns*: Signal[EventLogColumns]
      ## PLAT-49 part B: which columns show, in which order
      ## (`defaultEventLogColumns` — the desktop's set, the location column
      ## hidden). Every front-end draws `visibleColumns(columns.val)`.
    columnsMenuOpen*: Signal[bool]
      ## PLAT-49 part B: the column menu is open — Event-Log-Pane.md's
      ## "[+ Columns]" control, a checkbox per column (show / hide) with its
      ## move left / right. The desktop draws it from here; the terminal's
      ## `:columns` lists the same rows.
    tableMetrics*: Signal[tuple[cells: int; charPx: float]]
      ## PLAT-70 Part I (Horizontal-Overflow.md §5.5): the columns' viewport
      ## a pixel front-end measured — its width in characters of the table's
      ## font, and that character's width — so the desktop lays its columns
      ## out by the shared solver in the same cells as the terminal. (0, 0)
      ## until measured; the terminal and GPUI lay out without it.
    onColumnsLayoutChanged*: proc()
      ## Called by `toggleColumn`, `moveColumn`, `placeColumn`, and
      ## `placeColumnLower` after the layout (order or hidden) changes.
      ## The desktop registers a handler that persists the new state; nil
      ## on frontends that persist differently (TUI, GPUI) or not at all.

    # -- Event log data — THE STORE'S OWN SIGNALS --
    #
    # These three fields are not the VM's. Each one IS the corresponding
    # `ReplayDataStore.eventLog` signal (a `Signal[T]` is a ref, so this is
    # aliasing and not copying), which is what makes the pattern
    # `applyLocalsResponse` set up hold here too: the backend answer is decoded
    # ONCE, into the store, and every front-end reads the same object.
    #
    # They stayed writable on purpose. Two producers legitimately write them —
    # `ReplayDataStore.applyEventLogResponse` for persisted events and
    # `appendLiveDebuggerStop` for the live debugger head — and the storybook
    # and the unit suites seed them directly. A `Memo` would have made the
    # ViewModel read-only and pushed all five callers into the store for no
    # gain, since the signal they would then write is this same object.
    eventRows*: Signal[seq[EventLogRow]]
      ## Alias of `store.eventLog.rows`.
    totalEventCount*: Signal[int]
      ## Alias of `store.eventLog.recordsTotal`.
    loadingState*: Signal[LoadingState]
      ## Alias of `store.eventLog.loadingState`.

    # -- M25b: Correlation-marker reactive surface --
    markerRows*: Signal[seq[MarkerEventRow]]
      ## The cached marker projection — populated by
      ## `applyMarkerRowsResponse`. The view reads this signal to
      ## render direction icons, boundary chips, and formatted show
      ## values per spec §5.1.
    counterpartCache*: Signal[Table[CounterpartKey, seq[MarkerEventRow]]]
      ## Per-`(boundary, direction, key)` cache populated by
      ## `applyPairIndexLookupResponse`. Reads serve from this map;
      ## the view never re-issues `ct/pairIndexLookup` for the same
      ## key (the §3.2.1 one-time-evaluation contract on the GUI
      ## side).
    counterpartPicker*: Signal[CounterpartPickerState]
      ## Open state and peer list for a 1-to-many multicast boundary
      ## chip jump menu. Closed when empty/1:1; renderer-local UI state.
    loadingBanner*: Signal[MarkerLoadingBanner]
    filterBar*: Signal[MarkerFilterBar]
    emptyState*: Signal[MarkerEmptyState]
    toastState*: Signal[MarkerToastState]
    dismissedWorkspaces*: Signal[seq[string]]
      ## Per-workspace dismissal log. `dismissToast` adds the active
      ## workspace; `applyDiscoveredMarkers` skips the toast when the
      ## workspace already dismissed it.

    # -- Derived state --
    totalPages*: Memo[int]
    isLoading*: Memo[bool]
    degradedState*: Memo[PaneDegradation]
      ## Page-Descriptions.md §14, resolved against
      ## `EventLogPaneDegradations`. `pdTraceTruncated` is the row this
      ## pane owes the user: the last row of a truncated log is not the
      ## last event of the execution, and an event log that does not say
      ## so is the most quietly misleading pane in the debugger.
    visibleMarkerRows*: Memo[seq[MarkerEventRow]]
      ## §5.4 filter result. Computed reactively from `markerRows` +
      ## `filterBar` + `counterpartCache`.
    visibleRows*: Memo[seq[EventLogRow]]
      ## The held rows the viewport shows (`shownViewport.firstRow` onwards,
      ## `shownViewport.rows` of them); every held row while unmeasured.
      ## No production code reads it (the DOM view draws the held window and
      ## scrolls it; only `signal_registry` names it, as derived); it is
      ## pinned by `test_viewport_contract.nim`.
    rowHeightPx*: Signal[float]
      ## A row's measured advance in CSS pixels, from the desktop's rendered
      ## rows (`setRowHeightPx`): the list's scroll height is the log's size
      ## times it, and the held window sits `loadedStart` rows down.
    reloadToken*: Signal[int]
      ## Bumped by `reload`: the log changed under an unchanged request (a
      ## tracepoint run added or removed trace-log rows), so the window is
      ## asked for again.
    rowsLoad: AsyncValue[JsonNode]
      ## The engine's answer to the window the pane asks for (`EventRowsAsk`):
      ## asked again when the window, order, filter or `reloadToken` changes,
      ## and, for a pane that follows the stop, on a move.
      ## Its rows go into the store; what they show is read there.
    liveStops: seq[EventLogRow]
      ## The live session's debugger stops this ViewModel added
      ## (`appendLiveDebuggerStop`), in order. The engine's windows do not
      ## carry them, so each window answer is followed by them again.

    # -- Host bridge --
    onSwitchProcessProc*: proc(recordingId: string)
      ## §5.3 — rotate the session's active recording.
      ##
      ## Installed by the renderer bootstrap (`ui_js.nim`) and routed
      ## to `SessionViewModel.onSwitchProcess`, exactly as the State
      ## Pane's "Switch process" menu is. The Event Log holds a hook
      ## rather than the `SessionViewModel` itself so that a single-
      ## recording session — where there is nothing to switch to —
      ## leaves it nil and the jump degrades to a plain seek.

    # -- Unified Chronology / Typed Presets surface --
    preset*: ChronologyPreset
      ## Named instantiation (`cpEventLog`, `cpHttpRequests`, or a
      ## registered typed table's).
    presetSignal*: Signal[ChronologyPreset]
      ## Reactive mirror of `preset` read by `chronologyDisplayMode` and `chronologyRows`.
    importanceFilter*: Signal[ImportanceFilter]
      ## `High-level` | `All` segmented toggle in `cpEventLog`.
    categoryFilters*: Signal[set[ChronologyCategory]]
      ## Active category chips in `cpEventLog` (empty = all categories).
    schemaFilter*: Signal[string]
      ## Optional explicit schema filter (`""`, `"http"`, `"tx"`, etc.).
    expandedRowKey*: Signal[string]
      ## Currently expanded row key for the inline detail drawer (empty = none).
    httpMethodFilter*: Signal[string]
      ## HTTP method filter used in `cdmHttpTable` mode (`""` = all).
    statusBucketFilter*: Signal[string]
      ## Status bucket filter used in typed table modes (`""` = all).
    typedSortCol*: Signal[ChronologySortCol]
      ## Active sortable column in typed table modes (`cdmHttpTable` or a registered table's).
    typedSortAsc*: Signal[bool]
      ## Sort direction for `typedSortCol`.
    chronologyRows*: Memo[seq[EventLogRow]]
      ## Unified chronological stream (interleaving `eventRows` + `store.requestSpans.requests`,
      ## filtered by preset/importance/category/schema/search and sorted by `typedSortCol`).
      ## NEVER reads `store.debugger`, strictly preserving the static-row dimming invariant.
    chronologyDisplayMode*: Memo[ChronologyDisplayMode]
      ## Derived layout mode: `cdmMixed`, `cdmHttpTable`, or a registered table's.
    chronologyCategoryChips*: Memo[seq[ChronologyCategoryChip]]
      ## Derived category chips + live counts for `cpEventLog`.
    hasMultipleProcesses*: Memo[bool]
      ## True when merged chronology rows span more than one process/tier.
    openExternalTrace*: proc(tracePath: string; startGeid: int64)
      ## Optional host hook for opening an external span container.

    # -- Bidirectional Timeline Synced Scrolling (Sequence Diagram <-> Event Log) --
    syncScrollEnabled*: Signal[bool]
      ## Bound to `SessionViewModel.syncScrollTimeline` when part of a session.
    syncScrollAvailable*: Signal[bool]
      ## True when a sibling synced timeline pane (Sequence Diagram) is available/open.
    syncScrollRequest*: Signal[EventLogScrollRequest]
      ## Programmatic scroll request applied by the Event Log view without re-emitting.
    onToggleSyncScrollProc*: proc()
      ## Session-level toggle callback for the toolbar "Sync Scroll" button.
    onVisibleAnchorChangedProc*: proc(anchor: EventLogVisibleAnchor)
      ## Fired when the user scrolls the Event Log so sibling timeline panes follow.
    suppressSyncEmit*: bool
      ## Loop-prevention guard active while applying a programmatic sync scroll.

# ---------------------------------------------------------------------------
# Row addresses (Shared-DOM-Front-Ends D10)
# ---------------------------------------------------------------------------

proc rowAddress*(vm: EventLogVM; position: int): RowAddress =
  ## The logical address of the row at `position` of the list the pane pages
  ## through: which recorded event it shows, in the recording's coordinates,
  ## with no URL (`store/row_address`). A host with a URL scheme builds the
  ## row's link from it. `rakNone` once the held window moved past the row.
  let at = position - vm.store.eventLog.loadedStart.val
  let rows = vm.eventRows.val
  if at < 0 or at >= rows.len: RowAddress() else: eventAddress(rows[at])

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc selectRow*(vm: EventLogVM; row: Option[int]) =
  ## Set the currently selected row. Pass `none(int)` to clear.
  if vm.actionSink.forwards("eventLog", "selectRow",
      %*{"row": sinkArg(row)}):
    return
  vm.selectedRow.val = row

proc appendLiveDebuggerStop*(vm: EventLogVM; row: EventLogRow) =
  ## Add a semantic live debugger-stop row.
  ##
  ## Persisted event rows come from the backend through
  ## `ReplayDataStore.applyEventLogResponse`; this covers the live debugger
  ## head, where each stop is visible immediately and may later be mirrored by
  ## a backend event load.
  ##
  ## The append itself is `ReplayDataStore.appendLiveEventRow` — the dedup rule
  ## and the index assignment belong beside the rows, not on one of the
  ## ViewModels that reads them, so a host with no `EventLogVM` (a VS Code
  ## surface, BlockTracer) can add a live stop too. The ViewModel keeps the
  ## stop as well, to put it back after each window the engine answers.
  if vm.store.appendLiveEventRow(row):
    vm.liveStops.add row

func liveDebuggerStopRow*(dbg: DebuggerState; earlierStops: int): EventLogRow =
  ## The `debugger-stop` row of a live session's stop at `dbg`. Its identity
  ## is the stop's tick; a stop at tick 0 (every position of a db-backend
  ## trace) is told apart from the next by a synthetic id past any tick.
  let path = dbg.location.file
  let line = dbg.location.line
  let id =
    if dbg.rrTicks > 0'u64: dbg.rrTicks
    else: 1_000_000_000'u64 + uint64(earlierStops)
  EventLogRow(
    eventId: id,
    kindId: 10, # `EventLogKind.Open`, which the desktop always gave a stop.
    kind: "debugger-stop",
    file: path,
    line: line,
    value: "debugger stop at " & path & ":" & $line,
    rrTicks: id,
    maxRRTicks: id,
    sourceGeneration: dbg.location.sourceGeneration,
    sourceDigest: dbg.location.sourceDigest)

proc setRowHeightPx*(vm: EventLogVM; h: float) =
  ## The measured row advance (`rowHeightPx`), kept when it changes by less
  ## than a hundredth of a pixel so an unchanged layout re-runs nothing.
  if h > 0.0 and abs(h - vm.rowHeightPx.val) > 0.01:
    vm.rowHeightPx.val = h

proc reload*(vm: EventLogVM) =
  ## Ask for the current window again: the log changed although the request
  ## did not (a tracepoint run's trace-log rows came or went).
  vm.reloadToken.val = vm.reloadToken.val + 1

proc resetLog*(vm: EventLogVM) =
  ## A new recording: drop the previous one's rows, counts and live stops,
  ## and ask for the new log's window.
  vm.liveStops = @[]
  vm.counterpartPicker.val = CounterpartPickerState()
  vm.store.clearEventLog()
  vm.reload()

proc doubleClickRow*(vm: EventLogVM; row: int) =
  ## Navigate to the source location of the event at `row`.
  ## Looks up the event in the VM's event rows and sends a
  ## ProgramEvent-shaped navigation command via the backend.
  if vm.actionSink.forwards("eventLog", "doubleClickRow",
      %*{"row": row}):
    return
  let rows = vm.eventRows.val
  if row >= 0 and row < rows.len:
    let event = rows[row]
    # An event the producer gave no position is not a place to go: jumping to
    # its placeholder tick 0 would move the session to the start of the trace.
    if event.noPosition:
      return
    let rrTicks =
      if event.rrTicks != 0'u64: event.rrTicks
      else: event.eventId
    let maxRRTicks =
      if event.maxRRTicks != 0'u64: event.maxRRTicks
      else: vm.store.timeline.val.maxRRTicks
    let args = %*{
      "kind": event.kindId,
      "content": event.value,
      "rrEventId": event.eventId,
      "eventId": event.eventId,
      "highLevelPath": event.file,
      "highLevelLine": event.line,
      "metadata": "",
      "bytes": event.value.len,
      "stdout": false,
      "directLocationRRTicks": rrTicks,
      "tracepointResultIndex": -1,
      "eventIndex": event.eventIndex,
      "base64Encoded": false,
      "maxRRTicks": maxRRTicks,
      "line": event.line,
      "sourceGeneration": event.sourceGeneration,
      "sourceDigest": event.sourceDigest,
    }
    vm.store.requestHistoricalNavigation("ct/event-jump", args)

proc emitVisibleAnchorForRow*(vm: EventLogVM; rowIdx: int)

proc setViewport*(vm: EventLogVM; v: Viewport) =
  ## The size and scroll position the view was given — the ONE way a view
  ## tells this ViewModel what it shows (Viewport-Driven-Loading V1). The
  ## report is SHOWN at once (`shownViewport`, which the footer reads); the
  ## REQUEST is debounced on the store's `viewportScheduler`, and the
  ## pane's load (`rowsLoad`) then asks for the window `viewport.listWindow`
  ## derives.
  # A mirror reports its measured size to the primary and keeps it too.
  discard vm.actionSink.forwards("viewport", "set", %*{
    "pane": "eventLog", "rows": v.rows, "depth": v.cols,
    "firstRow": v.firstRow})
  vm.shownViewport.val = v
  vm.viewportGate.submit(v)
  if not vm.suppressSyncEmit and not vm.onVisibleAnchorChangedProc.isNil:
    let centerRow = v.firstRow + max(0, v.rows div 2)
    vm.emitVisibleAnchorForRow(centerRow)

proc reportMeasure*(vm: EventLogVM; v: Viewport; rowPx: float) =
  ## What the pane's host measured: `v`, at rows `rowPx` apart. Reports at the
  ## pitch the ViewModel already holds are debounced like any other (a
  ## scroll's window request must be; the footer follows each one anyway,
  ## through `setViewport`'s `shownViewport`); one that carries a NEW pitch
  ## is applied to the request at once.
  ##
  ## With no row rendered there is no pitch to measure, so the pane has to ask
  ## for its first rows at a fallback pitch, and the size that gives is
  ## provisional. When the rows arrive the true size is known, and debouncing
  ## it leaves the footer on the provisional range until the timer can fire:
  ## measured at `c12d777ef`, a 355 px pane said "to 15" at the fallback 24 px
  ## for about 0.8 s after its 26.79 px rows had made it 14, because long
  ## main-thread work delayed the timer (codetracer-pm issue 2026-10-25). The
  ## debounce coalesces bursts, and a pitch change is not one: a pitch settles
  ## once, while a scroll keeps it, so nothing here defeats it.
  ##
  ## A hidden pane's report (no rows; its rows have no boxes, so it names the
  ## fallback pitch) also differs from a measured pitch, but it measures
  ## nothing, and it stays debounced as it always was: a hide must not cut a
  ## pending report's wait short. Its fallback pitch does replace the held one,
  ## so the pane's first report when shown again applies at once too.
  let wasPitch = vm.rowHeightPx.val
  vm.setRowHeightPx(rowPx)
  vm.setViewport(v)
  if v.measured and vm.rowHeightPx.val != wasPitch:
    vm.viewportGate.flush()

proc followStop*(vm: EventLogVM; follow = true) =
  ## Name the current stop in each window request, and ask again on a move
  ## (`followsStop`).
  vm.followsStop = follow

proc isFiltered*(vm: EventLogVM): bool =
  ## Whether the list the pane pages through is narrower than the log: a
  ## search or a kind filter is in effect.
  vm.searchQuery.val.len > 0 or vm.selectedKinds.val.len > 0

proc listTotal*(vm: EventLogVM): int =
  ## The size of the list the pane pages through: the filtered count under a
  ## search or a kind filter, the whole log's otherwise.
  if vm.isFiltered: vm.store.eventLog.recordsFiltered.val
  else: vm.store.eventLog.recordsTotal.val

proc shownPage(v: Viewport): int =
  ## The page `v` shows: `currentPage`'s rule, applied to the shown viewport.
  if v.rows > 0: max(0, v.firstRow) div v.rows else: 0

proc nextPage*(vm: EventLogVM) =
  ## Show the next screenful of rows, clamped to the last page.
  ##
  ## The step starts from `shownViewport`, what the footer shows, not from
  ## the debounced `viewport` / `currentPage`, which lag a scroll burst by
  ## `ViewportDebounceMs`: stepping from them moved the footer backwards
  ## (pxor #904 review). The step is one more report, so the burst it joins
  ## still asks for one window.
  if vm.actionSink.forwards("eventLog", "nextPage", %*{}):
    return
  let v = vm.shownViewport.val
  if v.rows <= 0:
    return
  let maxPage = (vm.listTotal + v.rows - 1) div v.rows - 1
  let next = shownPage(v) + 1
  if next <= maxPage:
    vm.setViewport(v.scrolledTo(next * v.rows))

proc prevPage*(vm: EventLogVM) =
  ## Show the previous screenful of rows, clamped to the first page. From
  ## `shownViewport`, as `nextPage`.
  if vm.actionSink.forwards("eventLog", "prevPage", %*{}):
    return
  let v = vm.shownViewport.val
  let prev = shownPage(v) - 1
  if v.rows > 0 and prev >= 0:
    vm.setViewport(v.scrolledTo(prev * v.rows))

proc sort*(vm: EventLogVM; column: int) =
  ## Sort by the given column. If already sorting by this column,
  ## toggle the direction. Otherwise, set the column and default
  ## to ascending.
  if vm.actionSink.forwards("eventLog", "sort", %*{"column": column}):
    return
  if vm.sortColumn.val == column:
    vm.sortAscending.val = not vm.sortAscending.val
  else:
    vm.sortColumn.val = column
    vm.sortAscending.val = true

proc order*(vm: EventLogVM): EventLogOrder =
  ## PLAT-50: the order `sortColumn` / `sortAscending` say, by column: the
  ## index is into the columns shown.
  let shown = vm.columns.val.visibleColumns
  let col = vm.sortColumn.val
  EventLogOrder(column: (if col >= 0 and col < shown.len: shown[col]
                         else: elcTick),
                ascending: vm.sortAscending.val)

proc sortBy*(vm: EventLogVM; order: EventLogOrder) =
  ## PLAT-50: order the log by `order` (the header click's answer,
  ## `clickedHeader`) — the column's index among those shown, and the
  ## direction.
  if vm.actionSink.forwards("eventLog", "sortBy",
      %*{"order": sinkArg(order)}):
    return
  let shown = vm.columns.val.visibleColumns
  let at = shown.find(order.column)
  vm.sortColumn.val = max(0, at)
  vm.sortAscending.val = order.ascending

proc toggleColumnsMenu*(vm: EventLogVM) =
  ## `columnsMenuOpen` is view-local state: not synced, so this must NOT
  ## forward to the host — the panel owns its own menu visibility.
  vm.columnsMenuOpen.val = not vm.columnsMenuOpen.val

proc showColumn*(vm: EventLogVM; col: EventLogColumn): bool =
  var c = vm.columns.val
  result = c.showColumn(col)
  if result: vm.columns.val = c

proc hideColumn*(vm: EventLogVM; col: EventLogColumn): bool =
  var c = vm.columns.val
  result = c.hideColumn(col)
  if result: vm.columns.val = c

proc toggleColumn*(vm: EventLogVM; col: EventLogColumn): bool =
  var c = vm.columns.val
  result = c.toggleColumn(col)
  if result:
    vm.columns.val = c
    if not vm.onColumnsLayoutChanged.isNil: vm.onColumnsLayoutChanged()

proc moveColumn*(vm: EventLogVM; col: EventLogColumn; delta: int): bool =
  var c = vm.columns.val
  result = c.moveColumn(col, delta)
  if result:
    vm.columns.val = c
    if not vm.onColumnsLayoutChanged.isNil: vm.onColumnsLayoutChanged()

proc placeColumn*(vm: EventLogVM; col, target: EventLogColumn): bool =
  var c = vm.columns.val
  result = c.placeColumn(col, target)
  if result:
    vm.columns.val = c
    if not vm.onColumnsLayoutChanged.isNil: vm.onColumnsLayoutChanged()

proc placeColumnLower*(vm: EventLogVM; col: EventLogColumn): bool =
  var c = vm.columns.val
  result = c.placeColumnLower(col)
  if result:
    vm.columns.val = c
    if not vm.onColumnsLayoutChanged.isNil: vm.onColumnsLayoutChanged()

proc setColumnWidth*(vm: EventLogVM; col: EventLogColumn;
                     cells: int): bool =
  ## PLAT-70 Part B: `col` is `cells` wide (§5.2) — a drag on a separator,
  ## `:column-width`, the desktop's `colResize`.
  var c = vm.columns.val
  result = c.setColumnWidth(col, cells)
  vm.columns.val = c

proc setTableMetrics*(vm: EventLogVM; cells: int; charPx: float) =
  ## PLAT-70 Part I: the columns' viewport a pixel front-end measured.
  let m = (cells: max(0, cells), charPx: max(0.0, charPx))
  if vm.tableMetrics.val != m:
    vm.tableMetrics.val = m

proc resizeColumn*(vm: EventLogVM; col: EventLogColumn;
                   delta, current: int): bool =
  ## PLAT-70 Part B: `table.resize-column(column, delta)`.
  var c = vm.columns.val
  result = c.resizeColumn(col, delta, current)
  vm.columns.val = c

proc setSearchQuery*(vm: EventLogVM; query: string) =
  ## Search the log: the engine returns only the matching events
  ## (`ct/event-load`'s `search`), and the pane shows them from the top.
  if vm.actionSink.forwards("eventLog", "setSearchQuery",
      %*{"query": query}):
    return
  batch(proc() =
    vm.searchQuery.val = query
    vm.setViewport(vm.shownViewport.val.scrolledTo(0)))

proc clearSearchQuery*(vm: EventLogVM) =
  ## Clear the active live search query.
  if vm.isNil:
    return
  if vm.searchQuery.val.len == 0:
    return
  vm.setSearchQuery("")

proc filteredRowCountLabel*(vm: EventLogVM): string =
  ## Compact live filtered row count label (e.g. `"3 / 42"`) shown while
  ## searching/filtering the Event Log.
  if vm.isNil:
    return ""
  let shown = vm.listTotal
  let total = vm.totalEventCount.val
  if total > 0 and shown != total:
    $shown & " / " & $total
  else:
    $shown & (if shown == 1: " match" else: " matches")

proc toggleSyncScroll*(vm: EventLogVM) =
  if vm.isNil:
    return
  if not vm.onToggleSyncScrollProc.isNil:
    vm.onToggleSyncScrollProc()
  elif not vm.syncScrollEnabled.isNil:
    vm.syncScrollEnabled.val = not vm.syncScrollEnabled.val

proc findNearestRowForTick*(rows: openArray[EventLogRow]; targetTick: uint64;
                            targetEventId: uint64 = 0'u64): int =
  ## Return the index in `rows` chronologically closest to `targetTick`
  ## (breaking exact matches by `targetEventId` when supplied), or -1 if empty.
  if rows.len == 0:
    return -1
  if targetEventId != 0'u64:
    for i, r in rows:
      if r.eventId == targetEventId:
        return i
  var bestIdx = 0
  var bestDiff = high(uint64)
  for i, r in rows:
    let t = if r.rrTicks != 0'u64: r.rrTicks else: r.eventId
    let diff = if t >= targetTick: t - targetTick else: targetTick - t
    if diff < bestDiff:
      bestDiff = diff
      bestIdx = i
      if diff == 0'u64:
        break
  bestIdx

proc emitVisibleAnchorForRow*(vm: EventLogVM; rowIdx: int) =
  ## Notify listeners of the visible Event Log row during user scroll.
  ## Strictly no-op while `suppressSyncEmit` is active to prevent feedback loops.
  if vm.isNil or vm.suppressSyncEmit or vm.onVisibleAnchorChangedProc.isNil:
    return
  let chronRows = vm.chronologyRows.val
  let rawRows = vm.eventRows.val
  var chosen: Option[EventLogRow] = none(EventLogRow)
  var effectiveIdx = max(0, rowIdx)
  if chronRows.len > 0:
    let clamped = clamp(effectiveIdx, 0, chronRows.high)
    effectiveIdx = clamped
    chosen = some(chronRows[clamped])
  elif rawRows.len > 0:
    let loadedStart = vm.store.eventLog.loadedStart.val
    let localIdx = clamp(effectiveIdx - loadedStart, 0, rawRows.high)
    effectiveIdx = loadedStart + localIdx
    chosen = some(rawRows[localIdx])
  if chosen.isNone:
    return
  let row = chosen.get
  var markerId = 0
  for m in vm.markerRows.val:
    if m.eventIndex == row.eventIndex or (m.stepId > 0 and uint64(m.stepId) == row.rrTicks):
      markerId = m.markerId
      break
  vm.onVisibleAnchorChangedProc(EventLogVisibleAnchor(
    rowIndex: effectiveIdx,
    tick: if row.rrTicks != 0'u64: row.rrTicks else: row.eventId,
    eventId: row.eventId,
    markerId: markerId,
    processName: row.processName,
  ))

proc scrollToChronologicalAnchor*(vm: EventLogVM; targetTick: uint64;
                                  targetEventId: uint64 = 0'u64): int =
  ## Programmatically scroll the Event Log to the row nearest `targetTick`
  ## (or `targetEventId`) without re-emitting a scroll sync event back.
  if vm.isNil:
    return -1
  let chronRows = vm.chronologyRows.val
  let rawRows = vm.eventRows.val
  var targetIdx = -1
  if chronRows.len > 0:
    targetIdx = findNearestRowForTick(chronRows, targetTick, targetEventId)
  elif rawRows.len > 0:
    let local = findNearestRowForTick(rawRows, targetTick, targetEventId)
    if local >= 0:
      targetIdx = vm.store.eventLog.loadedStart.val + local
  if targetIdx < 0:
    return -1
  let prevSuppress = vm.suppressSyncEmit
  vm.suppressSyncEmit = true
  try:
    let cur = vm.syncScrollRequest.val
    vm.syncScrollRequest.val = EventLogScrollRequest(
      serial: cur.serial + 1,
      targetRow: targetIdx,
      targetTick: targetTick,
    )
    let vp = vm.shownViewport.val
    if vp.rows > 0:
      vm.setViewport(vp.scrolledTo(targetIdx))
  finally:
    vm.suppressSyncEmit = prevSuppress
  targetIdx

proc normalizedKinds(kinds: seq[bool]): seq[bool] =
  ## Every kind selected is no filter at all: kept as the empty selection, so
  ## the unfiltered log has one spelling and asks the engine nothing extra.
  for selected in kinds:
    if not selected:
      return kinds
  @[]

proc setSelectedKinds*(vm: EventLogVM; kinds: seq[bool]) =
  ## Filter the log by kind (one flag per `EventLogKind` ordinal; empty or
  ## all-true for every kind): the engine returns only the selected kinds'
  ## events, and the pane shows them from the top, as a search does.
  if vm.actionSink.forwards("eventLog", "setSelectedKinds",
      %*{"kinds": kinds}):
    return
  let normalized = normalizedKinds(kinds)
  if normalized == vm.selectedKinds.val:
    return
  batch(proc() =
    vm.selectedKinds.val = normalized
    vm.setViewport(vm.shownViewport.val.scrolledTo(0)))

const EventLogKindSource =
  staticRead("../../../common/common_types/codetracer_features/events.nim")

proc declaredEventLogKinds(src: string): seq[string] {.compileTime.} =
  ## The member names of `EventLogKind`, in ordinal order, read from its
  ## declaration (the ViewModel layer cannot import the enum: its module
  ## needs the legacy front-end's `langstring`). Anchored on the declaration,
  ## as `timeline_vm.ErrorEventKindId`'s check is.
  let at = src.find("EventLogKind* {.pure.} = enum")
  doAssert at >= 0, "EventLogKind is no longer declared where event_log_vm reads it"
  for line in src[at .. ^1].splitLines:
    let t = line.strip
    if t.startsWith("EventLogKind*") or t.len == 0 or t.startsWith("#"):
      continue
    if '*' in t or '=' in t:
      break
    result.add t.split({',', ' '})[0]

const
  EventLogKindNames* = declaredEventLogKinds(EventLogKindSource)
    ## `EventLogKind`'s names by ordinal (`kindId`).
  TraceLogEventKindId* = EventLogKindNames.find("TraceLogEvent")
    ## Ordinal of `EventLogKind.TraceLogEvent`, used to prefix tracepoint rows.

func eventLogText*(r: EventLogRow): string =
  ## The event's text as an Event Log shows it: a write is prefixed with the
  ## stream it went to — `stdout: 2 + 3 = 5` — a tracepoint hit is prefixed with
  ## `trace: `, and every other event is its content, without its line
  ## terminator (a cell holding the `\n` of a `print` draws a blank line under
  ## every event in a medium that honours it). ANSI SGR color sequences (e.g.
  ## `std/unittest` `\x1b[1m\x1b[32m`) are stripped so terminal output renders
  ## cleanly across all surfaces.
  let content = stripAnsiSgr(r.value).strip(leading = false, chars = {'\n', '\r'})
  if r.kind == "stdout":
    "stdout: " & content
  elif r.kindId == TraceLogEventKindId or r.kind == "trace":
    if content.startsWith("trace: "): content
    else: "trace: " & content
  else:
    content

func eventLogKindName*(r: EventLogRow): string =
  ## The row's kind as one word: its semantic kind when the producer gave one
  ## (`debugger-stop`), else the recorded kind's name (`Write`, `ReadFile`).
  ## What the desktop's rows carry as `data-event-kind`.
  if r.kind.len > 0 and r.kind notin ["stdout", "event"]:
    r.kind
  elif r.kindId >= 0 and r.kindId < EventLogKindNames.len:
    EventLogKindNames[r.kindId]
  else:
    $r.kindId

# ---------------------------------------------------------------------------
# M25b — Marker-row metadata + counterpart cache helpers
# ---------------------------------------------------------------------------

proc parseMarkerDirection*(raw: string): MarkerDirection =
  ## Decode the wire-encoded direction (spec §2 — lowercase `send` /
  ## `recv` / `milestone`). Returns `mdUnknown` for legacy / malformed values
  ## so the renderer can degrade gracefully instead of throwing.
  case raw
  of "send": mdSend
  of "recv": mdRecv
  of "milestone": mdMilestone
  else: mdUnknown

proc directionWireText*(direction: MarkerDirection): string =
  ## Inverse of `parseMarkerDirection` — used by the DAP outbound
  ## arguments. `mdUnknown` falls back to the empty string so a buggy
  ## consumer surfaces the failure rather than silently asking the
  ## backend for the wrong direction.
  case direction
  of mdSend: "send"
  of mdRecv: "recv"
  of mdMilestone: "milestone"
  of mdUnknown: ""

proc directionDisplayIcon*(direction: MarkerDirection): string =
  ## §5.1 row icon. The view-layer renderer concatenates the icon with
  ## the boundary chip / show value; keeping the mapping inside the
  ## ViewModel ensures both the Electron + VS Code surfaces render the
  ## same string.
  case direction
  of mdSend: "↑"
  of mdRecv: "↓"
  of mdMilestone: "◆"
  of mdUnknown: "?"

proc rowFromJson*(node: JsonNode): MarkerEventRow =
  ## Decode one `MarkerEventRow` wire entry. Tolerant of missing
  ## fields — the backend's `Option<String>` map to empty strings,
  ## which the renderer treats as "no value supplied".
  result = MarkerEventRow()
  if node.kind != JObject:
    return
  if node.hasKey("eventIndex"): result.eventIndex = node["eventIndex"].getInt
  if node.hasKey("markerId"): result.markerId = node["markerId"].getInt
  if node.hasKey("boundaryId"): result.boundaryId = node["boundaryId"].getStr
  if node.hasKey("direction"):
    result.direction = parseMarkerDirection(node["direction"].getStr)
  if node.hasKey("keyText"): result.keyText = node["keyText"].getStr
  if node.hasKey("keyValue"): result.keyValue = node["keyValue"].getStr
  if node.hasKey("showText") and node["showText"].kind == JString:
    result.showText = node["showText"].getStr
  if node.hasKey("showValue") and node["showValue"].kind == JString:
    result.showValue = node["showValue"].getStr
  if node.hasKey("description") and node["description"].kind == JString:
    result.description = node["description"].getStr
  if node.hasKey("format") and node["format"].kind == JString:
    result.format = node["format"].getStr
  if node.hasKey("sourcePath"): result.sourcePath = node["sourcePath"].getStr
  if node.hasKey("sourceLine"): result.sourceLine = node["sourceLine"].getInt
  if node.hasKey("stepId"): result.stepId = node["stepId"].getBiggestInt
  if node.hasKey("recordingId") and node["recordingId"].kind == JString:
    result.recordingId = node["recordingId"].getStr
  if node.hasKey("role") and node["role"].kind == JString:
    result.role = node["role"].getStr

func summarise*(base: string; width: int): string =
  ## `base` reduced to at most `width` CHARACTERS, with a middle ellipsis.
  ##
  ## ## WHY THIS IS NOT ON PLAT-2'S PIPELINE, AND WHY IT IS STILL NOT THE
  ## ## BYTE-INDEXED TRUNCATION THE MILESTONE'S SURVEY COMPLAINS ABOUT
  ##
  ## PLAT-2 collapsed seven "recorded value -> string" implementations into one
  ## presenter with a per-surface BUDGET, and its survey of what it replaced
  ## names "BYTES with a middle ellipsis" as one of the eleven inconsistent
  ## truncation policies. This function was that policy's last site, and it is
  ## retained rather than migrated for a reason that is about WHAT IT CUTS:
  ##
  ##   * `row.showValue` IS NOT A RECORDED `Value`. It is a string a marker
  ##     event carries on the wire, chosen by the instrumented program (§5.2's
  ##     `show` argument). Nothing decodes it into a `PValue`, no
  ##     `PresentationClass` describes it, and there is no adapter that could
  ##     produce one: the format hints beside it are `text`, `json` and `hex`,
  ##     which are string-to-string transforms of an opaque payload.
  ##   * `summary:<n>` IS A USER-FACING FORMAT SPEC, not a surface budget. The
  ##     `<n>` comes from the recorded marker, not from the pane, and the SAME
  ##     `n` must produce the same answer in the Electron renderer and in the
  ##     VS Code surface. A `Budget` is the SURFACE's declaration of what it can
  ##     hold, which is the opposite arrangement.
  ##   * The MIDDLE ellipsis is the spec's, and it is load-bearing here in a way
  ##     a budget's trailing ellipsis is not: a marker payload's identifying
  ##     part is very often its tail (an id, a status, a closing brace).
  ##
  ## WHAT WAS A DEFECT, AND IS FIXED: the previous implementation indexed
  ## `base` by BYTES (`base[0 ..< prefixLen]`, `base[^suffixLen .. ^1]`), so on
  ## any non-ASCII payload it cut in the middle of a UTF-8 sequence and emitted
  ## invalid UTF-8 to the renderer — and it compared `base.len`, a byte count,
  ## against a width the user wrote meaning characters. It counts RUNES now.
  ## `width` is in characters because that is what a person writing
  ## `summary:80` in their program means; cells are a terminal concept and this
  ## value's surfaces are a DOM.
  const Ellipsis = "…"
  let total = base.runeLen
  if total <= width:
    return base
  let usable = max(width - 1, 1)   ## 1 = the ellipsis, in characters
  # The prefix is biased larger for odd widths, so a 9-character limit on
  # "1234567890" yields "1234…7890" rather than "123…67890".
  let prefixLen = (usable + 1) div 2
  let suffixLen = usable - prefixLen
  if prefixLen + suffixLen >= total:
    return base
  result = base.runeSubStr(0, prefixLen) & Ellipsis
  if suffixLen > 0:
    result.add base.runeSubStr(total - suffixLen, suffixLen)

proc formatShowValue*(row: MarkerEventRow): string =
  ## Apply the §5.2 format hint to the row's `showValue`. The
  ## supported specs are `text`, `json`, `hex`, and `summary:<n>` —
  ## anything else falls back to the default `summary:80` behaviour.
  ##
  ## The renderer reads this proc; encoding the rules in the
  ## ViewModel layer keeps the Electron + VS Code surfaces in lockstep
  ## without duplicating the JSON pretty-print + hex-dump logic in two
  ## places.
  let base = if row.showValue.len > 0: row.showValue else: row.keyValue
  let spec = if row.format.len > 0: row.format else: DEFAULT_MARKER_FORMAT
  if spec == "text":
    return base
  if spec == "json":
    try:
      let parsed = parseJson(base)
      return parsed.pretty(2)
    except JsonParsingError, ValueError:
      return base
  if spec == "hex":
    var hex = ""
    for ch in base:
      hex.add(toHex(ord(ch), 2))
    return hex
  if spec.startsWith("summary:"):
    var width = 80
    let rest = spec[8 .. ^1]
    try:
      width = parseInt(rest)
    except ValueError:
      width = 80
    if width <= 0:
      return base
    return summarise(base, width)
  base

proc counterpartKey*(row: MarkerEventRow): CounterpartKey =
  ## Compose the `counterpartCache` lookup key. The key uses the
  ## *opposite* direction because the cache holds counterparts: a
  ## Send marker queries `(boundary, recv, key)` to find its Recv
  ## counterparts.
  let opposite =
    case row.direction
    of mdSend: mdRecv
    of mdRecv: mdSend
    of mdMilestone: mdMilestone
    of mdUnknown: mdUnknown
  (row.boundaryId, opposite, row.keyValue)

proc applyMarkerRowsResponse*(vm: EventLogVM; payload: JsonNode) =
  ## Populate `markerRows` from a `ct/event-load` response body. The
  ## body's `markers` field carries the decoded MarkerPayload rows;
  ## this proc converts them to typed `MarkerEventRow`s without
  ## re-evaluating tracepoints (the §3.2.1 contract).
  ##
  ## `payload` is the answer as any transport resolves it: a bare body, or
  ## the whole DAP response, which is what the WebAssembly core's transport
  ## gives the desktop's Event Log (`responseBody`).
  let body = responseBody(payload)
  if not body.hasKey("markers"):
    return
  let markersNode = body["markers"]
  if markersNode.kind != JArray:
    return
  var rows: seq[MarkerEventRow] = @[]
  for entry in markersNode:
    rows.add(rowFromJson(entry))
  vm.counterpartPicker.val = CounterpartPickerState()
  vm.markerRows.val = rows

proc applyPairIndexLookupResponse*(vm: EventLogVM; key: CounterpartKey; response: JsonNode) =
  ## Insert a `ct/pairIndexLookup` response into the counterpart
  ## cache. The response carries one entry per counterpart row —
  ## decoded into a `MarkerEventRow` (with `recordingId` populated)
  ## so the jump button has every field it needs without a second
  ## DAP request.
  ## `response` is a bare body or a whole DAP response (`responseBody`).
  var entries: seq[MarkerEventRow] = @[]
  let body = responseBody(response)
  if body.hasKey("counterparts"):
    let arr = body["counterparts"]
    if arr.kind == JArray:
      for entry in arr:
        entries.add(rowFromJson(entry))
  var cache = vm.counterpartCache.val
  cache[key] = entries
  vm.counterpartCache.val = cache

proc counterpartsFor*(vm: EventLogVM; row: MarkerEventRow): seq[MarkerEventRow] =
  ## Lookup helper used by the renderer.
  let key = counterpartKey(row)
  let cache = vm.counterpartCache.val
  if cache.hasKey(key):
    cache[key]
  else:
    @[]

proc requestCounterparts*(vm: EventLogVM; row: MarkerEventRow;
                          then: proc(counterparts: seq[MarkerEventRow]) = nil) =
  ## Issue `ct/pairIndexLookup` for `row`'s counterpart set and store
  ## the response in `counterpartCache`. The request is keyed by the
  ## row's `(boundary, direction, key_value)` triple per spec §5.3.
  ## Multiple rows sharing a key collapse into one cache entry — the
  ## cache key includes the *opposite* direction (see
  ## `counterpartKey`) so a single Send query satisfies every Send
  ## row sharing the same key.
  ##
  ## `then` (optional) runs once the set is known, whether it came
  ## from the cache or from a fresh lookup. It exists so the §5.3 jump
  ## gesture can be written as one call instead of duplicating the
  ## cache-hit / cache-miss split at the call site.
  let key = counterpartKey(row)
  let cache = vm.counterpartCache.val
  if cache.hasKey(key):
    if not then.isNil:
      then(cache[key])
    return
  let args = %*{
    "boundaryId": row.boundaryId,
    "direction": directionWireText(row.direction),
    "keyValue": row.keyValue,
  }
  # The counterparts are this side's cache (the chip's gesture runs where
  # the pane is), so the lookup takes this side's connection: on a `ct host`
  # page the page's, not the mirror's inert backend (`directBackend`).
  let future = vm.store.directBackend.send("ct/pairIndexLookup", args)
  let vmRef = vm
  let cacheKey = key
  let continuation = then
  onComplete(future,
    proc(response: JsonNode) =
      vmRef.applyPairIndexLookupResponse(cacheKey, response)
      if not continuation.isNil:
        continuation(vmRef.counterpartCache.val.getOrDefault(cacheKey)),
    proc(message: string) =
      # On error, install an empty counterpart slot so the renderer
      # treats the row as unmatched rather than blocking on a pending
      # request indefinitely. The error itself is surfaced through
      # the existing notification surface (not modelled here).
      vmRef.applyPairIndexLookupResponse(cacheKey, newJNull())
      if not continuation.isNil:
        continuation(@[]))

proc parseFilterBar*(raw: string): MarkerFilterBar =
  ## Tokenise the §5.4 filter input. `boundary:<id>` and `unmatched`
  ## are extracted as composable shorthands; the residual free-text
  ## composes with both per the spec wording. Multiple `boundary:`
  ## tokens keep the *last* one (the spec doesn't allow OR-of-
  ## boundaries; a single boundary id is the only meaningful query).
  result.raw = raw
  var freeTextParts: seq[string] = @[]
  for tok in raw.split({' ', '\t'}):
    if tok.len == 0:
      continue
    if tok.startsWith(MARKER_BOUNDARY_PREFIX):
      result.boundaryFilter = tok[MARKER_BOUNDARY_PREFIX.len .. ^1]
    elif tok == MARKER_UNMATCHED_TOKEN:
      result.unmatchedOnly = true
    else:
      freeTextParts.add(tok)
  result.freeText = freeTextParts.join(" ")

proc setFilterInput*(vm: EventLogVM; raw: string) =
  ## Update the filter input. Recognises the §5.4 shorthands.
  ##
  ## The free text left after the shorthands is the log's search
  ## (`ct/event-load`'s `search`). The shorthands are not: `boundary:<id>`
  ## and `unmatched` select marker rows by their boundary and their
  ## counterpart set (Correlation-Markers §5.4), which `visibleMarkerRows`
  ## reads from the marker cache. Sent as text, the engine would match them
  ## against event content and path, find nothing, and empty the pane.
  ##
  ## As `setSearchQuery` does, the pane shows the search's results from the
  ## top: the engine cuts the window from the matching events, and the old
  ## scroll offset may lie past their end. The scroll goes through the
  ## viewport, not `currentPage`, which is derived from it and moves no window.
  if vm.actionSink.forwards("eventLog", "setFilterInput",
      %*{"raw": raw}):
    return
  let bar = parseFilterBar(raw)
  batch(proc() =
    vm.filterBar.val = bar
    vm.searchQuery.val = bar.freeText
    vm.setViewport(vm.shownViewport.val.scrolledTo(0)))

proc rowMatchesFilter*(row: MarkerEventRow; filter: MarkerFilterBar; isUnmatched: bool): bool =
  ## Predicate used by the `visibleMarkerRows` memo. Encapsulated as
  ## a free proc so the unit tests can pin the matching rules without
  ## touching VM state.
  ##
  ## Only the §5.4 shorthands are applied here. The free text is the log's
  ## ONE text filter and the engine applies it (`ct/event-load`'s `search`,
  ## which matches a marker's boundary, key and shown value as well as its
  ## event's content), so the marker rows of an answer already match it.
  ## Matching it again here, on fewer fields, dropped markers the search had
  ## found by their event's content.
  if filter.boundaryFilter.len > 0 and row.boundaryId != filter.boundaryFilter:
    return false
  if filter.unmatchedOnly and not isUnmatched:
    return false
  true

proc setLoadingBanner*(vm: EventLogVM; banner: MarkerLoadingBanner) =
  ## Direct setter for the loading banner. The DAP-event integrator
  ## uses this to drive the §5.4.1 banner transitions; tests use it
  ## to assert reactive subscribers fire.
  vm.loadingBanner.val = banner

proc applyMarkerLoadEvent*(vm: EventLogVM; event: JsonNode) =
  ## Drive the loading banner from a `ct/markerLoad*` DAP event.
  ## Recognises the three event shapes per spec §3.2.1.2:
  ## `ct/markerLoadStarted { totalDeclared }`,
  ## `ct/markerLoadProgress { loaded, total }`, and
  ## `ct/markerLoadCompleted { finalLoaded }`. Unknown shapes are
  ## ignored so the consumer can route every DAP event through here
  ## without filtering.
  if event.kind != JObject:
    return
  let kind =
    if event.hasKey("event") and event["event"].kind == JString:
      event["event"].getStr
    elif event.hasKey("kind") and event["kind"].kind == JString:
      event["kind"].getStr
    else:
      ""
  let body =
    if event.hasKey("body") and event["body"].kind == JObject:
      event["body"]
    else:
      event
  case kind
  of "ct/markerLoadStarted", "markerLoadStarted":
    let total = if body.hasKey("totalDeclared"): body["totalDeclared"].getInt else: 0
    vm.loadingBanner.val = MarkerLoadingBanner(phase: mlbLoading, loaded: 0, total: total)
  of "ct/markerLoadProgress", "markerLoadProgress":
    let loaded = if body.hasKey("loaded"): body["loaded"].getInt else: 0
    let total = if body.hasKey("total"): body["total"].getInt else: 0
    vm.loadingBanner.val = MarkerLoadingBanner(phase: mlbLoading, loaded: loaded, total: total)
  of "ct/markerLoadCompleted", "markerLoadCompleted":
    let final = if body.hasKey("finalLoaded"): body["finalLoaded"].getInt else: vm.loadingBanner.val.loaded
    vm.loadingBanner.val = MarkerLoadingBanner(phase: mlbDone, loaded: final, total: final)
  else:
    discard

proc applyDiscoveredMarkers*(vm: EventLogVM; declaredCount, firedCount: int; workspaceId: string) =
  ## Drive the §5.5 empty-state banner and the §7 one-time discovery
  ## toast. Called once per session-load after the marker load
  ## completes.
  if declaredCount > 0 and firedCount == 0:
    vm.emptyState.val = MarkerEmptyState(kind: mesDeclaredNoneFired, declaredCount: declaredCount)
  else:
    vm.emptyState.val = MarkerEmptyState(kind: mesHidden, declaredCount: declaredCount)
  if declaredCount > 0 and workspaceId notin vm.dismissedWorkspaces.val:
    vm.toastState.val = MarkerToastState(
      kind: mtVisible,
      discoveredCount: declaredCount,
      workspaceId: workspaceId,
    )
  else:
    vm.toastState.val = MarkerToastState(
      kind: mtHidden,
      discoveredCount: declaredCount,
      workspaceId: workspaceId,
    )

proc dismissToast*(vm: EventLogVM; workspaceId: string) =
  ## Hide the discovery toast and record the dismissal so the same
  ## workspace doesn't re-trigger it. The dismissal log is held on
  ## the VM here; production wiring persists it through the
  ## preferences-store bridge per spec §7.
  if vm.actionSink.forwards("eventLog", "dismissToast",
      %*{"workspaceId": workspaceId}):
    return
  if workspaceId notin vm.dismissedWorkspaces.val:
    var dismissed = vm.dismissedWorkspaces.val
    dismissed.add(workspaceId)
    vm.dismissedWorkspaces.val = dismissed
  vm.toastState.val = MarkerToastState(
    kind: mtHidden,
    discoveredCount: vm.toastState.val.discoveredCount,
    workspaceId: workspaceId,
  )

proc jumpToCounterpart*(vm: EventLogVM; row: MarkerEventRow) =
  ## §5.3 jump-button action. Switches the active process via
  ## `ct/listProcesses` (when the counterpart lives in a sibling
  ## trace) then seeks the timeline via `ct/goto-ticks`. The Event
  ## Log highlights the row on the subsequent move-complete event.
  ##
  ## We deliberately do *not* introduce a new DAP request — the
  ## navigation reuses the surfaces M24 already shipped.
  if vm.loadingBanner.val.phase == mlbLoading:
    # Spec §5.4.1: "Jump-button rendering is deferred per row until
    # both endpoints of the pair are loaded." The view should not
    # render the button at all in this state, but defend in depth.
    return
  if row.recordingId.len > 0 and not vm.onSwitchProcessProc.isNil:
    # Rotate the session's active recording through the same entry
    # point the process tree and the State Pane's "Switch process"
    # menu use. An earlier revision sent `ct/listProcesses
    # {recordingId}` here and described it as the switch; that request
    # is a pure query — `dap_server.rs` builds the process list and
    # ignores every argument — so the click moved the timeline inside
    # whichever recording happened to be active and nothing rotated.
    vm.onSwitchProcessProc(row.recordingId)
  # `threadId` is REQUIRED and was missing. Rust's `GoToTicksArguments`
  # declares `{thread_id, ticks}` with no `#[serde(default)]`, so a payload
  # without it never reaches the handler: `load_args` fails and the engine
  # answers `JSON error: missing field \`threadId\``. Measured against a real
  # replay-server, not inferred — the jump moved nothing.
  #
  # It looked correct because of a coincidence of routing. `dap.nim` stamps a
  # `threadId` onto outgoing requests only when the session's `DapApi.routingThreadId != 0`,
  # i.e. only after a MULTI-process session has rotated — which the
  # `onSwitchProcessProc` call just above does when the counterpart lives in a
  # sibling recording. So the cross-recording path was accidentally
  # well-formed, and every other path sent an incomplete request and silently
  # did nothing: any single-recording session, and any case where
  # `entryForRecording` / `routingThreadId` bails out and leaves routing
  # unchanged (both of which only `cerror` and return).
  #
  # Sending it explicitly makes the payload complete by construction rather
  # than by side effect. `dap.nim` still overwrites it when multi-process
  # routing is active, which is the precedence we want: that value is the
  # recording-routing id.
  #
  # The dropped `rrTicks` was read by nothing: `dap_server.rs` deserialises
  # `GoToTicksArguments` (`ticks` only) and the backend-manager arm reads
  # `arguments.ticks`. A field no consumer reads, sitting beside the one that
  # matters, makes the next reader think the payload was considered.
  let threadId =
    if vm.store.debugger.val.threadId != 0'u32:
      int(vm.store.debugger.val.threadId)
    else:
      1
  let gotoArgs = %*{
    "threadId": threadId,
    "ticks": row.stepId,
  }
  # A move made from the pane, over this side's connection, as the lookup.
  discard vm.store.directBackend.send("ct/goto-ticks", gotoArgs)

proc isCounterpartPickerOpenFor*(vm: EventLogVM; row: MarkerEventRow): bool =
  ## True when the 1-to-many counterpart jump menu is currently open
  ## for `row`.
  let picker = vm.counterpartPicker.val
  picker.open and
    picker.sourceMarkerId == row.markerId and
    picker.sourceEventIndex == row.eventIndex and
    picker.boundaryId == row.boundaryId and
    picker.keyValue == row.keyValue

proc closeCounterpartPicker*(vm: EventLogVM) =
  ## Dismiss any open 1-to-many counterpart jump menu.
  if vm.counterpartPicker.val.open:
    vm.counterpartPicker.val = CounterpartPickerState()

proc selectCounterpart*(vm: EventLogVM; target: MarkerEventRow) =
  ## Choose one peer counterpart from an open 1-to-many picker menu,
  ## close the menu, and navigate to that peer's trace and tick.
  vm.closeCounterpartPicker()
  vm.jumpToCounterpart(target)

proc counterpartDisplayLabel*(row: MarkerEventRow): string =
  ## Primary peer label shown in a 1-to-many counterpart menu item.
  ## Prefers the manifest `role` (e.g. `"lighthouse-cl"`), falling back
  ## to `recordingId` or `boundaryId`.
  if row.role.len > 0:
    return row.role
  if row.recordingId.len > 0:
    return row.recordingId
  row.boundaryId

proc counterpartDisplayMeta*(row: MarkerEventRow): string =
  ## Compact secondary location/step hint for a 1-to-many menu item.
  if row.sourcePath.len > 0:
    var slashIdx = -1
    for i in countdown(row.sourcePath.len - 1, 0):
      if row.sourcePath[i] == '/' or row.sourcePath[i] == '\\':
        slashIdx = i
        break
    let baseName =
      if slashIdx >= 0 and slashIdx + 1 < row.sourcePath.len:
        row.sourcePath[slashIdx + 1 .. ^1]
      else:
        row.sourcePath
    if row.sourceLine > 0:
      return baseName & ":" & $row.sourceLine
    return baseName
  "@" & $row.stepId

proc jumpToCounterpartOf*(vm: EventLogVM; row: MarkerEventRow) =
  ## §5.3 — the boundary-chip gesture on a marker row.
  ##
  ## `row` is a firing in the recording currently being viewed, so it
  ## is not itself the jump target: the target is its counterpart on
  ## the other side of the boundary, which lives in a sibling
  ## recording and is the only row that carries a `recordingId`.
  ##
  ## - 0 counterparts (unmatched): close any open picker and do nothing.
  ## - 1 counterpart (1:1 pair or receiver -> 1 proposer): jump directly.
  ## - >1 counterparts (1:N broadcast/multicast fan-out): toggle the
  ##   native peer picker dropdown so the user chooses which peer
  ##   client to jump to.
  # A mirror's chip (a VS Code panel): the lookup and the jump take the
  # primary's connection to the replay, which the mirror does not have. The
  # row is named by what the primary's own copy of it carries.
  if vm.actionSink.forwards("eventLog", "jumpToCounterpartOf",
      %*{"markerId": row.markerId, "eventIndex": row.eventIndex}):
    return
  let vmRef = vm
  let sourceRow = row
  vm.requestCounterparts(row, proc(counterparts: seq[MarkerEventRow]) =
    if counterparts.len == 0:
      vmRef.closeCounterpartPicker()
      return
    if counterparts.len == 1:
      vmRef.closeCounterpartPicker()
      vmRef.jumpToCounterpart(counterparts[0])
      return
    if vmRef.isCounterpartPickerOpenFor(sourceRow):
      vmRef.closeCounterpartPicker()
    else:
      vmRef.counterpartPicker.val = CounterpartPickerState(
        open: true,
        sourceMarkerId: sourceRow.markerId,
        sourceEventIndex: sourceRow.eventIndex,
        boundaryId: sourceRow.boundaryId,
        keyValue: sourceRow.keyValue,
        counterparts: counterparts,
      ))

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createEventLogVM*(store: ReplayDataStore): EventLogVM =
  ## Create an EventLogVM inside a reactive root owned by `withViewModel`.
  ## The reactive root is disposed via `vm.dispose()`.
  ##
  ## Sets up:
  ## 1. Mutable signals with sensible defaults
  ## 2. Derived memos for `totalPages` and `isLoading`
  ## 3. The async value that loads the viewport's window of the
  ##    log when the viewport, the sort or the search changes
  withViewModel proc(dispose: proc()): EventLogVM =
    let selectedRow = createSignal(none(int))
    let viewport = createSignal(Viewport())
    let shownViewport = createSignal(Viewport())
    let currentPage = createSignal(0)
    let pageSize = createSignal(0)
    let viewportGate = newViewportGate(
      proc(): ViewportScheduler = store.viewportScheduler,
      proc(v: Viewport) =
        batch(proc() =
          viewport.val = v
          pageSize.val = max(0, v.rows)
          currentPage.val =
            if v.rows > 0: max(0, v.firstRow) div v.rows else: 0))
    let searchQuery = createSignal("")
    let selectedKinds = createSignal(newSeq[bool]())
    let rowHeightPx = createSignal(24.0)
    let reloadToken = createSignal(0)
    let sortColumn = createSignal(0)
    let sortAscending = createSignal(true)
    let columns = createSignal(defaultEventLogColumns())
    let columnsMenuOpen = createSignal(false)
    let tableMetrics = createSignal((cells: 0, charPx: 0.0))

    # Event-log state, READ OFF THE STORE rather than created here. See the
    # field declarations above for why these are aliases and not copies.
    let eventRows = store.eventLog.rows
    let totalEventCount = store.eventLog.recordsTotal
    let loadingState = store.eventLog.loadingState

    # M25b — Marker reactive surface (spec §5).
    let markerRows = createSignal(newSeq[MarkerEventRow]())
    let counterpartCache = createSignal(initTable[CounterpartKey, seq[MarkerEventRow]]())
    let counterpartPicker = createSignal(CounterpartPickerState())
    let loadingBanner = createSignal(MarkerLoadingBanner(phase: mlbIdle, loaded: 0, total: 0))
    let filterBar = createSignal(MarkerFilterBar())
    let emptyState = createSignal(MarkerEmptyState(kind: mesHidden, declaredCount: 0))
    let toastState = createSignal(MarkerToastState(kind: mtHidden, discoveredCount: 0, workspaceId: ""))
    let dismissedWorkspaces = createSignal(newSeq[string]())

    # Derived: total pages from the event count and page size. Under a search
    # the pages are cut from the MATCHING events (`ct/event-load`'s `total` is
    # then the number of matches, which the store keeps in `recordsFiltered`),
    # so counting the whole log would offer pages past the last match, each of
    # them empty. The kind filter narrows the list the same way.
    let totalPages = createMemo[int] proc(): int =
      let total =
        if searchQuery.val.len > 0 or selectedKinds.val.len > 0:
          store.eventLog.recordsFiltered.val
        else: totalEventCount.val
      let ps = pageSize.val
      if ps <= 0:
        return 0
      (total + ps - 1) div ps

    # Derived: loading indicator.
    let isLoading = createMemo[bool] proc(): bool =
      loadingState.val == lsLoading

    # Derived: the rows the viewport shows, cut from the held window (which
    # carries `TrailRows` above and `LeadRows` below them).
    let loadedStart = store.eventLog.loadedStart
    # The SHOWN viewport, so the rows follow the scroll like the footer does;
    # rows the held window does not reach yet are cut off until it arrives.
    let visibleRows = createMemo[seq[EventLogRow]] proc(): seq[EventLogRow] =
      let v = shownViewport.val
      let rows = eventRows.val
      if v.rows <= 0:
        return rows
      let first = max(0, v.firstRow) - loadedStart.val
      let lo = clamp(first, 0, rows.len)
      let hi = clamp(first + v.rows, 0, rows.len)
      if lo >= hi: @[] else: rows[lo ..< hi]

    # M25b — §5.4 visible-rows derivation. Reactive on markerRows +
    # filterBar + counterpartCache (the `unmatched` shorthand needs
    # the cache to know which rows have empty counterpart sets).
    let visibleMarkerRows = createMemo[seq[MarkerEventRow]] proc(): seq[MarkerEventRow] =
      let rows = markerRows.val
      let filter = filterBar.val
      let cache = counterpartCache.val
      var visible: seq[MarkerEventRow] = @[]
      for row in rows:
        let key = counterpartKey(row)
        let cps = if cache.hasKey(key): cache[key] else: @[]
        let isUnmatched = cps.len == 0
        if rowMatchesFilter(row, filter, isUnmatched):
          visible.add(row)
      visible

    # Derived: the §14 degraded state this pane renders.
    let degradedState = createMemo[PaneDegradation] proc(): PaneDegradation =
      resolveDegradation(store.degradedSnapshot(), EventLogPaneDegradations)

    # Unified Chronology / Typed Presets reactive state.
    let presetSig = createSignal(cpEventLog)
    let importanceFilter = createSignal(ifAll)
    let categoryFilters = createSignal(set[ChronologyCategory]({}))
    let schemaFilter = createSignal("")
    let expandedRowKey = createSignal("")
    let httpMethodFilter = createSignal("")
    let statusBucketFilter = createSignal("")
    let typedSortCol = createSignal(cscDefault)
    let typedSortAsc = createSignal(true)

    let mergedChronology = createMemo[seq[EventLogRow]] proc(): seq[EventLogRow] =
      mergeChronologyRows(eventRows.val, store.requestSpans.requests.val)

    let chronologyDisplayMode = createMemo[ChronologyDisplayMode] proc(): ChronologyDisplayMode =
      resolveDisplayMode(presetSig.val, categoryFilters.val, schemaFilter.val)

    let chronologyCategoryChips = createMemo[seq[ChronologyCategoryChip]] proc(): seq[ChronologyCategoryChip] =
      categoryChipCounts(mergedChronology.val, importanceFilter.val, categoryFilters.val)

    let chronologyRows = createMemo[seq[EventLogRow]] proc(): seq[EventLogRow] =
      filterAndSortChronologyRows(
        mergedChronology.val,
        preset = presetSig.val,
        importance = importanceFilter.val,
        categories = categoryFilters.val,
        schemaFilter = schemaFilter.val,
        searchQuery = searchQuery.val,
        httpMethodFilter = httpMethodFilter.val,
        statusFilter = statusBucketFilter.val,
        sortCol = typedSortCol.val,
        sortAsc = typedSortAsc.val)

    let hasMultipleProcesses = createMemo[bool] proc(): bool =
      hasDistinctProcesses(mergedChronology.val)

    let syncScrollEnabled = createSignal(true)
    let syncScrollAvailable = createSignal(false)
    let syncScrollRequest = createSignal(EventLogScrollRequest())

    let vm = EventLogVM(
      store: store,
      selectedRow: selectedRow,
      viewport: viewport,
      shownViewport: shownViewport,
      viewportGate: viewportGate,
      visibleRows: visibleRows,
      currentPage: currentPage,
      pageSize: pageSize,
      searchQuery: searchQuery,
      selectedKinds: selectedKinds,
      rowHeightPx: rowHeightPx,
      reloadToken: reloadToken,
      sortColumn: sortColumn,
      sortAscending: sortAscending,
      columns: columns,
      columnsMenuOpen: columnsMenuOpen,
      tableMetrics: tableMetrics,
      eventRows: eventRows,
      totalEventCount: totalEventCount,
      loadingState: loadingState,
      markerRows: markerRows,
      counterpartCache: counterpartCache,
      counterpartPicker: counterpartPicker,
      loadingBanner: loadingBanner,
      filterBar: filterBar,
      emptyState: emptyState,
      toastState: toastState,
      dismissedWorkspaces: dismissedWorkspaces,
      totalPages: totalPages,
      isLoading: isLoading,
      degradedState: degradedState,
      visibleMarkerRows: visibleMarkerRows,
      preset: cpEventLog,
      presetSignal: presetSig,
      importanceFilter: importanceFilter,
      categoryFilters: categoryFilters,
      schemaFilter: schemaFilter,
      expandedRowKey: expandedRowKey,
      httpMethodFilter: httpMethodFilter,
      statusBucketFilter: statusBucketFilter,
      typedSortCol: typedSortCol,
      typedSortAsc: typedSortAsc,
      chronologyRows: chronologyRows,
      chronologyDisplayMode: chronologyDisplayMode,
      chronologyCategoryChips: chronologyCategoryChips,
      hasMultipleProcesses: hasMultipleProcesses,
      syncScrollEnabled: syncScrollEnabled,
      syncScrollAvailable: syncScrollAvailable,
      syncScrollRequest: syncScrollRequest,
      disposeProc: dispose,
    )

    # THE ROWS SHOWN ARE AN ASYNC VALUE (`rowsLoad`): whenever page, sort or
    # search changes, the question (`rowsAsk`) does, and the backend is asked
    # for fresh event log data.  **The debugger's position is not one
    # of those things**, and the pane must never reload because the reader
    # moved.  `GUI/Core-Panes/Event-Log-Pane.md` § "What a move changes, and
    # what it does not" states the contract: the row set is a property of the
    # recording, a move changes only which rows are dimmed, and the position
    # is not a parameter of the fetch.
    #
    # Only a pane that follows the stop (``followsStop``) names the position
    # in its question.  Every pane used to: ``rrTicks`` sat in the request's
    # dedup tuple, so every jump issued a fresh ``ct/event-load``.  That
    # was the mechanism behind "the event log completely disappears after some
    # jumps".  The chain is worth spelling out, because no single link looks
    # like a bug on its own:
    #
    #   jump → ``updateDebuggerPosition`` → the auto-load effect refired
    #        → ``ct/event-load`` → the backend re-emits ``updatedEvents``
    #        → ``onUpdatedEvents`` → ``ajax.reload`` → ``ct/update-table``
    #        → ``onUpdatedTable``, which drops any response whose ``draw``
    #          is not the newest (``event_log.nim``'s ``self.drawId`` guard).
    #
    # ``store.debugger`` is reassigned once per panel per CtCompleteMove, and
    # those writes are not all equal — each panel syncs the position it saw,
    # so a single jump could fire that effect several times and put several
    # draws in flight at once.
    #
    # THIS USED TO SAY "the signal does not compare values". THAT IS FALSE.
    # IsoNim's ``writeSignal`` (isonim/core/signals.nim) returns early on
    # ``state.value == value`` and ``DebuggerState`` is a plain object, so a
    # byte-identical reassignment notifies nobody — measured at 145 identical
    # writes re-running an effect exactly once, in
    # ``src/tests/gui/tests/state/state_render_storm_test.nim``. The claim
    # survived here and in ``flow_vm.nim`` long enough to be quoted into a bug
    # brief as a measurement, and sent a fix one layer away from the defect.
    # What is true is only the first sentence above: several DIFFERING writes,
    # not a signal that fails to deduplicate.
    #
    # Whenever a
    # newer draw is issued before the previous reply lands, the previous reply
    # is discarded — and if the newest reply is the one that goes missing,
    # ``tableCallback`` is never invoked and DataTables is left holding no
    # rows at all.  That is the pane vanishing, and it explains why only
    # *some* jumps do it: it takes a lost race, not merely a jump.
    #
    # Keying on the window, the search and the sort alone means a move
    # issues no request, so there is no race to lose.
    # Nothing is given up by dropping ``rrTicks``: the backend's ``event_load``
    # cuts its window from ``start``/``count``, the sort and the search, and a
    # position (``atRRTicks``) only locates "now" in that list. Growth in a live
    # session is not this load's job either — ``event_log.nim``'s
    # CtCompleteMove subscriber emits ``CtEventLoad`` for a first load or a
    # source revision, which is where a genuinely growing event set is picked
    # up.
    # THE WINDOW IS THE VIEWPORT'S (Viewport-Driven-Loading V2): `start` /
    # `count` from `listWindow` — the Electron GUI's 10 above / 20 below,
    # every windowed list's policy (Q1) — with the sort and the search, the
    # only arguments `ct/event-load` reads. An unmeasured pane asks nothing.
    # The question is every one of those arguments (Pattern 5).
    var asked = none(EventRowsAsk)
    proc rowsAsk(): Option[EventRowsAsk] =
      let v = viewport.val
      let query = searchQuery.val
      let kinds = selectedKinds.val
      let token = reloadToken.val
      let col = sortColumn.val
      let asc = sortAscending.val
      let shown = vm.columns.val.visibleColumns
      let w = listWindow(v)
      if w.count <= 0:
        # The last question stands: a pane that is not measured for a while
        # keeps its rows, and asks nothing when it is back where it was.
        return asked
      var args = %*{
        "start": w.start,
        "count": w.count,
        "sortAscending": asc,
      }
      # PLAT-50: the engine orders by a column NAME (`sortKey`); the
      # column index alone was never read, so a sorted pane got the
      # recorded order back.
      if col >= 0 and col < shown.len:
        args["sortKey"] = %($shown[col])
      if query.len > 0:
        args["search"] = %query
      if kinds.len > 0:
        args["selectedKinds"] = %kinds
      # The stop, for a pane that follows it: read only then, so a move
      # re-asks only there.
      let atTicks =
        if vm.followsStop: int64(store.debugger.val.rrTicks) else: -1'i64
      if atTicks >= 0:
        args["atRRTicks"] = %atTicks
      asked = some(EventRowsAsk(args: $args, token: token, start: w.start,
                                searched: query.len > 0 or kinds.len > 0,
                                followsStop: atTicks >= 0))
      asked

    # AN ANSWER TO A SUPERSEDED REQUEST IS DROPPED, by the async value.
    # Answers can arrive in another order than their requests left, and every
    # answer replaces the store's window, so an older one landing last put
    # back rows the pane no longer asks for — or none at all. A pane that
    # follows the stop and is measured before the entry stop asks twice in
    # quick succession (before the stop, and at it).
    vm.rowsLoad = createAsync(
      rowsAsk,
      proc(ask: Option[EventRowsAsk]): PlatformFuture[JsonNode] =
        store.backend.send("ct/event-load", parseJson(ask.get.args)),
      onDone = proc(ask: Option[EventRowsAsk]; response: JsonNode) =
        # BOTH PROJECTIONS OF THE SAME ANSWER. The response carries
        # `events` and `markers`; the rows go through the store rather
        # than into `vm.eventRows` directly, so this load is one
        # producer among several rather than a second decoder.
        # `applyEventLogResponse` leaves the store alone when the payload
        # has no `events` key, so a marker-only answer cannot empty the log.
        store.applyEventLogResponse(response, ask.get.start,
                                    searched = ask.get.searched)
        # The live session's stops, which no engine window carries, after
        # the window that replaced them.
        for stop in vm.liveStops:
          discard store.appendLiveEventRow(stop)
        if ask.get.followsStop and responseSucceeded(response):
          store.eventLog.currentIndex.val =
            responseBody(response).getOrDefault("indexAtTick").getInt(-1)
        vm.applyMarkerRowsResponse(response))

    # IMMEDIATE IN-WINDOW CURRENT-ROW SYNC: when the debugger moves (e.g.
    # clicking an event row or stepping), update `currentIndex` synchronously
    # from the held window when the window already spans the current tick so
    # `.event-selected` moves immediately on the same frame as `.past`/`.active`/
    # `.future` instead of lagging behind on the previous row during the async
    # `ct/event-load` round-trip. Also drop any stale click selection when the
    # debugger moves away from the previously clicked row.
    var prevSyncTicks = store.debugger.val.rrTicks
    createEffect proc() =
      let now = store.debugger.val.rrTicks
      if now == prevSyncTicks:
        return
      prevSyncTicks = now
      untrack proc() =
        let rows = store.eventLog.rows.val
        let start = store.eventLog.loadedStart.val
        if rows.len > 0 and sortColumn.val == 0 and sortAscending.val:
          var bestIdx = -1
          for i, r in rows:
            if not r.noPosition and r.rrTicks <= now:
              bestIdx = i
          let firstOk = not rows[0].noPosition and rows[0].rrTicks <= now
          let lastAfter = rows[^1].noPosition or rows[^1].rrTicks > now
          if bestIdx >= 0 and (rows[bestIdx].rrTicks == now or (firstOk and lastAfter)):
            store.eventLog.currentIndex.val = start + bestIdx
          elif start == 0 and not firstOk and not rows[0].noPosition:
            store.eventLog.currentIndex.val = -1
        let sel = selectedRow.val
        if sel.isSome:
          let idx = sel.get
          if idx < 0 or idx >= rows.len or rows[idx].rrTicks != now:
            selectedRow.val = none(int)

    # A LIVE SESSION'S STOPS ARE EVENTS OF ITS LOG: each stop the debugger
    # makes in a live recording is a `debugger-stop` row, visible at once
    # (the recorded events of the live head arrive later, if at all). A
    # mirror leaves this to its primary, whose rows it receives.
    createEffect proc() =
      let dbg = store.debugger.val
      let mode = store.session.val.debugSessionMode
      if not vm.actionSink.isNil or
          mode notin {liveMcr, liveMaterialized, historicalFromLive}:
        return
      let path = dbg.location.file
      let line = dbg.location.line
      if path.len == 0 or line <= 0:
        return
      let stop = liveDebuggerStopRow(dbg, vm.liveStops.len)
      if vm.liveStops.len > 0:
        let last = vm.liveStops[^1]
        if last.rrTicks == stop.rrTicks and last.file == stop.file and
            last.line == stop.line and
            last.sourceGeneration == stop.sourceGeneration and
            last.sourceDigest == stop.sourceDigest:
          return
      untrack proc() = vm.appendLiveDebuggerStop(stop)

    vm

# ---------------------------------------------------------------------------
# Unified Chronology actions & named presets
# ---------------------------------------------------------------------------

proc setImportanceFilter*(vm: EventLogVM; filter: ImportanceFilter) =
  ## Toggle between `High-level` (`ifHighLevel`) and `All` (`ifAll`).
  if vm.actionSink.forwards("eventLog", "setImportanceFilter",
      %*{"importance": $filter}):
    return
  if vm.importanceFilter.val != filter:
    vm.importanceFilter.val = filter
    vm.expandedRowKey.val = ""

proc setCategoryFilters*(vm: EventLogVM; categories: set[ChronologyCategory]) =
  ## Replace the active category chip filter set (locked presets ignore changes).
  if vm.preset != cpEventLog:
    return
  if vm.actionSink.forwards("eventLog", "setCategoryFilters",
      %*{"count": categories.card}):
    return
  vm.categoryFilters.val = categories
  vm.expandedRowKey.val = ""

proc toggleCategoryFilter*(vm: EventLogVM; category: ChronologyCategory) =
  ## Toggle one category chip in `cpEventLog`.
  if vm.preset != cpEventLog:
    return
  var cats = vm.categoryFilters.val
  if category in cats:
    cats.excl category
  else:
    cats.incl category
  vm.setCategoryFilters(cats)

proc setSchemaFilter*(vm: EventLogVM; schemaId: string) =
  ## Narrow the chronology to a single typed schema (`"http"`, `"tx"`, etc.)
  ## or `""` for mixed mode.
  if vm.preset != cpEventLog:
    return
  vm.schemaFilter.val = schemaId.strip().toLowerAscii()
  vm.expandedRowKey.val = ""

proc setHttpMethodFilter*(vm: EventLogVM; httpMethod: string) =
  vm.httpMethodFilter.val = httpMethod.strip().toUpperAscii()
  vm.expandedRowKey.val = ""

proc setStatusBucketFilter*(vm: EventLogVM; statusFilter: string) =
  vm.statusBucketFilter.val = statusFilter.strip().toLowerAscii()
  vm.expandedRowKey.val = ""

proc toggleChronologyRowExpanded*(vm: EventLogVM; key: string) =
  if vm.expandedRowKey.val == key:
    vm.expandedRowKey.val = ""
  else:
    vm.expandedRowKey.val = key

proc sortTypedColumn*(vm: EventLogVM; col: ChronologySortCol) =
  ## Click a sortable column header in typed table mode (`cdmHttpTable` or a registered table's).
  if vm.typedSortCol.val == col:
    vm.typedSortAsc.val = not vm.typedSortAsc.val
  else:
    vm.typedSortCol.val = col
    vm.typedSortAsc.val = true

proc activateChronologyRow*(vm: EventLogVM; row: EventLogRow) =
  ## Seek the debugger straight to `row`'s `startGeid` / `rrTicks` (switching
  ## process or opening an external span container when required).
  if row.noPosition and row.startGeid <= 0 and row.externalTracePath.len == 0:
    return
  if row.externalTracePath.len > 0 and not vm.openExternalTrace.isNil:
    vm.openExternalTrace(row.externalTracePath, row.startGeid)
    return
  if row.processName.len > 0 and not vm.onSwitchProcessProc.isNil:
    vm.onSwitchProcessProc(row.processName)
  if row.startGeid > 0:
    let args = %*{
      "geid": row.startGeid,
      "spanId": int64(row.spanId),
      "schemaId": row.schemaId,
      "category": $row.category,
      "url": httpUrlOf(row),
      "httpMethod": httpMethodOf(row),
      "externalTracePath": row.externalTracePath,
    }
    vm.store.requestHistoricalNavigation("ct/seek-to-geid", args)
  else:
    let rrTicks =
      if row.rrTicks != 0'u64: row.rrTicks
      else: row.eventId
    let maxRRTicks =
      if row.maxRRTicks != 0'u64: row.maxRRTicks
      else: vm.store.timeline.val.maxRRTicks
    let args = %*{
      "kind": row.kindId,
      "content": row.value,
      "rrEventId": row.eventId,
      "eventId": row.eventId,
      "highLevelPath": row.file,
      "highLevelLine": row.line,
      "metadata": "",
      "bytes": row.value.len,
      "stdout": row.stdout,
      "directLocationRRTicks": rrTicks,
      "tracepointResultIndex": -1,
      "eventIndex": row.eventIndex,
      "base64Encoded": false,
      "maxRRTicks": maxRRTicks,
      "line": row.line,
      "sourceGeneration": row.sourceGeneration,
      "sourceDigest": row.sourceDigest,
    }
    vm.store.requestHistoricalNavigation("ct/event-jump", args)

proc applyChronologyPreset*(vm: EventLogVM; preset: ChronologyPreset;
                            initialImportance = ifHighLevel) =
  ## Reconfigure an `EventLogVM` instance to a named preset (`cpEventLog`,
  ## `cpHttpRequests`, or a registered typed table's).
  batch(proc() =
    vm.preset = preset
    vm.presetSignal.val = preset
    vm.importanceFilter.val =
      if preset == cpEventLog: initialImportance else: ifAll
    vm.categoryFilters.val = presetLockedCategories(preset)
    vm.schemaFilter.val = presetSchema(preset)
    vm.httpMethodFilter.val = ""
    vm.statusBucketFilter.val = ""
    vm.typedSortCol.val = cscDefault
    vm.typedSortAsc.val = true
    vm.expandedRowKey.val = "")

proc createChronologyVM*(store: ReplayDataStore;
                         preset: ChronologyPreset = cpEventLog;
                         initialImportance: ImportanceFilter = ifHighLevel): EventLogVM =
  ## Instantiate the shared Chronology / Event Log ViewModel with a named preset:
  ## - `cpEventLog`: full controls (`High-level | All` + category chips + mixed/typed)
  ## - `cpHttpRequests`: lean preset narrowed to `http`, typed sortable HTTP columns
  ## - a registered `ChronologyTypedTable`'s preset: that table's schema and columns
  result = createEventLogVM(store)
  result.applyChronologyPreset(preset, initialImportance)

proc createHttpRequestsChronologyVM*(store: ReplayDataStore): EventLogVM =
  ## Lean `HTTP Requests` preset over the shared Chronology ViewModel.
  createChronologyVM(store, preset = cpHttpRequests, initialImportance = ifAll)

# ---------------------------------------------------------------------------
# The columns as JSON: one ViewModel's columns given to another
# ---------------------------------------------------------------------------

proc columnsToJson*(columns: EventLogColumns): JsonNode =
  ## `columns` as JSON, each column by its name: what a renderer whose Event
  ## Log is drawn by its WebAssembly core sends that core, and the core sends
  ## back when its own pane changed them (`columnsFromJson`).
  var order = newJArray()
  for col in columns.order:
    order.add %($col)
  var hidden = newJArray()
  var widths = newJObject()
  for col in EventLogColumn:
    if col in columns.hidden:
      hidden.add %($col)
    widths[$col] = %columns.widths[col]
  %*{"order": order, "hidden": hidden, "widths": widths,
     "focused": $columns.focused}

proc columnsFromJson*(node: JsonNode; base: EventLogColumns): EventLogColumns =
  ## `columnsToJson`'s value read back over `base`: a name this build does not
  ## know is skipped, and a column `order` does not name keeps its place
  ## after the named ones, so the result always holds every column once.
  result = base
  if node.isNil or node.kind != JObject:
    return
  if node.hasKey("order") and node["order"].kind == JArray:
    var order: seq[EventLogColumn] = @[]
    for item in node["order"]:
      let (known, col) = parseEventLogColumn(item.getStr)
      if known and col notin order:
        order.add col
    for col in base.order:
      if col notin order:
        order.add col
    result.order = order
  if node.hasKey("hidden") and node["hidden"].kind == JArray:
    result.hidden = {}
    for item in node["hidden"]:
      let (known, col) = parseEventLogColumn(item.getStr)
      if known:
        result.hidden.incl col
  if node.hasKey("widths") and node["widths"].kind == JObject:
    for name, width in node["widths"]:
      let (known, col) = parseEventLogColumn(name)
      if known and width.kind == JInt:
        result.widths[col] = width.getInt
  if node.hasKey("focused"):
    let (known, col) = parseEventLogColumn(node["focused"].getStr)
    if known:
      result.focused = col
