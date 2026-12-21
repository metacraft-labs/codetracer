## gpui/sequence_diagram_leaf.nim — Thin GPUI native leaf binding directly to
## the shared headless `SequenceDiagramVM` (`codetracer_embed`).
##
## Architectural invariant:
##   This leaf holds ZERO backend state, ZERO filtering logic, and ZERO window
##   bookkeeping beyond local pixel scroll position & scrubber drag state.
##   Every participant, anomaly counter pill (`◀ ▶`), virtualized visible row
##   (1:1 message, 1:N multicast, unmatched/undelivered, milestone divider,
##   activation span with SLA badge, inline note), playhead marker, and
##   click/keyboard jump delegates directly to `SequenceDiagramVM`.
##
## Every rendered element carries deterministic `data-ct-seq-*` attributes so
## headless GPUI render-plan tests can verify every visual primitive.

import std/[options, strutils]

import isonim_gpui/renderer
import isonim/core/signals

import codetracer_embed
import ./window_geometry
import ./chrome
import ./app/leaves
import ./list_scrubber
from ../../common/view_vocabulary/layout_questions import trEditorCode
import ../styles/generated/design_tokens

type
  GSequenceDiagramPane* = object
    ## Local GPUI viewport state: first visible row index and held scrubber thumb.
    scrollTop*: int
    dragging*: bool

  SequenceCounterPillRect* = object
    counterId*: string
    pillRect*: PxRect
    prevRect*: PxRect
    nextRect*: PxRect

  SequenceDiagramLayout* = object
    body*: PxRect
    toolbar*: PxRect
    counterBar*: PxRect
    counterPills*: seq[SequenceCounterPillRect]
    header*: PxRect
    participantRects*: seq[PxRect]
    list*: PxRect
    rows*: int
    overflow*: bool
    footer*: PxRect

  GSequenceDiagramHitKind* = enum
    gsdNone
    gsdCounterFilter
    gsdCounterPrev
    gsdCounterNext
    gsdParticipant
    gsdRow
    gsdSender
    gsdReceiver
    gsdSpanStart
    gsdSpanEnd
    gsdMilestone
    gsdNote
    gsdTrack
    gsdThumb
    gsdOther

  GSequenceDiagramHit* = object
    kind*: GSequenceDiagramHitKind
    position*: int
      ## Row position in the full virtual sequence `[0 .. totalCount)`.
    edgeIndex*: int
      ## `SequenceEdgeItem.index`, or -1 when that position is not in the loaded slice.
    receiverPos*: int
      ## Index into `edge.targetJumps` for `gsdReceiver`, else -1.
    counterId*: string
    processId*: string
    fraction*: float

const
  SeqRowPx* = 26
  SeqToolbarPx* = 26
  SeqCounterBarPx* = 24
  SeqHeaderPx* = 26
  SeqFooterPx* = 22
  SeqGapPx = 6
  SeqPadPx = 8
  SeqStepperPx = 18

  SeqPaneAttribute* = "data-ct-seq-pane"
  SeqRowAttribute* = "data-ct-seq-row"
  SeqCounterAttribute* = "data-ct-seq-counter"
  SeqParticipantAttribute* = "data-ct-seq-participant"

  SeqTextColour = DesignTokenHex[dtColorsUiTextPrimaryBody][dmDark]
  SeqMutedColour = DesignTokenHex[dtColorsUiTextPrimaryBodySubtle][dmDark]
  SeqLabelColour = DesignTokenHex[dtColorsUiTextPrimaryLabel][dmDark]
  SeqSelectedGround = DesignTokenHex[dtColorsUiSurfaceActionPrimary][dmDark]
  SeqRaisedGround = DesignTokenHex[dtColorsUiSurfacePrimarySecondary][dmDark]
  SeqFieldGround = DesignTokenHex[dtColorsUiSurfaceInputDefault][dmDark]
  SeqAccentColour = DesignTokenHex[dtColorsUiTextInformationPrimary][dmDark]
  SeqSuccessColour = DesignTokenHex[dtColorsUiTextSuccessPrimary][dmDark]
  SeqWarningColour = DesignTokenHex[dtColorsUiTextWarningPrimary][dmDark]
  SeqErrorColour = DesignTokenHex[dtColorsUiTextErrorPrimary][dmDark]
  SeqWarnGround = DesignTokenHex[dtColorsUiSurfaceAlertWarning][dmDark]
  SeqErrorGround = DesignTokenHex[dtColorsUiSurfaceAlertError][dmDark]
  SeqInfoGround = DesignTokenHex[dtColorsUiSurfaceAlertInformation][dmDark]

