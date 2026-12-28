## views/isonim_event_log_view.nim
##
## The Event Log panel: ONE generic view, `renderEventLogPanel[R, N]`, over
## `EventLogVM` — under `MockRenderer` for the headless tests, under
## `WebRenderer` for the desktop (mounted by `ui/panel_host.mountPanel`), the
## VS Code webview and the storybook.
##
## The rows are a keyed list (`forEachKeyed`) of the window the ViewModel
## holds, each keyed by its position in the list the pane pages through, so a
## scroll that slides the window keeps the rows it still shows. They sit
## `loadedStart` rows down inside a scroll area as tall as the whole
## (filtered) list, so the scrollbar spans the log and a scrolled-to window
## lands where it belongs. The panel host measures the area and reports it to
## the ViewModel (`setViewport`, `setRowHeightPx`), which asks the engine for
## the rows it shows (`ct/event-load`).
##
## The markup keeps the class names the desktop's Event Log always had — the
## dense table's `tbody tr` rows with their `data-*` identity, the
## `.eventLog-index` / `.rr-ticks-time` / `.eventLog-text` cells, the
## `.data-tables-footer` counters — which the Playwright page objects read
## (`src/tests/gui/page-objects/panes/event-log/`) and the stylesheets size.
##
## What only a browser has — the search field's typing, the footer's row
## field, the expander of a multi-line event and the scrollbar scrubber — is
## decoration added under `when N is isonim_dom.Element`.

import std/[math, options, strutils]
import ./field_keys

import isonim/core/[signals, computation]
import isonim/dsl/ui
import isonim/dsl/components
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom
  from std/jsffi import JsObject
  from ./list_scrubber_dom import attachListScrubber
  from ./table_fit_dom import attachEventLogFit
  # Enter and Space on a `role="button"` row or header cell are its click.
  import ./isonim_activation
  import ./keyboard_focus
  from ./row_link_dom import attachRowLinkClicks

  when not declared(isonim_dom.preventDefault):
    proc preventDefault(ev: isonim_dom.Event) {.importcpp: "#.preventDefault()".}
  proc startDrag(ev: isonim_dom.Event; payload: cstring) {.importcpp:
    "(function(e, p){ if (e.dataTransfer) { e.dataTransfer.effectAllowed = 'move'; e.dataTransfer.setData('text/plain', p); } })(#, #)".}
  proc showMoveCursor(ev: isonim_dom.Event) {.importcpp:
    "(function(e){ if (e.dataTransfer) { e.dataTransfer.dropEffect = 'move'; } })(#)".}
  proc addClass(el: isonim_dom.Element; cls: cstring) {.importcpp: "#.classList.add(#)".}
  proc removeClasses(el: isonim_dom.Element; a, b, c: cstring) {.importcpp: "#.classList.remove(#, #, #)".}
  proc clickDetail(ev: isonim_dom.Event): int {.importcpp: "#.detail".}
  proc stopClick(ev: isonim_dom.Event) {.importcpp: "#.stopPropagation()".}
  proc focusElement(el: isonim_dom.Element) {.importcpp: "#.focus()".}

when defined(ctWasmCore):
  # The command-frame renderer a WebAssembly core draws through
  # (`src/frontend/web_core/web_core.nim`). Imported before the generic procs
  # below for the reason `isonim_calltrace_view.nim` gives: a generic binds a
  # renderer call at its definition when only one overload is in scope.
  import isonim/web/frame_renderer
  import ./frame_mock_events

import ../store/types
import ./row_links
import ../viewmodels/event_log_vm
# The boundary messages as a section that folds away (Nikolay, 2026-12-14).
import ./isonim_event_log_messages_view
when not defined(js):
  # A native renderer's table cells (`attachNativeTableOverflow` below).
  import ./table_overflow_native
from ../viewmodels/table_overflow import pxOfCells, EventLogTablePane, oneLine
from std/unicode import runeLen
# PLAT-70 Part I: fit or scroll (Horizontal-Overflow.md §5.5).
import ../viewmodels/table_fit

export signals, computation, components

# ---------------------------------------------------------------------------
# What the DSL binds: free procs, so each attribute and text is one effect
# ---------------------------------------------------------------------------

const
  EventLogColumnsButtonClass* = "eventLog-columns-button"
  EventLogColumnsButtonText* = "Columns"
  ## The plus is the icon collection's `icons-lg=plus-sm`, painted by CSS
  ## (`.eventLog-columns-icon`); it was a typed "+".  Since 2026-12-14 it is
  ## the button's narrow face only: with room the button reads "Columns".
  EventLogColumnsIconClass* = "eventLog-columns-icon"
  EventLogToolbarClass* = "eventLog-toolbar"
    ## The Find event / Filter / Columns row; its width picks the buttons'
    ## faces (word or icon).
  EventLogToolbarLabelClass* = "eventLog-toolbar-label"
    ## A toolbar button's word, hidden when the toolbar is narrow.
  EventLogFilterButtonClass* = "eventLog-filter-button"
  EventLogFilterButtonText* = "Filter"
  EventLogFilterIconClass* = "eventLog-filter-icon"
    ## The filter's narrow face: the "…" (`icons-lg=tab-menu`).
  EventLogColumnsMenuClass* = "eventLog-columns-menu"
  EventLogColumnOptionClass* = "eventLog-column-option"
  EventLogColumnCheckClass* = "eventLog-column-check"
  ## The drag handle at a row's end (Nikolay, 2026-10-20): the design
  ## system's `type=arrows-expand-vertical-diamond, theme=dark`.  Rows are
  ## reordered by dragging; it replaced the move-left / move-right arrows.
  EventLogColumnHandleClass* = "eventLog-column-handle"
  EventLogColumnMoveDownOperation* = "event-log.columns.move-down"
    ## The operation a Columns menu row's handle carries: Enter or Space on
    ## the focused handle (`isonim_activation` turns them into its click)
    ## moves its row one lower. The front-end's router performs it
    ## (`ui/event_log`), so a user's keybindings row can rebind it.
  EventLogColumnDraggingClass* = "dragging"
  EventLogColumnDropBeforeClass* = "drop-before"
  EventLogColumnDropAfterClass* = "drop-after"
  EventLogColumnGripClass* = "eventLog-column-grip"
    ## A header cell's separator grip, at its right edge (Horizontal-
    ## Overflow.md §5.2): a drag on it resizes the column (`ui/event_log`).
  EventLogColumnGripAttribute* = "data-ct-column-separator"
    ## On the grip: its column.
  EventLogRowClass* = "eventLog-row"
    ## Every event row; the panel host measures the rows' advance by it.
  EventLogScrollBodyClass* = "eventLog-scroll-body"
    ## The element that scrolls: the panel host's measured viewport.
  EventLogEmptyText* =
    "The current record appears to not have any system events like " &
    "std read/write, network or disc operations. You can add trace point " &
    "events to your code by selecting any line of code and pressing \"Enter\""
    ## What an empty log says (the desktop table's `emptyTable` text).

