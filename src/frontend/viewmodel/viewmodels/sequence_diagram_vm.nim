## viewmodels/sequence_diagram_vm.nim
##
## Strictly backend-windowed, lazily virtualized ViewModel for the multi-process
## Sequence Diagram pane (`ct/sequence-diagram-load`).
##
## Core UI invariant:
##   The VM NEVER holds the full trace's edges. It holds ONLY the active
##   fetched slice `[windowStart .. windowStart + windowEdges.len)` (bounded
##   server-side to at most `SequenceMaxWindowCount` = 200 edges) plus compact
##   header metadata (`participants`, `topics`, `totalCount`, `playheadIndex`).
##   Scrolling triggers `onViewportScroll` -> `needsFetch` -> `fetchWindow`
##   just-in-time. Live streaming deltas only re-fetch when `mutatedIndices`
##   intersects the currently loaded window.

import std/[json, options, strutils]

import isonim/core/[signals, computation, owner, batch, async_compat]
import isonim/viewmodel

import ../backend/backend_service
import ../store/replay_data_store

export signals, computation, options

const
  SequenceRowHeightPx* = 44
    ## Fixed vertical row pitch used for O(1) virtual scroll geometry.
  SequenceDefaultWindowCount* = 60
    ## Default slice size requested from `ct/sequence-diagram-load`.
  SequenceMaxWindowCount* = 200
    ## Mirrors backend `MAX_WINDOW_COUNT`; frontend never asks for more.
  SequenceDefaultOverscan* = 15
    ## Extra rows fetched above and below the visible viewport.
  SequenceFetchMargin* = 6
    ## Cushion (in rows) before the edge of the loaded window that triggers a
    ## just-in-time slice fetch.

type
  SequenceEdgeKind* = enum
    sekMatched = "matched"
    sekMulticast = "multicast"
    sekUnmatched = "unmatched"
    sekMilestone = "milestone"
    sekSpan = "span"
    sekNote = "note"

  SequenceSlaStatus* = enum
    slaOk = "ok"
    slaLateStart = "late_start"
    slaSlow = "slow"
    slaMissedDeadline = "missed_deadline"

  SequenceHeaderCounterItem* = object
    id*: string
    label*: string
    query*: string
    count*: int
    severity*: string
    showStepper*: bool
    currentMatchPos*: Option[int]
    prevIndex*: Option[int]
    nextIndex*: Option[int]

  SequenceScrollRequest* = object
    ## Programmatic scroll command sent to the Sequence Diagram viewport when
    ## synced scrolling follows another timeline pane (e.g. Event Log).
    serial*: int
    targetIndex*: int
    scrollTopPx*: int

  SequenceVisibleAnchor* = object
    ## Chronological anchor describing the top/center visible edge in the
    ## Sequence Diagram, emitted on user scroll for bidirectional sync.
    edgeIndex*: int
    timestampNs*: Option[int64]
    tick*: int64
    stepId*: int64
    processId*: string

  SequenceDeliveryState* = enum
    sdsPending = "pending"
    sdsDelivered = "delivered"
    sdsUndelivered = "undelivered"
    sdsInFlightAtTraceEnd = "in_flight_at_trace_end"
    sdsExternal = "external"

  SequenceJumpTargetItem* = object
    processId*: string
    tick*: int64
    stepId*: int64
    timestampNs*: Option[int64]
    sourcePath*: string
    sourceLine*: int

  SequenceParticipantItem* = object
    index*: int
    processId*: string
    label*: string
    language*: string
    role*: string
    edgeCount*: int

  SequenceTopicItem* = object
    topic*: string
    count*: int

  SequenceEdgeItem* = object
    index*: int
    kind*: SequenceEdgeKind
    deliveryState*: SequenceDeliveryState
    topic*: string
    label*: string
    key*: string
    detail*: string
    fromParticipant*: int
    toParticipants*: seq[int]
    sourceJump*: SequenceJumpTargetItem
    targetJumps*: seq[SequenceJumpTargetItem]
    latencyUs*: Option[int64]
    isFuture*: bool
    startJump*: Option[SequenceJumpTargetItem]
    endJump*: Option[SequenceJumpTargetItem]
    durationUs*: Option[int64]
    depth*: int
    slaStatus*: SequenceSlaStatus
    slaSeverity*: string
    slaDeltaMs*: Option[int64]
    slaBadge*: string
    slaColor*: string

  SequenceDiagramVM* = ref object of ViewModel
    store*: ReplayDataStore

    # -- Strictly bounded active window ------------------------------------
    windowStart*: Signal[int]
    windowEdges*: Signal[seq[SequenceEdgeItem]]
    totalCount*: Signal[int]
    hasMoreBefore*: Signal[bool]
    hasMoreAfter*: Signal[bool]

    # -- Column header, config presets & anomaly quick-jump counters -------
    participants*: Signal[seq[SequenceParticipantItem]]
    topics*: Signal[seq[SequenceTopicItem]]
    headerCounters*: Signal[seq[SequenceHeaderCounterItem]]
    availableConfigs*: Signal[seq[string]]
    activeConfig*: Signal[string]
    activeConfigDescription*: Signal[string]
    activeCounterId*: Signal[string]

    # -- Playhead & live streaming state -----------------------------------
    playheadIndex*: Signal[Option[int]]
    followPlayhead*: Signal[bool]
    isLive*: Signal[bool]
    activeProcessId*: Signal[string]

    # -- Active filters & selection ----------------------------------------
    activeTopics*: Signal[seq[string]]
    activeParticipants*: Signal[seq[string]]
    searchQuery*: Signal[string]
    selectedEdgeIndex*: Signal[Option[int]]

    # -- Viewport & loading state ------------------------------------------
    viewportHeightPx*: Signal[int]
    scrollTopPx*: Signal[int]
    loading*: Signal[bool]
    errorMessage*: Signal[string]
    fetchCount*: Signal[int]
      ## Diagnostic counter incremented on every backend request issued.

    # -- Cross-process jump bridge -----------------------------------------
    onSwitchProcessProc*: proc(recordingId: string)
      ## Reuses CodeTracer's cross-process correlation jump path (rotates
      ## active recording + DAP routing threadId without redundant runToEntry).
    onJumpDispatchedProc*: proc(target: SequenceJumpTargetItem)
      ## Optional notification hook invoked when a jump command is dispatched.
    onCopyMermaidProc*: proc(mermaidText: string)
      ## Optional host clipboard callback for "Copy Visible Window as Mermaid".

    # -- Bidirectional Timeline Synced Scrolling (Sequence Diagram <-> Event Log)
    syncScrollEnabled*: Signal[bool]
      ## Bound to `SessionViewModel.syncScrollTimeline` when part of a session.
    syncScrollAvailable*: Signal[bool]
      ## True when a sibling synced timeline pane (Event Log) is open/available.
    syncScrollRequest*: Signal[SequenceScrollRequest]
      ## Programmatic scroll request applied by the view without re-emitting.
    onToggleSyncScrollProc*: proc()
      ## Session-level toggle callback for the toolbar "Sync Scroll" button.
    onVisibleAnchorChangedProc*: proc(anchor: SequenceVisibleAnchor)
      ## Fired on user scroll so sibling timeline panes follow chronologically.
    suppressSyncEmit*: bool
      ## Loop-prevention guard active while applying a programmatic sync scroll.
    pendingSyncAnchorScroll: bool
      ## True while awaiting an anchored backend fetch triggered by Event Log scroll.
    pendingCounterFocusIndex: Option[int]
      ## When set, emitting a counter quick-jump highlights & syncs this exact row on load.

    # -- Internal concurrency / follow-playhead bookkeeping ----------------
    requestGen: int
    followingDebugger: bool
    hasLoadedOnce: bool
    lastMoveKey: string

