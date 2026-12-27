## views/isonim_sequence_diagram_view.nim
##
## Strictly virtualized IsoNim view for the multi-process Sequence Diagram pane.
##
## Virtualization invariant:
## - `.ct-seq-spacer` sets `height: <totalCount * SequenceRowHeightPx>px`.
## - `.ct-seq-window` is translated via `transform: translateY(<windowStart * SequenceRowHeightPx>px)`.
## - ONLY `vm.windowEdges.val` (bounded server-side to <= 200 rows) are ever
##   materialized in the DOM/SVG tree, regardless of whether the trace has
##   300 edges or 1,000,000 edges.
##
## Works identically over both `WebRenderer` (browser/Electron SVG namespace)
## and `MockRenderer` (native unit tests).

import std/[options, strutils]

import isonim/core/[signals, computation]
import isonim/dsl/[ui, components]
import isonim/testing/mock_dom

when defined(js):
  import isonim/web/web_renderer
  import isonim/web/dom_api as isonim_dom

import ../viewmodels/sequence_diagram_vm
import ./agent_harbor_dropdown_view

export signals, computation, components

const
  SequenceDiagramContainerClass* = "component-container ct-sequence-diagram"
  SequenceColWidthPx* = 168

# ---------------------------------------------------------------------------
# SVG element helper (SVG namespace on WebRenderer, plain element on MockRenderer)
# ---------------------------------------------------------------------------

when defined(js):
  proc createSvgDomElement(tag: cstring): isonim_dom.Element
    {.importjs: "document.createElementNS('http://www.w3.org/2000/svg', #)".}
  proc domScrollTop(el: isonim_dom.Element): int
    {.importjs: "Math.max(0, Math.floor(#.scrollTop || 0))".}
  proc setDomScrollTop(el: isonim_dom.Element; top: int)
    {.importjs: "#.scrollTop = #".}
  proc domClientHeight(el: isonim_dom.Element): int
    {.importjs: "Math.max(0, Math.floor(#.clientHeight || 0))".}
  proc domClientWidth(el: isonim_dom.Element): int
    {.importjs: "Math.max(0, Math.floor(#.clientWidth || 0))".}
  proc observeElementWidth(el: isonim_dom.Element; cb: proc(w: int))
    {.importjs: """(function(el, cb){
      if (!el) return;
      var notify = function(){ cb(Math.max(0, Math.floor(el.clientWidth || 0))); };
      if (typeof ResizeObserver !== 'undefined') {
        var ro = new ResizeObserver(notify);
        ro.observe(el);
      }
      if (typeof window !== 'undefined') {
        window.addEventListener('resize', notify, { passive: true });
      }
      if (typeof requestAnimationFrame !== 'undefined') {
        requestAnimationFrame(notify);
      } else {
        setTimeout(notify, 0);
      }
    })(#, #)""".}
  proc seqInputValue(node: isonim_dom.Node): cstring
    {.importjs: "(#.value || '')".}
  proc setSeqInputValue(node: isonim_dom.Node; v: cstring)
    {.importjs: "(function(el, val){ if (el && el.value !== val) el.value = val; })(#, #)".}
  proc attachScrollListener(el: isonim_dom.Element; cb: proc())
    {.importjs: "#.addEventListener('scroll', #, { passive: true })".}
  proc copyTextToClipboard(text: cstring)
    {.importjs: "(navigator.clipboard && navigator.clipboard.writeText ? navigator.clipboard.writeText(#) : Promise.resolve())".}
  proc seqSetTimeout(cb: proc(); ms: int) {.importjs: "setTimeout(#, #)".}

proc createSvgEl[R, N](r: R; tag: string): N =
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener, clearChildren
  when defined(js):
    when R is WebRenderer:
      createSvgDomElement(cstring(tag))
    else:
      r.createElement(tag)
  else:
    r.createElement(tag)

# ---------------------------------------------------------------------------
# Closure factories (safe inside loops on Nim JS backend)
# ---------------------------------------------------------------------------

proc makeTopicClickHandler(vm: SequenceDiagramVM; topic: string): proc() =
  let captured = topic
  result = proc() = vm.toggleTopicFilter(captured)

proc makeParticipantClickHandler(vm: SequenceDiagramVM; pid: string): proc() =
  let captured = pid
  result = proc() = vm.toggleParticipantFilter(captured)

proc makeSenderJumpHandler(vm: SequenceDiagramVM; edgeIdx: int): proc() =
  let captured = edgeIdx
  result = proc() = vm.jumpToEdgeSender(captured)

proc makeReceiverJumpHandler(vm: SequenceDiagramVM; edgeIdx, recvPos: int): proc() =
  let capturedEdge = edgeIdx
  let capturedPos = recvPos
  result = proc() = vm.jumpToEdgeReceiver(capturedEdge, capturedPos)

proc makeSpanStartJumpHandler(vm: SequenceDiagramVM; edgeIdx: int): proc() =
  let captured = edgeIdx
  result = proc() = vm.jumpToSpanStart(captured)

proc makeSpanEndJumpHandler(vm: SequenceDiagramVM; edgeIdx: int): proc() =
  let captured = edgeIdx
  result = proc() = vm.jumpToSpanEnd(captured)

proc makeCounterFilterHandler(vm: SequenceDiagramVM; counterId: string): proc() =
  let captured = counterId
  result = proc() = vm.filterByCounter(captured)

proc makeCounterStepHandler(vm: SequenceDiagramVM; counterId: string; forward: bool): proc() =
  let captured = counterId
  let dir = forward
  result = proc() = vm.stepCounter(captured, dir)

func slaModifierClass*(status: SequenceSlaStatus): string =
  case status
  of slaOk: ""
  of slaLateStart: "is-late"
  of slaSlow: "is-slow"
  of slaMissedDeadline: "is-missed"

# ---------------------------------------------------------------------------
# Geometry helpers
# ---------------------------------------------------------------------------

func columnWidthAt*(participantIdx, participantCount, viewportWidthPx: int;
                    minColWidth: int = SequenceColWidthPx): int =
  let pCount = max(1, participantCount)
  let minTotal = pCount * minColWidth
  if viewportWidthPx <= minTotal:
    return minColWidth
  let baseW = viewportWidthPx div pCount
  let rem = viewportWidthPx mod pCount
  baseW + (if participantIdx < rem: 1 else: 0)

func columnLeftX*(participantIdx, participantCount, viewportWidthPx: int;
                  minColWidth: int = SequenceColWidthPx): int =
  let pCount = max(1, participantCount)
  let minTotal = pCount * minColWidth
  if viewportWidthPx <= minTotal:
    return participantIdx * minColWidth
  let baseW = viewportWidthPx div pCount
  let rem = viewportWidthPx mod pCount
  participantIdx * baseW + min(participantIdx, rem)

func columnCenterX*(participantIdx: int; colWidth: int = SequenceColWidthPx): int =
  participantIdx * colWidth + (colWidth div 2)

func columnCenterXFit*(participantIdx, participantCount, viewportWidthPx: int;
                       minColWidth: int = SequenceColWidthPx): int =
  columnLeftX(participantIdx, participantCount, viewportWidthPx, minColWidth) +
    (columnWidthAt(participantIdx, participantCount, viewportWidthPx, minColWidth) div 2)

