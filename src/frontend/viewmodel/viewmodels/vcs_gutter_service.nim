## viewmodels/vcs_gutter_service.nim — Asynchronous, incremental, non-blocking
## Git / VCS line-diff gutter service (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Design invariants:
## 1. **Never blocks the editor thread.** All external git / baseline reads go
##    through an asynchronous callback provider (`VcsBaselineProvider`) with
##    debouncing and generation-stamped cancellation. Synchronous git calls are
##    strictly forbidden here.
## 2. **Instant live edit line-shift tracking.** Every keystroke or line
##    insertion/deletion immediately shifts existing hunks in O(hunks) and
##    records optimistic added/modified marks so the gutter never freezes or
##    jumps backward while an async diff is in flight.
## 3. **Generation-stamped stale-response drop.** Responses carrying a
##    `documentVersion` older than the current buffer version are silently
##    dropped and counted (`staleResponsesDropped`), preventing out-of-order
##    flicker.
## 4. **Canonical git diff -U0 semantics.** Both the in-memory Myers line differ
##    (`computeLineDiffHunks`) and the unified-diff parser
##    (`parseUnifiedDiffHunks`) classify hunks identically:
##    - `oldCount == 0, newCount > 0` -> `vlcAdded`
##    - `oldCount > 0, newCount > 0`  -> `vlcModified`
##    - `oldCount > 0, newCount == 0` -> `vlcDeletedBelow` (or `vlcDeletedAbove` at top)
## 5. **Pure Nim (C and JS backends).** No threads, no DOM, no filesystem.

import std/[algorithm, strutils, tables]
import ./editor_chrome_settings

type
  VcsLineChangeKind* = enum
    vlcNone = "none"
    vlcAdded = "added"
    vlcModified = "modified"
    vlcDeletedAbove = "deleted-above"
    vlcDeletedBelow = "deleted-below"

  VcsDiffHunk* = object
    kind*: VcsLineChangeKind
    startLine*: int
      ## 1-based inclusive start line in the current buffer.
      ## For `vlcDeletedBelow`, this is the line directly above the deletion
      ## seam (`>= 1`). For `vlcDeletedAbove`, this is `1` (top-of-file seam).
    endLine*: int
      ## 1-based inclusive end line in the current buffer (`>= startLine`).
    oldStart*: int
      ## 1-based start line in HEAD baseline (0 when inserted at top).
    oldCount*: int
      ## Number of lines removed/replaced from HEAD baseline.
    newStart*: int
      ## 1-based start line in current buffer (0 when deleted at top).
    newCount*: int
      ## Number of lines added/replaced in current buffer.

  VcsDiffRequest* = object
    filePath*: string
    documentVersion*: uint64
    currentText*: string
    viewportFirstLine*: int
    viewportLastLine*: int
    needBaseline*: bool

  VcsDiffResponseKind* = enum
    vdrHunks
      ## Provider computed hunks directly (e.g. from `git diff -U0` or worker).
    vdrBaselineText
      ## Provider fetched the HEAD blob text; service computes incremental diff.
    vdrNotTracked
      ## File is untracked or outside a git repo (clears marks cleanly).
    vdrError
      ## Provider failed/timed out; preserve graceful degradation state.

  VcsDiffResponse* = object
    filePath*: string
    documentVersion*: uint64
    kind*: VcsDiffResponseKind
    hunks*: seq[VcsDiffHunk]
    baselineText*: string
    errorMessage*: string

  VcsDiffCallback* = proc(resp: VcsDiffResponse) {.closure.}
  VcsDiffProvider* = proc(req: VcsDiffRequest; onDone: VcsDiffCallback) {.closure.}
    ## Non-blocking provider interface. Must NOT block the caller.

  VcsGutterObserver* = proc() {.closure.}

  VcsGutterService* = ref object
    filePath*: string
    documentVersion*: uint64
    syncedVersion*: uint64
    currentLines*: seq[string]
    currentText*: string
    baselineLines*: seq[string]
    hasBaseline*: bool
    hunks*: seq[VcsDiffHunk]
    lineMarks*: Table[int, OverviewMarkerKind]
    lineMarksDirty: bool
    viewportFirstLine*: int
    viewportLastLine*: int
    debounceMs*: int64
    pendingDebounce*: bool
    debounceDeadlineMs*: int64
    inFlight*: bool
    inFlightVersion*: uint64
    queuedAfterInFlight*: bool
    degradedReason*: string
    provider*: VcsDiffProvider
    onChange*: VcsGutterObserver
    # Observability counters for headless verification & diagnostics
    requestsDispatched*: int
    completedDiffs*: int
    staleResponsesDropped*: int
    liveShiftEdits*: int