# ---------------------------------------------------------------------------
# Pure window-planning & formatting helpers (unit-tested in Nim)
# ---------------------------------------------------------------------------

func computeNeededWindow*(scrollTop, viewportHeight, rowHeight, overscan,
                          totalCount: int): tuple[startIdx, count: int] =
  ## Compute the `[startIdx, startIdx + count)` window needed to cover the
  ## visible viewport plus `overscan` rows on both sides, clamped to
  ## `[0 .. totalCount]` and capped at `SequenceMaxWindowCount`.
  if totalCount <= 0:
    return (0, 0)
  let pitch = max(1, rowHeight)
  let clampedScroll = max(0, scrollTop)
  let vpHeight = max(pitch, viewportHeight)
  let safeOverscan = max(0, overscan)

  let firstVisible = clampedScroll div pitch
  let visibleRows = (vpHeight + pitch - 1) div pitch
  let lastVisible = firstVisible + visibleRows

  let rawStart = max(0, firstVisible - safeOverscan)
  let rawEnd = min(totalCount, lastVisible + safeOverscan)
  let span = max(1, rawEnd - rawStart)
  let cappedCount = min(span, min(SequenceMaxWindowCount, totalCount))
  let maxStart = max(0, totalCount - cappedCount)
  let finalStart = min(rawStart, maxStart)
  (finalStart, cappedCount)

func needsFetch*(visibleStart, visibleEnd, loadedStart, loadedEnd,
                 margin: int; totalCount: int = high(int)): bool =
  ## True when the currently loaded slice `[loadedStart, loadedEnd)` no longer
  ## covers `[visibleStart, visibleEnd)` with at least `margin` rows of
  ## overscan cushion on any side that still has unloaded rows.
  if totalCount <= 0:
    return false
  if loadedEnd <= loadedStart:
    return true
  let safeMargin = max(0, margin)
  let needBefore = visibleStart < loadedStart + safeMargin and loadedStart > 0
  let needAfter = visibleEnd > loadedEnd - safeMargin and loadedEnd < totalCount
  needBefore or needAfter

func shouldRefreshForDelta*(mutatedIndices: openArray[int];
                            loadedStart, loadedEnd: int): bool =
  ## True iff a live streaming `SequenceDelta`'s `mutatedIndices` intersects
  ## the currently loaded viewport slice `[loadedStart, loadedEnd)`.
  if loadedEnd <= loadedStart:
    return mutatedIndices.len > 0
  for idx in mutatedIndices:
    if idx >= loadedStart and idx < loadedEnd:
      return true
  false

func languageToneClass*(language: string): string =
  ## CSS modifier class for a participant's language badge.
  case language.toLowerAscii()
  of "nim": "ct-seq-lang-nim"
  of "go", "golang": "ct-seq-lang-go"
  of "rust": "ct-seq-lang-rust"
  of "typescript", "ts", "javascript", "js": "ct-seq-lang-ts"
  of "python": "ct-seq-lang-py"
  of "wasm", "evm", "noir": "ct-seq-lang-vm"
  else: "ct-seq-lang-default"

func formatLatencyUs*(latencyUs: Option[int64]): string =
  ## Compact human-readable latency label (`245µs`, `12.4ms`, `1.25s`).
  if latencyUs.isNone:
    return ""
  let us = latencyUs.get
  if us < 1_000:
    $us & "µs"
  elif us < 1_000_000:
    let whole = us div 1_000
    let tenths = (us mod 1_000) div 100
    if tenths == 0: $whole & "ms"
    else: $whole & "." & $tenths & "ms"
  else:
    let whole = us div 1_000_000
    let hundredths = (us mod 1_000_000) div 10_000
    if hundredths == 0: $whole & "s"
    elif hundredths < 10: $whole & ".0" & $hundredths & "s"
    else: $whole & "." & $hundredths & "s"

func sanitizeMermaidText(s: string): string =
  result = newStringOfCap(s.len)
  for ch in s:
    case ch
    of '\n', '\r': result.add(' ')
    of ';': result.add(',')
    else: result.add(ch)

func mermaidParticipantAlias(idx: int): string =
  "P" & $idx

