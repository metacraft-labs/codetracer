## tui/sequence_diagram_view.nim — Thin Unicode box-drawing TUI view over the
## shared headless `SequenceDiagramVM` (`codetracer_embed`).
##
## Architectural invariant:
##   Zero backend state, zero window/filter duplication. Every participant
##   column, anomaly counter pill (`◀ ▶`), lifeline (`│`), 1:1 arrow (`───▶`),
##   1:N fan-out, horizontal milestone divider (`═══ Slot N ═══`), activation
##   span bar (`█` with `LATE`/`SLOW`/`MISSED` badges), inline note pill,
##   and keyboard command (`j`/`k`/`Enter`/`n`/`p`/`f`/`s`/`c`) reads from
##   and dispatches directly onto `SequenceDiagramVM`.

import std/[options, strutils, unicode]

import codetracer_embed

type
  TuiSequenceViewState* = object
    ## Local terminal viewport state: top visible row index in `[0 .. totalCount)`.
    scrollTop*: int
    viewportRows*: int

  TuiSequenceFrame* = object
    ## Rendered Unicode box-drawing frame ready for terminal emission or unit testing.
    width*: int
    height*: int
    counterStrip*: string
    headerLines*: seq[string]
    bodyLines*: seq[string]
    footerLine*: string
    lines*: seq[string]
    selectedEdgeIndex*: Option[int]
    visibleStart*: int
    visibleEnd*: int

proc initTuiSequenceViewState*(viewportRows: int = 16): TuiSequenceViewState =
  TuiSequenceViewState(scrollTop: 0, viewportRows: max(1, viewportRows))

proc runeLenStr(s: string): int =
  s.runeLen

proc padCenter(s: string; width: int): string =
  if width <= 0:
    return ""
  let rs = toRunes(s)
  if rs.len >= width:
    if width == 1:
      return "…"
    var cut = newSeq[Rune](width - 1)
    for i in 0 ..< width - 1:
      cut[i] = rs[i]
    return $cut & "…"
  let padTotal = width - rs.len
  let leftPad = padTotal div 2
  let rightPad = padTotal - leftPad
  repeat(" ", leftPad) & s & repeat(" ", rightPad)

proc fitWidth(s: string; width: int): string =
  if width <= 0:
    return ""
  let rs = toRunes(s)
  if rs.len == width:
    return s
  if rs.len < width:
    return s & repeat(" ", width - rs.len)
  if width == 1:
    return "…"
  var cut = newSeq[Rune](width - 1)
  for i in 0 ..< width - 1:
    cut[i] = rs[i]
  $cut & "…"

proc setRuneAt(buf: var seq[Rune]; pos: int; r: Rune) =
  if pos >= 0 and pos < buf.len:
    buf[pos] = r

proc writeRunesAt(buf: var seq[Rune]; startPos: int; text: string) =
  var p = startPos
  for r in text.runes:
    if p >= 0 and p < buf.len:
      buf[p] = r
    inc p

proc columnCenters(partCount, colWidth: int): seq[int] =
  result = newSeq[int](partCount)
  for i in 0 ..< partCount:
    # Account for 1-char border between columns: left border at 0, col i starts at 1 + i*(colWidth+1)
    result[i] = 1 + i * (colWidth + 1) + (colWidth div 2)

proc makeLifelineCanvas(totalWidth: int; centers: openArray[int]): seq[Rune] =
  result = newSeq[Rune](totalWidth)
  for i in 0 ..< totalWidth:
    result[i] = Rune(' ')
  for c in centers:
    setRuneAt(result, c, "│".runeAt(0))

proc formatCounterStrip*(vm: SequenceDiagramVM; width: int): string =
  ## Render the anomaly counter navigation bar (`[Undelivered: 2 ◀ ▶] ...`).
  if vm.isNil:
    return fitWidth("", width)
  var parts = newSeq[string]()
  let cfg = if vm.activeConfig.val.len > 0: vm.activeConfig.val else: "default"
  parts.add("[" & cfg & "]")
  for c in vm.headerCounters.val:
    var tag = c.label & ": " & $c.count
    if c.currentMatchPos.isSome and c.count > 0:
      tag &= " " & $(c.currentMatchPos.get + 1) & "/" & $c.count
    let marker = if vm.activeCounterId.val == c.id: "*" else: ""
    if c.showStepper:
      parts.add("[" & marker & tag & " ◀ ▶]")
    else:
      parts.add("[" & marker & tag & "]")
  let syncTag = if vm.syncScrollEnabled.val: "[⇄ Sync]" else: "[Sync off]"
  let followTag = if vm.followPlayhead.val: "[Follow]" else: "[Free]"
  parts.add(syncTag)
  parts.add(followTag)
  fitWidth(parts.join(" "), width)

