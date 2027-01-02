## Headless unit tests for `omniscience_viewport_protocol.nim` (C + JS).
## Verifies viewport pixel-budget negotiation, 3-tier priority ordering
## (P0 urgent hover preempting P1 visible & P2 backfill), what a new viewport
## replaces, and cache-hit behavior.

import std/[tables, unittest]
import ../../viewmodels/[flow_layout, omniscience_viewport_protocol]

proc makeStressLoops(): tuple[sourceLines: seq[string], loops: seq[TimelineLoopSpec]] =
  let src = @[
    "pub fn verify() {",
    "  for b in 0..4 {",
    "    let cap = caps[b];",
    "    for i in 0..10000 {",
    "      let deb = amt + fee;",
    "    }",
    "  }",
    "}",
  ]
  var outerVals: seq[seq[TimelineIterValue]] = @[]
  var outerBr: seq[TimelineBranchState] = @[]
  for b in 0 ..< 4:
    outerVals.add(@[
      TimelineIterValue(name: "b", value: $b, line: 2),
      TimelineIterValue(name: "cap", value: $(500 - b * 20), line: 3),
    ])
    outerBr.add(tbsTaken)

  var innerVals: seq[seq[TimelineIterValue]] = @[]
  var innerBr: seq[TimelineBranchState] = @[]
  for k in 0 ..< 256:
    innerVals.add(@[
      TimelineIterValue(name: "i", value: $(k mod 64), line: 4),
      TimelineIterValue(name: "deb", value: $(10 + (k mod 40)), changed: (k mod 7) == 0, line: 5),
    ])
    innerBr.add(if (k mod 11) == 0: tbsWarning else: tbsTaken)

  let loops = @[
    TimelineLoopSpec(
      loopId: 1, parentLoopId: -1, label: "for b in 0..4",
      firstLine: 2, lastLine: 7, iterationCount: 4,
      perIterationValues: outerVals, perIterationBranchState: outerBr),
    TimelineLoopSpec(
      loopId: 2, parentLoopId: 1, label: "for i in 0..256",
      firstLine: 4, lastLine: 6, iterationCount: 256,
      perIterationValues: innerVals, perIterationBranchState: innerBr),
  ]
  (src, loops)

