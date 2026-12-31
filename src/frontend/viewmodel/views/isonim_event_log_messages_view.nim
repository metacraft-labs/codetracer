## views/isonim_event_log_messages_view.nim
##
## A design proposal (Nikolay, 2026-12-14): the Event Log's boundary marker
## rows (Correlation-Markers §5.1), the messages a process sent to or received
## from another, as a section of their own that folds away.
##
## Two halves since 2026-12-14 (Nikolay: "the messages in the same row as the
## search and the filters, same height"):
##
##   div.event-log-messages-header        FIRST IN THE TOOLBAR ROW, 26px
##     button.event-log-messages-toggle   chevron, "Messages", count
##   section.event-log-messages           UNDER the toolbar row (open only)
##     div.event-log-messages-bar         one icon-only filter (both / sent /
##                                        received, a press moves to the next),
##                                        then the last message in words
##     div.event-log-messages-rows        a row per shown message
##       div.event-log-message              arrow (sent / received), boundary
##                                          tag (jumps to the other side),
##                                          value, source location
##         span.marker-boundary-chip-wrapper  the tag and, for a message with
##                                          several counterparts (1:N,
##                                          Correlation-Markers §5.3), the
##           div.marker-counterpart-menu    menu of peers it opens
##
## It reads the same `EventLogVM.visibleMarkerRows` the panel's marker rows
## read. Whether it is open and which direction it shows are this view's
## own signals for now; the panel would keep them per pane.
##
## `renderEventLogPanel` draws it where the plain marker rows were.

import std/strutils

import isonim/core/[signals, computation]
import isonim/dsl/ui
import isonim/dsl/components

import ../viewmodels/event_log_vm

export signals, computation, components

proc directionWord(direction: MarkerDirection): string =
  ## The direction slot's name, as the marker rows named it.
  case direction
  of mdSend: "Sent"
  of mdRecv: "Received"
  of mdMilestone: "Milestone"
  of mdUnknown: "Unknown direction"

proc directionGlyph(direction: MarkerDirection): string =
  ## Sent and received are icons the stylesheet paints
  ## (event_log_messages.styl); a milestone and an unknown direction keep
  ## their text glyph (D-60).
  if direction in {mdMilestone, mdUnknown}: directionDisplayIcon(direction) else: ""

proc directionClass(direction: MarkerDirection): string =
  case direction
  of mdSend: "send"
  of mdRecv: "recv"
  of mdMilestone: "milestone"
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
    of mdMilestone: "milestone "
    of mdUnknown: ""
  "Last: " & verb & last.boundaryId & " · " & formatShowValue(last)

proc shownIf(cond: bool): string =
  if cond: "" else: "none"

proc displayIf(cond: bool): string =
  ## The counterpart menu's `display`, as the marker rows' menu had it
  ## (isonim_event_log_view's `displayIf`).
  if cond: "block" else: "none"

proc markerBoundaryChip(row: MarkerEventRow): string =
  ## §5.1 boundary chip text, "[order-processing]". It moved here from
  ## isonim_event_log_view with the marker rows it labelled.
  "[" & row.boundaryId & "]"

type
  MessagesShown* = enum
    ## Which messages the list shows.  One button steps through them
    ## (Nikolay, 2026-12-14): both -> sent -> received -> both.
    msBoth, msSent, msRecv

  MessagesFold* = ref object
    ## The Messages part's own state, shared by its two halves (the header in
    ## the toolbar row, the rows under it): open or folded, and which
    ## direction it shows.  The panel would keep them per pane.
    open*: Signal[bool]
    shown*: Signal[MessagesShown]

proc newMessagesFold*(startOpen = true): MessagesFold =
  MessagesFold(open: createSignal(startOpen), shown: createSignal(msBoth))

proc nextShown(shown: MessagesShown): MessagesShown =
  case shown
  of msBoth: msSent
  of msSent: msRecv
  of msRecv: msBoth

proc shownClass(shown: MessagesShown): string =
  ## Picks the button's icon (event_log_messages.styl).
  case shown
  of msBoth: "both"
  of msSent: "send"
  of msRecv: "recv"

proc shownWords(shown: MessagesShown): string =
  case shown
  of msBoth: "sent and received messages"
  of msSent: "sent messages only"
  of msRecv: "received messages only"

proc shownRows(vm: EventLogVM; fold: MessagesFold): seq[MarkerEventRow] =
  let shown = fold.shown.val
  for row in vm.visibleMarkerRows.val:
    case row.direction
    of mdSend:
      if shown != msRecv: result.add row
    of mdRecv:
      if shown != msSent: result.add row
    of mdMilestone, mdUnknown:
      result.add row