proc initGSequenceDiagramPane*(): GSequenceDiagramPane =
  GSequenceDiagramPane()

proc px(cells: int): int =
  int(float(cells) * EditorColumnPx + 0.5)

proc cellsOf(widthPx: int): int =
  max(1, int(float(widthPx) / EditorColumnPx))

proc severityColours*(severity: string): tuple[text, ground: string] =
  case severity.toLowerAscii()
  of "error", "critical":
    (SeqErrorColour, SeqErrorGround)
  of "warn", "warning":
    (SeqWarningColour, SeqWarnGround)
  else:
    (SeqAccentColour, SeqInfoGround)

proc slaColours*(edge: SequenceEdgeItem): tuple[text, ground: string] =
  if edge.slaSeverity.len > 0:
    return severityColours(edge.slaSeverity)
  case edge.slaStatus
  of slaMissedDeadline:
    (SeqErrorColour, SeqErrorGround)
  of slaLateStart, slaSlow:
    (SeqWarningColour, SeqWarnGround)
  of slaOk:
    (SeqAccentColour, SeqInfoGround)

proc deliveryColour*(state: SequenceDeliveryState): string =
  case state
  of sdsDelivered: SeqSuccessColour
  of sdsPending: SeqWarningColour
  of sdsUndelivered: SeqErrorColour
  of sdsInFlightAtTraceEnd, sdsExternal: SeqMutedColour

proc findLoadedEdgeByPos(vm: SequenceDiagramVM; position: int): Option[SequenceEdgeItem] =
  if vm.isNil:
    return none(SequenceEdgeItem)
  for e in vm.windowEdges.val:
    if e.index == position:
      return some(e)
  none(SequenceEdgeItem)

const CounterDot = "● "
  ## Leading severity dot: the only coloured part of a counter pill at rest.

proc counterPillText(c: SequenceHeaderCounterItem): string =
  result = c.label & ": " & $c.count
  if c.currentMatchPos.isSome and c.count > 0:
    result &= " (" & $(c.currentMatchPos.get + 1) & "/" & $c.count & ")"

proc sequenceDiagramLayout*(vm: SequenceDiagramVM; body: PxRect): SequenceDiagramLayout =
  ## Compute pixel geometry for toolbar, header counters (`◀ ▶`), participant
  ## headers, virtualized visible rows, scrubber, and footer inside `body`.
  result.body = body
  let inner = PxRect(
    x: body.x + ChromePaddingPx,
    y: body.y + ChromePaddingPx,
    w: max(0, body.w - 2 * ChromePaddingPx),
    h: max(0, body.h - 2 * ChromePaddingPx),
  )
  var y = inner.y
  result.toolbar = PxRect(x: inner.x, y: y, w: inner.w, h: SeqToolbarPx)
  y += SeqToolbarPx + 2

  let counters = if vm.isNil: @[] else: vm.headerCounters.val
  if counters.len > 0:
    result.counterBar = PxRect(x: inner.x, y: y, w: inner.w, h: SeqCounterBarPx)
    var cx = inner.x
    for c in counters:
      let textW = px(table_overflow.runeMeasure(CounterDot & counterPillText(c))) + 2 * SeqPadPx
      let stepperW = if c.showStepper: 2 * SeqStepperPx + 4 else: 0
      let totalW = textW + stepperW
      if cx + totalW > inner.x + inner.w and result.counterPills.len > 0:
        break
      let pillRect = PxRect(x: cx, y: y, w: textW, h: SeqCounterBarPx)
      let prevRect =
        if c.showStepper:
          PxRect(x: cx + textW + 2, y: y, w: SeqStepperPx, h: SeqCounterBarPx)
        else:
          PxRect()
      let nextRect =
        if c.showStepper:
          PxRect(x: cx + textW + 2 + SeqStepperPx + 2, y: y, w: SeqStepperPx, h: SeqCounterBarPx)
        else:
          PxRect()
      result.counterPills.add(SequenceCounterPillRect(
        counterId: c.id,
        pillRect: pillRect,
        prevRect: prevRect,
        nextRect: nextRect,
      ))
      cx += totalW + SeqGapPx
    y += SeqCounterBarPx + 2

  result.header = PxRect(x: inner.x, y: y, w: inner.w, h: SeqHeaderPx)
  y += SeqHeaderPx + 2

  let total = if vm.isNil: 0 else: vm.totalCount.val
  var bottom = inner.y + inner.h
  if bottom - y >= SeqFooterPx + SeqRowPx:
    result.footer = PxRect(x: inner.x, y: bottom - SeqFooterPx, w: inner.w, h: SeqFooterPx)
    bottom -= SeqFooterPx + 2

  result.rows = max(0, (bottom - y) div SeqRowPx)
  result.overflow = total > result.rows
  let listW = max(0, inner.w - (if result.overflow: ListTrackPx + 2 else: 0))
  result.list = PxRect(x: inner.x, y: y, w: listW, h: result.rows * SeqRowPx)

  let participants = if vm.isNil: @[] else: vm.participants.val
  if participants.len > 0 and listW > 0:
    let colW = max(px(8), listW div participants.len)
    for i in 0 ..< participants.len:
      let colX = inner.x + i * colW
      let w = if i == participants.high: max(0, inner.x + listW - colX) else: colW
      result.participantRects.add(PxRect(x: colX, y: result.header.y, w: w, h: SeqHeaderPx))