suite "Omniscience Viewport & Pixel-Budget Protocol":
  test "negotiates exact slice for expanded loop and W pixel buckets for condensed loop":
    let (src, loops) = makeStressLoops()
    let plan = computeMultilineLoopTableLayout(
      src, loops, focusedLoopId = 1, zoomScale = 1.0,
      editorContentWidthPx = 720.0, charWidthPx = 8.4)
    var active = {1: 1, 2: 20}.toTable
    let vp = negotiateOmniscienceViewport(
      plan, firstVisibleLine = 1, lastVisibleLine = 8,
      scrollLeftPx = 0.0, viewportWidthPx = 320.0, activeIterations = active)
    check vp.budgets.len == 2
    check vp.budgets[0].loopId == 1
    check vp.budgets[0].kind == olbExactSlice
    check vp.budgets[0].pixelBucketCount == 0
    check vp.budgets[1].loopId == 2
    check vp.budgets[1].kind == olbPixelBuckets
    check vp.budgets[1].pixelBucketCount > 0
    check vp.budgets[1].pixelBucketCount <= 256

  test "P0 urgent hover preempts P1 visible and P2 background backfill":
    let (src, loops) = makeStressLoops()
    let plan = computeMultilineLoopTableLayout(
      src, loops, focusedLoopId = 1, zoomScale = 1.0,
      editorContentWidthPx = 720.0, charWidthPx = 8.4)
    var proto = initOmniscienceViewportProtocol()
    let active = {1: 0, 2: 10}.toTable
    proto.syncViewport(plan, 1, 8, 0.0, 320.0, active, backfillRadius = 4)
    check proto.pendingQueue.len > 0

    # Hover an uncached iteration far from active (iter 199).
    let miss = proto.lookupOrRequestHoverTooltip(2, 5, "deb", 199)
    check not miss.hitCache
    check miss.pending

    # Next batch MUST return the P0 urgent hover first!
    let batch1 = proto.nextFetchBatch(maxRequests = 1)
    check batch1.len == 1
    check batch1[0].priority == ofpUrgentHover
    check batch1[0].loopId == 2
    check batch1[0].iterStart == 199

    # Fulfill from specs -> subsequent hover is an instant cache hit!
    proto.fulfillFromSpecs(loops, batch1)
    let hit = proto.lookupOrRequestHoverTooltip(2, 5, "deb", 199)
    check hit.hitCache
    check not hit.pending
    check hit.cell.value == $(10 + (199 mod 40))

  test "scroll or zoom replaces the requests the old viewport queued":
    let (src, loops) = makeStressLoops()
    let plan = computeMultilineLoopTableLayout(
      src, loops, focusedLoopId = 1, zoomScale = 1.0,
      editorContentWidthPx = 720.0, charWidthPx = 8.4)
    var proto = initOmniscienceViewportProtocol()
    let active = {1: 0, 2: 10}.toTable
    proto.syncViewport(plan, 1, 8, 0.0, 320.0, active, backfillRadius = 6)
    let queuedBefore = proto.pendingQueue.len
    check queuedBefore > 0
    # A hover on an uncached cell queues a P0 request for the old viewport.
    discard proto.lookupOrRequestHoverTooltip(2, 0, "v", 200)
    check proto.pendingQueue.len == queuedBefore + 1

    # Zoom / focus change -> every request still queued is dropped and
    # counted; what is queued now is what the new viewport asked for.
    proto.syncViewport(plan, 1, 8, 120.0, 320.0, {1: 2, 2: 40}.toTable, backfillRadius = 6)
    check proto.stats.cancelledRequests == queuedBefore + 1
    var fresh = initOmniscienceViewportProtocol()
    fresh.syncViewport(plan, 1, 8, 120.0, 320.0, {1: 2, 2: 40}.toTable, backfillRadius = 6)
    check proto.pendingQueue == fresh.pendingQueue
    check proto.lastPlan == fresh.lastPlan

  test "pixel bucket builder condenses 256 iterations into exact W buckets":
    let (_, loops) = makeStressLoops()
    let buckets = buildPixelBucketsFromLoop(loops[1], bucketCount = 64)
    check buckets.len == 64
    check buckets[0].iterStart == 0
    check buckets[^1].iterEnd == 255
    # Verify warning state propagates into any bucket containing a multiple of 11.
    var sawWarning = false
    for b in buckets:
      if b.branchState == tbsWarning:
        sawWarning = true
        break
    check sawWarning

  test "scrolling an overflowing loop preserves full pixel buckets on un-scrolled sibling loops":
    let (src, baseLoops) = makeStressLoops()
    var loops = baseLoops
    # Add an independent non-overflowing sibling loop (loop 3) on lines 9..10
    var sibVals: seq[seq[TimelineIterValue]] = @[]
    var sibBr: seq[TimelineBranchState] = @[]
    for s in 0 ..< 48:
      sibVals.add(@[TimelineIterValue(name: "step", value: $s, line: 9)])
      sibBr.add(if (s mod 15) == 0: tbsWarning else: tbsTaken)
    loops.add(TimelineLoopSpec(
      loopId: 3, parentLoopId: -1, label: "for step in 0..48",
      firstLine: 9, lastLine: 10, iterationCount: 48,
      perIterationValues: sibVals, perIterationBranchState: sibBr))
    let srcWithSib = src & @["  for step in 0..48 {", "    let h = step * 3;"]
    # Each top-level loop scales on its own (`TimelineRootFocus`); left at
    # its default, the sibling would be legible values and as wide as the
    # focused loop. Zoomed out on its own root it is the condensed strip
    # this case is about: an ideal column of 72..132 px (`minLegiblePx` 68)
    # at 0.05 is 3.6..6.6 px, under `minShrinkPx` 14, so `ttContinuous`,
    # and 48 columns are 173..317 px, at least one pixel per iteration.
    let plan = computeMultilineLoopTableLayout(
      srcWithSib, loops, focusedLoopId = 2, zoomScale = 1.0,
      editorContentWidthPx = 720.0, charWidthPx = 8.4,
      rootFocuses = @[TimelineRootFocus(rootLoopId: 3, focusedLoopId: 3,
                                        zoomScale: 0.05)])
    # Scroll focused loop 2 far right (scrollLeftPx = 1200.0) past sibling's 300px strip
    let vpPlan = negotiateOmniscienceViewport(
      plan, firstVisibleLine = 1, lastVisibleLine = 10,
      scrollLeftPx = 1200.0, viewportWidthPx = 300.0,
      activeIterations = {1: 0, 2: 20, 3: 4}.toTable)
    var foundSib = false
    for b in vpPlan.budgets:
      if b.loopId == 3:
        foundSib = true
        check b.tier == ttContinuous
        check b.pixelBucketCount == 48
    check foundSib