func renderVisibleWindowAsMermaid*(participants: openArray[SequenceParticipantItem];
                                   edges: openArray[SequenceEdgeItem];
                                   maxEdges: int = SequenceMaxWindowCount): string =
  ## Export ONLY the currently loaded visible window (bounded by `maxEdges`)
  ## as valid Mermaid `sequenceDiagram` text.
  result = "sequenceDiagram\n"
  for p in participants:
    let display =
      if p.language.len > 0 and p.language != "Process":
        sanitizeMermaidText(p.label & " (" & p.language & ")")
      else:
        sanitizeMermaidText(p.label)
    result.add("    participant " & mermaidParticipantAlias(p.index) & " as " & display & "\n")

  let limit = min(edges.len, max(0, maxEdges))
  for i in 0 ..< limit:
    let e = edges[i]
    if e.kind == sekMilestone:
      let text = sanitizeMermaidText(e.label)
      if participants.len >= 2:
        let firstAlias = mermaidParticipantAlias(participants[0].index)
        let lastAlias = mermaidParticipantAlias(participants[^1].index)
        result.add("    Note over " & firstAlias & "," & lastAlias & ": " & text & "\n")
      elif participants.len == 1:
        let onlyAlias = mermaidParticipantAlias(participants[0].index)
        result.add("    Note over " & onlyAlias & ": " & text & "\n")
      else:
        result.add("    Note over P0: " & text & "\n")
      continue
    if e.kind == sekSpan:
      let fromId = mermaidParticipantAlias(e.fromParticipant)
      let dur = formatLatencyUs(e.durationUs)
      let slaSuffix = if e.slaBadge.len > 0: " [" & e.slaBadge & "]" else: ""
      let text = sanitizeMermaidText(
        e.topic & ": " & e.label &
        (if dur.len > 0: " (" & dur & ")" else: "") & slaSuffix)
      result.add("    activate " & fromId & "\n")
      result.add("    Note over " & fromId & ": " & text & "\n")
      if e.deliveryState != sdsPending:
        result.add("    deactivate " & fromId & "\n")
      continue
    if e.kind == sekNote:
      let fromId = mermaidParticipantAlias(e.fromParticipant)
      let text = sanitizeMermaidText(e.label)
      result.add("    Note over " & fromId & ": " & text & "\n")
      continue
    let fromId = mermaidParticipantAlias(e.fromParticipant)
    let lat = formatLatencyUs(e.latencyUs)
    let text = sanitizeMermaidText(
      e.topic & ": " & e.label & (if lat.len > 0: " (" & lat & ")" else: ""))
    if e.toParticipants.len == 0:
      let tag =
        case e.deliveryState
        of sdsUndelivered: "undelivered"
        of sdsPending: "pending"
        of sdsInFlightAtTraceEnd: "in-flight"
        of sdsExternal: "external"
        of sdsDelivered: "sent"
      result.add("    Note over " & fromId & ": [" & tag & "] " & text & "\n")
    else:
      let arrow =
        if e.deliveryState == sdsUndelivered or e.kind == sekUnmatched: "--x"
        elif e.kind == sekMulticast: "->>"
        else: "->>"
      for toIdx in e.toParticipants:
        let toId = mermaidParticipantAlias(toIdx)
        result.add("    " & fromId & arrow & toId & ": " & text & "\n")

# ---------------------------------------------------------------------------
# JSON decoders for `ct/sequence-diagram-load`
# ---------------------------------------------------------------------------

proc parseEdgeKind(raw: string): SequenceEdgeKind =
  case raw.toLowerAscii()
  of "matched": sekMatched
  of "multicast": sekMulticast
  of "milestone": sekMilestone
  of "span": sekSpan
  of "note": sekNote
  else: sekUnmatched

proc parseSlaStatus(raw: string): SequenceSlaStatus =
  case raw.toLowerAscii()
  of "late_start", "late-start", "late": slaLateStart
  of "slow": slaSlow
  of "missed_deadline", "missed-deadline", "missed": slaMissedDeadline
  else: slaOk

proc parseDeliveryState(raw: string): SequenceDeliveryState =
  case raw.toLowerAscii()
  of "pending": sdsPending
  of "delivered": sdsDelivered
  of "undelivered": sdsUndelivered
  of "in_flight_at_trace_end", "in-flight-at-trace-end": sdsInFlightAtTraceEnd
  else: sdsExternal

proc parseJumpTarget(node: JsonNode): SequenceJumpTargetItem =
  if node.isNil or node.kind != JObject:
    return SequenceJumpTargetItem()
  let tsNode = node.getOrDefault("timestampNs")
  let tsOpt =
    if not tsNode.isNil and tsNode.kind == JInt:
      some(int64(tsNode.getBiggestInt(0)))
    else:
      none(int64)
  SequenceJumpTargetItem(
    processId: node{"processId"}.getStr(""),
    tick: int64(node{"tick"}.getBiggestInt(0)),
    stepId: int64(node{"stepId"}.getBiggestInt(0)),
    timestampNs: tsOpt,
    sourcePath: node{"sourcePath"}.getStr(""),
    sourceLine: node{"sourceLine"}.getInt(0),
  )

