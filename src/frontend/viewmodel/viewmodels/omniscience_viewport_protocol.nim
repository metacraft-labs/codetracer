## Demand-Driven Core <-> ViewModel Viewport & Pixel-Budget Protocol for
## Omniscience's Zoomable Loop-Iteration Timeline.
##
## Pure Nim (zero DOM/JS imports — compiles cleanly on C, JS, and WASM).
##
## Design goals:
##   1. Never pull all iterations of a large loop from the core at once.
##      Negotiate exact visible iteration slices for expanded (`ttValues`)
##      loops and exact pixel bucket counts `W = ceil(visibleStripWidthPx)` for
##      condensed (`ttShrinked` / `ttContinuous`) loops.
##   2. Strictly prioritize fetches across 3 priority tiers:
##        - P0 (`ofpUrgentHover`):    On-demand tooltip fetch when hovering an
##                                    uncached pixel/cell — preempts backfill.
##        - P1 (`ofpVisibleScreen`):  Immediate visible screen cells & pixel
##                                    buckets required to render the viewport.
##        - P2 (`ofpTooltipBackfill`): Idle background chunked prefetch of
##                                    tooltip values radiating outward from the
##                                    active/hovered iteration.
##   3. Epoch-based cancellation: any scroll, zoom, or Fit/focus change bumps
##      `viewportEpoch`, immediately cancelling stale P1/P2 requests while
##      preserving valid cached values for instant reuse.

import std/[algorithm, math, tables]
import ./flow_layout

type
  OmniscienceFetchPriority* = enum
    ofpUrgentHover = 0     ## P0: User hovered an uncached pixel/cell -> fetch NOW
    ofpVisibleScreen = 1   ## P1: Visible cells or pixel-budgeted strips on screen
    ofpTooltipBackfill = 2 ## P2: Idle background backfill for tooltip readiness

  OmniscienceLoopBudgetKind* = enum
    olbExactSlice   ## Expanded loop (`ttValues`): fetch exact visible iterations
    olbPixelBuckets ## Condensed loop (`ttShrinked`/`ttContinuous`): fetch W buckets

  OmniscienceLoopViewportBudget* = object
    loopId*: int
    tier*: TimelineTier
    kind*: OmniscienceLoopBudgetKind
    firstIter*: int         ## Inclusive first iteration intersecting viewport
    lastIter*: int          ## Inclusive last iteration intersecting viewport
    pixelBucketCount*: int  ## Exact pixel budget W for condensed strips (0 for exact)
    stripWidthPx*: float
    activeIteration*: int

  OmniscienceViewportPlan* = object
    epoch*: int
    firstVisibleLine*: int
    lastVisibleLine*: int
    scrollLeftPx*: float
    viewportWidthPx*: float
    budgets*: seq[OmniscienceLoopViewportBudget]

  OmniscienceCellKey* = object
    loopId*: int
    line*: int
    varName*: string
    iteration*: int

  OmniscienceCachedCell* = object
    key*: OmniscienceCellKey
    value*: string
    beforeText*: string
    afterText*: string
    changed*: bool
    branchState*: TimelineBranchState

  OmnisciencePixelBucket* = object
    bucketIndex*: int
    iterStart*: int
    iterEnd*: int
    representativeIter*: int
    branchState*: TimelineBranchState
    anyChanged*: bool
    intensity*: float

  OmniscienceFetchKind* = enum
    ofkCellValue
    ofkPixelBuckets

  OmniscienceFetchRequest* = object
    priority*: OmniscienceFetchPriority
    epoch*: int
    kind*: OmniscienceFetchKind
    loopId*: int
    line*: int
    varName*: string
    iterStart*: int
    iterEnd*: int
    pixelBucketCount*: int

  OmniscienceTooltipLookup* = object
    hitCache*: bool
    pending*: bool
    cell*: OmniscienceCachedCell
    representativeIter*: int

  OmniscienceProtocolStats* = object
    cacheHits*: int
    cacheMisses*: int
    urgentHoverRequests*: int
    visibleScreenRequests*: int
    backfillRequests*: int
    cancelledRequests*: int
    deliveredCells*: int
    deliveredBuckets*: int

  OmniscienceViewportProtocol* = object
    viewportEpoch*: int
    maxCacheEntries*: int
    lastPlan*: OmniscienceViewportPlan
    cellCache*: Table[OmniscienceCellKey, OmniscienceCachedCell]
    cacheOrder*: seq[OmniscienceCellKey]
    bucketCache*: Table[tuple[loopId, widthBuckets: int], seq[OmnisciencePixelBucket]]
    pendingQueue*: seq[OmniscienceFetchRequest]
    stats*: OmniscienceProtocolStats