proc displayIf(cond: bool): string =
  if cond: "block" else: "none"

proc columnsButtonClass(vm: EventLogVM): string =
  ## The "Columns +" button: the medium control size (26px, the height of the
  ## search field beside it), and `open` while its menu is up — the button
  ## look's active state, the brand border every menu trigger shows
  ## (`control-button-active`, button.styl).
  let base = "ct-button-md-secondary " & EventLogColumnsButtonClass
  if vm.columnsMenuOpen.val: base & " open" else: base

proc columnCheckClass*(vm: EventLogVM; col: EventLogColumn): string =
  ## The check is the shared menu row's icon slot (`ct-menu-item-icon`,
  ## menu_item.styl); `checked` stays for the GUI tests that read it.
  EventLogColumnCheckClass & " ct-menu-item-icon" &
    (if vm.columns.val.isVisible(col): " checked" else: "")

proc columnCheckState*(vm: EventLogVM; col: EventLogColumn): string =
  ## `data-state` of the shared checkbox (`ct-checkmark`, checkmark.styl) —
  ## it replaced the ☑ / ☐ text glyphs.
  if vm.columns.val.isVisible(col): "checked" else: "unchecked"

proc columnOptionTitle*(col: EventLogColumn): string =
  eventLogColumnTitle(col)

proc columnClass*(col: EventLogColumn): string =
  ## A column's cells' class — a header cell's and a body cell's alike, so
  ## the rules that size one size the other.
  case col
  of elcTick: "direct-location-rr-ticks eventLog-cell"
  of elcIndex: "eventLog-index eventLog-cell"
  of elcLocation: "eventLog-fullpath eventLog-cell"
  of elcKind: "eventLog-event eventLog-cell"
  of elcOutput: "eventLog-text eventLog-cell"

# ---------------------------------------------------------------------------
# PLAT-70 Part I: the columns fit or scroll (Horizontal-Overflow.md §5.5)
# ---------------------------------------------------------------------------

const DesktopColumnGapCells* = 1
  ## The space between two columns, in characters (the cells' padding): the
  ## terminal's `GapCells`, so both lay out the same table.

var fitCache: tuple[key: string; fit: TableFit]

proc rowLocation*(row: EventLogRow): string

proc desktopFit*(vm: EventLogVM): TableFit =
  ## The Event Log's columns in CHARACTERS of the table's font, laid out by
  ## the shared solver over the viewport the panel measured
  ## (`EventLogVM.tableMetrics`) and each column's widest cell over the rows
  ## held — the terminal's declaration (`eventLogFitColumns`,
  ## `eventLogDefaultCells`) in the terminal's units, so the desktop and the
  ## terminal make the same decision for the same rows and width (HO-13).
  let m = vm.tableMetrics.val
  let columns = vm.columns.val
  let rows = vm.eventRows.val
  var key = $m.cells & "|" & $columns.visibleColumns & "|" & $rows.len & "|" &
            $vm.reloadToken.val
  for col in EventLogColumn: key.add "," & $columns.widths[col]
  if rows.len > 0:
    key.add "|" & $rows[0].eventId & "|" & $rows[rows.len div 2].eventId &
            "|" & $rows[^1].eventId
  if fitCache.key == key:
    return fitCache.fit
  var widest: array[EventLogColumn, int]
  for row in rows:
    widest[elcTick] = max(widest[elcTick], ($row.rrTicks).len)
    widest[elcIndex] = max(widest[elcIndex], ($row.eventId).len)
    widest[elcLocation] = max(widest[elcLocation], rowLocation(row).runeLen)
    widest[elcOutput] = max(widest[elcOutput],
                            oneLine(eventLogText(row)).runeLen)
  result = fitTable(columns.eventLogFitColumns(widest, eventLogDefaultCells()),
                    m.cells, DesktopColumnGapCells)
  fitCache = (key, result)

proc desktopScrolls*(vm: EventLogVM): bool =
  ## SCROLL: the columns' floors do not fit the measured viewport — the
  ## table is laid out at them and its body scrolls sideways (HO-11).
  vm.tableMetrics.val.cells > 0 and vm.desktopFit.overflows

proc fitPx(vm: EventLogVM; cells: int): int =
  int(round(float(cells) * vm.tableMetrics.val.charPx))

proc tableMinWidthStyle*(vm: EventLogVM): string =
  ## The header's and the rows' width in SCROLL: the laid-out table's.
  if vm.desktopScrolls: "min-width: " & $vm.fitPx(vm.desktopFit.contentUnits) & "px"
  else: ""

proc scrollBodyStyle*(vm: EventLogVM): string =
  ## The body scrolls sideways only in SCROLL (the bar is overflow-only).
  if vm.desktopScrolls: "overflow-x: auto" else: ""

proc fitModeOf*(vm: EventLogVM): string =
  ## `data-ct-fit` on the table: the solver's mode, `fit` until measured.
  if vm.tableMetrics.val.cells <= 0: $fmFit else: $vm.desktopFit.mode

proc columnWidthStyle*(vm: EventLogVM; col: EventLogColumn): string =
  ## A column's width as its cells' style — header and body alike. In SCROLL
  ## (PLAT-70 Part I) every column is the solver's width; otherwise a column
  ## the user set (`EventLogColumns.widths`, `ColumnCellPx` pixels a cell) is
  ## that width and the others the stylesheet's own (Horizontal-Overflow.md
  ## §5.2), whose flex layout is the solver's FIT and SHRINK rule (fixed
  ## columns, the output the flex column).
  if vm.desktopScrolls:
    let fit = vm.desktopFit
    let k = vm.columns.val.visibleColumns.find(col)
    if k >= 0 and k < fit.widths.len:
      let px = $vm.fitPx(fit.widths[k] + DesktopColumnGapCells) & "px"
      return "flex: 0 0 " & px & "; width: " & px & "; max-width: " & px &
             "; min-width: " & px & "; box-sizing: border-box"
  let cells = vm.columns.val.widths[col]
  if cells <= 0: ""
  else:
    let px = $pxOfCells(cells) & "px"
    "flex: 0 0 " & px & "; width: " & px & "; max-width: " & px &
      "; min-width: " & px

proc columnHeaderText*(vm: EventLogVM; col: EventLogColumn): string =
  ## A header's label, with the order's arrow on the ordering column once the
  ## order is not the recorded one (tick, ascending).
  let order = vm.order()
  let title = eventLogColumnTitle(col)
  if order != RecordedEventOrder and order.column == col and title.len > 0:
    title & (if order.ascending: " ▲" else: " ▼")
  else:
    title