proc renderStickyHeader(participants: openArray[SequenceParticipantItem];
                        colWidth: int): seq[string] =
  if participants.len == 0:
    return @["┌───────────────────────────┐",
             "│ (no sequence participants) │",
             "└───────────────────────────┘"]
  var topBorder = "┌"
  var labelRow = "│"
  var metaRow = "│"
  var botBorder = "├"
  for i, p in participants:
    let sepTop = if i == participants.high: "┐" else: "┬"
    let sepBot = if i == participants.high: "┤" else: "┼"
    topBorder &= repeat("─", colWidth) & sepTop
    botBorder &= repeat("─", colWidth) & sepBot
    let name = if p.label.len > 0: p.label else: p.role
    labelRow &= padCenter(name, colWidth) & "│"
    let meta =
      (if p.language.len > 0: "[" & p.language & "] " else: "") &
      $p.edgeCount
    metaRow &= padCenter(meta, colWidth) & "│"
  @[topBorder, labelRow, metaRow, botBorder]

proc findParticipantPos(participants: openArray[SequenceParticipantItem];
                        participantIndex: int): int =
  for i, p in participants:
    if p.index == participantIndex:
      return i
  if participantIndex >= 0 and participantIndex < participants.len:
    return participantIndex
  0

proc renderMilestoneRow(edge: SequenceEdgeItem; totalWidth: int;
                        isSelected, isPlayhead: bool): string =
  let prefix =
    if isSelected: "▸"
    elif isPlayhead: "▶"
    else: " "
  let innerW = max(4, totalWidth - 1)
  let core = " " & edge.label & " "
  let coreLen = runeLenStr(core)
  if coreLen >= innerW:
    return prefix & fitWidth(core, innerW)
  let sideTotal = innerW - coreLen
  let leftBar = sideTotal div 2
  let rightBar = sideTotal - leftBar
  prefix & repeat("═", leftBar) & core & repeat("═", rightBar)

proc slaBadgeTag(edge: SequenceEdgeItem): string =
  if edge.slaBadge.len > 0:
    let baseTag =
      case edge.slaStatus
      of slaLateStart: "LATE "
      of slaSlow: "SLOW "
      of slaMissedDeadline: "MISSED "
      of slaOk: ""
    return "[" & baseTag & edge.slaBadge & "]"
  case edge.slaStatus
  of slaLateStart: "[LATE]"
  of slaSlow: "[SLOW]"
  of slaMissedDeadline: "[MISSED]"
  of slaOk: ""

proc renderSpanRow(edge: SequenceEdgeItem;
                   participants: openArray[SequenceParticipantItem];
                   centers: openArray[int]; totalWidth: int;
                   isSelected, isPlayhead: bool): string =
  var buf = makeLifelineCanvas(totalWidth, centers)
  let pos = findParticipantPos(participants, edge.fromParticipant)
  let center = if pos < centers.len: centers[pos] else: 1
  let offset = min(3, max(0, edge.depth))
  let barPos = min(totalWidth - 2, center + offset)
  setRuneAt(buf, barPos, "█".runeAt(0))
  if offset > 0:
    setRuneAt(buf, center, "│".runeAt(0))

  let dur = formatLatencyUs(edge.durationUs)
  let badge = slaBadgeTag(edge)
  var caption = edge.topic
  if edge.label.len > 0:
    caption &= " " & edge.label
  if dur.len > 0:
    caption &= " (" & dur & ")"
  if badge.len > 0:
    caption &= " " & badge
  if edge.isFuture:
    caption &= " ·"
  let capLen = runeLenStr(caption)
  if barPos + 2 + capLen < totalWidth:
    writeRunesAt(buf, barPos + 2, caption)
  elif barPos - 1 - capLen >= 1:
    writeRunesAt(buf, barPos - 1 - capLen, caption)
  else:
    let startPos = max(1, totalWidth - capLen - 1)
    writeRunesAt(buf, startPos, caption)
  if isSelected:
    setRuneAt(buf, 0, "▸".runeAt(0))
  elif isPlayhead:
    setRuneAt(buf, 0, "▶".runeAt(0))
  $buf