func totalCanvasWidth*(participantCount: int; colWidth: int = SequenceColWidthPx;
                       viewportWidthPx: int = 0): int =
  let minTotal = max(1, participantCount) * colWidth
  if viewportWidthPx > minTotal: viewportWidthPx else: minTotal

func edgeDeliveryWords*(state: SequenceDeliveryState): string =
  ## The words a label's delivery tag shows, in sentence case (part 48).
  ## `edgeDeliveryBadge` stays the class-name spelling.
  case state
  of sdsPending: "Pending"
  of sdsDelivered: "Delivered"
  of sdsUndelivered: "Undelivered"
  of sdsInFlightAtTraceEnd: "In flight"
  of sdsExternal: "External"

func edgeDeliveryBadge*(state: SequenceDeliveryState): string =
  case state
  of sdsPending: "pending"
  of sdsDelivered: "delivered"
  of sdsUndelivered: "undelivered"
  of sdsInFlightAtTraceEnd: "in-flight"
  of sdsExternal: "external"

# ---------------------------------------------------------------------------
# SVG arrow row renderer
# ---------------------------------------------------------------------------

proc buildRowSvg[R, N](r: R; edge: SequenceEdgeItem;
                       participantCount: int;
                       viewportWidthPx: int = 0): N =
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener, clearChildren
  let pCount = max(1, participantCount)
  let width = totalCanvasWidth(pCount, SequenceColWidthPx, viewportWidthPx)
  let height = SequenceRowHeightPx
  let midY = height div 2 + 6
  let fromX = columnCenterXFit(edge.fromParticipant, pCount, viewportWidthPx)

  let svg = createSvgEl[R, N](r, "svg")
  r.setAttribute(svg, "class", "ct-seq-row-svg")
  r.setAttribute(svg, "width", $width)
  r.setAttribute(svg, "height", $height)
  r.setAttribute(svg, "viewBox", "0 0 " & $width & " " & $height)

  # Subtle vertical lifeline segments for this row
  for pIdx in 0 ..< pCount:
    let lx = columnCenterXFit(pIdx, pCount, viewportWidthPx)
    let line = createSvgEl[R, N](r, "line")
    r.setAttribute(line, "class", "ct-seq-lifeline")
    r.setAttribute(line, "shape-rendering", "crispEdges")
    r.setAttribute(line, "x1", $lx)
    r.setAttribute(line, "y1", "0")
    r.setAttribute(line, "x2", $lx)
    r.setAttribute(line, "y2", $height)
    r.appendChild(svg, line)

  let stateClass = "ct-seq-arrow-" & edgeDeliveryBadge(edge.deliveryState)
  let slaMod = slaModifierClass(edge.slaStatus)
  let slaCls = if slaMod.len > 0: " " & slaMod else: ""
  let kindClass =
    case edge.kind
    of sekMatched: "ct-seq-kind-matched"
    of sekMulticast: "ct-seq-kind-multicast"
    of sekUnmatched: "ct-seq-kind-unmatched"
    of sekMilestone: "ct-seq-kind-milestone"
    of sekSpan: "ct-seq-kind-span"
    of sekNote: "ct-seq-kind-note"

  if edge.toParticipants.len == 0:
    # Unmatched / Pending / In-flight / External stub arrow
    let dir = if edge.fromParticipant + 1 < pCount: 1 else: -1
    let stubEnd = fromX + dir * 56
    let shaft = createSvgEl[R, N](r, "line")
    r.setAttribute(shaft, "class", "ct-seq-shaft ct-seq-shaft-dashed " & stateClass & slaCls)
    r.setAttribute(shaft, "stroke-linecap", "round")
    r.setAttribute(shaft, "x1", $fromX)
    r.setAttribute(shaft, "y1", $midY)
    r.setAttribute(shaft, "x2", $stubEnd)
    r.setAttribute(shaft, "y2", $midY)
    r.appendChild(svg, shaft)

    if edge.deliveryState == sdsUndelivered:
      # Red × terminator for contract-violating Undelivered edge
      let x1 = createSvgEl[R, N](r, "line")
      r.setAttribute(x1, "class", "ct-seq-undelivered-x")
      r.setAttribute(x1, "x1", $(stubEnd - 4))
      r.setAttribute(x1, "y1", $(midY - 4))
      r.setAttribute(x1, "x2", $(stubEnd + 4))
      r.setAttribute(x1, "y2", $(midY + 4))
      r.appendChild(svg, x1)
      let x2 = createSvgEl[R, N](r, "line")
      r.setAttribute(x2, "class", "ct-seq-undelivered-x")
      r.setAttribute(x2, "x1", $(stubEnd - 4))
      r.setAttribute(x2, "y1", $(midY + 4))
      r.setAttribute(x2, "x2", $(stubEnd + 4))
      r.setAttribute(x2, "y2", $(midY - 4))
      r.appendChild(svg, x2)
    else:
      # Neutral open circle terminator for Pending / External / InFlight
      let term = createSvgEl[R, N](r, "circle")
      r.setAttribute(term, "class", "ct-seq-stub-end " & stateClass & slaCls)
      r.setAttribute(term, "cx", $stubEnd)
      r.setAttribute(term, "cy", $midY)
      r.setAttribute(term, "r", "3.5")
      r.appendChild(svg, term)
  else:
    # Draw trunk from sender across all receiver lifelines (1:1 or 1:N fan-out)
    var minX = fromX
    var maxX = fromX
    for toP in edge.toParticipants:
      let tx = columnCenterXFit(toP, pCount, viewportWidthPx)
      if tx < minX: minX = tx
      if tx > maxX: maxX = tx

    if minX == maxX:
      # Self-loop arrow on the same participant
      let loopPath = createSvgEl[R, N](r, "path")
      let d = "M " & $fromX & " " & $(midY - 5) &
              " C " & $(fromX + 36) & " " & $(midY - 5) & ", " &
              $(fromX + 36) & " " & $(midY + 7) & ", " &
              $(fromX + 4) & " " & $(midY + 7)
      r.setAttribute(loopPath, "class", "ct-seq-shaft " & kindClass & " " & stateClass & slaCls)
      r.setAttribute(loopPath, "d", d)
      r.setAttribute(loopPath, "fill", "none")
      r.setAttribute(loopPath, "stroke-linecap", "round")
      r.appendChild(svg, loopPath)
    else:
      let trunk = createSvgEl[R, N](r, "line")
      let dashed =
        if edge.deliveryState in {sdsUndelivered, sdsPending, sdsInFlightAtTraceEnd}:
          " ct-seq-shaft-dashed"
        else:
          ""
      # Inset trunk ends slightly inside arrowheads so strokes never poke past dart tips
      var shaftX1 = minX
      var shaftX2 = maxX
      if edge.toParticipants.len == 1:
        let tx = columnCenterXFit(edge.toParticipants[0], pCount, viewportWidthPx)
        if tx > fromX:
          shaftX2 = max(fromX, tx - 7)
        elif tx < fromX:
          shaftX1 = min(fromX, tx + 7)
      else:
        if maxX > fromX:
          shaftX2 = max(fromX, maxX - 5)
        if minX < fromX:
          shaftX1 = min(fromX, minX + 5)
      r.setAttribute(trunk, "class", "ct-seq-shaft " & kindClass & " " & stateClass & slaCls & dashed)
      r.setAttribute(trunk, "stroke-linecap", "round")
      r.setAttribute(trunk, "x1", $shaftX1)
      r.setAttribute(trunk, "y1", $midY)
      r.setAttribute(trunk, "x2", $shaftX2)
      r.setAttribute(trunk, "y2", $midY)
      r.appendChild(svg, trunk)

    # Individual arrowheads at every receiver lifeline
    for toP in edge.toParticipants:
      let tx = columnCenterXFit(toP, pCount, viewportWidthPx)
      let dir = if tx >= fromX: 1 else: -1
      let tipX = tx - dir * 2
      let baseX = tipX - dir * 7
      let notchX = tipX - dir * 5
      let pts = $tipX & "," & $midY & " " &
                $baseX & "," & $(float(midY) - 3.5) & " " &
                $notchX & "," & $midY & " " &
                $baseX & "," & $(float(midY) + 3.5)
      let arrow = createSvgEl[R, N](r, "polygon")
      r.setAttribute(arrow, "class", "ct-seq-arrowhead " & kindClass & " " & stateClass & slaCls)
      r.setAttribute(arrow, "points", pts)
      r.appendChild(svg, arrow)

      if edge.toParticipants.len > 1:
        # Subtle lifeline arrival node makes 1:N fan-out delivery points unmistakable
        let recvNode = createSvgEl[R, N](r, "circle")
        r.setAttribute(recvNode, "class", "ct-seq-recv-dot " & kindClass & " " & stateClass & slaCls)
        r.setAttribute(recvNode, "cx", $tx)
        r.setAttribute(recvNode, "cy", $midY)
        r.setAttribute(recvNode, "r", "2.25")
        r.appendChild(svg, recvNode)

  # Sender tail origin dot
  let originDot = createSvgEl[R, N](r, "circle")
  r.setAttribute(originDot, "class", "ct-seq-sender-dot " & kindClass & " " & stateClass & slaCls)
  r.setAttribute(originDot, "cx", $fromX)
  r.setAttribute(originDot, "cy", $midY)
  r.setAttribute(originDot, "r", "3.5")
  r.appendChild(svg, originDot)

  svg