proc listBody(lay: SequenceDiagramLayout): PxRect =
  PxRect(
    x: lay.body.x,
    y: lay.list.y - ChromePaddingPx,
    w: lay.body.w,
    h: lay.list.h + 2 * ChromePaddingPx,
  )

proc visibleTop*(st: GSequenceDiagramPane; total, rows: int): int =
  max(0, min(st.scrollTop, total - max(1, rows)))

proc scrubberOf*(st: GSequenceDiagramPane; total, rows: int): ScrubberModel =
  scrubberModel(total, st.visibleTop(total, rows), rows)

proc syncViewportToVM*(st: GSequenceDiagramPane; vm: SequenceDiagramVM;
                       body: PxRect) =
  ## Notify `SequenceDiagramVM.onViewportScroll` so lazy windowing and
  ## Event Log synced scrolling stay in lockstep with GPUI scroll position.
  if vm.isNil:
    return
  let lay = sequenceDiagramLayout(vm, body)
  let top = st.visibleTop(vm.totalCount.val, lay.rows)
  vm.onViewportScroll(top * SequenceRowHeightPx, max(1, lay.rows) * SequenceRowHeightPx)

proc scrollBy*(st: var GSequenceDiagramPane; vm: SequenceDiagramVM;
               body: PxRect; delta: int) =
  if vm.isNil:
    return
  let lay = sequenceDiagramLayout(vm, body)
  let total = vm.totalCount.val
  st.scrollTop = max(0, min(st.visibleTop(total, lay.rows) + delta,
                            total - max(1, lay.rows)))
  st.syncViewportToVM(vm, body)

proc revealPosition*(st: var GSequenceDiagramPane; vm: SequenceDiagramVM;
                     body: PxRect; position: int) =
  if vm.isNil:
    return
  let lay = sequenceDiagramLayout(vm, body)
  if position < 0 or lay.rows <= 0:
    return
  let top = st.visibleTop(vm.totalCount.val, lay.rows)
  if position < top:
    st.scrollTop = position
  elif position >= top + lay.rows:
    st.scrollTop = position - lay.rows + 1
  st.syncViewportToVM(vm, body)

proc textRun(r: GpuiRenderer; text, colour: string; widthPx = -1): GpuiElement =
  result = r.createElement("span")
  r.setStyle(result, "color", colour)
  r.setStyle(result, "white-space", "pre")
  r.setStyle(result, "flex-shrink", "0")
  if widthPx >= 0:
    r.setStyle(result, "width", $widthPx & "px")
    r.setStyle(result, "overflow", "hidden")
  let shown =
    if widthPx < 0: text
    else: fitCell(text, cellsOf(widthPx)).text
  r.appendChild(result, r.createTextNode(shown))