proc listPositions*(vm: EventLogVM): seq[int] =
  ## The positions, in the list the pane pages through, of the rows the
  ## ViewModel holds — the keys of the rows drawn.
  let start = vm.store.eventLog.loadedStart.val
  for i in 0 ..< vm.eventRows.val.len:
    result.add start + i

proc rowAt*(vm: EventLogVM; position: int): EventLogRow =
  ## The held row at `position`; an empty row once the window moved past it
  ## (its node is about to be dropped).
  let at = position - vm.store.eventLog.loadedStart.val
  let rows = vm.eventRows.val
  if at >= 0 and at < rows.len: rows[at] else: EventLogRow()

proc cellKey*(vm: EventLogVM; position: int; col: EventLogColumn): string =
  ## A body cell's name in the table panes' model (`data-ct-cell`): the pane,
  ## the event's id and the column, so it is cut, hovered and its `…`
  ## pressed through `table_overflow_dom` (Horizontal-Overflow.md §5).
  EventLogTablePane & "|" & $vm.rowAt(position).eventId & "|" & $col

proc rowClass*(vm: EventLogVM; position: int): string =
  ## A row's class: where it is against the debugger's position (`past`,
  ## `active`, `future` — the dimming a move changes, and the only thing it
  ## changes), and whether it is the current event (`event-selected`).
  let row = vm.rowAt(position)
  let now = vm.store.debugger.val.rrTicks
  let timing =
    if row.rrTicks < now: "past"
    elif row.rrTicks == now: "active"
    else: "future"
  var cls = EventLogRowClass & " " & timing
  if vm.store.eventLog.currentIndex.val == position:
    cls.add " event-selected"
  let sel = vm.selectedRow.val
  if sel.isSome and sel.get == position - vm.store.eventLog.loadedStart.val:
    cls.add " selected"
  cls

proc tickPercent(vm: EventLogVM; row: EventLogRow): float =
  ## Where the event's tick is on the recording's extent, for its tick bar.
  let timeline = vm.store.timeline.val
  let lo = float(timeline.minRRTicks)
  let hi = float(max(timeline.maxRRTicks, row.maxRRTicks))
  let t = float(row.rrTicks)
  if hi <= lo or t < lo: 0.0
  else: min(100.0, (t - lo) * 100.0 / (hi - lo))

proc tickRemainingWidth*(vm: EventLogVM; position: int): string =
  $(101.0 - tickPercent(vm, vm.rowAt(position))) & "%"

proc tickRemainingLeft*(vm: EventLogVM; position: int): string =
  $tickPercent(vm, vm.rowAt(position)) & "%"

proc rowLocation*(row: EventLogRow): string =
  ## The location column's text: the file's name and the line.
  if row.file.len == 0: ""
  else: row.file.rsplit('/', maxsplit = 1)[^1] & ":" & $row.line

proc isMultiline*(row: EventLogRow): bool =
  ## Whether the event's text spans lines (a trailing line break aside), so
  ## its kind cell offers to expand it.
  row.value.strip(leading = false, chars = {'\n', '\r'}).contains('\n')

proc expanderClass*(vm: EventLogVM; position: int): string =
  if vm.rowAt(position).isMultiline:
    "row-expander flow-hide-content flow-view-more-button"
  else:
    "row-expander-none"

proc listHeight*(vm: EventLogVM): string =
  ## The scroll area's height: the whole list's rows.
  $int(float(vm.listTotal) * vm.rowHeightPx.val) & "px"

func physicalScrollExtent*(content, viewport, deviceScale: float): float =
  ## Round the scrollable range outward, because browser offsets stop on
  ## device pixels even when the final row ends between them.
  if content <= viewport or deviceScale <= 0.0:
    content
  else:
    viewport + ceil((content - viewport) * deviceScale) / deviceScale

proc windowOffset*(vm: EventLogVM): string =
  ## The held window's place in the scroll area.
  "translateY(" &
    $int(float(vm.store.eventLog.loadedStart.val) * vm.rowHeightPx.val) &
    "px)"

proc joinStyle(parts: varargs[string]): string =
  ## Inline style declarations joined into one `style` attribute.
  for part in parts:
    if part.len > 0:
      if result.len > 0: result.add "; "
      result.add part

proc scrollSpaceStyle*(vm: EventLogVM): string =
  ## The scroll area's whole style: its height (`listHeight`) and, in SCROLL,
  ## its width. ONE `style` binding, because a `style = …` binding replaces
  ## the element's whole inline style each time it re-runs: a separate
  ## `height = …` binding beside it was wiped whenever the table's fit
  ## changed, the scroll area shrank to the held window, and the scrollbar
  ## reached only the rows already loaded (codetracer-vscode-extension#40).
  joinStyle("height: " & listHeight(vm),
    "min-height: max(100%, var(--ct-event-log-scroll-height, 0px))",
    tableMinWidthStyle(vm))

proc rowsTableStyle*(vm: EventLogVM): string =
  ## The held window's table's whole style: its place in the scroll area
  ## (`windowOffset`) and, in SCROLL, its width — one binding, for the reason
  ## `scrollSpaceStyle` gives.
  joinStyle("transform: " & windowOffset(vm), tableMinWidthStyle(vm))

proc footerStart*(vm: EventLogVM): int =
  ## The footer's first row shown, counted from 1 (0 for an empty list).
  ## Read off `shownViewport`, which every report writes at once: the footer
  ## follows each scroll event, and only the window request is debounced
  ## (Event-Log-Pane.md § Table Display; pxor #904, when it read the
  ## debounced `viewport` and stood still until the scroll stopped).
  if vm.listTotal <= 0: 0
  else: min(vm.listTotal, max(0, vm.shownViewport.val.firstRow) + 1)

proc footerEnd*(vm: EventLogVM): int =
  ## The footer's last row shown (`shownViewport`, as `footerStart`).
  let v = vm.shownViewport.val
  min(vm.listTotal, max(0, v.firstRow) + max(0, v.rows))

proc footerClass*(vm: EventLogVM): string =
  ## The footer's class carries `<start>to<end>`, which the page objects
  ## read (`EventLogPane.rows`).
  "data-tables-footer " & $vm.footerStart & "to" & $vm.footerEnd

proc emptyDisplay*(vm: EventLogVM): string =
  displayIf(vm.loadingState.val != lsLoading and vm.listTotal <= 0 and
            vm.eventRows.val.len == 0)