proc buildLifelinesOnlySvg[R, N](r: R; participantCount: int;
                                 viewportWidthPx: int = 0): N =
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener, clearChildren
  let pCount = max(1, participantCount)
  let width = totalCanvasWidth(pCount, SequenceColWidthPx, viewportWidthPx)
  let height = SequenceRowHeightPx
  let svg = createSvgEl[R, N](r, "svg")
  r.setAttribute(svg, "class", "ct-seq-row-svg")
  r.setAttribute(svg, "width", $width)
  r.setAttribute(svg, "height", $height)
  r.setAttribute(svg, "viewBox", "0 0 " & $width & " " & $height)
  for pIdx in 0 ..< pCount:
    let lx = columnCenterXFit(pIdx, pCount, viewportWidthPx)
    let line = createSvgEl[R, N](r, "line")
    r.setAttribute(line, "class", "ct-seq-lifeline")
    r.setAttribute(line, "shape-rendering", "crispEdges")
    r.setAttribute(line, "x1", $lx)
    r.setAttribute(line, "y1", "0")
    r.setAttribute(line, "x2", $lx)
    r.setAttribute(line, "y2", $height)
    r.appendChild(svg, line)
  svg

proc buildEdgeRow[R, N](r: R; vm: SequenceDiagramVM; edge: SequenceEdgeItem;
                        participants: seq[SequenceParticipantItem];
                        playheadIdx: Option[int];
                        selectedIdx: Option[int];
                        viewportWidthPx: int = 0): N =
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener, clearChildren
  let pCount = max(1, participants.len)
  let width = totalCanvasWidth(pCount, SequenceColWidthPx, viewportWidthPx)
  let isPlayhead = playheadIdx.isSome and playheadIdx.get == edge.index
  let isSelected = selectedIdx.isSome and selectedIdx.get == edge.index

  let slaMod = slaModifierClass(edge.slaStatus)
  var rowClass = "ct-seq-row ct-seq-state-" & edgeDeliveryBadge(edge.deliveryState)
  if edge.isFuture:
    rowClass.add(" is-future")
  if isPlayhead:
    rowClass.add(" is-playhead")
  if isSelected:
    rowClass.add(" is-selected")
  if slaMod.len > 0:
    rowClass.add(" " & slaMod)

  if edge.kind == sekMilestone:
    rowClass.add(" ct-seq-row-milestone")
  elif edge.kind == sekSpan:
    rowClass.add(" ct-seq-row-span")
  elif edge.kind == sekNote:
    rowClass.add(" ct-seq-row-note")

  let row = r.createElement("div")
  r.setAttribute(row, "class", rowClass)
  r.setAttribute(row, "role", "row")
  r.setAttribute(row, "data-edge-index", $edge.index)
  r.setAttribute(row, "data-kind", $edge.kind)
  r.setAttribute(row, "data-delivery-state", $edge.deliveryState)
  if edge.slaStatus != slaOk:
    r.setAttribute(row, "data-sla-status", $edge.slaStatus)
  r.setAttribute(row, "style",
    "height:" & $SequenceRowHeightPx & "px;width:" & $width & "px;")

  if edge.kind == sekMilestone:
    # Project-configured full-width horizontal milestone / divider line spanning all lifelines.
    let divider = r.createElement("div")
    r.setAttribute(divider, "class", "ct-seq-milestone-divider")
    r.setAttribute(divider, "style", "width:" & $width & "px;")

    let leftRule = r.createElement("span")
    r.setAttribute(leftRule, "class", "ct-seq-milestone-line")
    r.setAttribute(leftRule, "aria-hidden", "true")
    r.appendChild(divider, leftRule)

    let pill = r.createElement("button")
    r.setAttribute(pill, "type", "button")
    r.setAttribute(pill, "class", "ct-seq-milestone-pill")
    r.setAttribute(pill, "data-role", "milestone-jump")
    r.setAttribute(pill, "data-edge-index", $edge.index)
    r.setAttribute(pill, "title",
      edge.label &
      (if edge.detail.len > 0: " — " & edge.detail else: "") &
      " (@ tick " & $edge.sourceJump.tick & ")")
    r.addEventListener(pill, "click", makeSenderJumpHandler(vm, edge.index))

    let pillDot = r.createElement("span")
    r.setAttribute(pillDot, "class", "ct-seq-milestone-dot")
    r.setAttribute(pillDot, "aria-hidden", "true")
    r.appendChild(pill, pillDot)

    let pillLabel = r.createElement("span")
    r.setAttribute(pillLabel, "class", "ct-seq-milestone-label")
    r.appendChild(pillLabel, r.createTextNode(edge.label))
    r.appendChild(pill, pillLabel)
    r.appendChild(divider, pill)

    let rightRule = r.createElement("span")
    r.setAttribute(rightRule, "class", "ct-seq-milestone-line")
    r.setAttribute(rightRule, "aria-hidden", "true")
    r.appendChild(divider, rightRule)

    r.appendChild(row, divider)
    return row

  if edge.kind == sekSpan:
    # Lifeline Activation / Computational Span (`span_start` -> `span_end`)
    r.appendChild(row, buildLifelinesOnlySvg[R, N](r, pCount, viewportWidthPx))

    let barCenterX = columnCenterXFit(edge.fromParticipant, pCount, viewportWidthPx) + edge.depth * 10
    var barClass = "ct-seq-span-bar"
    if slaMod.len > 0:
      barClass.add(" " & slaMod)
    if edge.deliveryState == sdsPending:
      barClass.add(" is-pending")

    let bar = r.createElement("div")
    r.setAttribute(bar, "class", barClass)
    r.setAttribute(bar, "data-depth", $edge.depth)
    var barStyle = "left:" & $(barCenterX - 6) & "px;"
    if edge.slaColor.len > 0 and slaMod.len == 0:
      barStyle.add("border-color:" & edge.slaColor & ";")
    r.setAttribute(bar, "style", barStyle)

    let startTick =
      if edge.startJump.isSome: edge.startJump.get.tick else: edge.sourceJump.tick
    let startCap = r.createElement("button")
    r.setAttribute(startCap, "type", "button")
    r.setAttribute(startCap, "class", "ct-seq-span-cap ct-seq-span-cap-start")
    r.setAttribute(startCap, "data-role", "span-start-jump")
    r.setAttribute(startCap, "data-edge-index", $edge.index)
    r.setAttribute(startCap, "title",
      "Jump to span start " & edge.topic & " @ tick " & $startTick)
    r.setAttribute(startCap, "aria-label",
      "Jump to start of " & edge.label)
    r.addEventListener(startCap, "click", makeSpanStartJumpHandler(vm, edge.index))
    r.appendChild(bar, startCap)

    let endTick =
      if edge.endJump.isSome: edge.endJump.get.tick else: startTick
    let endCap = r.createElement("button")
    r.setAttribute(endCap, "type", "button")
    r.setAttribute(endCap, "class", "ct-seq-span-cap ct-seq-span-cap-end")
    r.setAttribute(endCap, "data-role", "span-end-jump")
    r.setAttribute(endCap, "data-edge-index", $edge.index)
    r.setAttribute(endCap, "title",
      if edge.endJump.isSome:
        "Jump to span end " & edge.topic & " @ tick " & $endTick
      else:
        "Span still open (jumps to start @ tick " & $startTick & ")")
    r.setAttribute(endCap, "aria-label",
      "Jump to end of " & edge.label)
    r.addEventListener(endCap, "click", makeSpanEndJumpHandler(vm, edge.index))
    r.appendChild(bar, endCap)

    r.appendChild(row, bar)

    let durStr = formatLatencyUs(edge.durationUs)
    let pill = r.createElement("button")
    r.setAttribute(pill, "type", "button")
    let alignLeft = edge.fromParticipant >= pCount - 1 and pCount > 1
    var pillClass = "ct-seq-label-pill ct-seq-span-pill"
    if alignLeft:
      pillClass.add(" is-align-left")
    if slaMod.len > 0:
      pillClass.add(" " & slaMod)
    r.setAttribute(pill, "class", pillClass)
    let pillX = if alignLeft: barCenterX - 14 else: barCenterX + 14
    r.setAttribute(pill, "style", "left:" & $pillX & "px;")
    r.setAttribute(pill, "title",
      edge.topic & " · " & edge.label &
      (if durStr.len > 0: " (" & durStr & ")" else: "") &
      (if edge.slaBadge.len > 0: " · " & edge.slaBadge else: "") &
      (if edge.detail.len > 0: " — " & edge.detail else: ""))
    r.addEventListener(pill, "click", makeSpanStartJumpHandler(vm, edge.index))

    let topicSpan = r.createElement("span")
    r.setAttribute(topicSpan, "class", "ct-seq-label-topic")
    r.appendChild(topicSpan, r.createTextNode(edge.topic))
    r.appendChild(pill, topicSpan)

    let textSpan = r.createElement("span")
    r.setAttribute(textSpan, "class", "ct-seq-label-text")
    r.appendChild(textSpan, r.createTextNode(edge.label))
    r.appendChild(pill, textSpan)

    if durStr.len > 0:
      let durEl = r.createElement("span")
      r.setAttribute(durEl, "class", "ct-seq-label-latency")
      r.appendChild(durEl, r.createTextNode(durStr))
      r.appendChild(pill, durEl)
    elif edge.deliveryState == sdsPending:
      let pendEl = r.createElement("span")
      r.setAttribute(pendEl, "class", "ct-seq-state-pill ct-seq-state-pill-pending")
      r.appendChild(pendEl, r.createTextNode("active"))
      r.appendChild(pill, pendEl)

    if edge.slaBadge.len > 0:
      let slaEl = r.createElement("span")
      r.setAttribute(slaEl, "class", "ct-seq-sla-badge " & slaMod)
      r.appendChild(slaEl, r.createTextNode(edge.slaBadge))
      r.appendChild(pill, slaEl)

    r.appendChild(row, pill)
    return row

  if edge.kind == sekNote:
    # Compact inline point annotation pinned to one participant lifeline
    r.appendChild(row, buildLifelinesOnlySvg[R, N](r, pCount, viewportWidthPx))
    let noteX = columnCenterXFit(edge.fromParticipant, pCount, viewportWidthPx)
    let noteBtn = r.createElement("button")
    r.setAttribute(noteBtn, "type", "button")
    r.setAttribute(noteBtn, "class", "ct-seq-note-pill")
    r.setAttribute(noteBtn, "data-role", "note-jump")
    r.setAttribute(noteBtn, "data-edge-index", $edge.index)
    r.setAttribute(noteBtn, "style", "left:" & $noteX & "px;")
    r.setAttribute(noteBtn, "title",
      edge.topic & ": " & edge.label &
      (if edge.detail.len > 0: " — " & edge.detail else: "") &
      " (@ tick " & $edge.sourceJump.tick & ")")
    r.addEventListener(noteBtn, "click", makeSenderJumpHandler(vm, edge.index))

    let noteText = r.createElement("span")
    r.setAttribute(noteText, "class", "ct-seq-note-label")
    r.appendChild(noteText, r.createTextNode(edge.label))
    r.appendChild(noteBtn, noteText)

    r.appendChild(row, noteBtn)
    return row

  # 1) SVG lifelines + arrow geometry
  r.appendChild(row, buildRowSvg[R, N](r, edge, pCount, viewportWidthPx))

  # 2) Floating message label pill centered across the full arrow / 1:N fan-out span
  let fromX = columnCenterXFit(edge.fromParticipant, pCount, viewportWidthPx)
  var labelCenterX = fromX + 36
  if edge.toParticipants.len > 0:
    var spanMinX = fromX
    var spanMaxX = fromX
    for toP in edge.toParticipants:
      let tx = columnCenterXFit(toP, pCount, viewportWidthPx)
      if tx < spanMinX: spanMinX = tx
      if tx > spanMaxX: spanMaxX = tx
    if spanMaxX > spanMinX:
      labelCenterX = (spanMinX + spanMaxX) div 2
  if width >= 360:
    labelCenterX = max(168, min(width - 168, labelCenterX))
  elif width >= 220:
    labelCenterX = max(96, min(width - 96, labelCenterX))
  let latStr = formatLatencyUs(edge.latencyUs)
  let labelBtn = r.createElement("button")
  r.setAttribute(labelBtn, "type", "button")
  var labelPillClass = "ct-seq-label-pill"
  if slaMod.len > 0:
    labelPillClass.add(" " & slaMod)
  if edge.deliveryState == sdsUndelivered:
    labelPillClass.add(" is-undelivered")
  r.setAttribute(labelBtn, "class", labelPillClass)
  r.setAttribute(labelBtn, "style", "left:" & $labelCenterX & "px;")
  r.setAttribute(labelBtn, "title",
    edge.topic & " · " & edge.label &
    (if edge.detail.len > 0: " — " & edge.detail else: ""))
  r.addEventListener(labelBtn, "click", makeSenderJumpHandler(vm, edge.index))

  let topicSpan = r.createElement("span")
  r.setAttribute(topicSpan, "class", "ct-seq-label-topic")
  r.appendChild(topicSpan, r.createTextNode(edge.topic))
  r.appendChild(labelBtn, topicSpan)

  let textSpan = r.createElement("span")
  r.setAttribute(textSpan, "class", "ct-seq-label-text")
  r.appendChild(textSpan, r.createTextNode(edge.label))
  r.appendChild(labelBtn, textSpan)

  if edge.kind == sekMulticast and edge.toParticipants.len > 1:
    let fanout = r.createElement("span")
    r.setAttribute(fanout, "class", "ct-seq-fanout-badge")
    r.appendChild(fanout, r.createTextNode("1:" & $edge.toParticipants.len))
    r.appendChild(labelBtn, fanout)

  if latStr.len > 0:
    let latSpan = r.createElement("span")
    r.setAttribute(latSpan, "class", "ct-seq-label-latency")
    r.appendChild(latSpan, r.createTextNode(latStr))
    r.appendChild(labelBtn, latSpan)

  if edge.deliveryState in {sdsPending, sdsUndelivered, sdsInFlightAtTraceEnd}:
    let stSpan = r.createElement("span")
    r.setAttribute(stSpan, "class", "ct-seq-state-pill ct-seq-state-pill-" &
      edgeDeliveryBadge(edge.deliveryState))
    r.appendChild(stSpan, r.createTextNode(edgeDeliveryWords(edge.deliveryState)))
    r.appendChild(labelBtn, stSpan)

  if edge.slaBadge.len > 0:
    let slaSpan = r.createElement("span")
    r.setAttribute(slaSpan, "class", "ct-seq-sla-badge " & slaMod)
    r.appendChild(slaSpan, r.createTextNode(edge.slaBadge))
    r.appendChild(labelBtn, slaSpan)

  r.appendChild(row, labelBtn)

  # 3) Clickable sender tail hotspot
  let senderLabel =
    if edge.fromParticipant >= 0 and edge.fromParticipant < participants.len:
      participants[edge.fromParticipant].label
    else:
      edge.sourceJump.processId
  let senderHit = r.createElement("button")
  r.setAttribute(senderHit, "type", "button")
  r.setAttribute(senderHit, "class", "ct-seq-hit ct-seq-hit-sender")
  r.setAttribute(senderHit, "data-role", "sender-jump")
  r.setAttribute(senderHit, "data-edge-index", $edge.index)
  r.setAttribute(senderHit, "style", "left:" & $fromX & "px;")
  r.setAttribute(senderHit, "title",
    "Jump to sender " & senderLabel & " @ tick " & $edge.sourceJump.tick)
  r.setAttribute(senderHit, "aria-label",
    "Jump to sender " & senderLabel & " for " & edge.label)
  r.addEventListener(senderHit, "click", makeSenderJumpHandler(vm, edge.index))
  r.appendChild(row, senderHit)

  # 4) Clickable receiver arrowhead hotspots (one per receiver lifeline!)
  for recvPos, toP in edge.toParticipants:
    let rx = columnCenterXFit(toP, pCount, viewportWidthPx)
    let recvLabel =
      if toP >= 0 and toP < participants.len:
        participants[toP].label
      elif recvPos < edge.targetJumps.len:
        edge.targetJumps[recvPos].processId
      else:
        "receiver"
    let recvTick =
      if recvPos < edge.targetJumps.len: edge.targetJumps[recvPos].tick
      else: 0'i64
    let recvHit = r.createElement("button")
    r.setAttribute(recvHit, "type", "button")
    r.setAttribute(recvHit, "class", "ct-seq-hit ct-seq-hit-receiver")
    r.setAttribute(recvHit, "data-role", "receiver-jump")
    r.setAttribute(recvHit, "data-edge-index", $edge.index)
    r.setAttribute(recvHit, "data-receiver-pos", $recvPos)
    r.setAttribute(recvHit, "style", "left:" & $rx & "px;")
    r.setAttribute(recvHit, "title",
      "Jump to receiver " & recvLabel & " @ tick " & $recvTick)
    r.setAttribute(recvHit, "aria-label",
      "Jump to receiver " & recvLabel & " for " & edge.label)
    r.addEventListener(recvHit, "click", makeReceiverJumpHandler(vm, edge.index, recvPos))
    r.appendChild(row, recvHit)

  row