const
  DefaultVcsDebounceMs* = 120'i64
  MaxMyersEditDistance* = 2048
    ## Guard against pathological O(D^2) blowup on huge binary/minified diffs:
    ## if two regions differ by more than this many lines, fall back cleanly in
    ## O(N) to a single replacement hunk without ever stalling the UI.

func toOverviewMarkerKind*(kind: VcsLineChangeKind): OverviewMarkerKind =
  case kind
  of vlcAdded: omGitAdded
  of vlcModified: omGitModified
  of vlcDeletedAbove, vlcDeletedBelow: omGitDeleted
  of vlcNone: omCursor

func toVcsKindStr*(kind: VcsLineChangeKind): string =
  case kind
  of vlcAdded: "added"
  of vlcModified: "modified"
  of vlcDeletedAbove, vlcDeletedBelow: "deleted"
  of vlcNone: ""

func splitDocumentLines*(text: string): seq[string] =
  ## Split document text into lines matching git's line counting: a single
  ## trailing LF does not create a phantom empty line, while an empty document
  ## has 0 lines.
  if text.len == 0:
    return @[]
  var s = text
  if s.endsWith("\r\n"):
    s.setLen(s.len - 2)
  elif s.endsWith("\n"):
    s.setLen(s.len - 1)
  result = s.splitLines()

func normalizeHunks(hunks: seq[VcsDiffHunk]): seq[VcsDiffHunk] =
  ## Sort hunks by startLine and merge adjacent identical added/modified spans.
  if hunks.len == 0: return @[]
  var isSorted = true
  for i in 1 ..< hunks.len:
    let a = hunks[i - 1]
    let b = hunks[i]
    if a.startLine > b.startLine or
       (a.startLine == b.startLine and a.endLine > b.endLine):
      isSorted = false
      break
  var sorted = hunks
  if not isSorted:
    sorted.sort proc(a, b: VcsDiffHunk): int =
      result = cmp(a.startLine, b.startLine)
      if result == 0:
        result = cmp(a.endLine, b.endLine)
      if result == 0:
        result = cmp(ord(a.kind), ord(b.kind))
  result = newSeqOfCap[VcsDiffHunk](sorted.len)
  for h in sorted:
    if h.kind == vlcNone: continue
    if result.len > 0 and result[^1].kind == h.kind and
       h.kind in {vlcAdded, vlcModified} and
       h.startLine <= result[^1].endLine + 1:
      result[^1].endLine = max(result[^1].endLine, h.endLine)
      result[^1].newCount = result[^1].endLine - result[^1].startLine + 1
      result[^1].oldCount += h.oldCount
    else:
      result.add h

# ---------------------------------------------------------------------------
# Pure Myers O(ND) Line Hunk Differ (matches `git diff -U0`)
# ---------------------------------------------------------------------------

type
  EditOpKind = enum
    eokEqual
    eokDelete
    eokInsert

  EditOp = object
    kind: EditOpKind
    oldIdx: int
    newIdx: int