proc markerBannerText*(vm: EventLogVM): string =
  ## §5.4.1 banner text.
  let banner = vm.loadingBanner.val
  case banner.phase
  of mlbLoading:
    "loading correlation markers… " & $banner.loaded & " / " & $banner.total & " firings"
  of mlbDone, mlbIdle:
    ""

proc markerBannerDisplay*(vm: EventLogVM): string =
  displayIf(vm.loadingBanner.val.phase == mlbLoading)

proc markerEmptyStateText*(vm: EventLogVM): string =
  ## §5.5 "N markers declared in source; none fired" banner.
  let state = vm.emptyState.val
  case state.kind
  of mesHidden: ""
  of mesDeclaredNoneFired:
    $state.declaredCount & " correlation markers declared in source; none fired during this recording"

proc markerEmptyStateDisplay*(vm: EventLogVM): string =
  displayIf(vm.emptyState.val.kind == mesDeclaredNoneFired)

proc markerToastText*(vm: EventLogVM): string =
  ## §7 one-time discovery toast.
  let toast = vm.toastState.val
  case toast.kind
  of mtHidden: ""
  of mtVisible:
    "CodeTracer discovered " & $toast.discoveredCount &
      " correlation markers in your source — matched output appears in the Event Log"

proc markerToastDisplay*(vm: EventLogVM): string =
  displayIf(vm.toastState.val.kind == mtVisible)

proc markerBoundaryChip*(row: MarkerEventRow): string =
  ## §5.1 boundary chip text, "[order-processing]".
  "[" & row.boundaryId & "]"

# ---------------------------------------------------------------------------
# Handlers, made by factories so each closes over its own value
# ---------------------------------------------------------------------------

# A row's and a column header's presses are not this view's: the pointer
# rows (`pointer_rows`: Click on a row jumps to the event, RightClick shows its
# content, Click on a header orders by its column) resolve them and the
# front-end's procedure performs them — on a DOM front-end `input/pane_presses`' (the right press's,
# `ui/event_log.nim`'s),
# on the element `input/dom_pointer` hit-tests, by its `data-position` and
# `data-column`.

proc onToggleColumn(vm: EventLogVM; col: EventLogColumn): proc() =
  result = proc() = discard vm.toggleColumn(col)

proc columnShownText(vm: EventLogVM; col: EventLogColumn): string =
  ## The column menu's check is a toggle button: pressed while the column is
  ## shown (https://www.w3.org/TR/wai-aria-1.2/#aria-pressed).
  if vm.columns.val.isVisible(col): "true" else: "false"

# ---------------------------------------------------------------------------
# Rows
# ---------------------------------------------------------------------------

proc eventLink(vm: EventLogVM; links: RowLinks; position: int): string =
  ## The index cell's `href`: what the host's builder makes of the row's
  ## address (Shared-DOM-Front-Ends D10); empty, which removes the attribute,
  ## when it makes nothing.
  links.linkOf(vm.rowAddress(position))

proc renderEventCell*[R, N](r: R; vm: EventLogVM; position: int;
                            col: EventLogColumn; links: RowLinks = nil): N =
  ## One cell of the row at `position`, for column `col`.
  ##
  ## With a host's link builder (D10) the index cell's number is a link to
  ## what it builds — `a.eventLog-row-link`, out of the tab order because the
  ## row is the keyboard's control, so the link only adds the pointer's
  ## new-tab and copy-link affordances (`row_link_dom` keeps a plain click the
  ## row's).
  if col == elcIndex and not links.isNil:
    var link: N
    result = ui(r):
      td(class = columnClass(col), style = columnWidthStyle(vm, col),
         `data-ct-cell` = cellKey(vm, position, col)):
        a(ref = link, class = "eventLog-row-link", tabindex = "-1"):
          text $vm.rowAt(position).eventId
    bindLinkAttributes[R, N](r, link, proc(): string =
      eventLink(vm, links, position))
    return
  case col
  of elcTick:
    ui(r):
      td(class = columnClass(col), style = columnWidthStyle(vm, col)):
        tdiv(class = "rr-ticks-time-container"):
          span(class = "rr-ticks-time"):
            text $vm.rowAt(position).rrTicks
        tdiv(class = "rr-ticks-line-container"):
          span(class = "rr-ticks-line event-rr-ticks-line"):
            discard
          span(class = "rr-ticks-empty-remaining",
               width = tickRemainingWidth(vm, position),
               left = tickRemainingLeft(vm, position)):
            discard
  of elcIndex:
    ui(r):
      td(class = columnClass(col), style = columnWidthStyle(vm, col),
         `data-ct-cell` = cellKey(vm, position, col)):
        text $vm.rowAt(position).eventId
  of elcLocation:
    ui(r):
      td(class = columnClass(col), style = columnWidthStyle(vm, col),
         `data-ct-cell` = cellKey(vm, position, col)):
        text rowLocation(vm.rowAt(position))
  of elcKind:
    ui(r):
      td(class = columnClass(col), style = columnWidthStyle(vm, col)):
        span(class = expanderClass(vm, position)):
          discard
  of elcOutput:
    ui(r):
      td(class = columnClass(col), style = columnWidthStyle(vm, col),
         `data-ct-cell` = cellKey(vm, position, col)):
        text eventLogText(vm.rowAt(position))

proc renderEventRow*[R, N](r: R; vm: EventLogVM; position: int;
                           links: RowLinks = nil): N =
  ## The row at `position` of the list: its identity as `data-*` attributes
  ## (what the page objects find rows by), a cell per shown column.
  var rowEl: N
  let row = ui(r):
    tr(ref = rowEl, class = rowClass(vm, position),
       `data-position` = $position,
       `data-event-kind` = eventLogKindName(vm.rowAt(position)),
       `data-event-path` = vm.rowAt(position).file,
       `data-rr-ticks` = $vm.rowAt(position).rrTicks,
       `data-max-rr-ticks` = $vm.rowAt(position).maxRRTicks,
       `data-source-generation` = $vm.rowAt(position).sourceGeneration,
       `data-source-digest` = vm.rowAt(position).sourceDigest,
       role = "button", tabindex = "0"):
      discard

  forEachKeyed[EventLogColumn, R, N](r, rowEl,
    proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns,
    proc(col: proc(): EventLogColumn; index: proc(): int): N =
      renderEventCell[R, N](r, vm, position, col(), links))
  when defined(js):
    when N is isonim_dom.Element:
      if not links.isNil:
        attachRowLinkClicks(rowEl)
  row

proc markerDirectionLabel(direction: MarkerDirection): string =
  case direction
  of mdSend: "Sent"
  of mdRecv: "Received"
  of mdMilestone: "Milestone"
  of mdUnknown: "Unknown direction"