# ---------------------------------------------------------------------------
# Main Panel Component
# ---------------------------------------------------------------------------

proc renderSequenceDiagramPanel*[R, N](r: R; vm: SequenceDiagramVM): N =
  mixin createElement, createTextNode, setAttribute, appendChild, addEventListener, clearChildren
  ## Render the strictly virtualized multi-process Sequence Diagram pane.
  let copiedState = createSignal(false)
  var copyClicks = 0

  let root = r.createElement("div")
  r.setAttribute(root, "class", SequenceDiagramContainerClass)
  r.setAttribute(root, "role", "region")
  r.setAttribute(root, "aria-label", "Multi-Process Sequence Diagram")

  # -- 1. Toolbar: Config Preset + Search + Follow Playhead + Sync + Mermaid + Live
  let toolbar = r.createElement("div")
  r.setAttribute(toolbar, "class", "ct-seq-toolbar")

  # Config preset dropdown (visible when `.codetracer/sequence-diagrams/*.toml`
  # exist): the design system's Dropdown (`agent_harbor_dropdown_view`), not a
  # native <select>, whose open list the OS draws in its own style (D-61, D-63).
  let configHost = r.createElement("span")
  r.setAttribute(configHost, "class", "ct-seq-config")
  r.setAttribute(configHost, "aria-label", "Sequence diagram configuration preset")
  # The tooltip (the preset's description) is the host's, kept apart: it
  # arrives after a pick, and a redraw would take the focus off the trigger.
  createEffect proc() =
    let desc = vm.activeConfigDescription.val
    r.setAttribute(configHost, "title",
      if desc.len > 0: desc else: "Select sequence diagram SLA & layout config")
  # Redrawn only when what it shows changes: every reload sets the configs
  # again, and a redraw replaces the trigger the keyboard just returned to.
  var drawnConfig: tuple[configs: seq[string]; active: string]
  var drawnOnce = false
  createEffect proc() =
    let configs = vm.availableConfigs.val
    let activeCfg = vm.activeConfig.val
    if drawnOnce and drawnConfig == (configs, activeCfg):
      return
    drawnOnce = true
    drawnConfig = (configs, activeCfg)
    r.setAttribute(configHost, "style", if configs.len > 0: "" else: "display:none;")
    r.clearChildren(configHost)
    if configs.len == 0:
      return
    var choices = @[DropdownChoice(id: "", label: "Default")]
    for cfgName in configs:
      choices.add DropdownChoice(id: cfgName, label: cfgName)
    let shown = if activeCfg.len > 0: activeCfg else: "Default"
    let pick = proc(id: string) = vm.selectConfig(id)
    r.appendChild(configHost, renderAgentHarborDropdown[R, N](
      r, shown, choices, activeCfg, pick, cls = "ct-seq-config-select"))
  r.appendChild(toolbar, configHost)

  let searchInput = r.createElement("input")
  r.setAttribute(searchInput, "type", "search")
  r.setAttribute(searchInput, "class", "ct-input ct-input-search-image ct-seq-search")
  r.setAttribute(searchInput, "placeholder", "Query (status:late, duration>500ms, kind:span)...")
  r.setAttribute(searchInput, "aria-label", "Filter or query sequence diagram")
  when N is MockNode:
    let captureSearch = searchInput
    r.addEventListener(searchInput, "input", proc() =
      vm.setSearchQuery(captureSearch.attributes.getOrDefault("value", "")))
    createEffect proc() =
      r.setAttribute(captureSearch, "value", vm.searchQuery.val)
  when defined(js):
    when N is isonim_dom.Element:
      let searchNode = isonim_dom.Node(searchInput)
      isonim_dom.addEventListener(searchNode, cstring"input", proc(ev: isonim_dom.Event) =
        vm.setSearchQuery($searchNode.seqInputValue()))
      createEffect proc() =
        setSeqInputValue(searchNode, cstring(vm.searchQuery.val))
  r.appendChild(toolbar, searchInput)

  let controls = r.createElement("div")
  r.setAttribute(controls, "class", "ct-seq-toolbar-controls")

  # D-127: Follow Playhead and Sync Scroll each turn one setting on and off,
  # so each is the shared switch with its words (`.ct-switch-button`,
  # toggle.styl), not a button that turned brand-tinted when on. The words
  # and the switch are built once; an effect sets only the state.
  proc seqSwitchParts(btn: N; words: string): N =
    r.setAttribute(btn, "type", "button")
    r.setAttribute(btn, "role", "switch")
    let label = r.createElement("span")
    r.setAttribute(label, "class", "ct-switch-button-label")
    r.appendChild(label, r.createTextNode(words))
    r.appendChild(btn, label)
    let track = r.createElement("span")
    r.setAttribute(track, "class", "ct-toggle")
    r.setAttribute(track, "data-size", "sm")
    r.setAttribute(track, "aria-hidden", "true")
    let thumb = r.createElement("span")
    r.setAttribute(thumb, "class", "ct-toggle-thumb")
    r.appendChild(track, thumb)
    r.appendChild(btn, track)
    track

  let followBtn = r.createElement("button")
  r.setAttribute(followBtn, "class", "ct-switch-button ct-seq-follow-btn")
  let followTrack = seqSwitchParts(followBtn, "Follow Playhead")
  r.addEventListener(followBtn, "click", proc() = vm.setFollowPlayhead(not vm.followPlayhead.val))
  createEffect proc() =
    let on = vm.followPlayhead.val
    r.setAttribute(followBtn, "aria-checked", if on: "true" else: "false")
    r.setAttribute(followBtn, "data-active", if on: "true" else: "false")
    r.setAttribute(followTrack, "data-checked", if on: "true" else: "false")
  r.appendChild(controls, followBtn)

  let syncScrollBtn = r.createElement("button")
  r.setAttribute(syncScrollBtn, "class", "ct-switch-button ct-seq-sync-scroll-btn")
  r.setAttribute(syncScrollBtn, "title",
    "Synchronize timeline scrolling between Sequence Diagram and Event Log")
  let syncTrack = seqSwitchParts(syncScrollBtn, "Sync Scroll")
  r.addEventListener(syncScrollBtn, "click", proc() = vm.toggleSyncScroll())
  createEffect proc() =
    let avail = vm.syncScrollAvailable.isNil or vm.syncScrollAvailable.val
    let on = not vm.syncScrollEnabled.isNil and vm.syncScrollEnabled.val
    r.setAttribute(syncScrollBtn, "style", if avail: "" else: "display:none;")
    r.setAttribute(syncScrollBtn, "aria-checked", if on: "true" else: "false")
    r.setAttribute(syncScrollBtn, "data-active", if on: "true" else: "false")
    r.setAttribute(syncTrack, "data-checked", if on: "true" else: "false")
  r.appendChild(controls, syncScrollBtn)

  let mermaidBtn = r.createElement("button")
  r.setAttribute(mermaidBtn, "type", "button")
  r.setAttribute(mermaidBtn, "class", "ct-seq-btn ct-seq-mermaid-btn")
  r.setAttribute(mermaidBtn, "title", "Copy the currently visible window as Mermaid sequenceDiagram")
  r.addEventListener(mermaidBtn, "click", proc() =
    let txt = vm.copyVisibleWindowAsMermaid()
    when defined(js):
      when R is WebRenderer:
        if txt.len > 0:
          copyTextToClipboard(cstring(txt))
    copiedState.val = true
    # "Copied" (the words, or the tick in the icon face) for 2s, like the
    # Agent Activity copy button, then back to "Copy"; a second click starts
    # the 2s again.  It used to stay "Copied Mermaid" for good (part100).
    inc copyClicks
    let thisClick = copyClicks
    when defined(js):
      when R is WebRenderer:
        seqSetTimeout(proc() =
          if thisClick == copyClicks:
            copiedState.val = false, 2000))
  # Two faces, like the Event Log's Filter button: the words, and the
  # design-system copy icon (`icons-lg=copy`) that replaces them when the
  # toolbar is too narrow for the words to stay on the switches' line
  # (sequence_diagram.styl, part100).  The words stay the button's name
  # (`aria-label`) when they are hidden; the tooltip is unchanged.
  let mermaidIcon = r.createElement("span")
  r.setAttribute(mermaidIcon, "class", "ct-seq-mermaid-icon")
  r.setAttribute(mermaidIcon, "aria-hidden", "true")
  r.appendChild(mermaidBtn, mermaidIcon)
  let mermaidLabel = r.createElement("span")
  r.setAttribute(mermaidLabel, "class", "ct-seq-mermaid-label")
  r.appendChild(mermaidBtn, mermaidLabel)
  createEffect proc() =
    let copied = copiedState.val
    let words = if copied: "Copied Mermaid" else: "Copy Mermaid"
    r.clearChildren(mermaidLabel)
    r.appendChild(mermaidLabel, r.createTextNode(words))
    r.setAttribute(mermaidBtn, "aria-label", words)
    r.setAttribute(mermaidBtn, "data-copied", if copied: "true" else: "false")
  r.appendChild(controls, mermaidBtn)

  let liveBadge = r.createElement("span")
  r.setAttribute(liveBadge, "class", "ct-seq-live-badge")
  createEffect proc() =
    let live = vm.isLive.val
    r.setAttribute(liveBadge, "data-live", if live: "true" else: "false")
    r.clearChildren(liveBadge)
    if live:
      r.appendChild(liveBadge, r.createTextNode("Live"))
  r.appendChild(controls, liveBadge)

  r.appendChild(toolbar, controls)
  r.appendChild(root, toolbar)

  # -- 1b. Header Quick-Jump Anomaly Counter Chips (`Undelivered 2 ‹ ›`, ...)
  let counterBar = r.createElement("div")
  r.setAttribute(counterBar, "class", "ct-seq-counters")
  r.setAttribute(counterBar, "role", "toolbar")
  r.setAttribute(counterBar, "aria-label", "Anomaly quick-jump counters")
  createEffect proc() =
    let counters = vm.headerCounters.val
    let activeCid = vm.activeCounterId.val
    r.clearChildren(counterBar)
    for c in counters:
      let sevClass =
        case c.severity.toLowerAscii()
        of "error": "is-error"
        of "warn", "warning": "is-warn"
        else: "is-info"
      var chipClass = "ct-seq-counter-chip " & sevClass
      if c.count == 0:
        chipClass.add(" is-zero")
      if activeCid == c.id:
        chipClass.add(" is-active")

      let chip = r.createElement("div")
      r.setAttribute(chip, "class", chipClass)
      r.setAttribute(chip, "data-counter-id", c.id)

      let labelBtn = r.createElement("button")
      r.setAttribute(labelBtn, "type", "button")
      r.setAttribute(labelBtn, "class", "ct-seq-counter-label-btn")
      r.setAttribute(labelBtn, "data-role", "counter-filter")
      r.setAttribute(labelBtn, "data-counter-id", c.id)
      r.setAttribute(labelBtn, "title",
        c.label & " (" & c.query & ") — click to filter")
      r.addEventListener(labelBtn, "click", makeCounterFilterHandler(vm, c.id))

      let dotSpan = r.createElement("span")
      r.setAttribute(dotSpan, "class", "ct-seq-counter-dot")
      r.setAttribute(dotSpan, "aria-hidden", "true")
      r.appendChild(labelBtn, dotSpan)

      let nameSpan = r.createElement("span")
      r.setAttribute(nameSpan, "class", "ct-seq-counter-name")
      r.appendChild(nameSpan, r.createTextNode(c.label))
      r.appendChild(labelBtn, nameSpan)

      let cntSpan = r.createElement("span")
      r.setAttribute(cntSpan, "class", "ct-seq-counter-count")
      let cntText =
        if c.currentMatchPos.isSome and c.count > 0:
          $(c.currentMatchPos.get + 1) & "/" & $c.count
        else:
          $c.count
      r.appendChild(cntSpan, r.createTextNode(cntText))
      r.appendChild(labelBtn, cntSpan)
      r.appendChild(chip, labelBtn)

      if c.showStepper and c.count > 0:
        let prevBtn = r.createElement("button")
        r.setAttribute(prevBtn, "type", "button")
        r.setAttribute(prevBtn, "class", "ct-seq-counter-step-btn")
        r.setAttribute(prevBtn, "data-role", "counter-prev")
        r.setAttribute(prevBtn, "data-counter-id", c.id)
        r.setAttribute(prevBtn, "title", "Jump to previous " & c.label)
        r.setAttribute(prevBtn, "aria-label", "Previous " & c.label)
        r.addEventListener(prevBtn, "click", makeCounterStepHandler(vm, c.id, false))
        # No text: the Design System chevron is drawn by the stylesheet
        # (part 48, D-57); `aria-label` names it.
        r.appendChild(chip, prevBtn)

        let nextBtn = r.createElement("button")
        r.setAttribute(nextBtn, "type", "button")
        r.setAttribute(nextBtn, "class", "ct-seq-counter-step-btn")
        r.setAttribute(nextBtn, "data-role", "counter-next")
        r.setAttribute(nextBtn, "data-counter-id", c.id)
        r.setAttribute(nextBtn, "title", "Jump to next " & c.label)
        r.setAttribute(nextBtn, "aria-label", "Next " & c.label)
        r.addEventListener(nextBtn, "click", makeCounterStepHandler(vm, c.id, true))
        r.appendChild(chip, nextBtn)

      r.appendChild(counterBar, chip)
  r.appendChild(root, counterBar)

  # -- 2. Topic filter chips strip -----------------------------------------
  let chipBar = r.createElement("div")
  r.setAttribute(chipBar, "class", "ct-seq-chips")
  r.setAttribute(chipBar, "role", "toolbar")
  r.setAttribute(chipBar, "aria-label", "Protocol and topic filters")
  createEffect proc() =
    let topics = vm.topics.val
    let active = vm.activeTopics.val
    r.clearChildren(chipBar)
    if active.len > 0 or vm.activeParticipants.val.len > 0 or vm.searchQuery.val.len > 0:
      let clearBtn = r.createElement("button")
      r.setAttribute(clearBtn, "type", "button")
      r.setAttribute(clearBtn, "class", "ct-seq-chip ct-seq-chip-clear")
      r.addEventListener(clearBtn, "click", proc() = vm.clearFilters())
      r.appendChild(clearBtn, r.createTextNode("All"))
      r.appendChild(chipBar, clearBtn)
    for t in topics:
      let isOn = t.topic in active
      let chip = r.createElement("button")
      r.setAttribute(chip, "type", "button")
      r.setAttribute(chip, "class",
        if isOn: "ct-seq-chip is-active" else: "ct-seq-chip")
      r.setAttribute(chip, "aria-pressed", if isOn: "true" else: "false")
      r.setAttribute(chip, "data-topic", t.topic)
      r.addEventListener(chip, "click", makeTopicClickHandler(vm, t.topic))

      let nameEl = r.createElement("span")
      r.setAttribute(nameEl, "class", "ct-seq-chip-name")
      r.appendChild(nameEl, r.createTextNode(t.topic))
      r.appendChild(chip, nameEl)

      let cntEl = r.createElement("span")
      r.setAttribute(cntEl, "class", "ct-seq-chip-count")
      r.appendChild(cntEl, r.createTextNode($t.count))
      r.appendChild(chip, cntEl)

      r.appendChild(chipBar, chip)
  r.appendChild(root, chipBar)

  # -- 3. Virtual scroll viewport (sticky participant header + virtual canvas)
  let viewport = r.createElement("div")
  r.setAttribute(viewport, "class", "ct-seq-viewport")
  r.setAttribute(viewport, "role", "grid")
  r.setAttribute(viewport, "aria-label", "Sequence diagram timeline")
  let viewportWidthSig = createSignal(0)

  when defined(js):
    when R is WebRenderer:
      let vpEl = viewport
      var programmaticScroll = false
      var lastSyncSerial = 0
      observeElementWidth(vpEl, proc(w: int) =
        if w > 0 and w != viewportWidthSig.val:
          viewportWidthSig.val = w)
      createEffect proc() =
        if vm.syncScrollRequest.isNil:
          return
        let req = vm.syncScrollRequest.val
        if req.serial == 0 or req.serial == lastSyncSerial:
          return
        lastSyncSerial = req.serial
        programmaticScroll = true
        setDomScrollTop(vpEl, req.scrollTopPx)
        programmaticScroll = false
      attachScrollListener(vpEl, proc() =
        if programmaticScroll:
          return
        vm.onViewportScroll(domScrollTop(vpEl), domClientHeight(vpEl)))

  # Sticky top header with participant columns
  let header = r.createElement("div")
  r.setAttribute(header, "class", "ct-seq-header")
  r.setAttribute(header, "role", "row")
  createEffect proc() =
    let parts = vm.participants.val
    let activeParts = vm.activeParticipants.val
    let vpW = viewportWidthSig.val
    let width = totalCanvasWidth(parts.len, SequenceColWidthPx, vpW)
    r.setAttribute(header, "style", "width:" & $width & "px;")
    r.clearChildren(header)
    for pIdx, p in parts:
      let isFiltered = p.processId in activeParts or p.role in activeParts
      let colW = columnWidthAt(pIdx, parts.len, vpW)
      let col = r.createElement("button")
      r.setAttribute(col, "type", "button")
      r.setAttribute(col, "role", "columnheader")
      r.setAttribute(col, "class",
        if isFiltered: "ct-seq-participant is-active" else: "ct-seq-participant")
      r.setAttribute(col, "style", "width:" & $colW & "px;")
      r.setAttribute(col, "data-process-id", p.processId)
      r.setAttribute(col, "title",
        p.label & " (" & p.role & " · " & p.language & ") — click to filter")
      r.addEventListener(col, "click", makeParticipantClickHandler(vm, p.processId))

      let topRow = r.createElement("div")
      r.setAttribute(topRow, "class", "ct-seq-participant-top")
      let titleEl = r.createElement("span")
      r.setAttribute(titleEl, "class", "ct-seq-participant-label")
      r.appendChild(titleEl, r.createTextNode(p.label))
      r.appendChild(topRow, titleEl)
      r.appendChild(col, topRow)

      let metaRow = r.createElement("div")
      r.setAttribute(metaRow, "class", "ct-seq-participant-meta")
      let langPill = r.createElement("span")
      r.setAttribute(langPill, "class", "ct-seq-lang-pill " & languageToneClass(p.language))
      r.appendChild(langPill, r.createTextNode(p.language))
      r.appendChild(metaRow, langPill)

      let edgeCnt = r.createElement("span")
      r.setAttribute(edgeCnt, "class", "ct-seq-participant-count")
      r.appendChild(edgeCnt, r.createTextNode($p.edgeCount))
      r.appendChild(metaRow, edgeCnt)

      r.appendChild(col, metaRow)
      r.appendChild(header, col)
  r.appendChild(viewport, header)

  # Virtual scroll spacer (`height = totalCount * SequenceRowHeightPx`)
  let spacer = r.createElement("div")
  r.setAttribute(spacer, "class", "ct-seq-spacer")

  # Translated active window (`transform: translateY(windowStart * ROW_HEIGHT)`)
  let windowEl = r.createElement("div")
  r.setAttribute(windowEl, "class", "ct-seq-window")

  createEffect proc() =
    let total = vm.totalCount.val
    let startIdx = vm.windowStart.val
    let edges = vm.windowEdges.val
    let parts = vm.participants.val
    let playhead = vm.playheadIndex.val
    let selected = vm.selectedEdgeIndex.val
    let vpW = viewportWidthSig.val
    let width = totalCanvasWidth(parts.len, SequenceColWidthPx, vpW)
    let totalHeight = max(SequenceRowHeightPx, total * SequenceRowHeightPx)
    let offsetY = startIdx * SequenceRowHeightPx

    r.setAttribute(spacer, "style",
      "height:" & $totalHeight & "px;width:" & $width & "px;")
    r.setAttribute(windowEl, "style",
      "transform:translateY(" & $offsetY & "px);width:" & $width & "px;")
    r.setAttribute(windowEl, "data-window-start", $startIdx)
    r.setAttribute(windowEl, "data-window-count", $edges.len)
    r.clearChildren(windowEl)

    if total == 0:
      let emptyEl = r.createElement("div")
      r.setAttribute(emptyEl, "class", "ct-seq-empty")
      let msg =
        if vm.loading.val: "Loading sequence diagram window..."
        elif vm.errorMessage.val.len > 0: vm.errorMessage.val
        else: "No cross-process messages match the current filters."
      r.appendChild(emptyEl, r.createTextNode(msg))
      r.appendChild(windowEl, emptyEl)
      return

    # Live indigo horizontal playhead bar when playhead lies inside window
    if playhead.isSome:
      let pIdx = playhead.get
      if pIdx >= startIdx and pIdx < startIdx + edges.len:
        let bar = r.createElement("div")
        let barTop = (pIdx - startIdx) * SequenceRowHeightPx + SequenceRowHeightPx - 2
        r.setAttribute(bar, "class", "ct-seq-playhead-bar")
        r.setAttribute(bar, "style",
          "top:" & $barTop & "px;width:" & $width & "px;")
        r.setAttribute(bar, "aria-hidden", "true")
        r.appendChild(windowEl, bar)

    for edge in edges:
      r.appendChild(windowEl,
        buildEdgeRow[R, N](r, vm, edge, parts, playhead, selected, vpW))

  r.appendChild(spacer, windowEl)
  r.appendChild(viewport, spacer)
  r.appendChild(root, viewport)

  # -- 4. Compact status footer --------------------------------------------
  let footer = r.createElement("div")
  r.setAttribute(footer, "class", "ct-seq-footer")
  createEffect proc() =
    let total = vm.totalCount.val
    let startIdx = vm.windowStart.val
    let shown = vm.windowEdges.val.len
    let pCount = vm.participants.val.len
    r.clearChildren(footer)

    let summary = r.createElement("span")
    r.setAttribute(summary, "class", "ct-seq-footer-summary")
    # Plain words (part 48): "3 processes · 13 messages", and only when the
    # panel holds part of the list, which part ("messages 1–60 of 240").
    let processes = $pCount & (if pCount == 1: " process" else: " processes")
    let text =
      if total == 0:
        processes & " · no messages"
      elif shown >= total:
        processes & " · " & $total & (if total == 1: " message" else: " messages")
      else:
        processes & " · messages " & $(startIdx + 1) & "–" &
        $(startIdx + shown) & " of " & $total
    r.appendChild(summary, r.createTextNode(text))
    r.appendChild(footer, summary)

    let legend = r.createElement("span")
    r.setAttribute(legend, "class", "ct-seq-footer-legend")
    const LegendItems = [
      ("ct-seq-swatch-matched", "Message"),
      ("ct-seq-swatch-multicast", "To several"),
      ("ct-seq-swatch-span", "Span"),
      ("ct-seq-swatch-milestone", "Milestone"),
      ("ct-seq-swatch-slow", "Slow"),
      ("ct-seq-swatch-late", "Late or lost"),
    ]
    for (cls, label) in LegendItems:
      let item = r.createElement("span")
      r.setAttribute(item, "class", "ct-seq-legend-item")
      let sw = r.createElement("span")
      r.setAttribute(sw, "class", "ct-seq-legend-swatch " & cls)
      r.setAttribute(sw, "aria-hidden", "true")
      r.appendChild(item, sw)
      r.appendChild(item, r.createTextNode(label))
      r.appendChild(legend, item)
    r.appendChild(footer, legend)
  r.appendChild(root, footer)

  root