proc applyLoadResponse*(vm: SequenceDiagramVM; body: JsonNode) =
  ## Decode a `ct/sequence-diagram-load` response body into the VM's signals.
  if vm.isNil or body.isNil or body.kind != JObject:
    return

  var parts = newSeq[SequenceParticipantItem]()
  let rawParts = body{"participants"}
  if not rawParts.isNil and rawParts.kind == JArray:
    for p in rawParts:
      if p.kind != JObject:
        continue
      parts.add(SequenceParticipantItem(
        index: p{"index"}.getInt(parts.len),
        processId: p{"processId"}.getStr(""),
        label: p{"label"}.getStr(""),
        language: p{"language"}.getStr(""),
        role: p{"role"}.getStr(""),
        edgeCount: p{"edgeCount"}.getInt(0),
      ))

  var topicList = newSeq[SequenceTopicItem]()
  let rawTopics = body{"topics"}
  if not rawTopics.isNil and rawTopics.kind == JArray:
    for t in rawTopics:
      if t.kind != JObject:
        continue
      topicList.add(SequenceTopicItem(
        topic: t{"topic"}.getStr(""),
        count: t{"count"}.getInt(0),
      ))

  var edgeList = newSeq[SequenceEdgeItem]()
  let rawEdges = body{"edges"}
  if not rawEdges.isNil and rawEdges.kind == JArray:
    for e in rawEdges:
      if e.kind != JObject:
        continue
      var toParts = newSeq[int]()
      let rawTo = e{"toParticipants"}
      if not rawTo.isNil and rawTo.kind == JArray:
        for tp in rawTo:
          if tp.kind == JInt:
            toParts.add(tp.getInt(0))
      var targetJumps = newSeq[SequenceJumpTargetItem]()
      let rawTargets = e{"targetJumps"}
      if not rawTargets.isNil and rawTargets.kind == JArray:
        for tj in rawTargets:
          targetJumps.add(parseJumpTarget(tj))
      let latNode = e.getOrDefault("latencyUs")
      let latOpt =
        if not latNode.isNil and latNode.kind == JInt:
          some(int64(latNode.getBiggestInt(0)))
        else:
          none(int64)
      let durNode = e.getOrDefault("durationUs")
      let durOpt =
        if not durNode.isNil and durNode.kind == JInt:
          some(int64(durNode.getBiggestInt(0)))
        else:
          none(int64)
      let startJumpNode = e.getOrDefault("startJump")
      let startJumpOpt =
        if not startJumpNode.isNil and startJumpNode.kind == JObject:
          some(parseJumpTarget(startJumpNode))
        else:
          none(SequenceJumpTargetItem)
      let endJumpNode = e.getOrDefault("endJump")
      let endJumpOpt =
        if not endJumpNode.isNil and endJumpNode.kind == JObject:
          some(parseJumpTarget(endJumpNode))
        else:
          none(SequenceJumpTargetItem)
      let deltaNode = e.getOrDefault("slaDeltaMs")
      let deltaOpt =
        if not deltaNode.isNil and deltaNode.kind == JInt:
          some(int64(deltaNode.getBiggestInt(0)))
        else:
          none(int64)
      edgeList.add(SequenceEdgeItem(
        index: e{"index"}.getInt(edgeList.len),
        kind: parseEdgeKind(e{"kind"}.getStr("unmatched")),
        deliveryState: parseDeliveryState(e{"deliveryState"}.getStr("external")),
        topic: e{"topic"}.getStr(""),
        label: e{"label"}.getStr(""),
        key: e{"key"}.getStr(""),
        detail: e{"detail"}.getStr(""),
        fromParticipant: e{"fromParticipant"}.getInt(0),
        toParticipants: toParts,
        sourceJump: parseJumpTarget(e{"sourceJump"}),
        targetJumps: targetJumps,
        latencyUs: latOpt,
        isFuture: e{"isFuture"}.getBool(false),
        startJump: startJumpOpt,
        endJump: endJumpOpt,
        durationUs: durOpt,
        depth: e{"depth"}.getInt(0),
        slaStatus: parseSlaStatus(e{"slaStatus"}.getStr("ok")),
        slaSeverity: e{"slaSeverity"}.getStr(""),
        slaDeltaMs: deltaOpt,
        slaBadge: e{"slaBadge"}.getStr(""),
        slaColor: e{"slaColor"}.getStr(""),
      ))

  var counterList = newSeq[SequenceHeaderCounterItem]()
  let rawCounters = body{"headerCounters"}
  if not rawCounters.isNil and rawCounters.kind == JArray:
    for c in rawCounters:
      if c.kind != JObject:
        continue
      let curPosNode = c.getOrDefault("currentMatchPos")
      let prevNode = c.getOrDefault("prevIndex")
      let nextNode = c.getOrDefault("nextIndex")
      counterList.add(SequenceHeaderCounterItem(
        id: c{"id"}.getStr(""),
        label: c{"label"}.getStr(""),
        query: c{"query"}.getStr(""),
        count: c{"count"}.getInt(0),
        severity: c{"severity"}.getStr("info"),
        showStepper: c{"showStepper"}.getBool(true),
        currentMatchPos:
          if not curPosNode.isNil and curPosNode.kind == JInt: some(curPosNode.getInt(0))
          else: none(int),
        prevIndex:
          if not prevNode.isNil and prevNode.kind == JInt: some(prevNode.getInt(0))
          else: none(int),
        nextIndex:
          if not nextNode.isNil and nextNode.kind == JInt: some(nextNode.getInt(0))
          else: none(int),
      ))

  var configList = newSeq[string]()
  let rawConfigs = body{"availableConfigs"}
  if not rawConfigs.isNil and rawConfigs.kind == JArray:
    for cfg in rawConfigs:
      if cfg.kind == JString and cfg.getStr("").len > 0:
        configList.add(cfg.getStr(""))

  let activeCfgNode = body.getOrDefault("activeConfig")
  let activeCfgStr =
    if not activeCfgNode.isNil and activeCfgNode.kind == JString: activeCfgNode.getStr("")
    else: ""
  let activeCfgDescNode = body.getOrDefault("activeConfigDescription")
  let activeCfgDescStr =
    if not activeCfgDescNode.isNil and activeCfgDescNode.kind == JString: activeCfgDescNode.getStr("")
    else: ""

  var playheadNode = body.getOrDefault("currentPlayheadIndex")
  if playheadNode.isNil or playheadNode.kind != JInt:
    playheadNode = body.getOrDefault("playheadIndex")
  let playheadOpt =
    if not playheadNode.isNil and playheadNode.kind == JInt:
      some(playheadNode.getInt(0))
    else:
      none(int)

  vm.hasLoadedOnce = true
  vm.participants.val = parts
  vm.topics.val = topicList
  vm.headerCounters.val = counterList
  vm.availableConfigs.val = configList
  if body.hasKey("activeConfig"):
    vm.activeConfig.val = activeCfgStr
  vm.activeConfigDescription.val = activeCfgDescStr
  vm.totalCount.val = body{"totalCount"}.getInt(edgeList.len)
  vm.windowStart.val = body{"startIndex"}.getInt(0)
  vm.hasMoreBefore.val = body{"hasMoreBefore"}.getBool(false)
  vm.hasMoreAfter.val = body{"hasMoreAfter"}.getBool(false)
  vm.playheadIndex.val = playheadOpt
  vm.isLive.val = body{"isLive"}.getBool(false)
  vm.windowEdges.val = edgeList
  vm.errorMessage.val = ""

  if vm.pendingCounterFocusIndex.isSome:
    let targetIdx = vm.pendingCounterFocusIndex.get
    vm.pendingCounterFocusIndex = none(int)
    vm.selectedEdgeIndex.val = some(targetIdx)
    let targetScroll = max(0, targetIdx * SequenceRowHeightPx)
    let prevSuppress = vm.suppressSyncEmit
    vm.suppressSyncEmit = true
    try:
      vm.scrollTopPx.val = targetScroll
      let cur = vm.syncScrollRequest.val
      vm.syncScrollRequest.val = SequenceScrollRequest(
        serial: cur.serial + 1,
        targetIndex: targetIdx,
        scrollTopPx: targetScroll,
      )
    finally:
      vm.suppressSyncEmit = prevSuppress
    if not vm.onVisibleAnchorChangedProc.isNil:
      for e in edgeList:
        if e.index == targetIdx:
          vm.onVisibleAnchorChangedProc(SequenceVisibleAnchor(
            edgeIndex: e.index,
            timestampNs: e.sourceJump.timestampNs,
            tick: if e.sourceJump.tick != 0: e.sourceJump.tick else: e.sourceJump.stepId,
            stepId: e.sourceJump.stepId,
            processId: e.sourceJump.processId,
          ))
          break

  if vm.pendingSyncAnchorScroll:
    vm.pendingSyncAnchorScroll = false
    if playheadOpt.isSome:
      let targetIdx = playheadOpt.get
      let targetScroll = max(0, targetIdx * SequenceRowHeightPx)
      let prevSuppress = vm.suppressSyncEmit
      vm.suppressSyncEmit = true
      try:
        vm.scrollTopPx.val = targetScroll
        let cur = vm.syncScrollRequest.val
        vm.syncScrollRequest.val = SequenceScrollRequest(
          serial: cur.serial + 1,
          targetIndex: targetIdx,
          scrollTopPx: targetScroll,
        )
      finally:
        vm.suppressSyncEmit = prevSuppress