proc renderNoteRow(edge: SequenceEdgeItem;
                   participants: openArray[SequenceParticipantItem];
                   centers: openArray[int]; totalWidth: int;
                   isSelected, isPlayhead: bool): string =
  var buf = makeLifelineCanvas(totalWidth, centers)
  let pos = findParticipantPos(participants, edge.fromParticipant)
  let center = if pos < centers.len: centers[pos] else: 1
  let pill = "[" & edge.label & "]"
  let startPos = max(1, min(totalWidth - runeLenStr(pill) - 1, center - (runeLenStr(pill) div 2)))
  writeRunesAt(buf, startPos, pill)
  if isSelected:
    setRuneAt(buf, 0, "▸".runeAt(0))
  elif isPlayhead:
    setRuneAt(buf, 0, "▶".runeAt(0))
  $buf

proc renderMessageRow(edge: SequenceEdgeItem;
                      participants: openArray[SequenceParticipantItem];
                      centers: openArray[int]; totalWidth: int;
                      isSelected, isPlayhead: bool): seq[string] =
  let fromPos = findParticipantPos(participants, edge.fromParticipant)
  let fromCol = if fromPos < centers.len: centers[fromPos] else: 1

  # Caption line (above arrow) keeping lifelines intact where possible
  var capBuf = makeLifelineCanvas(totalWidth, centers)
  let lat = formatLatencyUs(edge.latencyUs)
  let multiTag =
    if edge.kind == sekMulticast: " [1:" & $edge.toParticipants.len & "]"
    else: ""
  let stateTag =
    case edge.deliveryState
    of sdsUndelivered: " [UNDELIVERED]"
    of sdsPending: " [PENDING]"
    of sdsInFlightAtTraceEnd: " [IN-FLIGHT]"
    of sdsExternal: " [EXTERNAL]"
    of sdsDelivered: ""
  let futureTag = if edge.isFuture: " ·" else: ""
  let caption =
    edge.topic &
    (if edge.label.len > 0: " " & edge.label else: "") &
    multiTag &
    (if lat.len > 0: " " & lat else: "") &
    stateTag & futureTag

  var arrowBuf = makeLifelineCanvas(totalWidth, centers)
  let dashRune =
    if edge.deliveryState == sdsDelivered: "─".runeAt(0)
    else: "┄".runeAt(0)

  if edge.toParticipants.len == 0:
    # Unmatched / undelivered / pending / external stub
    setRuneAt(arrowBuf, fromCol, "●".runeAt(0))
    let stubEnd = min(totalWidth - 2, fromCol + 6)
    for x in (fromCol + 1) ..< stubEnd:
      setRuneAt(arrowBuf, x, dashRune)
    let termRune =
      case edge.deliveryState
      of sdsUndelivered: "✕".runeAt(0)
      of sdsPending, sdsInFlightAtTraceEnd: "⋯".runeAt(0)
      of sdsExternal: "○".runeAt(0)
      of sdsDelivered: "▶".runeAt(0)
    setRuneAt(arrowBuf, stubEnd, termRune)
    writeRunesAt(capBuf, max(1, min(totalWidth - runeLenStr(caption) - 1, fromCol + 1)), caption)
  else:
    var targetCols = newSeq[int]()
    var minCol = fromCol
    var maxCol = fromCol
    for tp in edge.toParticipants:
      let pPos = findParticipantPos(participants, tp)
      let tc = if pPos < centers.len: centers[pPos] else: fromCol
      targetCols.add(tc)
      if tc < minCol: minCol = tc
      if tc > maxCol: maxCol = tc

    if minCol == maxCol:
      # Self-loop message on same lifeline
      setRuneAt(arrowBuf, fromCol, "●".runeAt(0))
      writeRunesAt(arrowBuf, fromCol + 1, "───▶")
      writeRunesAt(capBuf, max(1, fromCol + 1), caption)
    else:
      for x in minCol .. maxCol:
        setRuneAt(arrowBuf, x, dashRune)
      setRuneAt(arrowBuf, fromCol, "●".runeAt(0))
      for tc in targetCols:
        if tc > fromCol:
          setRuneAt(arrowBuf, tc, "▶".runeAt(0))
        elif tc < fromCol:
          setRuneAt(arrowBuf, tc, "◀".runeAt(0))
      let mid = (minCol + maxCol) div 2
      let capStart = max(1, min(totalWidth - runeLenStr(caption) - 1, mid - (runeLenStr(caption) div 2)))
      writeRunesAt(capBuf, capStart, caption)

  if isSelected:
    setRuneAt(arrowBuf, 0, "▸".runeAt(0))
  elif isPlayhead:
    setRuneAt(arrowBuf, 0, "▶".runeAt(0))

  @[$capBuf, $arrowBuf]