proc rowElement(r: GpuiRenderer; widthPx, heightPx: int): GpuiElement =
  result = r.createElement("div")
  for (k, v) in [("display", "flex"), ("white-space", "nowrap"),
                 ("overflow", "hidden"), ("flex-shrink", "0"),
                 ("items", "center")]:
    r.setStyle(result, k, v)
  r.setStyle(result, "height", $heightPx & "px")
  r.setStyle(result, "width", $widthPx & "px")
  r.setStyle(result, "gap", $SeqGapPx & "px")
  r.setAttribute(result, TextMetricAttribute, gpuiMetricFor(trEditorCode))

proc pillBox(r: GpuiRenderer; rect: PxRect; ground, colour, text: string;
             attr, value: string): GpuiElement =
  result = r.createElement("div")
  r.setStyle(result, "width", $rect.w & "px")
  r.setStyle(result, "height", $rect.h & "px")
  r.setStyle(result, "flex-shrink", "0")
  r.setStyle(result, "background", ground)
  r.setStyle(result, "color", colour)
  r.setStyle(result, "padding-left", "4px")
  r.setStyle(result, "white-space", "pre")
  r.setStyle(result, "overflow", "hidden")
  if attr.len > 0:
    r.setAttribute(result, attr, value)
  if text.len > 0:
    r.appendChild(result, r.createTextNode(text))

proc participantLabel(parts: seq[SequenceParticipantItem]; idx: int): string =
  for p in parts:
    if p.index == idx:
      return if p.label.len > 0: p.label else: p.role
  "P" & $idx

proc formatEdgeSummary*(vm: SequenceDiagramVM; edge: SequenceEdgeItem): string =
  ## Compact single-line visual projection of any of the 5 sequence primitives.
  let parts = vm.participants.val
  let fromName = participantLabel(parts, edge.fromParticipant)
  case edge.kind
  of sekMilestone:
    "═══ " & edge.label & " ═══"
  of sekSpan:
    let indent = repeat("  ", min(3, max(0, edge.depth)))
    let dur = formatLatencyUs(edge.durationUs)
    let badge =
      if edge.slaBadge.len > 0: " [" & edge.slaBadge & "]"
      elif edge.slaStatus != slaOk: " [" & ($edge.slaStatus).toUpperAscii() & "]"
      else: ""
    indent & "█ " & fromName & " · " & edge.topic &
      (if edge.label.len > 0: " " & edge.label else: "") &
      (if dur.len > 0: " (" & dur & ")" else: "") & badge
  of sekNote:
    "● " & fromName & " [" & edge.label & "]"
  of sekMulticast:
    var targets = newSeq[string]()
    for tp in edge.toParticipants:
      targets.add(participantLabel(parts, tp))
    let lat = formatLatencyUs(edge.latencyUs)
    fromName & " ───▶ " & targets.join(", ") & " [1:" & $edge.toParticipants.len & "] " &
      edge.topic & (if edge.label.len > 0: " · " & edge.label else: "") &
      (if lat.len > 0: " (" & lat & ")" else: "")
  of sekMatched:
    let toName =
      if edge.toParticipants.len > 0: participantLabel(parts, edge.toParticipants[0])
      else: "?"
    let lat = formatLatencyUs(edge.latencyUs)
    fromName & " ───▶ " & toName & " " & edge.topic &
      (if edge.label.len > 0: " · " & edge.label else: "") &
      (if lat.len > 0: " (" & lat & ")" else: "")
  of sekUnmatched:
    let stateTag =
      case edge.deliveryState
      of sdsUndelivered: "✕ UNDELIVERED"
      of sdsPending: "⋯ PENDING"
      of sdsInFlightAtTraceEnd: "⋯ IN-FLIGHT"
      of sdsExternal: "○ EXTERNAL"
      of sdsDelivered: "───▶"
    fromName & " " & stateTag & " " & edge.topic &
      (if edge.label.len > 0: " · " & edge.label else: "")