# ---------------------------------------------------------------------------
# Backend fetch & viewport scrolling
# ---------------------------------------------------------------------------

proc fetchWindow*(vm: SequenceDiagramVM;
                  startIndex: int = 0;
                  count: int = SequenceDefaultWindowCount;
                  anchorToCurrentStep: bool = false;
                  overrideProcessId: string = "";
                  overrideTick: Option[int64] = none(int64);
                  overrideTimestampNs: Option[int64] = none(int64);
                  cursorIndex: Option[int] = none(int);
                  sendConfig: bool = false) =
  ## Request one strictly bounded window from `ct/sequence-diagram-load`.
  if vm.isNil or vm.store.isNil or vm.store.directBackend.isNil:
    return

  let clampedCount = clamp(
    if count <= 0: SequenceDefaultWindowCount else: count,
    1,
    SequenceMaxWindowCount,
  )
  let args = newJObject()
  args["startIndex"] = %max(0, startIndex)
  args["count"] = %clampedCount
  if anchorToCurrentStep:
    args["anchorToCurrentStep"] = %true

  let topics = vm.activeTopics.val
  if topics.len > 0:
    let arr = newJArray()
    for t in topics:
      arr.add(%t)
    args["topicFilter"] = arr

  let participants = vm.activeParticipants.val
  if participants.len > 0:
    let arr = newJArray()
    for p in participants:
      arr.add(%p)
    args["participantFilter"] = arr

  let q = vm.searchQuery.val.strip()
  if q.len > 0:
    args["search"] = %q

  if sendConfig or vm.activeConfig.val.len > 0:
    args["config"] = %vm.activeConfig.val

  if cursorIndex.isSome:
    args["cursorIndex"] = %cursorIndex.get
  elif vm.selectedEdgeIndex.val.isSome:
    args["cursorIndex"] = %vm.selectedEdgeIndex.val.get

  let activePid =
    if overrideProcessId.len > 0: overrideProcessId
    else: vm.activeProcessId.val
  if activePid.len > 0:
    args["activeProcessId"] = %activePid
  if overrideTimestampNs.isSome:
    args["activeTimestampNs"] = %overrideTimestampNs.get
  if overrideTick.isSome:
    args["activeTick"] = %overrideTick.get
    args["activeStepId"] = %overrideTick.get
  else:
    let dbg = vm.store.debugger.val
    if dbg.rrTicks != 0:
      args["activeTick"] = %dbg.rrTicks
      args["activeStepId"] = %dbg.rrTicks

  inc vm.requestGen
  let gen = vm.requestGen
  vm.loading.val = true
  vm.fetchCount.val = vm.fetchCount.val + 1

  let vmRef = vm
  let fut = vm.store.directBackend.send("ct/sequence-diagram-load", args)
  fut.onComplete(
    proc(resp: JsonNode) =
      if vmRef.requestGen != gen:
        return
      vmRef.loading.val = false
      if not responseSucceeded(resp):
        vmRef.errorMessage.val = "ct/sequence-diagram-load failed"
        return
      vmRef.applyLoadResponse(responseBody(resp)),
    proc(err: string) =
      if vmRef.requestGen != gen:
        return
      vmRef.loading.val = false
      vmRef.errorMessage.val = err
  )

proc visibleEdgeAnchorForScroll*(vm: SequenceDiagramVM;
                                 scrollTop, viewportHeight: int): Option[SequenceVisibleAnchor] =
  ## Resolve the loaded edge closest to the center/top of the visible viewport.
  if vm.isNil:
    return none(SequenceVisibleAnchor)
  let edges = vm.windowEdges.val
  if edges.len == 0:
    return none(SequenceVisibleAnchor)
  let firstVis = max(0, scrollTop) div SequenceRowHeightPx
  let visRows = max(1, (max(SequenceRowHeightPx, viewportHeight) + SequenceRowHeightPx - 1) div SequenceRowHeightPx)
  let centerIdx = firstVis + (visRows div 2)
  var best = edges[0]
  var bestDist = abs(best.index - centerIdx)
  for e in edges:
    let d = abs(e.index - centerIdx)
    if d < bestDist:
      bestDist = d
      best = e
  some(SequenceVisibleAnchor(
    edgeIndex: best.index,
    timestampNs: best.sourceJump.timestampNs,
    tick: if best.sourceJump.tick != 0: best.sourceJump.tick else: best.sourceJump.stepId,
    stepId: best.sourceJump.stepId,
    processId: best.sourceJump.processId,
  ))

proc toggleSyncScroll*(vm: SequenceDiagramVM) =
  if vm.isNil:
    return
  if not vm.onToggleSyncScrollProc.isNil:
    vm.onToggleSyncScrollProc()
  elif not vm.syncScrollEnabled.isNil:
    vm.syncScrollEnabled.val = not vm.syncScrollEnabled.val

proc scrollToChronologicalPoint*(vm: SequenceDiagramVM;
                                 tick: int64;
                                 timestampNs: Option[int64] = none(int64);
                                 processId: string = "") =
  ## Programmatically align the Sequence Diagram viewport to the chronological
  ## point `(tick, timestampNs, processId)` without emitting a scroll sync event
  ## back to the Event Log.
  if vm.isNil:
    return
  let edges = vm.windowEdges.val
  if edges.len > 0:
    var bestIdx = -1
    var bestDiff = high(int64)
    var exactInWindow = false
    for e in edges:
      if timestampNs.isSome and e.sourceJump.timestampNs.isSome:
        let diff = abs(e.sourceJump.timestampNs.get - timestampNs.get)
        if diff < bestDiff:
          bestDiff = diff
          bestIdx = e.index
          exactInWindow = true
      else:
        let edgeTick = if e.sourceJump.tick != 0: e.sourceJump.tick else: e.sourceJump.stepId
        let diff = abs(edgeTick - tick)
        if diff < bestDiff:
          bestDiff = diff
          bestIdx = e.index
          exactInWindow = true
    # Check whether the requested point falls within the loaded window span.
    let firstTick =
      if edges[0].sourceJump.tick != 0: edges[0].sourceJump.tick else: edges[0].sourceJump.stepId
    let lastTick =
      if edges[^1].sourceJump.tick != 0: edges[^1].sourceJump.tick else: edges[^1].sourceJump.stepId
    let insideSpan =
      (not vm.hasMoreBefore.val and tick <= firstTick) or
      (not vm.hasMoreAfter.val and tick >= lastTick) or
      (tick >= min(firstTick, lastTick) and tick <= max(firstTick, lastTick))
    if exactInWindow and insideSpan and bestIdx >= 0:
      let targetScroll = max(0, bestIdx * SequenceRowHeightPx)
      let prevSuppress = vm.suppressSyncEmit
      vm.suppressSyncEmit = true
      try:
        vm.scrollTopPx.val = targetScroll
        let cur = vm.syncScrollRequest.val
        vm.syncScrollRequest.val = SequenceScrollRequest(
          serial: cur.serial + 1,
          targetIndex: bestIdx,
          scrollTopPx: targetScroll,
        )
      finally:
        vm.suppressSyncEmit = prevSuppress
      return

  # Outside the currently loaded slice: request an anchored backend window.
  vm.pendingSyncAnchorScroll = true
  vm.fetchWindow(
    startIndex = 0,
    count = SequenceDefaultWindowCount,
    anchorToCurrentStep = true,
    overrideProcessId = processId,
    overrideTick = some(tick),
    overrideTimestampNs = timestampNs,
  )