proc renderTuiSequenceDiagram*(vm: SequenceDiagramVM;
                               state: TuiSequenceViewState;
                               width: int = 100;
                               height: int = 24): TuiSequenceFrame =
  ## Render the current `SequenceDiagramVM` state into crisp Unicode box-drawing lines.
  let safeW = max(36, width)
  let safeH = max(8, height)
  result.width = safeW
  result.height = safeH
  if vm.isNil:
    result.lines = @["(no SequenceDiagramVM attached)"]
    return

  let participants = vm.participants.val
  let pCount = max(1, participants.len)
  let colWidth = max(10, (safeW - (pCount + 1)) div pCount)
  let tableWidth =
    if participants.len > 0: pCount * (colWidth + 1) + 1
    else: safeW
  let centers =
    if participants.len > 0: columnCenters(participants.len, colWidth)
    else: @[tableWidth div 2]

  result.counterStrip = formatCounterStrip(vm, tableWidth)
  result.headerLines = renderStickyHeader(participants, colWidth)
  result.selectedEdgeIndex = vm.selectedEdgeIndex.val

  let edges = vm.windowEdges.val
  let total = vm.totalCount.val
  let selectedOpt = vm.selectedEdgeIndex.val
  let playheadOpt = vm.playheadIndex.val

  let maxBodyLines = max(2, safeH - result.headerLines.len - 2)
  let startOffset =
    if edges.len == 0: 0
    else: max(0, min(state.scrollTop - vm.windowStart.val, edges.high))
  result.visibleStart =
    if edges.len > 0: edges[startOffset].index
    else: 0
  result.visibleEnd = result.visibleStart

  if edges.len == 0:
    var emptyBuf = makeLifelineCanvas(tableWidth, centers)
    let msg = if vm.loading.val: "Loading sequence window..." else: "(no sequence events in window)"
    writeRunesAt(emptyBuf, 2, msg)
    result.bodyLines.add($emptyBuf)
  else:
    for i in startOffset ..< edges.len:
      if result.bodyLines.len >= maxBodyLines:
        break
      let edge = edges[i]
      let isSel = selectedOpt.isSome and selectedOpt.get == edge.index
      let isPh = playheadOpt.isSome and playheadOpt.get == edge.index
      result.visibleEnd = edge.index
      case edge.kind
      of sekMilestone:
        result.bodyLines.add(renderMilestoneRow(edge, tableWidth, isSel, isPh))
      of sekSpan:
        result.bodyLines.add(renderSpanRow(edge, participants, centers, tableWidth, isSel, isPh))
      of sekNote:
        result.bodyLines.add(renderNoteRow(edge, participants, centers, tableWidth, isSel, isPh))
      of sekMatched, sekMulticast, sekUnmatched:
        let rows = renderMessageRow(edge, participants, centers, tableWidth, isSel, isPh)
        for line in rows:
          if result.bodyLines.len < maxBodyLines:
            result.bodyLines.add(line)

  let footText =
    $participants.len & " participants · showing " &
    (if total == 0: "0 of 0"
     else: $(result.visibleStart + 1) & "–" & $(result.visibleEnd + 1) & " of " & $total) &
    "  [j/k:nav Enter:jump n/p:anomaly f:follow s:sync]"
  result.footerLine = fitWidth(footText, tableWidth)

  result.lines = @[result.counterStrip]
  for h in result.headerLines:
    result.lines.add(h)
  for b in result.bodyLines:
    result.lines.add(b)
  result.lines.add(result.footerLine)