proc myersEditScript(a, b: openArray[string]; maxD: int): tuple[ok: bool; ops: seq[EditOp]] =
  ## Standard Eugene W. Myers O(ND) shortest edit script over line slices.
  ## Returns `(false, @[])` if edit distance exceeds `maxD`.
  let n = a.len
  let m = b.len
  let limit = min(maxD, n + m)
  let offset = limit
  var v = newSeq[int](2 * limit + 1)
  var trace: seq[seq[int]] = @[]
  var foundD = -1

  for d in 0 .. limit:
    trace.add v
    var k = -d
    while k <= d:
      var x: int
      if k == -d or (k != d and v[offset + k - 1] < v[offset + k + 1]):
        x = v[offset + k + 1]
      else:
        x = v[offset + k - 1] + 1
      var y = x - k
      while x < n and y < m and a[x] == b[y]:
        inc x
        inc y
      v[offset + k] = x
      if x >= n and y >= m:
        foundD = d
        break
      k += 2
    if foundD >= 0:
      break

  if foundD < 0:
    return (false, @[])

  # Backtrack from (n, m) to (0, 0).
  var revOps: seq[EditOp] = @[]
  var x = n
  var y = m
  for d in countdown(foundD, 1):
    let prev = trace[d]
    let k = x - y
    var prevK: int
    if k == -d or (k != d and prev[offset + k - 1] < prev[offset + k + 1]):
      prevK = k + 1
    else:
      prevK = k - 1
    let prevX = prev[offset + prevK]
    let prevY = prevX - prevK
    while x > prevX and y > prevY:
      dec x
      dec y
      revOps.add EditOp(kind: eokEqual, oldIdx: x, newIdx: y)
    if x == prevX:
      dec y
      revOps.add EditOp(kind: eokInsert, oldIdx: x, newIdx: y)
    else:
      dec x
      revOps.add EditOp(kind: eokDelete, oldIdx: x, newIdx: y)
  while x > 0 and y > 0:
    dec x
    dec y
    revOps.add EditOp(kind: eokEqual, oldIdx: x, newIdx: y)
  revOps.reverse()
  (true, revOps)

proc computeLineDiffHunks*(baseLines, currentLines: openArray[string]): seq[VcsDiffHunk] =
  ## Compute exact 1-based VCS gutter hunks comparing `baseLines` (HEAD) against
  ## `currentLines` (live buffer). Matches `git diff -U0` hunk classification.
  let n = baseLines.len
  let m = currentLines.len
  if n == 0 and m == 0:
    return @[]

  # Fast common prefix & suffix trimming (O(prefix + suffix)).
  var prefix = 0
  let minLen = min(n, m)
  while prefix < minLen and baseLines[prefix] == currentLines[prefix]:
    inc prefix

  if prefix == n and prefix == m:
    return @[]

  var suffix = 0
  while suffix < (n - prefix) and suffix < (m - prefix) and
        baseLines[n - 1 - suffix] == currentLines[m - 1 - suffix]:
    inc suffix

  let oldMidLen = n - prefix - suffix
  let newMidLen = m - prefix - suffix

  if oldMidLen == 0 and newMidLen > 0:
    return @[VcsDiffHunk(
      kind: vlcAdded,
      startLine: prefix + 1,
      endLine: prefix + newMidLen,
      oldStart: prefix,
      oldCount: 0,
      newStart: prefix + 1,
      newCount: newMidLen
    )]

  if newMidLen == 0 and oldMidLen > 0:
    if prefix == 0:
      return @[VcsDiffHunk(
        kind: vlcDeletedAbove,
        startLine: 1,
        endLine: 1,
        oldStart: 1,
        oldCount: oldMidLen,
        newStart: 0,
        newCount: 0
      )]
    else:
      return @[VcsDiffHunk(
        kind: vlcDeletedBelow,
        startLine: prefix,
        endLine: prefix,
        oldStart: prefix + 1,
        oldCount: oldMidLen,
        newStart: prefix,
        newCount: 0
      )]

  let oldSlice = baseLines[prefix ..< n - suffix]
  let newSlice = currentLines[prefix ..< m - suffix]
  let (ok, ops) = myersEditScript(oldSlice, newSlice, MaxMyersEditDistance)
  if not ok:
    # Bounded-time fallback for gigantic diffs: treat changed middle as modified.
    return @[VcsDiffHunk(
      kind: vlcModified,
      startLine: prefix + 1,
      endLine: prefix + newMidLen,
      oldStart: prefix + 1,
      oldCount: oldMidLen,
      newStart: prefix + 1,
      newCount: newMidLen
    )]

  # Group contiguous non-equal runs into hunks.
  var i = 0
  while i < ops.len:
    if ops[i].kind == eokEqual:
      inc i
      continue
    var delCount = 0
    var insCount = 0
    let firstOld = prefix + ops[i].oldIdx
    let firstNew = prefix + ops[i].newIdx
    while i < ops.len and ops[i].kind != eokEqual:
      if ops[i].kind == eokDelete: inc delCount
      else: inc insCount
      inc i
    if delCount == 0 and insCount > 0:
      result.add VcsDiffHunk(
        kind: vlcAdded,
        startLine: firstNew + 1,
        endLine: firstNew + insCount,
        oldStart: firstOld,
        oldCount: 0,
        newStart: firstNew + 1,
        newCount: insCount
      )
    elif insCount == 0 and delCount > 0:
      if firstNew == 0:
        result.add VcsDiffHunk(
          kind: vlcDeletedAbove,
          startLine: 1,
          endLine: 1,
          oldStart: firstOld + 1,
          oldCount: delCount,
          newStart: 0,
          newCount: 0
        )
      else:
        result.add VcsDiffHunk(
          kind: vlcDeletedBelow,
          startLine: firstNew,
          endLine: firstNew,
          oldStart: firstOld + 1,
          oldCount: delCount,
          newStart: firstNew,
          newCount: 0
        )
    else:
      result.add VcsDiffHunk(
        kind: vlcModified,
        startLine: firstNew + 1,
        endLine: firstNew + insCount,
        oldStart: firstOld + 1,
        oldCount: delCount,
        newStart: firstNew + 1,
        newCount: insCount
      )