proc drawSequenceDiagram*(r: GpuiRenderer; pane: GpuiElement;
                          vm: SequenceDiagramVM; st: GSequenceDiagramPane;
                          body: PxRect): bool =
  ## Draw the Sequence Diagram pane natively from `SequenceDiagramVM` into `pane`.
  if pane.isNil or vm.isNil:
    return false
  while childCount(pane) > 0:
    r.removeChild(pane, nthChild(pane, childCount(pane) - 1))
  r.setStyle(pane, "position", "relative")
  r.setStyle(pane, "display", "flex")
  r.setStyle(pane, "flex-direction", "column")

  let lay = sequenceDiagramLayout(vm, body)
  let total = vm.totalCount.val
  let top = st.visibleTop(total, lay.rows)
  r.setAttribute(pane, SeqPaneAttribute, $total)
  r.setAttribute(pane, "data-ct-seq-top", $top)
  r.setAttribute(pane, "data-ct-seq-rows", $lay.rows)
  r.setAttribute(pane, "data-ct-seq-config", vm.activeConfig.val)
  r.setAttribute(pane, "data-ct-seq-sync", if vm.syncScrollEnabled.val: "on" else: "off")

  # 1. Toolbar strip
  let toolbar = rowElement(r, lay.toolbar.w, SeqToolbarPx)
  r.setAttribute(toolbar, "data-ct-seq-toolbar", "true")
  let cfgLabel = if vm.activeConfig.val.len > 0: vm.activeConfig.val else: "default"
  r.appendChild(toolbar, textRun(r, "[" & cfgLabel & "]", SeqAccentColour))
  let q = vm.searchQuery.val
  r.appendChild(toolbar, textRun(
    r,
    if q.len > 0: "Query: " & q else: "Filter sequence...",
    if q.len > 0: SeqTextColour else: SeqMutedColour,
  ))
  r.appendChild(toolbar, textRun(
    r,
    if vm.syncScrollEnabled.val: "[⇄ Sync: ON]" else: "[⇄ Sync: OFF]",
    if vm.syncScrollEnabled.val: SeqSuccessColour else: SeqMutedColour,
  ))
  r.appendChild(toolbar, textRun(
    r,
    if vm.followPlayhead.val: "[Follow: ON]" else: "[Follow: OFF]",
    if vm.followPlayhead.val: SeqAccentColour else: SeqMutedColour,
  ))
  r.appendChild(pane, toolbar)

  # 2. Header anomaly counter pills (`◀ ▶`)
  if lay.counterPills.len > 0:
    let bar = rowElement(r, lay.counterBar.w, SeqCounterBarPx)
    r.setAttribute(bar, "data-ct-seq-counters", $lay.counterPills.len)
    let counters = vm.headerCounters.val
    for pill in lay.counterPills:
      for c in counters:
        if c.id != pill.counterId:
          continue
        # Rest: grey pill, only the dot carries the severity colour.
        # Active (its filter is on): the full severity colours.
        let (sevFg, sevBg) = severityColours(c.severity)
        let active = vm.activeCounterId.val == c.id
        let (fg, bg) =
          if active: (sevFg, sevBg)
          elif c.count > 0: (SeqTextColour, SeqRaisedGround)
          else: (SeqMutedColour, SeqRaisedGround)
        let chip = pillBox(r, pill.pillRect, bg, fg, "",
                           SeqCounterAttribute, c.id)
        r.appendChild(chip, textRun(r, CounterDot, sevFg))
        r.appendChild(chip, textRun(r, counterPillText(c), fg))
        r.setAttribute(chip, "data-ct-seq-counter-count", $c.count)
        r.setAttribute(chip, "data-ct-seq-counter-severity", c.severity)
        r.setAttribute(chip, "data-ct-seq-counter-active", if active: "true" else: "false")
        r.appendChild(bar, chip)
        if c.showStepper:
          let prevBtn = pillBox(r, pill.prevRect, SeqFieldGround, fg, "◀",
                                "data-ct-seq-counter-prev", c.id)
          let nextBtn = pillBox(r, pill.nextRect, SeqFieldGround, fg, "▶",
                                "data-ct-seq-counter-next", c.id)
          r.appendChild(bar, prevBtn)
          r.appendChild(bar, nextBtn)
        break
    r.appendChild(pane, bar)

  # 3. Participants sticky header
  let header = rowElement(r, lay.header.w, SeqHeaderPx)
  r.setAttribute(header, "data-ct-seq-header", $vm.participants.val.len)
  let participants = vm.participants.val
  let activeParts = vm.activeParticipants.val
  for i, p in participants:
    if i >= lay.participantRects.len:
      break
    let rect = lay.participantRects[i]
    let filtered = p.processId in activeParts or p.role in activeParts
    let bg = if filtered: SeqSelectedGround else: SeqRaisedGround
    let label =
      p.label &
      (if p.language.len > 0: " [" & p.language & "]" else: "") &
      " (" & $p.edgeCount & ")"
    let col = pillBox(r, rect, bg, SeqTextColour, fitCell(label, cellsOf(rect.w)).text,
                      SeqParticipantAttribute, p.processId)
    r.setAttribute(col, "data-ct-seq-participant-role", p.role)
    r.appendChild(header, col)
  r.appendChild(pane, header)

  # 4. Virtualized visible rows
  let selectedOpt = vm.selectedEdgeIndex.val
  let playheadOpt = vm.playheadIndex.val
  for k in 0 ..< lay.rows:
    let pos = top + k
    if pos >= total:
      break
    let el = rowElement(r, lay.list.w, SeqRowPx)
    r.setAttribute(el, "data-ct-seq-position", $pos)
    let edgeOpt = vm.findLoadedEdgeByPos(pos)
    if edgeOpt.isSome:
      let edge = edgeOpt.get
      r.setAttribute(el, SeqRowAttribute, $edge.index)
      r.setAttribute(el, "data-ct-seq-kind", $edge.kind)
      r.setAttribute(el, "data-ct-seq-delivery", $edge.deliveryState)
      r.setAttribute(el, "data-ct-seq-sla", $edge.slaStatus)
      if edge.isFuture:
        r.setAttribute(el, "data-ct-seq-future", "true")
      if selectedOpt.isSome and selectedOpt.get == edge.index:
        r.setAttribute(el, "data-ct-selected", "true")
        r.setStyle(el, "background", SeqSelectedGround)
      elif edge.kind == sekSpan and edge.slaStatus != slaOk:
        let (_, bg) = slaColours(edge)
        r.setStyle(el, "background", bg)
      let isPlayhead = playheadOpt.isSome and playheadOpt.get == edge.index
      if isPlayhead:
        r.setAttribute(el, "data-ct-seq-playhead", "true")
      let prefix = if isPlayhead: "▶ " else: "  "
      let colour =
        if edge.isFuture: SeqMutedColour
        elif edge.kind == sekMilestone: SeqAccentColour
        elif edge.kind == sekSpan: slaColours(edge).text
        elif edge.kind == sekNote: SeqWarningColour
        else: deliveryColour(edge.deliveryState)
      let lineText = prefix & formatEdgeSummary(vm, edge)
      r.appendChild(el, textRun(r, lineText, colour, lay.list.w))
    else:
      r.setAttribute(el, "data-ct-seq-pending-slice", "true")
      r.appendChild(el, textRun(r, "  … loading row #" & $pos, SeqMutedColour, lay.list.w))
    r.appendChild(pane, el)

  if lay.overflow:
    drawListScrubber(r, pane, lay.listBody, st.scrubberOf(total, lay.rows), "sequence-diagram")

  # 5. Footer
  if lay.footer.h > 0:
    let foot = rowElement(r, lay.footer.w, SeqFooterPx)
    r.setAttribute(foot, "data-ct-seq-footer", "true")
    let endShown = min(total, top + lay.rows)
    let rangeText =
      if total == 0: "0 items"
      else: $(top + 1) & "–" & $endShown & " of " & $total
    let summary = $participants.len & " participants · " & rangeText &
      " · ───▶ 1:1  [1:N] multicast  █ span  ═══ milestone  ● note"
    r.appendChild(foot, textRun(r, summary, SeqLabelColour, lay.footer.w))
    r.appendChild(pane, foot)
  true