proc onViewportScroll*(vm: SequenceDiagramVM; scrollTop, viewportHeight: int) =
  ## Called by the virtual scroll container when the user scrolls or resizes.
  ## Computes the visible row range and fetches a new backend slice ONLY when
  ## the loaded overscan cushion is about to run out.
  if vm.isNil:
    return
  let clampedTop = max(0, scrollTop)
  let clampedVp = max(SequenceRowHeightPx, viewportHeight)
  vm.scrollTopPx.val = clampedTop
  vm.viewportHeightPx.val = clampedVp

  let total = vm.totalCount.val
  if total <= 0:
    if not vm.hasLoadedOnce and not vm.loading.val:
      vm.fetchWindow(0, SequenceDefaultWindowCount, anchorToCurrentStep = vm.followPlayhead.val)
    return

  let visStart = clampedTop div SequenceRowHeightPx
  let visRows = (clampedVp + SequenceRowHeightPx - 1) div SequenceRowHeightPx
  let visEnd = min(total, visStart + visRows)
  let loadedStart = vm.windowStart.val
  let loadedEnd = loadedStart + vm.windowEdges.val.len

  if needsFetch(visStart, visEnd, loadedStart, loadedEnd, SequenceFetchMargin, total):
    let needed = computeNeededWindow(
      clampedTop, clampedVp, SequenceRowHeightPx, SequenceDefaultOverscan, total)
    vm.fetchWindow(needed.startIdx, needed.count, anchorToCurrentStep = false)

  if not vm.suppressSyncEmit and not vm.onVisibleAnchorChangedProc.isNil:
    let anchorOpt = vm.visibleEdgeAnchorForScroll(clampedTop, clampedVp)
    if anchorOpt.isSome:
      vm.onVisibleAnchorChangedProc(anchorOpt.get)

# ---------------------------------------------------------------------------
# Filter, search, playhead & streaming delta controls
# ---------------------------------------------------------------------------

proc reloadForCurrentFilters(vm: SequenceDiagramVM) =
  let vp = max(SequenceRowHeightPx * 10, vm.viewportHeightPx.val)
  let count = min(
    SequenceMaxWindowCount,
    max(SequenceDefaultWindowCount, (vp div SequenceRowHeightPx) + SequenceDefaultOverscan * 2),
  )
  vm.fetchWindow(0, count, anchorToCurrentStep = vm.followPlayhead.val)

proc toggleTopicFilter*(vm: SequenceDiagramVM; topic: string) =
  if vm.isNil or topic.len == 0:
    return
  var cur = vm.activeTopics.val
  let pos = cur.find(topic)
  if pos >= 0:
    cur.delete(pos)
  else:
    cur.add(topic)
  vm.activeTopics.val = cur
  vm.reloadForCurrentFilters()

proc toggleParticipantFilter*(vm: SequenceDiagramVM; processId: string) =
  if vm.isNil or processId.len == 0:
    return
  var cur = vm.activeParticipants.val
  let pos = cur.find(processId)
  if pos >= 0:
    cur.delete(pos)
  else:
    cur.add(processId)
  vm.activeParticipants.val = cur
  vm.reloadForCurrentFilters()

proc setSearchQuery*(vm: SequenceDiagramVM; query: string) =
  if vm.isNil:
    return
  if vm.searchQuery.val == query:
    return
  vm.searchQuery.val = query
  vm.reloadForCurrentFilters()

proc selectConfig*(vm: SequenceDiagramVM; configName: string) =
  ## Activate (or clear with "" / "default") a named `.codetracer/sequence-diagrams/<name>.toml` config.
  if vm.isNil:
    return
  let normalized =
    if configName.strip().toLowerAscii() == "default": ""
    else: configName.strip()
  vm.activeConfig.val = normalized
  vm.activeCounterId.val = ""
  vm.selectedEdgeIndex.val = none(int)
  let vp = max(SequenceRowHeightPx * 10, vm.viewportHeightPx.val)
  let count = min(
    SequenceMaxWindowCount,
    max(SequenceDefaultWindowCount, (vp div SequenceRowHeightPx) + SequenceDefaultOverscan * 2),
  )
  vm.fetchWindow(0, count, anchorToCurrentStep = vm.followPlayhead.val, sendConfig = true)

proc filterByCounter*(vm: SequenceDiagramVM; counterId: string) =
  ## Toggle structured search filtering for a header anomaly counter chip.
  if vm.isNil or counterId.len == 0:
    return
  for c in vm.headerCounters.val:
    if c.id == counterId:
      if vm.activeCounterId.val == counterId and vm.searchQuery.val.strip() == c.query.strip():
        vm.activeCounterId.val = ""
        vm.setSearchQuery("")
      else:
        vm.activeCounterId.val = counterId
        vm.setSearchQuery(c.query)
      return

