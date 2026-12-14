## views/isonim_event_log_messages_view.nim
##
## A design proposal (Nikolay, 2026-12-14): the Event Log's boundary marker
## rows (Correlation-Markers §5.1), the messages a process sent to or received
## from another, as a section of their own that folds away.
##
##   section.event-log-messages
##     div.event-log-messages-header
##       button.event-log-messages-toggle   chevron, "Messages", count;
##                                          folded: the last message
##       div.event-log-messages-filters     Sent N / Received N (open only)
##     div.event-log-messages-rows          a row per shown message (open only)
##       div.event-log-message              arrow, Sent / Received, boundary
##                                          tag (jumps to the other side),
##                                          value, source location
##
## It reads the same `EventLogVM.visibleMarkerRows` the panel's marker rows
## read. Whether it is open and which directions it shows are this view's
## own signals for now; the panel would keep them per pane.
##
## Not wired into `renderEventLogPanel` yet: its story
## (`storybook_components.mountEventLogMessages`) puts it in the panel in
## place of the plain marker rows.

import std/strutils

import isonim/core/[signals, computation]
import isonim/dsl/ui
import isonim/dsl/components

import ../viewmodels/event_log_vm

export signals, computation, components

proc directionWord(direction: MarkerDirection): string =
  case direction
  of mdSend: "Sent"
  of mdRecv: "Received"
  of mdUnknown: "Unknown"

proc directionClass(direction: MarkerDirection): string =
  case direction
  of mdSend: "send"
  of mdRecv: "recv"
  of mdUnknown: "unknown"

proc countOf(rows: seq[MarkerEventRow]; direction: MarkerDirection): int =
  for row in rows:
    if row.direction == direction: inc result

proc sourceOf(row: MarkerEventRow): string =
  ## "app.js:51": the file's name and line, where the marker fired.
  if row.sourcePath.len == 0: return ""
  let slash = row.sourcePath.rfind('/')
  let name = if slash >= 0: row.sourcePath[slash + 1 .. ^1] else: row.sourcePath
  if row.sourceLine > 0: name & ":" & $row.sourceLine else: name

proc lastSummary(rows: seq[MarkerEventRow]): string =
  ## The folded header's line: the newest message, in words.
  if rows.len == 0: return "No messages"
  let last = rows[^1]
  let verb = case last.direction
    of mdSend: "sent to "
    of mdRecv: "received from "
    of mdUnknown: ""
  "Last: " & verb & last.boundaryId & " · " & formatShowValue(last)

proc shownIf(cond: bool): string =
  if cond: "" else: "none"

proc renderEventLogMessagesSection*[R, N](r: R; vm: EventLogVM;
                                          startOpen = true): N =
  let open = createSignal(startOpen)
  let showSent = createSignal(true)
  let showRecv = createSignal(true)

  proc shownRows(): seq[MarkerEventRow] =
    for row in vm.visibleMarkerRows.val:
      case row.direction
      of mdSend:
        if showSent.val: result.add row
      of mdRecv:
        if showRecv.val: result.add row
      of mdUnknown:
        result.add row

  var rowsHost: N
  result = ui(r):
    section(class = "event-log-messages",
            `aria-label` = "Messages",
            `data-open` = $open.val):
      tdiv(class = "event-log-messages-header"):
        button(class = "event-log-messages-toggle",
               `aria-expanded` = $open.val,
               title = (if open.val: "Fold the messages" else: "Show the messages"),
               onclick = proc() = open.val = not open.val):
          span(class = "event-log-messages-chevron", `aria-hidden` = "true"):
            discard
          span(class = "event-log-messages-title"):
            text "Messages"
          span(class = "event-log-messages-count"):
            text $vm.visibleMarkerRows.val.len
          span(class = "event-log-messages-last",
               style = "display: " & shownIf(not open.val)):
            text lastSummary(vm.visibleMarkerRows.val)
        tdiv(class = "event-log-messages-filters",
             style = "display: " & shownIf(open.val)):
          button(class = "event-log-messages-filter event-log-messages-filter-send",
                 `aria-pressed` = $showSent.val,
                 title = "Show or hide the messages this process sent",
                 onclick = proc() = showSent.val = not showSent.val):
            span(class = "event-log-message-arrow", `aria-hidden` = "true"):
              discard
            text "Sent " & $countOf(vm.visibleMarkerRows.val, mdSend)
          button(class = "event-log-messages-filter event-log-messages-filter-recv",
                 `aria-pressed` = $showRecv.val,
                 title = "Show or hide the messages this process received",
                 onclick = proc() = showRecv.val = not showRecv.val):
            span(class = "event-log-message-arrow", `aria-hidden` = "true"):
              discard
            text "Received " & $countOf(vm.visibleMarkerRows.val, mdRecv)
      tdiv(ref = rowsHost, class = "event-log-messages-rows",
           style = "display: " & shownIf(open.val)):
        discard

  indexEach[MarkerEventRow, R, N](r, rowsHost,
    proc(): seq[MarkerEventRow] = shownRows(),
    proc(item: proc(): MarkerEventRow, index: int): N =
      ui(r):
        tdiv(class = "event-log-message event-log-message-" &
               directionClass(item().direction),
             `data-marker-id` = $item().markerId,
             `data-boundary-id` = item().boundaryId,
             `data-step-id` = $item().stepId):
          span(class = "event-log-message-arrow", role = "img",
               `aria-label` = directionWord(item().direction)):
            discard
          span(class = "event-log-message-direction"):
            text directionWord(item().direction)
          span(class = "marker-boundary-chip event-log-message-boundary",
               role = "button", tabindex = "0",
               title = "Go to the other side of this message",
               onclick = proc() = vm.jumpToCounterpartOf(item())):
            text item().boundaryId
          span(class = "event-log-message-value"):
            text formatShowValue(item())
          span(class = "event-log-message-source"):
            text sourceOf(item()))