const
  DefaultOverscanIters* = 2
  DefaultMaxPixelBuckets* = 1024
  DefaultMaxCacheEntries* = 4096

func initOmniscienceViewportProtocol*(
    maxCacheEntries = DefaultMaxCacheEntries): OmniscienceViewportProtocol =
  OmniscienceViewportProtocol(
    viewportEpoch: 0,
    maxCacheEntries: max(64, maxCacheEntries),
    cellCache: initTable[OmniscienceCellKey, OmniscienceCachedCell](),
    cacheOrder: @[],
    bucketCache: initTable[tuple[loopId, widthBuckets: int], seq[OmnisciencePixelBucket]](),
    pendingQueue: @[])

func negotiateOmniscienceViewport*(
    plan: FlowMultilineLoopTablePlan;
    firstVisibleLine, lastVisibleLine: int;
    scrollLeftPx, viewportWidthPx: float;
    activeIterations: Table[int, int];
    epoch: int = 1;
    overscanIters: int = DefaultOverscanIters;
    maxPixelBuckets: int = DefaultMaxPixelBuckets): OmniscienceViewportPlan =
  ## Negotiate the minimal exact data budget needed from the Core for the
  ## currently visible lines and horizontal viewport:
  ## - Expanded (`ttValues`) loops ask ONLY for `[firstIter..lastIter]` + overscan.
  ## - Condensed (`ttShrinked`/`ttContinuous`) loops ask for `W = ceil(visiblePx)`
  ##   pixel buckets rather than raw per-iteration payloads.
  result = OmniscienceViewportPlan(
    epoch: epoch,
    firstVisibleLine: firstVisibleLine,
    lastVisibleLine: lastVisibleLine,
    scrollLeftPx: max(0.0, scrollLeftPx),
    viewportWidthPx: max(1.0, viewportWidthPx),
    budgets: @[])

  let viewStart = max(0.0, scrollLeftPx)
  let viewEnd = viewStart + max(1.0, viewportWidthPx)

  for tr in plan.timeline.tracks:
    if tr.iterationCount <= 0:
      continue
    # Skip loops completely outside the vertical viewport.
    if tr.lastLine < firstVisibleLine or tr.firstLine > lastVisibleLine:
      continue
    let trackStart = tr.xPx
    let trackEnd = tr.xPx + tr.totalWidthPx
    let vpW = max(1.0, viewportWidthPx)
    # Clamp per-track scroll offset to this track's own horizontal extent so
    # scrolling an overflowing focused loop never scrolls a shorter sibling
    # loop out of view or collapses its pixel budget to 1 bucket.
    let maxTrackScroll = max(0.0, tr.totalWidthPx - vpW)
    let trackScroll =
      if tr.totalWidthPx > vpW + 2.0: clamp(viewStart, 0.0, maxTrackScroll)
      else: 0.0
    let visStart = max(trackStart, trackScroll)
    let visEnd = min(trackEnd, trackScroll + vpW)
    let visWidth = max(0.0, visEnd - visStart)
    let colW = max(1e-6, tr.columnWidthPx)
    let activeIter = clamp(
      activeIterations.getOrDefault(tr.loopId, 0),
      0, max(0, tr.iterationCount - 1))

    if tr.tier == ttValues:
      var fIter = int(floor((visStart - trackStart) / colW)) - overscanIters
      var lIter = int(floor((max(visStart, visEnd - 0.001) - trackStart) / colW)) + overscanIters
      fIter = clamp(fIter, 0, tr.iterationCount - 1)
      lIter = clamp(lIter, fIter, tr.iterationCount - 1)
      result.budgets.add(OmniscienceLoopViewportBudget(
        loopId: tr.loopId,
        tier: tr.tier,
        kind: olbExactSlice,
        firstIter: fIter,
        lastIter: lIter,
        pixelBucketCount: 0,
        stripWidthPx: visWidth,
        activeIteration: activeIter))
    else:
      let rawBuckets = int(ceil(max(1.0, min(tr.totalWidthPx, max(visWidth, 1.0)))))
      let bucketCount = clamp(rawBuckets, 1, min(max(1, tr.iterationCount), maxPixelBuckets))
      let fIter = clamp(int(floor((visStart - trackStart) / colW)), 0, tr.iterationCount - 1)
      let lIter = clamp(int(floor((max(visStart, visEnd - 0.001) - trackStart) / colW)),
                        fIter, tr.iterationCount - 1)
      result.budgets.add(OmniscienceLoopViewportBudget(
        loopId: tr.loopId,
        tier: tr.tier,
        kind: olbPixelBuckets,
        firstIter: fIter,
        lastIter: lIter,
        pixelBucketCount: bucketCount,
        stripWidthPx: max(1.0, min(tr.totalWidthPx, visWidth)),
        activeIteration: activeIter))