proc renderEventLogMessagesHeader*[R, N](r: R; vm: EventLogVM;
                                         fold: MessagesFold): N =
  ## The header, FIRST IN THE TOOLBAR ROW (Nikolay, 2026-12-14): chevron,
  ## "Messages" and the count, on the row's 26px line.  No messages in this
  ## recording (or none the filter bar keeps): no header.
  let open = fold.open
  result = ui(r):
    tdiv(class = "event-log-messages-header",
         role = "group", `aria-label` = "Messages",
         `data-open` = $open.val,
         style = "display: " & shownIf(vm.visibleMarkerRows.val.len > 0)):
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

proc renderEventLogMessagesRows*[R, N](r: R; vm: EventLogVM;
                                       fold: MessagesFold): N =
  ## The messages themselves, a framed list UNDER the toolbar row while open.
  ## Its first line (Nikolay, 2026-12-14: "inside the dropdown area, above
  ## the first row") starts with the one direction filter, then the last
  ## message in words; the rows follow.
  let shown = fold.shown
  var rowsHost: N
  result = ui(r):
    section(class = "event-log-messages",
            `aria-label` = "Messages",
            `data-open` = $fold.open.val,
            style = "display: " &
              shownIf(fold.open.val and vm.visibleMarkerRows.val.len > 0)):
      tdiv(class = "event-log-messages-bar"):
        # One icon-only button with three states (Nikolay, 2026-12-14): its
        # icon says what the list shows now; a press moves to the next
        # state.  The words and counts are in the tooltip and the name.
        button(class = "event-log-messages-filter event-log-messages-filter-" &
                 shownClass(shown.val),
               `data-shown` = shownClass(shown.val),
               `aria-label` = "Showing " & shownWords(shown.val) &
                 " (sent " & $countOf(vm.visibleMarkerRows.val, mdSend) &
                 ", received " & $countOf(vm.visibleMarkerRows.val, mdRecv) &
                 "). Press to show " & shownWords(nextShown(shown.val)),
               title = "Showing " & shownWords(shown.val) &
                 " (sent " & $countOf(vm.visibleMarkerRows.val, mdSend) &
                 ", received " & $countOf(vm.visibleMarkerRows.val, mdRecv) &
                 ")\nClick to show " & shownWords(nextShown(shown.val)),
               onclick = proc() = shown.val = nextShown(shown.val)):
          span(class = "event-log-message-arrow", `aria-hidden` = "true"):
            discard
        span(class = "event-log-messages-last"):
          text lastSummary(vm.visibleMarkerRows.val)
      # `event-log-marker-rows`, `marker-row`, `marker-direction-icon`,
      # `marker-boundary-chip` and the `data-*` identity are the names the
      # marker rows always had; the GUI tests and Playwright bindings read
      # them (event-log-correlation-markers-three-trace.spec.ts).
      tdiv(ref = rowsHost, class = "event-log-messages-rows event-log-marker-rows"):
        discard

  indexEach[MarkerEventRow, R, N](r, rowsHost,
    proc(): seq[MarkerEventRow] = shownRows(vm, fold),
    proc(item: proc(): MarkerEventRow, index: int): N =
      var menuEl: N
      result = ui(r):
        tdiv(class = "event-log-message marker-row event-log-message-" &
               directionClass(item().direction),
             `data-marker-id` = $item().markerId,
             `data-boundary-id` = item().boundaryId,
             `data-key-value` = item().keyValue,
             `data-source-path` = item().sourcePath,
             `data-source-line` = $item().sourceLine,
             `data-step-id` = $item().stepId):
          # The arrow alone says the direction (Nikolay, 2026-12-14: no
          # "Sent" / "Received" word); its name is for screen readers and
          # the hover tooltip. A milestone or an unknown direction has no
          # arrow, and shows its glyph ("◆", "?") instead.
          span(class = "event-log-message-arrow marker-direction-icon", role = "img",
               `aria-label` = directionWord(item().direction),
               title = directionWord(item().direction)):
            text directionGlyph(item().direction)
          # The chip jumps straight to a 1:1 counterpart; for a message with
          # several (1:N multicast, Correlation-Markers §5.3) it opens the
          # menu of peers under it (`EventLogVM.counterpartPicker`). The
          # wrapper, the menu and its options keep the marker rows' names:
          # event_log.styl and keyboard_focus.nim read them.
          span(class = "marker-boundary-chip-wrapper"):
            span(class = "marker-boundary-chip event-log-message-boundary",
                 role = "button", tabindex = "0",
                 title = "Go to the other side of this message",
                 `aria-haspopup` = "menu",
                 `aria-expanded` = (if vm.isCounterpartPickerOpenFor(item()): "true" else: "false"),
                 onclick = proc() = vm.jumpToCounterpartOf(item())):
              text markerBoundaryChip(item())
            tdiv(ref = menuEl,
                 class = "marker-counterpart-menu",
                 role = "menu",
                 display = displayIf(vm.isCounterpartPickerOpenFor(item()))):
              discard
          span(class = "event-log-message-value"):
            text formatShowValue(item())
          span(class = "event-log-message-source"):
            text sourceOf(item())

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
                text counterpartDisplayMeta(cp())))