proc parseUnifiedDiffHunks*(diffText: string): seq[VcsDiffHunk] =
  ## Parse `@@ -oldStart[,oldCount] +newStart[,newCount] @@` headers from
  ## `git diff --unified=0` output into canonical `VcsDiffHunk` entries.
  proc parseRangeSpec(spec: string): tuple[startLine, count: int] =
    let comma = spec.find(',')
    if comma < 0:
      let s = try: parseInt(spec) except ValueError: 0
      return (s, 1)
    let s = try: parseInt(spec[0 ..< comma]) except ValueError: 0
    let c = try: parseInt(spec[comma + 1 .. ^1]) except ValueError: 0
    (s, c)

  for line in diffText.splitLines:
    if not line.startsWith("@@ "): continue
    let closeIdx = line.find(" @@", 3)
    if closeIdx < 0: continue
    let header = line[3 ..< closeIdx].strip
    let parts = header.splitWhitespace
    if parts.len < 2: continue
    if not parts[0].startsWith("-") or not parts[1].startsWith("+"): continue
    let (oldStart, oldCount) = parseRangeSpec(parts[0][1 .. ^1])
    let (newStart, newCount) = parseRangeSpec(parts[1][1 .. ^1])
    if oldCount == 0 and newCount > 0:
      result.add VcsDiffHunk(
        kind: vlcAdded,
        startLine: newStart,
        endLine: newStart + newCount - 1,
        oldStart: oldStart,
        oldCount: 0,
        newStart: newStart,
        newCount: newCount
      )
    elif newCount == 0 and oldCount > 0:
      if newStart <= 0:
        result.add VcsDiffHunk(
          kind: vlcDeletedAbove,
          startLine: 1,
          endLine: 1,
          oldStart: oldStart,
          oldCount: oldCount,
          newStart: 0,
          newCount: 0
        )
      else:
        result.add VcsDiffHunk(
          kind: vlcDeletedBelow,
          startLine: newStart,
          endLine: newStart,
          oldStart: oldStart,
          oldCount: oldCount,
          newStart: newStart,
          newCount: 0
        )
    elif oldCount > 0 and newCount > 0:
      result.add VcsDiffHunk(
        kind: vlcModified,
        startLine: newStart,
        endLine: newStart + newCount - 1,
        oldStart: oldStart,
        oldCount: oldCount,
        newStart: newStart,
        newCount: newCount
      )

# ---------------------------------------------------------------------------
# Service lifecycle & non-blocking request scheduling
# ---------------------------------------------------------------------------