proc stepCounter*(vm: SequenceDiagramVM; counterId: string; forward: bool = true) =
  ## Step `◀` / `▶` to the previous or next matching anomaly/milestone for `counterId`.
  ## Immediately scrolls & fetches the Sequence Diagram window centered on that
  ## exact row AND syncs the sibling Event Log timeline!
  if vm.isNil or counterId.len == 0:
    return
  var foundCounter = false
  var counter: SequenceHeaderCounterItem
  for c in vm.headerCounters.val:
    if c.id == counterId:
      counter = c
      foundCounter = true
      break
  if not foundCounter or counter.count <= 0:
    return

  let targetOpt = if forward: counter.nextIndex else: counter.prevIndex
  if targetOpt.isNone:
    return
  let targetIdx = targetOpt.get
  vm.activeCounterId.val = counterId
  vm.selectedEdgeIndex.val = some(targetIdx)

  # Compute a centered window around `targetIdx` and fetch with `cursorIndex = targetIdx`
  # so `prevIndex` / `nextIndex` / `currentMatchPos` immediately update for subsequent clicks.
  let vp = max(SequenceRowHeightPx * 10, vm.viewportHeightPx.val)
  let count = min(
    SequenceMaxWindowCount,
    max(SequenceDefaultWindowCount, (vp div SequenceRowHeightPx) + SequenceDefaultOverscan * 2),
  )
  let total = max(vm.totalCount.val, targetIdx + 1)
  let centeredStart = min(max(0, targetIdx - (count div 2)), max(0, total - count))

  # Immediately scroll DOM to target row and sync Event Log if edge is already in window.
  let targetScroll = max(0, targetIdx * SequenceRowHeightPx)
  let prevSuppress = vm.suppressSyncEmit
  vm.suppressSyncEmit = true
  try:
    vm.scrollTopPx.val = targetScroll
    let cur = vm.syncScrollRequest.val
    vm.syncScrollRequest.val = SequenceScrollRequest(
      serial: cur.serial + 1,
      targetIndex: targetIdx,
      scrollTopPx: targetScroll,
    )
  finally:
    vm.suppressSyncEmit = prevSuppress

  var syncedNow = false
  if not vm.onVisibleAnchorChangedProc.isNil:
    for e in vm.windowEdges.val:
      if e.index == targetIdx:
        vm.onVisibleAnchorChangedProc(SequenceVisibleAnchor(
          edgeIndex: e.index,
          timestampNs: e.sourceJump.timestampNs,
          tick: if e.sourceJump.tick != 0: e.sourceJump.tick else: e.sourceJump.stepId,
          stepId: e.sourceJump.stepId,
          processId: e.sourceJump.processId,
        ))
        syncedNow = true
        break

  if not syncedNow:
    vm.pendingCounterFocusIndex = some(targetIdx)
  vm.fetchWindow(
    centeredStart,
    count,
    anchorToCurrentStep = false,
    cursorIndex = some(targetIdx),
  )

proc clearFilters*(vm: SequenceDiagramVM) =
  if vm.isNil:
    return
  vm.activeTopics.val = @[]
  vm.activeParticipants.val = @[]
  vm.searchQuery.val = ""
  vm.activeCounterId.val = ""
  vm.reloadForCurrentFilters()

proc setFollowPlayhead*(vm: SequenceDiagramVM; enabled: bool) =
  if vm.isNil:
    return
  vm.followPlayhead.val = enabled
  if enabled:
    vm.fetchWindow(0, SequenceDefaultWindowCount, anchorToCurrentStep = true)

proc applyStreamingDelta*(vm: SequenceDiagramVM; totalCount: int;
                          mutatedIndices: openArray[int]) =
  ## Apply a live streaming `SequenceDelta`. Updates `totalCount` immediately
  ## and issues a window fetch ONLY when `mutatedIndices` intersects the
  ## currently loaded viewport slice `[windowStart .. windowEnd)` (or the
  ## window is still empty).
  if vm.isNil:
    return
  vm.totalCount.val = totalCount
  let loadedStart = vm.windowStart.val
  let loadedEnd = loadedStart + vm.windowEdges.val.len
  if shouldRefreshForDelta(mutatedIndices, loadedStart, loadedEnd):
    let count = max(SequenceDefaultWindowCount, loadedEnd - loadedStart)
    vm.fetchWindow(loadedStart, min(count, SequenceMaxWindowCount),
                   anchorToCurrentStep = false)

proc onDebuggerMoved*(vm: SequenceDiagramVM; processId: string; tick: int64) =
  ## Sync the playhead when the debugger moves.
  ## - Updates `activeProcessId`.
  ## - If `followPlayhead` is enabled, fetches a centered window lazily
  ##   (or re-anchors if the loaded slice doesn't yet know the new playhead).
  if vm.isNil:
    return
  if processId.len > 0:
    vm.activeProcessId.val = processId
  let moveKey = processId & "@" & $tick
  if moveKey == vm.lastMoveKey and vm.hasLoadedOnce:
    return
  vm.lastMoveKey = moveKey

  if not vm.followPlayhead.val:
    return

  # Check if we can estimate whether the active tick lies comfortably inside
  # the already-loaded window; if not (or on first move), anchor from backend.
  let edges = vm.windowEdges.val
  if edges.len > 0 and vm.hasLoadedOnce:
    var matchedIdx = -1
    for e in edges:
      if e.sourceJump.processId == processId and e.sourceJump.tick <= tick:
        matchedIdx = e.index
      else:
        for tj in e.targetJumps:
          if tj.processId == processId and tj.tick <= tick:
            matchedIdx = e.index
    if matchedIdx >= 0:
      let loadedStart = vm.windowStart.val
      let loadedEnd = loadedStart + edges.len
      if matchedIdx >= loadedStart + SequenceFetchMargin and
         matchedIdx < loadedEnd - SequenceFetchMargin:
        vm.playheadIndex.val = some(matchedIdx)
        var updated = newSeqOfCap[SequenceEdgeItem](edges.len)
        for e in edges:
          var copy = e
          copy.isFuture = copy.index > matchedIdx
          updated.add(copy)
        vm.windowEdges.val = updated
        return

  vm.fetchWindow(0, SequenceDefaultWindowCount, anchorToCurrentStep = true)

proc followDebuggerMoves*(vm: SequenceDiagramVM;
                          activeProcessIdSignal: Signal[string] = nil) =
  ## Subscribe lazily to `store.debugger` (and optional `activeProcessIdSignal`)
  ## so the playhead tracks debugger steps automatically while mounted.
  if vm.isNil or vm.followingDebugger or vm.store.isNil:
    return
  vm.followingDebugger = true
  let vmRef = vm
  createEffect proc() =
    let dbg = vmRef.store.debugger.val
    let pid =
      if not activeProcessIdSignal.isNil: activeProcessIdSignal.val
      else: vmRef.activeProcessId.val
    if dbg.rrTicks != 0 or pid.len > 0:
      untrack proc() =
        vmRef.onDebuggerMoved(pid, int64(dbg.rrTicks))

# ---------------------------------------------------------------------------
# Cross-process jump handlers (sender tail & individual receiver arrowheads)
# ---------------------------------------------------------------------------

proc findLoadedEdge(vm: SequenceDiagramVM; edgeIdx: int): Option[SequenceEdgeItem] =
  for e in vm.windowEdges.val:
    if e.index == edgeIdx:
      return some(e)
  none(SequenceEdgeItem)