func buildPixelBucketsFromLoop*(
    spec: TimelineLoopSpec;
    bucketCount: int;
    firstIter: int = 0;
    lastIter: int = -1): seq[OmnisciencePixelBucket] =
  ## Reference Core-side aggregation: condense `[firstIter..lastIter]` into
  ## exactly `W = bucketCount` pixel buckets (`O(W)` payload over the wire).
  let totalIters = spec.iterationCount
  if totalIters <= 0 or bucketCount <= 0:
    return @[]
  let lo = clamp(firstIter, 0, totalIters - 1)
  let hi = if lastIter < 0: totalIters - 1 else: clamp(lastIter, lo, totalIters - 1)
  let span = hi - lo + 1
  let w = clamp(bucketCount, 1, span)
  result = newSeqOfCap[OmnisciencePixelBucket](w)

  for b in 0 ..< w:
    let bStart = lo + (b * span) div w
    let bEnd = max(bStart, lo + ((b + 1) * span) div w - 1)
    let repIter = (bStart + bEnd) div 2
    var bestState = tbsNeutral
    var anyChanged = false
    var peakIntensity = 0.25

    for it in bStart .. bEnd:
      let st =
        if it < spec.perIterationBranchState.len: spec.perIterationBranchState[it]
        else: tbsNeutral
      # Priority order: Warning > Taken > NotTaken > Neutral
      if st == tbsWarning:
        bestState = tbsWarning
      elif st == tbsTaken and bestState != tbsWarning:
        bestState = tbsTaken
      elif st == tbsNotTaken and bestState == tbsNeutral:
        bestState = tbsNotTaken
      if it < spec.perIterationValues.len:
        for v in spec.perIterationValues[it]:
          if v.changed:
            anyChanged = true
            break
      let baseI =
        case st
        of tbsWarning: 0.95
        of tbsTaken: 0.72
        of tbsNotTaken: 0.30
        of tbsNeutral: 0.45
      let candI = clamp(baseI + (if anyChanged: 0.14 else: 0.0), 0.15, 1.0)
      if candI > peakIntensity:
        peakIntensity = candI

    result.add(OmnisciencePixelBucket(
      bucketIndex: b,
      iterStart: bStart,
      iterEnd: bEnd,
      representativeIter: repIter,
      branchState: bestState,
      anyChanged: anyChanged,
      intensity: peakIntensity))

proc enqueueUnique(proto: var OmniscienceViewportProtocol; req: OmniscienceFetchRequest) =
  for i in 0 ..< proto.pendingQueue.len:
    let ex = proto.pendingQueue[i]
    if ex.kind == req.kind and ex.loopId == req.loopId and
       ex.line == req.line and ex.varName == req.varName and
       ex.iterStart == req.iterStart and ex.iterEnd == req.iterEnd and
       ex.pixelBucketCount == req.pixelBucketCount:
      # Upgrade priority if a higher-priority request asks for the same data.
      if ord(req.priority) < ord(ex.priority):
        proto.pendingQueue[i].priority = req.priority
        proto.pendingQueue[i].epoch = req.epoch
      return
  proto.pendingQueue.add(req)
  case req.priority
  of ofpUrgentHover: inc proto.stats.urgentHoverRequests
  of ofpVisibleScreen: inc proto.stats.visibleScreenRequests
  of ofpTooltipBackfill: inc proto.stats.backfillRequests