proc renderText*(frame: TuiSequenceFrame): string =
  frame.lines.join("\n")

proc firstNavigableCounterId(vm: SequenceDiagramVM): string =
  if vm.isNil:
    return ""
  if vm.activeCounterId.val.len > 0:
    return vm.activeCounterId.val
  for c in vm.headerCounters.val:
    if c.showStepper and c.count > 0:
      return c.id
  ""

proc handleTuiSequenceKey*(state: var TuiSequenceViewState;
                           vm: SequenceDiagramVM;
                           key: string;
                           shift: bool = false): bool =
  ## Keyboard dispatcher bound directly to `SequenceDiagramVM`:
  ## `j`/`Down`, `k`/`Up`, `Enter` (jump to sender/span_start/milestone/note;
  ## `Shift+Enter` or `E` for span_end; `r` for first receiver),
  ## `n` (next anomaly counter match), `p` (previous anomaly counter match),
  ## `f` (toggle follow playhead), `s` (toggle sync scroll), `c` (copy Mermaid),
  ## `Escape` (clear filters).
  if vm.isNil:
    return false
  let edges = vm.windowEdges.val
  let total = vm.totalCount.val

  proc syncScroll(st: var TuiSequenceViewState; targetIdx: int) =
    let vpRows = max(1, st.viewportRows)
    if targetIdx < st.scrollTop:
      st.scrollTop = targetIdx
    elif targetIdx >= st.scrollTop + vpRows:
      st.scrollTop = targetIdx - vpRows + 1
    vm.onViewportScroll(st.scrollTop * SequenceRowHeightPx, vpRows * SequenceRowHeightPx)

  case key
  of "j", "Down":
    if total <= 0: return false
    let cur =
      if vm.selectedEdgeIndex.val.isSome: vm.selectedEdgeIndex.val.get
      elif edges.len > 0: edges[0].index - 1
      else: -1
    let nextIdx = min(total - 1, cur + 1)
    vm.selectedEdgeIndex.val = some(nextIdx)
    syncScroll(state, nextIdx)
    true
  of "k", "Up":
    if total <= 0: return false
    let cur =
      if vm.selectedEdgeIndex.val.isSome: vm.selectedEdgeIndex.val.get
      elif edges.len > 0: edges[0].index + 1
      else: 1
    let prevIdx = max(0, cur - 1)
    vm.selectedEdgeIndex.val = some(prevIdx)
    syncScroll(state, prevIdx)
    true
  of "Enter":
    if vm.selectedEdgeIndex.val.isNone: return false
    let idx = vm.selectedEdgeIndex.val.get
    for e in edges:
      if e.index == idx:
        if e.kind == sekSpan:
          if shift: vm.jumpToSpanEnd(idx)
          else: vm.jumpToSpanStart(idx)
        else:
          vm.jumpToEdgeSender(idx)
        return true
    false
  of "E":
    if vm.selectedEdgeIndex.val.isNone: return false
    let idx = vm.selectedEdgeIndex.val.get
    vm.jumpToSpanEnd(idx)
    true
  of "r":
    if vm.selectedEdgeIndex.val.isNone: return false
    let idx = vm.selectedEdgeIndex.val.get
    vm.jumpToEdgeReceiver(idx, 0)
    true
  of "n", "]":
    let cid = firstNavigableCounterId(vm)
    if cid.len == 0: return false
    vm.stepCounter(cid, forward = true)
    if vm.selectedEdgeIndex.val.isSome:
      state.scrollTop = max(0, vm.selectedEdgeIndex.val.get)
    true
  of "p", "[":
    let cid = firstNavigableCounterId(vm)
    if cid.len == 0: return false
    vm.stepCounter(cid, forward = false)
    if vm.selectedEdgeIndex.val.isSome:
      state.scrollTop = max(0, vm.selectedEdgeIndex.val.get)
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
  of "Escape":
    vm.clearFilters()
    true
  else:
    false