proc markerDirectionGlyph(direction: MarkerDirection): string =
  ## Send / receive are icons drawn by CSS (event_log.styl); milestones and
  ## unknown directions keep a text glyph.
  if direction in {mdMilestone, mdUnknown}: directionDisplayIcon(direction) else: ""

proc renderMarkerRow*[R, N](r: R; vm: EventLogVM;
                            item: proc(): MarkerEventRow): N =
  ## §5.1 marker row: direction icon, boundary chip (§5.3, jumping directly
  ## for 1:1 / recv->send or opening a native peer dropdown for 1:N multicast
  ## fan-out), formatted show value.
  var menuEl: N
  result = ui(r):
    tdiv(class = "marker-row marker-direction-" & directionWireText(item().direction),
         `data-marker-id` = $item().markerId,
         `data-boundary-id` = item().boundaryId,
         `data-key-value` = item().keyValue,
         `data-source-path` = item().sourcePath,
         `data-source-line` = $item().sourceLine,
         `data-step-id` = $item().stepId):
      # Send / receive are Design System icons painted by CSS
      # (event_log.styl); only an unknown direction still shows a glyph.
      span(class = "marker-direction-icon",
           role = "img",
           `aria-label` = markerDirectionLabel(item().direction)):
        text markerDirectionGlyph(item().direction)
      span(class = "marker-boundary-chip-wrapper"):
        span(class = "marker-boundary-chip",
             role = "button", tabindex = "0",
             `aria-haspopup` = "menu",
             `aria-expanded` = (if vm.isCounterpartPickerOpenFor(item()): "true" else: "false"),
             onclick = proc() = vm.jumpToCounterpartOf(item())):
          text markerBoundaryChip(item())
        tdiv(ref = menuEl,
             class = "marker-counterpart-menu",
             role = "menu",
             display = displayIf(vm.isCounterpartPickerOpenFor(item()))):
          discard
      span(class = "marker-show-value"):
        text formatShowValue(item())

  indexEach[MarkerEventRow, R, N](r, menuEl,
    proc(): seq[MarkerEventRow] =
      if vm.isCounterpartPickerOpenFor(item()):
        vm.counterpartPicker.val.counterparts
      else:
        @[],
    proc(cp: proc(): MarkerEventRow, index: int): N =
      ui(r):
        tdiv(class = "marker-counterpart-option ct-menu-item",
             role = "menuitem", tabindex = "-1",
             `data-recording-id` = cp().recordingId,
             `data-role` = cp().role,
             `data-step-id` = $cp().stepId,
             onclick = proc() = vm.selectCounterpart(cp())):
          span(class = "marker-counterpart-peer ct-menu-item-label"):
            text counterpartDisplayLabel(cp())
          span(class = "marker-counterpart-meta"):
            text counterpartDisplayMeta(cp()))

# ---------------------------------------------------------------------------
# Browser decoration
# ---------------------------------------------------------------------------