proc sequenceDiagramHitAt*(vm: SequenceDiagramVM; st: GSequenceDiagramPane;
                           body: PxRect; x, y: int): GSequenceDiagramHit =
  ## Resolve window pixel `(x, y)` to a typed hit target matching `drawSequenceDiagram`.
  result = GSequenceDiagramHit(kind: gsdNone, position: -1, edgeIndex: -1, receiverPos: -1)
  if vm.isNil or not body.contains(x, y):
    return
  let lay = sequenceDiagramLayout(vm, body)

  for pill in lay.counterPills:
    if pill.prevRect.w > 0 and pill.prevRect.contains(x, y):
      return GSequenceDiagramHit(kind: gsdCounterPrev, position: -1, edgeIndex: -1,
                                 receiverPos: -1, counterId: pill.counterId)
    if pill.nextRect.w > 0 and pill.nextRect.contains(x, y):
      return GSequenceDiagramHit(kind: gsdCounterNext, position: -1, edgeIndex: -1,
                                 receiverPos: -1, counterId: pill.counterId)
    if pill.pillRect.contains(x, y):
      return GSequenceDiagramHit(kind: gsdCounterFilter, position: -1, edgeIndex: -1,
                                 receiverPos: -1, counterId: pill.counterId)

  let participants = vm.participants.val
  for i, rect in lay.participantRects:
    if i < participants.len and rect.contains(x, y):
      return GSequenceDiagramHit(kind: gsdParticipant, position: -1, edgeIndex: -1,
                                 receiverPos: -1, processId: participants[i].processId)

  let total = vm.totalCount.val
  if lay.overflow:
    let hit = listScrubHit(lay.listBody, st.scrubberOf(total, lay.rows), x, y)
    if hit.onTrack:
      return GSequenceDiagramHit(
        kind: (if hit.onThumb: gsdThumb else: gsdTrack),
        position: -1,
        edgeIndex: -1,
        receiverPos: -1,
        fraction: hit.fraction,
      )

  if not lay.list.contains(x, y):
    return GSequenceDiagramHit(kind: gsdOther, position: -1, edgeIndex: -1, receiverPos: -1)

  let pos = st.visibleTop(total, lay.rows) + (y - lay.list.y) div SeqRowPx
  if pos < 0 or pos >= total:
    return GSequenceDiagramHit(kind: gsdOther, position: -1, edgeIndex: -1, receiverPos: -1)

  let edgeOpt = vm.findLoadedEdgeByPos(pos)
  if edgeOpt.isNone:
    return GSequenceDiagramHit(kind: gsdRow, position: pos, edgeIndex: -1, receiverPos: -1)

  let edge = edgeOpt.get
  case edge.kind
  of sekMilestone:
    return GSequenceDiagramHit(kind: gsdMilestone, position: pos,
                               edgeIndex: edge.index, receiverPos: -1)
  of sekNote:
    return GSequenceDiagramHit(kind: gsdNote, position: pos,
                               edgeIndex: edge.index, receiverPos: -1)
  of sekSpan:
    let rightHalf = x >= lay.list.x + (lay.list.w * 2) div 3
    return GSequenceDiagramHit(
      kind: (if rightHalf and edge.endJump.isSome: gsdSpanEnd else: gsdSpanStart),
      position: pos,
      edgeIndex: edge.index,
      receiverPos: -1,
    )
  of sekMatched, sekMulticast:
    let rightHalf = x >= lay.list.x + (lay.list.w div 2)
    if rightHalf and edge.targetJumps.len > 0:
      return GSequenceDiagramHit(kind: gsdReceiver, position: pos,
                                 edgeIndex: edge.index, receiverPos: 0)
    return GSequenceDiagramHit(kind: gsdSender, position: pos,
                               edgeIndex: edge.index, receiverPos: -1)
  of sekUnmatched:
    return GSequenceDiagramHit(kind: gsdSender, position: pos,
                               edgeIndex: edge.index, receiverPos: -1)