proc syncViewport*(
    proto: var OmniscienceViewportProtocol;
    plan: FlowMultilineLoopTablePlan;
    firstVisibleLine, lastVisibleLine: int;
    scrollLeftPx, viewportWidthPx: float;
    activeIterations: Table[int, int];
    backfillRadius: int = 8) =
  ## Re-negotiate viewport budgets after scroll, zoom, or Fit/focus change.
  ## Cancels stale P1/P2 requests from older epochs while keeping valid cache.
  inc proto.viewportEpoch
  let epoch = proto.viewportEpoch

  # Cancel any queued requests from older epochs (P0 urgent hovers are re-evaluated
  # by the pointer; stale P1/P2 work is dropped immediately).
  var kept: seq[OmniscienceFetchRequest] = @[]
  for q in proto.pendingQueue:
    if q.epoch == epoch:
      kept.add(q)
    else:
      inc proto.stats.cancelledRequests
  proto.pendingQueue = kept

  let vp = negotiateOmniscienceViewport(
    plan, firstVisibleLine, lastVisibleLine,
    scrollLeftPx, viewportWidthPx, activeIterations, epoch = epoch)
  proto.lastPlan = vp

  # Map loopId -> visible (line, varName) pairs.
  var loopRows = initTable[int, seq[tuple[line: int, varName: string]]]()
  for linePlan in plan.lines:
    if linePlan.line < firstVisibleLine or linePlan.line > lastVisibleLine:
      continue
    for row in linePlan.rows:
      if not loopRows.hasKey(row.loopId):
        loopRows[row.loopId] = @[]
      loopRows[row.loopId].add((linePlan.line, row.name))

  # Enqueue Priority 1 (Immediate Visible Screen) first.
  for b in vp.budgets:
    let rows = loopRows.getOrDefault(b.loopId, @[])
    if b.kind == olbExactSlice:
      for r in rows:
        for it in b.firstIter .. b.lastIter:
          let key = OmniscienceCellKey(
            loopId: b.loopId, line: r.line, varName: r.varName, iteration: it)
          if not proto.cellCache.hasKey(key):
            proto.enqueueUnique(OmniscienceFetchRequest(
              priority: ofpVisibleScreen,
              epoch: epoch,
              kind: ofkCellValue,
              loopId: b.loopId,
              line: r.line,
              varName: r.varName,
              iterStart: it,
              iterEnd: it))
    else:
      let bKey = (b.loopId, b.pixelBucketCount)
      if not proto.bucketCache.hasKey(bKey):
        proto.enqueueUnique(OmniscienceFetchRequest(
          priority: ofpVisibleScreen,
          epoch: epoch,
          kind: ofkPixelBuckets,
          loopId: b.loopId,
          iterStart: b.firstIter,
          iterEnd: b.lastIter,
          pixelBucketCount: b.pixelBucketCount))
      # Always make sure the active iteration's values are P1 ready too.
      for r in rows:
        let actKey = OmniscienceCellKey(
          loopId: b.loopId, line: r.line, varName: r.varName,
          iteration: b.activeIteration)
        if not proto.cellCache.hasKey(actKey):
          proto.enqueueUnique(OmniscienceFetchRequest(
            priority: ofpVisibleScreen,
            epoch: epoch,
            kind: ofkCellValue,
            loopId: b.loopId,
            line: r.line,
            varName: r.varName,
            iterStart: b.activeIteration,
            iterEnd: b.activeIteration))

  # Enqueue Priority 2 (Background Tooltip Backfill) radiating outward from
  # each condensed loop's active iteration so tooltips open instantaneously.
  for b in vp.budgets:
    if b.kind != olbPixelBuckets:
      continue
    let rows = loopRows.getOrDefault(b.loopId, @[])
    for delta in 1 .. backfillRadius:
      for sign in [-1, 1]:
        let cand = b.activeIteration + sign * delta
        if cand < b.firstIter or cand > b.lastIter:
          continue
        for r in rows:
          let key = OmniscienceCellKey(
            loopId: b.loopId, line: r.line, varName: r.varName, iteration: cand)
          if not proto.cellCache.hasKey(key):
            proto.enqueueUnique(OmniscienceFetchRequest(
              priority: ofpTooltipBackfill,
              epoch: epoch,
              kind: ofkCellValue,
              loopId: b.loopId,
              line: r.line,
              varName: r.varName,
              iterStart: cand,
              iterEnd: cand))