when defined(js):
  proc inputValueOf(el: isonim_dom.Element): cstring
    {.importjs: "(#.value || '')".}
  proc setInputValue(el: isonim_dom.Element; v: cstring)
    {.importjs: "#.value = #".}
  proc eventLogSetTimeout(cb: proc(); ms: int): int
    {.importjs: "setTimeout(#, #)".}
  proc eventLogClearTimeout(id: int)
    {.importjs: "clearTimeout(#)".}
  proc onDomEvent(el: isonim_dom.Element; name: cstring;
                  handler: proc(ev: JsObject); capture: bool)
    {.importjs: "#.addEventListener(#, #, #)".}
  proc targetOf(ev: JsObject): isonim_dom.Element {.importjs: "#.target".}
  proc closestOf(el: isonim_dom.Element; sel: cstring): isonim_dom.Element
    {.importjs: "((e, s) => (e && e.closest && e.closest(s)) || null)(#, #)".}
  proc classListToggle(el: isonim_dom.Element; cls: cstring)
    {.importjs: "#.classList.toggle(#)".}
  proc stopPropagationOf(ev: JsObject) {.importjs: "#.stopPropagation()".}
  proc keyOf(ev: JsObject): cstring {.importjs: "(#.key || '')".}
  proc scrollTopOf(el: isonim_dom.Element): float
    {.importjs: "(#.scrollTop || 0)".}
  proc setScrollTop(el: isonim_dom.Element; v: float)
    {.importjs: "#.scrollTop = #".}
  proc clientHeightOf(el: isonim_dom.Element): float
    {.importjs: "(#.clientHeight || 0)".}
  proc devicePixelScale(): float
    {.importjs: "(window.devicePixelRatio || 1)".}
  proc setScrollExtent(el: isonim_dom.Element; pixels: float)
    {.importjs: "#.parentElement.style.setProperty('--ct-event-log-scroll-height', # + 'px')".}
  proc isFocused(el: isonim_dom.Element): bool
    {.importjs: "(document.activeElement === #)".}

  proc focusWithoutScroll(el: isonim_dom.Element)
    {.importjs: "(function(e){ try { if (e && e.focus) e.focus({ preventScroll: true }); } catch(_) {} })(#)".}
  proc rowIntersectsBody(row, body: isonim_dom.Element): bool
    {.importjs: "(function(r,b){ if (!r || !b) return false; var rr = r.getBoundingClientRect(), br = b.getBoundingClientRect(); return rr.bottom > br.top && rr.top < br.bottom; })(#, #)".}
  proc preventDefaultOf(ev: JsObject) {.importjs: "#.preventDefault()".}

  proc projectEventLogScrollExtent*(vm: EventLogVM;
                                    scrollBody: isonim_dom.Element) =
    ## The pane host calls this with its ordinary viewport measurement. Keep
    ## the projection on the unbound parent so row/fit style updates retain it.
    let content = float(vm.listTotal) * vm.rowHeightPx.val
    scrollBody.setScrollExtent(physicalScrollExtent(
      content, scrollBody.clientHeightOf(), devicePixelScale()))

  proc decorateEventLogPanel*(vm: EventLogVM;
                              searchInput, footerInput, scrollBody,
                              dataTable: isonim_dom.Element) =
    ## The browser half of the panel.
    ##
    ## * The search field searches as the user types (`setSearchQuery`; the
    ##   engine matches, and the list restarts from the top).
    ## * The footer's row field scrolls the list to the row typed into it,
    ##   and otherwise follows the scroll.
    ## * A multi-line event's expander opens its text in place, without the
    ##   row click that would move the debugger.
    ## * The scrollbar is a scrubber over the whole (filtered) log
    ##   (Scrollbar-Scrubbers.md): its track jumps there, its thumb drags,
    ##   and a mark shows the current event (`currentIndex`).
    let rowPx = proc(): float = max(1.0, vm.rowHeightPx.val)
    # PLAT-70 Part I (§5.5): the columns' viewport, measured on every resize
    # and reported to the ViewModel; in SCROLL the header follows the body.
    attachEventLogFit(cast[JsObject](scrollBody), cast[JsObject](dataTable),
                      proc(cells: int; charPx: float) =
                        vm.setTableMetrics(cells, charPx))
    var searchDebounceTimer = 0
    onDomEvent(searchInput, cstring"input", proc(ev: JsObject) =
      if searchDebounceTimer != 0:
        eventLogClearTimeout(searchDebounceTimer)
        searchDebounceTimer = 0
      let q = $inputValueOf(searchInput)
      if q.len == 0:
        vm.setSearchQuery("")
      else:
        searchDebounceTimer = eventLogSetTimeout(proc() =
          searchDebounceTimer = 0
          vm.setSearchQuery(q)
        , 120), false)
    createEffect proc() =
      let q = vm.searchQuery.val
      if not searchInput.isFocused and $inputValueOf(searchInput) != q:
        searchInput.setInputValue(cstring(q))

    var lastSyncSerial = 0
    createEffect proc() =
      if vm.syncScrollRequest.isNil:
        return
      let req = vm.syncScrollRequest.val
      if req.serial == 0 or req.serial == lastSyncSerial:
        return
      lastSyncSerial = req.serial
      let prevSuppress = vm.suppressSyncEmit
      vm.suppressSyncEmit = true
      try:
        scrollBody.setScrollTop(float(max(0, req.targetRow)) * rowPx())
      finally:
        vm.suppressSyncEmit = prevSuppress

    createEffect proc() =
      let shown = $vm.footerStart
      if not footerInput.isFocused:
        footerInput.setInputValue(cstring(shown))
    onDomEvent(footerInput, cstring KeyDownEvent, proc(ev: JsObject) =
      if fieldKeyOf($ev.keyOf) == fkCommit:
        try:
          let row = max(1, parseInt($inputValueOf(footerInput)))
          scrollBody.setScrollTop(float(row - 1) * rowPx())
        except ValueError:
          discard, false)

    # Clicking a row that is already visible in the viewport must NEVER scroll
    # the Event Log (Chromium otherwise scrolls partially-clipped `tabindex=0`
    # rows on mousedown focus). Prevent default focus-scroll and focus cleanly
    # with `preventScroll: true`.
    onDomEvent(scrollBody, cstring"mousedown", proc(ev: JsObject) =  # ir1-gate: focus
      if not isonim_dom.isNodeNil(isonim_dom.Node(closestOf(ev.targetOf, cstring".row-expander"))):
        return
      let row = closestOf(ev.targetOf, cstring"tr.eventLog-row")
      if not isonim_dom.isNodeNil(isonim_dom.Node(row)) and rowIntersectsBody(row, scrollBody):
        ev.preventDefaultOf()
        row.focusWithoutScroll(), true)

    onDomEvent(scrollBody, cstring"click", proc(ev: JsObject) =
      let expander = closestOf(ev.targetOf, cstring".row-expander")
      if isonim_dom.isNodeNil(isonim_dom.Node(expander)):
        return
      ev.stopPropagationOf()
      let row = closestOf(expander, cstring"tr")
      if not isonim_dom.isNodeNil(isonim_dom.Node(row)):
        row.classListToggle(cstring"eventLog-expanded")
      expander.classListToggle(cstring"flow-hide-content")
      expander.classListToggle(cstring"flow-show-content"), true)

    # This is the generic table's ordinary scroll body. Use the shared
    # rounded row count and physical-end handling, including partial rows.
    # `onSeek` drives the debug cursor when the user drags or clicks the
    # scrubber track (PLAT-51 §4.1: seek, not just scroll).
    discard attachListScrubber(
      cast[JsObject](scrollBody), cast[JsObject](dataTable),
      total = proc(): int = vm.listTotal,
      current = proc(): int = vm.store.eventLog.currentIndex.val,
      rowHeight = rowPx,
      paneId = "eventLog",
      onSeek = proc(absoluteRow: int) =
        let loadedStart = vm.store.eventLog.loadedStart.val
        let at = absoluteRow - loadedStart
        let rows = vm.eventRows.val
        if at >= 0 and at < rows.len:
          vm.selectRow(some(at))
          vm.doubleClickRow(at))

# ---------------------------------------------------------------------------
# The panel
# ---------------------------------------------------------------------------

when defined(js):
  type ColumnDrag = ref object
    ## The Columns menu row being dragged, shared by every row's handlers.
    column: Option[EventLogColumn]

  proc clearDropLine(el: isonim_dom.Element) =
    el.removeClasses(cstring EventLogColumnDropBeforeClass,
                     cstring EventLogColumnDropAfterClass,
                     cstring EventLogColumnDropAfterClass)

  proc clearDropMarks(el: isonim_dom.Element) =
    el.removeClasses(cstring EventLogColumnDraggingClass,
                     cstring EventLogColumnDropBeforeClass,
                     cstring EventLogColumnDropAfterClass)

  proc wireColumnDrag(vm: EventLogVM; rowEl: isonim_dom.Element;
                      item: proc(): EventLogColumn; drag: ColumnDrag) =
    ## Drag a Columns menu row onto another to put its column there
    ## (`EventLogVM.placeColumn`).  While over a row, a brand line marks where
    ## the dragged one will land: above it when dragging up, below it when
    ## dragging down — the side the dragged row comes from.
    let node = isonim_dom.Node(rowEl)
    isonim_dom.addEventListener(node, cstring"dragstart",
      proc(ev: isonim_dom.Event) =
        drag.column = some(item())
        ev.startDrag(cstring($item()))
        rowEl.addClass(cstring EventLogColumnDraggingClass))
    isonim_dom.addEventListener(node, cstring"dragover",
      proc(ev: isonim_dom.Event) =
        if drag.column.isNone or drag.column.get == item():
          return
        # Allows the drop (the default refuses it).
        ev.preventDefault()
        ev.showMoveCursor()
        let order = vm.columns.val.order
        let down = order.find(drag.column.get) < order.find(item())
        rowEl.clearDropLine()
        rowEl.addClass(cstring(if down: EventLogColumnDropAfterClass
                               else: EventLogColumnDropBeforeClass)))
    isonim_dom.addEventListener(node, cstring"dragleave",
      proc(ev: isonim_dom.Event) =
        rowEl.clearDropLine())
    isonim_dom.addEventListener(node, cstring"drop",
      proc(ev: isonim_dom.Event) =
        ev.preventDefault()
        rowEl.clearDropMarks()
        if drag.column.isSome:
          discard vm.placeColumn(drag.column.get, item())
        drag.column = none(EventLogColumn))
    isonim_dom.addEventListener(node, cstring"dragend",
      proc(ev: isonim_dom.Event) =
        rowEl.clearDropMarks()
        drag.column = none(EventLogColumn))