proc applySequenceDiagramHit*(st: var GSequenceDiagramPane; vm: SequenceDiagramVM;
                              body: PxRect; hit: GSequenceDiagramHit): bool =
  ## Dispatch a resolved hit directly onto `SequenceDiagramVM`.
  if vm.isNil:
    return false
  case hit.kind
  of gsdCounterPrev:
    vm.stepCounter(hit.counterId, forward = false)
    if vm.selectedEdgeIndex.val.isSome:
      st.revealPosition(vm, body, vm.selectedEdgeIndex.val.get)
    true
  of gsdCounterNext:
    vm.stepCounter(hit.counterId, forward = true)
    if vm.selectedEdgeIndex.val.isSome:
      st.revealPosition(vm, body, vm.selectedEdgeIndex.val.get)
    true
  of gsdCounterFilter:
    vm.filterByCounter(hit.counterId)
    true
  of gsdParticipant:
    vm.toggleParticipantFilter(hit.processId)
    true
  of gsdSender, gsdMilestone, gsdNote:
    if hit.edgeIndex >= 0:
      vm.jumpToEdgeSender(hit.edgeIndex)
      true
    else:
      false
  of gsdReceiver:
    if hit.edgeIndex >= 0 and hit.receiverPos >= 0:
      vm.jumpToEdgeReceiver(hit.edgeIndex, hit.receiverPos)
      true
    else:
      false
  of gsdSpanStart:
    if hit.edgeIndex >= 0:
      vm.jumpToSpanStart(hit.edgeIndex)
      true
    else:
      false
  of gsdSpanEnd:
    if hit.edgeIndex >= 0:
      vm.jumpToSpanEnd(hit.edgeIndex)
      true
    else:
      false
  of gsdRow:
    if hit.position >= 0:
      vm.selectedEdgeIndex.val = some(hit.position)
      true
    else:
      false
  else:
    false