proc jumpToTarget*(vm: SequenceDiagramVM; target: SequenceJumpTargetItem) =
  ## Jump to a specific `(processId, tick/stepId)` reusing CodeTracer's exact
  ## cross-process correlation jump path (`onSwitchProcessProc` + `ct/goto-ticks`).
  if vm.isNil:
    return
  if target.processId.len > 0 and not vm.onSwitchProcessProc.isNil:
    vm.onSwitchProcessProc(target.processId)
  if not vm.store.isNil and not vm.store.directBackend.isNil:
    let threadId =
      if vm.store.debugger.val.threadId != 0'u32:
        int(vm.store.debugger.val.threadId)
      else:
        1
    let ticks = if target.tick != 0: target.tick else: target.stepId
    let gotoArgs = %*{
      "threadId": threadId,
      "ticks": ticks,
    }
    discard vm.store.directBackend.send("ct/goto-ticks", gotoArgs)
  if not vm.onJumpDispatchedProc.isNil:
    vm.onJumpDispatchedProc(target)

proc jumpToEdgeSender*(vm: SequenceDiagramVM; edgeIdx: int) =
  ## Click handler for an edge's sender tail dot.
  let edgeOpt = vm.findLoadedEdge(edgeIdx)
  if edgeOpt.isNone:
    return
  vm.selectedEdgeIndex.val = some(edgeIdx)
  vm.jumpToTarget(edgeOpt.get.sourceJump)

proc jumpToEdgeReceiver*(vm: SequenceDiagramVM; edgeIdx: int; receiverPos: int) =
  ## Click handler for a specific receiver arrowhead on a 1:1 or 1:N edge.
  let edgeOpt = vm.findLoadedEdge(edgeIdx)
  if edgeOpt.isNone:
    return
  let edge = edgeOpt.get
  if receiverPos < 0 or receiverPos >= edge.targetJumps.len:
    return
  vm.selectedEdgeIndex.val = some(edgeIdx)
  vm.jumpToTarget(edge.targetJumps[receiverPos])

proc jumpToSpanStart*(vm: SequenceDiagramVM; edgeIdx: int) =
  ## Click handler for a lifeline activation span's top (`start`) cap.
  let edgeOpt = vm.findLoadedEdge(edgeIdx)
  if edgeOpt.isNone:
    return
  let edge = edgeOpt.get
  vm.selectedEdgeIndex.val = some(edgeIdx)
  if edge.startJump.isSome:
    vm.jumpToTarget(edge.startJump.get)
  else:
    vm.jumpToTarget(edge.sourceJump)

proc jumpToSpanEnd*(vm: SequenceDiagramVM; edgeIdx: int) =
  ## Click handler for a lifeline activation span's bottom (`end`) cap.
  let edgeOpt = vm.findLoadedEdge(edgeIdx)
  if edgeOpt.isNone:
    return
  let edge = edgeOpt.get
  vm.selectedEdgeIndex.val = some(edgeIdx)
  if edge.endJump.isSome:
    vm.jumpToTarget(edge.endJump.get)
  elif edge.startJump.isSome:
    vm.jumpToTarget(edge.startJump.get)
  else:
    vm.jumpToTarget(edge.sourceJump)

proc copyVisibleWindowAsMermaid*(vm: SequenceDiagramVM): string =
  ## Render the currently loaded visible window as bounded Mermaid text and
  ## pass it to `onCopyMermaidProc` when wired by the host.
  if vm.isNil:
    return ""
  result = renderVisibleWindowAsMermaid(vm.participants.val, vm.windowEdges.val)
  if not vm.onCopyMermaidProc.isNil:
    vm.onCopyMermaidProc(result)

proc reset*(vm: SequenceDiagramVM) =
  ## Clear loaded window state when a new session or recording is opened.
  if vm.isNil:
    return
  inc vm.requestGen
  vm.hasLoadedOnce = false
  vm.lastMoveKey = ""
  vm.windowStart.val = 0
  vm.windowEdges.val = @[]
  vm.totalCount.val = 0
  vm.hasMoreBefore.val = false
  vm.hasMoreAfter.val = false
  vm.participants.val = @[]
  vm.topics.val = @[]
  vm.headerCounters.val = @[]
  vm.availableConfigs.val = @[]
  vm.activeConfig.val = ""
  vm.activeConfigDescription.val = ""
  vm.activeCounterId.val = ""
  vm.pendingCounterFocusIndex = none(int)
  vm.playheadIndex.val = none(int)
  vm.selectedEdgeIndex.val = none(int)
  vm.loading.val = false
  vm.errorMessage.val = ""

# ---------------------------------------------------------------------------
# Factory
# ---------------------------------------------------------------------------

proc createSequenceDiagramVM*(store: ReplayDataStore): SequenceDiagramVM =
  ## Construct a passive SequenceDiagramVM (issues zero backend requests on
  ## construction; fetches lazily only when mounted or explicitly requested).
  withViewModel proc(dispose: proc()): SequenceDiagramVM =
    SequenceDiagramVM(
      store: store,
      windowStart: createSignal(0),
      windowEdges: createSignal(newSeq[SequenceEdgeItem]()),
      totalCount: createSignal(0),
      hasMoreBefore: createSignal(false),
      hasMoreAfter: createSignal(false),
      participants: createSignal(newSeq[SequenceParticipantItem]()),
      topics: createSignal(newSeq[SequenceTopicItem]()),
      headerCounters: createSignal(newSeq[SequenceHeaderCounterItem]()),
      availableConfigs: createSignal(newSeq[string]()),
      activeConfig: createSignal(""),
      activeConfigDescription: createSignal(""),
      activeCounterId: createSignal(""),
      playheadIndex: createSignal(none(int)),
      followPlayhead: createSignal(true),
      isLive: createSignal(false),
      activeProcessId: createSignal(""),
      activeTopics: createSignal(newSeq[string]()),
      activeParticipants: createSignal(newSeq[string]()),
      searchQuery: createSignal(""),
      selectedEdgeIndex: createSignal(none(int)),
      viewportHeightPx: createSignal(SequenceRowHeightPx * 14),
      scrollTopPx: createSignal(0),
      loading: createSignal(false),
      errorMessage: createSignal(""),
      fetchCount: createSignal(0),
      syncScrollEnabled: createSignal(true),
      syncScrollAvailable: createSignal(true),
      syncScrollRequest: createSignal(SequenceScrollRequest()),
      pendingCounterFocusIndex: none(int),
      requestGen: 0,
      followingDebugger: false,
      hasLoadedOnce: false,
      lastMoveKey: "",
      disposeProc: dispose,
    )