proc eventLogSearchClearDisplay(vm: EventLogVM): string =
  if vm.searchQuery.val.len > 0: "inline-flex" else: "none"

proc eventLogSearchCountDisplay(vm: EventLogVM): string =
  if vm.searchQuery.val.len > 0: "inline-flex" else: "none"

proc eventLogSyncScrollDisplay(vm: EventLogVM): string =
  if not vm.syncScrollAvailable.isNil and vm.syncScrollAvailable.val: "inline-flex"
  else: "none"

proc eventLogSyncScrollActive(vm: EventLogVM): string =
  if not vm.syncScrollEnabled.isNil and vm.syncScrollEnabled.val: "true"
  else: "false"

proc eventLogSyncScrollClass(vm: EventLogVM): string =
  ## D-137: the shared checkbox with its words, box first
  ## (`.ct-check-button`, checkmark.styl; D-127: a switch), not a button that turned brand-tinted when on.
  let base = "ct-check-button eventLog-sync-scroll-btn"
  if not vm.syncScrollEnabled.isNil and vm.syncScrollEnabled.val:
    base & " active"
  else:
    base

proc renderEventLogPanel*[R, N](r: R; vm: EventLogVM;
                                links: RowLinks = nil;
                                messagesOpen = true): N =
  ## The Event Log panel. `links` is a host's link builder
  ## (Shared-DOM-Front-Ends D10): with one, each row's index cell links to
  ## what it builds from the row's address. CodeTracer's own front-ends pass
  ## none.
  ##
  ##   div.component-container.eventLog.event-log-component
  ##     div.ct-flex.eventLog-toolbar     Messages header, search, filter
  ##                                      button, columns button
  ##       div.eventLog-columns-menu      a row per column (show, move)
  ##     section.event-log-messages       §5.1 marker rows, open only
  ##       (isonim_event_log_messages_view; its rows keep the
  ##       `event-log-marker-rows` / `marker-row` names the tests read)
  ##     marker banner / toast / empty    Correlation-Markers §5.4.1, §7, §5.5
  ##     div.eventLog-dense-table.data-table
  ##       div.eventLog-column-header     a cell per shown column (sorts)
  ##       div.eventLog-scroll-body       the scroller
  ##         div.eventLog-scroll-space    as tall as the whole list
  ##           table > tbody              the held window, `loadedStart` down
  ##       div.dt-empty                   the empty log's text
  ##     div.data-tables-footer           Rows <start> to <end> of <total>
  ##
  ## The filter button (`#category-image`) is the desktop's: its drop-down,
  ## a selection of event kinds by tag, is the host's (`ui/event_log.nim`),
  ## and sets `EventLogVM.selectedKinds`.
  let messagesFold = newMessagesFold(messagesOpen)
  var searchInput, columnsMenu, headerStrip: N
  var scrollBody, tbodyEl, dataTable, footerInput: N
  let panel = ui(r):
    tdiv(class = "component-container eventLog event-log-component",
         tabindex = "-1"):
      # The toolbar: Messages, Find event, Filter, Columns (Nikolay,
      # 2026-12-14), one 26px row.  The Messages header comes first; its rows
      # open under the row (§5.1 marker rows, isonim_event_log_messages_view,
      # open unless `messagesOpen` is false).  The
      # two buttons carry both a word and an icon; the toolbar's width picks
      # one (event_log.styl, `@container eventlog-toolbar`): "Filter" and
      # "Columns" when there is room, the "…" and "+" icons alone when not.
      # The Columns menu sits inside the toolbar, so it opens under its
      # button wherever the toolbar is.
      # The shared panel toolbar row (D-121).
      tdiv(class = "ct-flex ct-panel-toolbar " & EventLogToolbarClass):
        renderEventLogMessagesHeader[R, N](r, vm, messagesFold)
        tdiv(class = "ct-chronology-search-wrap"):
          input(ref = searchInput,
                class = "ct-input-panel ct-input-search-image eventLog-search-field ct-chronology-search",
                `type` = "text",
                placeholder = "Find event",
                `aria-label` = "Search event log",
                value = vm.searchQuery.val)
          span(class = "ct-chronology-search-count",
               display = eventLogSearchCountDisplay(vm)):
            text vm.filteredRowCountLabel()
          button(class = "ct-chronology-search-clear",
                 `type` = "button",
                 title = "Clear search",
                 `aria-label` = "Clear search",
                 display = eventLogSearchClearDisplay(vm),
                 onclick = proc() = vm.clearSearchQuery()):
            text "×"
        # D-137: a checkbox comes before the toolbar's buttons (Nikolay,
        # 2026-12-28: "arrange check box first").
        button(class = eventLogSyncScrollClass(vm),
               `type` = "button", role = "checkbox",
               title = "Synchronize timeline scrolling between Event Log and Sequence Diagram",
               `aria-checked` = eventLogSyncScrollActive(vm),
               `data-active` = eventLogSyncScrollActive(vm),
               display = eventLogSyncScrollDisplay(vm),
               onclick = proc() = vm.toggleSyncScroll()):
          span(class = "ct-checkmark", `aria-hidden` = "true",
               `data-state` = (if eventLogSyncScrollActive(vm) == "true": "checked" else: "unchecked")):
            discard
          span(class = "ct-check-button-label"):
            text "Sync Scroll"
        button(id = "category-image",
               class = "ct-button-md-secondary " & EventLogFilterButtonClass,
               title = "Filter", `aria-label` = "Filter", tabindex = "0"):
          span(class = EventLogToolbarLabelClass):
            text EventLogFilterButtonText
          span(class = EventLogFilterIconClass, `aria-hidden` = "true"): discard
        button(class = columnsButtonClass(vm),
               title = "Show, hide or move the event log's columns",
               `aria-label` = EventLogColumnsButtonText,
               onclick = proc() = vm.toggleColumnsMenu()):
          span(class = EventLogToolbarLabelClass):
            text EventLogColumnsButtonText
          span(class = EventLogColumnsIconClass, `aria-hidden` = "true"): discard
        tdiv(ref = columnsMenu, class = EventLogColumnsMenuClass,
             display = displayIf(vm.columnsMenuOpen.val)):
          discard
      renderEventLogMessagesRows[R, N](r, vm, messagesFold)
      tdiv(class = "event-log-marker-banner",
           display = markerBannerDisplay(vm)):
        text markerBannerText(vm)
      tdiv(class = "event-log-marker-toast",
           display = markerToastDisplay(vm)):
        text markerToastText(vm)
      tdiv(class = "event-log-marker-empty",
           display = markerEmptyStateDisplay(vm)):
        text markerEmptyStateText(vm)
      tdiv(ref = dataTable, class = "eventLog-dense-table data-table",
           `data-ct-fit` = fitModeOf(vm)):
        tdiv(ref = headerStrip, class = "eventLog-column-header",
             style = tableMinWidthStyle(vm)):
          discard
        tdiv(ref = scrollBody, class = EventLogScrollBodyClass,
             style = scrollBodyStyle(vm)):
          tdiv(class = "eventLog-scroll-space",
               style = scrollSpaceStyle(vm)):
            table(class = "eventLog-rows", style = rowsTableStyle(vm)):
              tbody(ref = tbodyEl):
                discard
        tdiv(class = "dt-empty", display = emptyDisplay(vm)):
          text EventLogEmptyText
        tdiv(class = "event-log-loading",
             display = displayIf(vm.isLoading.val)):
          discard
      tdiv(class = footerClass(vm)):
        tdiv(class = "data-tables-footer-info"):
          span:
            text "Rows"
          input(ref = footerInput,
                class = "ct-input-small mx-2 data-tables-footer-input",
                value = "0")
          span:
            text "to"
          tdiv(class = "data-tables-footer-end-row"):
            text $vm.footerEnd
          span:
            text "of"
          tdiv(class = "data-tables-footer-rows-count"):
            text $vm.listTotal

  # The header: a cell per shown column, in the ViewModel's order. A cell
  # orders the log by its column, so it is a control, as a row is.
  forEachKeyed[EventLogColumn, R, N](r, headerStrip,
    proc(): seq[EventLogColumn] = vm.columns.val.visibleColumns,
    proc(col: proc(): EventLogColumn; index: proc(): int): N =
      ui(r):
        span(class = columnClass(col()), `data-column` = $col(),
             style = columnWidthStyle(vm, col()),
             role = "button", tabindex = "0"):
          span(class = "eventLog-column-label"):
            text columnHeaderText(vm, col())
          # Its separator: the grip a drag resizes the column by (§5.2).
          span(class = EventLogColumnGripClass,
               `data-ct-column-separator` = $col()):
            discard)

  # The rows: the held window, keyed by position in the list.
  forEachKeyed[int, R, N](r, tbodyEl,
    proc(): seq[int] = listPositions(vm),
    proc(position: proc(): int; index: proc(): int): N =
      renderEventRow[R, N](r, vm, position(), links))

  # The column menu: the ViewModel's ORDER, hidden columns in their places.
  # `dragged` is the row being dragged, shared by every row's handlers; none
  # between drags.
  when defined(js):
    when N is isonim_dom.Element:
      let dragged = ColumnDrag(column: none(EventLogColumn))
  forEachKeyed[EventLogColumn, R, N](r, columnsMenu,
    proc(): seq[EventLogColumn] = vm.columns.val.order,
    proc(item: proc(): EventLogColumn; index: proc(): int): N =
      # Each row is the shared menu row (`ct-menu-item`): its height, text and
      # hover are every dropdown's.  The check and the title toggle the column;
      # the whole row drags to reorder, the handle says so.
      var rowEl, handleEl: N
      result = ui(r):
        tdiv(ref = rowEl,
             class = EventLogColumnOptionClass & " ct-menu-item",
             draggable = "true",
             `data-column` = $item()):
          span(class = columnCheckClass(vm, item()),
               role = "button", tabindex = "-1",
               title = "Show or hide this column",
               `aria-pressed` = columnShownText(vm, item()),
               onclick = onToggleColumn(vm, item())):
            span(class = "ct-checkmark",
                 `data-state` = columnCheckState(vm, item()),
                 `aria-hidden` = "true")
          span(class = "eventLog-column-title ct-menu-item-label",
               onclick = onToggleColumn(vm, item())):
            text columnOptionTitle(item())
          span(ref = handleEl, class = EventLogColumnHandleClass,
               role = "button", tabindex = "-1",
               `data-ct-operation` = EventLogColumnMoveDownOperation,
               title = "Drag to reorder, or press Enter to move it down",
               `aria-label` = "Move " & columnOptionTitle(item()) & " down")
      when defined(js):
        when N is isonim_dom.Element:
          wireColumnDrag(vm, rowEl, item, dragged))

  when N is MockNode:
    let captureSearch = searchInput
    r.addEventListener(searchInput, "input", proc() =
      vm.setSearchQuery(captureSearch.attributes.getOrDefault("value", "")))

  when defined(js):
    when N is isonim_dom.Element:
      decorateEventLogPanel(vm, searchInput, footerInput, scrollBody,
                            dataTable)
  else:
    # A native renderer whose host draws the scrubber the browser draws
    # (`views/list_scrubber_native`, e.g. `zgui_view_support`).
    mixin attachNativeListScrubber
    when compiles(attachNativeListScrubber(r, scrollBody, dataTable,
        proc(): int = 0, proc(): int = 0, proc(): float = 1.0, "")):
      attachNativeListScrubber(r, scrollBody, dataTable,
        proc(): int = vm.listTotal,
        proc(): int = vm.store.eventLog.currentIndex.val,
        proc(): float = max(1.0, vm.rowHeightPx.val), "eventLog")
    # A native renderer whose host runs a pass after each layout and answers
    # for its layout and its pointer (`views/table_overflow_native`, e.g.
    # `zgui_view_support`): the rows' cells are table cells — cut (a path in
    # its middle, a number never silently), hovered, their `…` pressed, a
    # detail under the row — as the desktop's host makes them
    # (`ui/event_log`, `table_overflow_dom.attachTableOverflow`).
    mixin attachNativeLayoutPass
    when compiles(attachNativeLayoutPass(r, panel, proc() = discard)) and
        compiles(attachNativeTableOverflow(r, panel, EventLogTablePane)):
      discard attachNativeTableOverflow(r, panel, EventLogTablePane,
                                        tableRows = true)
    # The footer's row field shows the first row on screen (`footerStart`),
    # as the browser's effect writes it (`decorateEventLogPanel`): the view
    # draws it with a fixed value. Not while the user is typing a row into
    # it, where the host can say so (`fieldHasFocus`); elsewhere the effect
    # runs only when the shown range moves.
    mixin setFieldValue, fieldHasFocus
    when compiles(setFieldValue(r, footerInput, "")):
      let field = footerInput
      createEffect proc() =
        let shown = $vm.footerStart
        when compiles(fieldHasFocus(r, field)):
          if fieldHasFocus(r, field): return
        setFieldValue(r, field, shown)
  panel