proc firstNavigableCounterId(vm: SequenceDiagramVM): string =
  if vm.isNil:
    return ""
  if vm.activeCounterId.val.len > 0:
    return vm.activeCounterId.val
  for c in vm.headerCounters.val:
    if c.showStepper and c.count > 0:
      return c.id
  ""

proc handleSequenceDiagramKey*(st: var GSequenceDiagramPane; vm: SequenceDiagramVM;
                               body: PxRect; key: string;
                               shift: bool = false): bool =
  ## Keyboard navigation & jump handler over `SequenceDiagramVM`:
  ## `j`/`Down`, `k`/`Up`, `Enter` (primary jump; `Shift+Enter` for span end),
  ## `n`/`]` (next counter match), `p`/`[` (prev counter match),
  ## `f` (follow playhead), `s` (sync scroll), `c` (copy Mermaid), `Home`/`End`.
  if vm.isNil:
    return false
  let total = vm.totalCount.val
  case key
  of "j", "Down", "ArrowDown":
    if total <= 0: return false
    let cur = if vm.selectedEdgeIndex.val.isSome: vm.selectedEdgeIndex.val.get else: -1
    let nextIdx = min(total - 1, cur + 1)
    vm.selectedEdgeIndex.val = some(nextIdx)
    st.revealPosition(vm, body, nextIdx)
    true
  of "k", "Up", "ArrowUp":
    if total <= 0: return false
    let cur = if vm.selectedEdgeIndex.val.isSome: vm.selectedEdgeIndex.val.get else: 1
    let prevIdx = max(0, cur - 1)
    vm.selectedEdgeIndex.val = some(prevIdx)
    st.revealPosition(vm, body, prevIdx)
    true
  of "Home":
    if total <= 0: return false
    vm.selectedEdgeIndex.val = some(0)
    st.revealPosition(vm, body, 0)
    true
  of "End":
    if total <= 0: return false
    vm.selectedEdgeIndex.val = some(total - 1)
    st.revealPosition(vm, body, total - 1)
    true
  of "Enter":
    if vm.selectedEdgeIndex.val.isNone: return false
    let idx = vm.selectedEdgeIndex.val.get
    let edgeOpt = vm.findLoadedEdgeByPos(idx)
    if edgeOpt.isNone: return false
    let edge = edgeOpt.get
    if edge.kind == sekSpan:
      if shift: vm.jumpToSpanEnd(idx)
      else: vm.jumpToSpanStart(idx)
    else:
      vm.jumpToEdgeSender(idx)
    true
  of "n", "]":
    let cid = firstNavigableCounterId(vm)
    if cid.len == 0: return false
    vm.stepCounter(cid, forward = true)
    if vm.selectedEdgeIndex.val.isSome:
      st.revealPosition(vm, body, vm.selectedEdgeIndex.val.get)
    true
  of "p", "[":
    let cid = firstNavigableCounterId(vm)
    if cid.len == 0: return false
    vm.stepCounter(cid, forward = false)
    if vm.selectedEdgeIndex.val.isSome:
      st.revealPosition(vm, body, vm.selectedEdgeIndex.val.get)
    true
  of "f":
    vm.setFollowPlayhead(not vm.followPlayhead.val)
    true
  of "s":
    vm.toggleSyncScroll()
    true
  of "c":
    discard vm.copyVisibleWindowAsMermaid()
    true
  else:
    false

proc scrubSequenceDiagram*(st: var GSequenceDiagramPane; vm: SequenceDiagramVM;
                           body: PxRect; y: int; dragging: bool) =
  if vm.isNil:
    return
  let lay = sequenceDiagramLayout(vm, body)
  if not lay.overflow:
    return
  let track = listTrackRect(lay.listBody)
  let sm = st.scrubberOf(vm.totalCount.val, lay.rows)
  st.scrollTop = sm.scrubTop(trackFractionAt(y - track.y, track.h), dragging)
  st.syncViewportToVM(vm, body)