proc lookupOrRequestHoverTooltip*(
    proto: var OmniscienceViewportProtocol;
    loopId, line: int;
    varName: string;
    iteration: int): OmniscienceTooltipLookup =
  ## Look up an exact tooltip cell from cache; on a cache miss, immediately
  ## enqueue a Priority 0 (`ofpUrgentHover`) on-demand fetch that preempts
  ## all visible/backfill work.
  let key = OmniscienceCellKey(
    loopId: loopId, line: line, varName: varName, iteration: iteration)
  if proto.cellCache.hasKey(key):
    inc proto.stats.cacheHits
    return OmniscienceTooltipLookup(
      hitCache: true,
      pending: false,
      cell: proto.cellCache[key],
      representativeIter: iteration)

  inc proto.stats.cacheMisses
  proto.enqueueUnique(OmniscienceFetchRequest(
    priority: ofpUrgentHover,
    epoch: proto.viewportEpoch,
    kind: ofkCellValue,
    loopId: loopId,
    line: line,
    varName: varName,
    iterStart: iteration,
    iterEnd: iteration))
  OmniscienceTooltipLookup(
    hitCache: false,
    pending: true,
    representativeIter: iteration)

proc nextFetchBatch*(
    proto: var OmniscienceViewportProtocol;
    maxRequests: int = 8): seq[OmniscienceFetchRequest] =
  ## Pop up to `maxRequests` highest-priority pending requests (P0 -> P1 -> P2).
  if proto.pendingQueue.len == 0 or maxRequests <= 0:
    return @[]
  # Stable sort by priority ascending (0 = UrgentHover, 1 = Visible, 2 = Backfill).
  proto.pendingQueue.sort(proc(a, b: OmniscienceFetchRequest): int =
    cmp(ord(a.priority), ord(b.priority)))
  let take = min(maxRequests, proto.pendingQueue.len)
  result = proto.pendingQueue[0 ..< take]
  if take < proto.pendingQueue.len:
    proto.pendingQueue = proto.pendingQueue[take .. ^1]
  else:
    proto.pendingQueue = @[]

proc putCachedCell*(
    proto: var OmniscienceViewportProtocol;
    cell: OmniscienceCachedCell) =
  if not proto.cellCache.hasKey(cell.key):
    proto.cacheOrder.add(cell.key)
  proto.cellCache[cell.key] = cell
  inc proto.stats.deliveredCells
  while proto.cacheOrder.len > proto.maxCacheEntries:
    let evictKey = proto.cacheOrder[0]
    proto.cacheOrder.delete(0)
    proto.cellCache.del(evictKey)

proc deliverBuckets*(
    proto: var OmniscienceViewportProtocol;
    loopId, widthBuckets: int;
    buckets: seq[OmnisciencePixelBucket]) =
  proto.bucketCache[(loopId, widthBuckets)] = buckets
  proto.stats.deliveredBuckets += buckets.len

proc fulfillFromSpecs*(
    proto: var OmniscienceViewportProtocol;
    specs: openArray[TimelineLoopSpec];
    batch: openArray[OmniscienceFetchRequest]) =
  ## Local/in-memory Core simulator: satisfies a batch of protocol requests
  ## directly from `TimelineLoopSpec` fixtures (used by IsoNim Editor stories
  ## and headless tests with the exact same async/chunked delivery path).
  for req in batch:
    var matchedIdx = -1
    for i, sp in specs:
      if sp.loopId == req.loopId:
        matchedIdx = i
        break
    if matchedIdx < 0:
      continue
    let sp = specs[matchedIdx]
    case req.kind
    of ofkPixelBuckets:
      let buckets = buildPixelBucketsFromLoop(
        sp, req.pixelBucketCount, req.iterStart, req.iterEnd)
      proto.deliverBuckets(req.loopId, req.pixelBucketCount, buckets)
    of ofkCellValue:
      for it in req.iterStart .. req.iterEnd:
        if it < 0 or it >= sp.iterationCount:
          continue
        let br =
          if it < sp.perIterationBranchState.len: sp.perIterationBranchState[it]
          else: tbsNeutral
        var foundVal = TimelineIterValue(name: req.varName, line: req.line)
        if it < sp.perIterationValues.len:
          for cand in sp.perIterationValues[it]:
            if cand.name == req.varName and (req.line <= 0 or cand.line == req.line):
              foundVal = cand
              break
        proto.putCachedCell(OmniscienceCachedCell(
          key: OmniscienceCellKey(
            loopId: req.loopId, line: req.line,
            varName: req.varName, iteration: it),
          value: foundVal.value,
          beforeText: foundVal.beforeText,
          afterText: foundVal.afterText,
          changed: foundVal.changed,
          branchState: br))