proc newVcsGutterService*(provider: VcsDiffProvider = nil;
                          debounceMs = DefaultVcsDebounceMs;
                          onChange: VcsGutterObserver = nil): VcsGutterService =
  VcsGutterService(
    debounceMs: max(0'i64, debounceMs),
    lineMarks: initTable[int, OverviewMarkerKind](),
    provider: provider,
    onChange: onChange
  )

proc notifyChange(svc: VcsGutterService) =
  if not svc.onChange.isNil:
    svc.onChange()

proc ensureLineMarks*(svc: VcsGutterService) =
  if svc.isNil or not svc.lineMarksDirty: return
  svc.lineMarksDirty = false
  svc.lineMarks.clear()
  for h in svc.hunks:
    if h.kind == vlcNone: continue
    let om = h.kind.toOverviewMarkerKind
    case h.kind
    of vlcAdded, vlcModified:
      if h.startLine >= 1 and h.endLine >= h.startLine:
        for ln in h.startLine .. h.endLine:
          svc.lineMarks[ln] = om
    of vlcDeletedAbove, vlcDeletedBelow:
      let anchor = max(1, h.startLine)
      if not svc.lineMarks.hasKey(anchor):
        svc.lineMarks[anchor] = omGitDeleted
    of vlcNone:
      discard

proc setHunks(svc: VcsGutterService; hunks: seq[VcsDiffHunk]) =
  svc.hunks = normalizeHunks(hunks)
  svc.lineMarksDirty = true

proc handleResponse*(svc: VcsGutterService; resp: VcsDiffResponse): bool =
  ## Apply an asynchronous provider response. Returns `true` if accepted,
  ## `false` if dropped because the file or documentVersion is stale.
  if svc.isNil: return false
  if resp.filePath != svc.filePath:
    inc svc.staleResponsesDropped
    return false
  if resp.documentVersion == svc.inFlightVersion:
    svc.inFlight = false
  if resp.documentVersion < svc.documentVersion:
    inc svc.staleResponsesDropped
    return false

  inc svc.completedDiffs
  case resp.kind
  of vdrHunks:
    svc.degradedReason = ""
    svc.syncedVersion = resp.documentVersion
    svc.setHunks(resp.hunks)
    svc.notifyChange()
    return true
  of vdrBaselineText:
    svc.degradedReason = ""
    svc.baselineLines = splitDocumentLines(resp.baselineText)
    svc.hasBaseline = true
    svc.syncedVersion = resp.documentVersion
    svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
    svc.notifyChange()
    return true
  of vdrNotTracked:
    svc.degradedReason = ""
    svc.hasBaseline = false
    svc.baselineLines.setLen(0)
    svc.syncedVersion = resp.documentVersion
    svc.setHunks(@[])
    svc.notifyChange()
    return true
  of vdrError:
    svc.degradedReason = resp.errorMessage
    svc.notifyChange()
    return true

proc dispatchNow(svc: VcsGutterService) =
  if svc.provider.isNil or svc.filePath.len == 0:
    return
  svc.pendingDebounce = false
  svc.queuedAfterInFlight = false
  svc.inFlight = true
  svc.inFlightVersion = svc.documentVersion
  inc svc.requestsDispatched
  let req = VcsDiffRequest(
    filePath: svc.filePath,
    documentVersion: svc.documentVersion,
    currentText: svc.currentText,
    viewportFirstLine: svc.viewportFirstLine,
    viewportLastLine: svc.viewportLastLine,
    needBaseline: not svc.hasBaseline
  )
  let selfRef = svc
  svc.provider(req, proc(resp: VcsDiffResponse) =
    discard selfRef.handleResponse(resp)
  )

proc openDocument*(svc: VcsGutterService; filePath, text: string;
                   nowMs: int64; baselineText = ""; hasBaseline = false) =
  ## Attach the service to a document. Never blocks; schedules an async fetch
  ## if no baseline is already cached.
  if svc.isNil: return
  svc.filePath = filePath
  inc svc.documentVersion
  svc.currentText = text
  svc.currentLines = splitDocumentLines(text)
  svc.degradedReason = ""
  svc.inFlight = false
  svc.queuedAfterInFlight = false
  if hasBaseline:
    svc.baselineLines = splitDocumentLines(baselineText)
    svc.hasBaseline = true
    svc.syncedVersion = svc.documentVersion
    svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
    svc.pendingDebounce = false
    svc.notifyChange()
  else:
    svc.hasBaseline = false
    svc.baselineLines.setLen(0)
    svc.setHunks(@[])
    svc.pendingDebounce = true
    svc.debounceDeadlineMs = nowMs # immediate on first open tick
    svc.notifyChange()

proc setBaselineText*(svc: VcsGutterService; baselineText: string) =
  ## Supply or refresh the HEAD baseline directly and recompute hunks
  ## immediately in-memory.
  if svc.isNil: return
  svc.baselineLines = splitDocumentLines(baselineText)
  svc.hasBaseline = true
  svc.syncedVersion = svc.documentVersion
  svc.degradedReason = ""
  svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
  svc.notifyChange()

proc setViewport*(svc: VcsGutterService; firstLine1, lastLine1: int) =
  if svc.isNil: return
  svc.viewportFirstLine = max(1, firstLine1)
  svc.viewportLastLine = max(svc.viewportFirstLine, lastLine1)

proc applyLiveEdit*(svc: VcsGutterService; newText: string;
                    editStartLine, oldEndLine, newEndLine: int;
                    nowMs: int64) =
  ## O(hunks) live line-shift tracker + debounced async re-diff trigger.
  ##
  ## Runs synchronously on the editor thread in microseconds (< 0.1 ms even
  ## during rapid typing while a 2 s git provider is in flight):
  ## - Shifts hunks below `oldEndLine` by `delta = newEndLine - oldEndLine`.
  ## - Records optimistic added/modified/deleted feedback on the edited span.
  ## - Bumps `documentVersion` so any older in-flight provider response is
  ##   dropped when it arrives.
  ## - Schedules a debounced re-diff at `nowMs + svc.debounceMs`.
  if svc.isNil: return
  inc svc.documentVersion
  inc svc.liveShiftEdits
  svc.currentText = newText
  let startL = max(1, editStartLine)
  let oldEnd = max(startL, oldEndLine)
  let newEnd = max(startL - 1, newEndLine)
  let delta = newEnd - oldEnd

  var nextHunks: seq[VcsDiffHunk] = @[]
  for h in svc.hunks:
    var nh = h
    if nh.endLine < startL:
      # Strictly above edit: unchanged.
      nextHunks.add nh
    elif nh.startLine > oldEnd:
      # Strictly below edit: shift by delta.
      nh.startLine = max(1, nh.startLine + delta)
      nh.endLine = max(nh.startLine, nh.endLine + delta)
      nh.newStart = max(0, nh.newStart + delta)
      nextHunks.add nh
    else:
      # Overlaps edited region: preserve non-overlapping tail if any, and let
      # the optimistic edit hunk below cover the touched span.
      if nh.startLine < startL:
        var headPart = nh
        headPart.endLine = startL - 1
        headPart.newCount = headPart.endLine - headPart.startLine + 1
        nextHunks.add headPart
      if nh.endLine > oldEnd:
        var tailPart = nh
        tailPart.startLine = max(1, oldEnd + 1 + delta)
        tailPart.endLine = max(tailPart.startLine, nh.endLine + delta)
        tailPart.newCount = tailPart.endLine - tailPart.startLine + 1
        nextHunks.add tailPart

  # Optimistic mark for the edited lines until async/baseline diff converges.
  if newEnd < startL:
    # Pure deletion of lines [startL .. oldEnd].
    if startL == 1:
      nextHunks.add VcsDiffHunk(
        kind: vlcDeletedAbove, startLine: 1, endLine: 1,
        oldStart: 1, oldCount: oldEnd - startL + 1, newStart: 0, newCount: 0)
    else:
      nextHunks.add VcsDiffHunk(
        kind: vlcDeletedBelow, startLine: startL - 1, endLine: startL - 1,
        oldStart: startL, oldCount: oldEnd - startL + 1, newStart: startL - 1, newCount: 0)
  elif delta > 0 and oldEnd == startL and newEnd > startL:
    # Pure line insertion below or at startL: if startL is already inside an
    # added hunk, keep the whole span added so rapid typing stays 1 hunk.
    var touchingAdded = false
    for h in nextHunks:
      if h.kind == vlcAdded and h.endLine == startL - 1:
        touchingAdded = true
        break
    if touchingAdded:
      nextHunks.add VcsDiffHunk(
        kind: vlcAdded, startLine: startL, endLine: newEnd,
        oldStart: startL, oldCount: 0, newStart: startL, newCount: newEnd - startL + 1)
    else:
      nextHunks.add VcsDiffHunk(
        kind: vlcModified, startLine: startL, endLine: startL,
        oldStart: startL, oldCount: 1, newStart: startL, newCount: 1)
      nextHunks.add VcsDiffHunk(
        kind: vlcAdded, startLine: startL + 1, endLine: newEnd,
        oldStart: startL, oldCount: 0, newStart: startL + 1, newCount: newEnd - startL)
  else:
    nextHunks.add VcsDiffHunk(
      kind: vlcModified, startLine: startL, endLine: max(startL, newEnd),
      oldStart: startL, oldCount: max(1, oldEnd - startL + 1),
      newStart: startL, newCount: max(1, newEnd - startL + 1))

  svc.setHunks(nextHunks)
  svc.pendingDebounce = true
  svc.debounceDeadlineMs = nowMs + svc.debounceMs
  svc.notifyChange()

proc poll*(svc: VcsGutterService; nowMs: int64) =
  ## Non-blocking pump invoked on editor frame ticks / timer wakeups.
  ## Dispatches debounced async diff requests once their deadline arrives.
  if svc.isNil: return
  if not svc.pendingDebounce and not svc.queuedAfterInFlight:
    return
  if svc.pendingDebounce and nowMs < svc.debounceDeadlineMs:
    return
  # If a local baseline is already cached and no external provider is set,
  # converge directly from the cached HEAD lines without external I/O.
  if svc.provider.isNil:
    if svc.hasBaseline:
      svc.pendingDebounce = false
      svc.queuedAfterInFlight = false
      svc.currentLines = splitDocumentLines(svc.currentText)
      svc.syncedVersion = svc.documentVersion
      svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
      inc svc.completedDiffs
      svc.notifyChange()
    return
  if svc.inFlight and svc.inFlightVersion == svc.documentVersion:
    svc.pendingDebounce = false
    return
  if svc.inFlight:
    # A slow provider is still finishing an older version: coalesce and mark
    # queued so we dispatch the latest version as soon as it finishes, OR if
    # the provider supports overlapping generation-stamped calls we dispatch
    # immediately when debounce elapses so superseded requests never starve
    # fresh ones. Here we dispatch immediately (latest generation wins on reply).
    svc.dispatchNow()
    return
  svc.dispatchNow()

proc changeKindAt*(svc: VcsGutterService; line1: int): VcsLineChangeKind =
  ## O(log hunks) binary-search lookup of the VCS gutter change kind for
  ## 1-based `line1` with zero hash-table overhead during live editing.
  if svc.isNil or line1 < 1 or svc.hunks.len == 0: return vlcNone
  var lo = 0
  var hi = svc.hunks.len - 1
  while lo <= hi:
    let mid = (lo + hi) shr 1
    let h = svc.hunks[mid]
    if line1 < h.startLine:
      hi = mid - 1
    elif line1 > h.endLine:
      lo = mid + 1
    else:
      return h.kind
  vlcNone

proc changedLineCount*(svc: VcsGutterService): int =
  ## O(hunks) count of changed lines without forcing a full `lineMarks` table build.
  if svc.isNil: return 0
  for h in svc.hunks:
    if h.kind in {vlcAdded, vlcModified}:
      result += max(0, h.endLine - h.startLine + 1)
    elif h.kind in {vlcDeletedAbove, vlcDeletedBelow}:
      inc result

proc lineMarksInRange*(svc: VcsGutterService; firstLine1, lastLine1: int): Table[int, OverviewMarkerKind] =
  ## Viewport-bounded VCS line marks for O(visibleLines) rendering on huge files.
  result = initTable[int, OverviewMarkerKind]()
  if svc.isNil or lastLine1 < firstLine1: return
  let lo = max(1, firstLine1)
  let hi = max(lo, lastLine1)
  for h in svc.hunks:
    if h.endLine < lo or h.startLine > hi: continue
    let om = h.kind.toOverviewMarkerKind
    case h.kind
    of vlcAdded, vlcModified:
      for ln in max(lo, h.startLine) .. min(hi, h.endLine):
        result[ln] = om
    of vlcDeletedAbove, vlcDeletedBelow:
      let anchor = max(1, h.startLine)
      if anchor >= lo and anchor <= hi and not result.hasKey(anchor):
        result[anchor] = omGitDeleted
    of vlcNone:
      discard
