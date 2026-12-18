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
## 5. **The diff is always against the LIVE buffer.** `currentLines` is a
##    cache of `currentText` stamped with the `documentVersion` it was split
##    at; every diff re-splits it when the stamp is behind
##    (`refreshCurrentLines`), so a HEAD baseline that arrives after edits is
##    diffed against the edited text, never the text as it was opened.
## 6. **One request in flight.** A debounce that falls due while a request is
##    still out is queued (`queuedAfterInFlight`) and dispatched, latest
##    version only, as soon as that request answers; a provider that never
##    answers is given up on after `inFlightTimeoutMs`.
## 7. **The HEAD baseline is a cache, not a constant.** It is re-read when
##    older than `baselineMaxAgeMs`, and at once on `invalidateBaseline`
##    (save, window focus, a VCS refresh), so a commit, checkout or reset is
##    picked up without reopening the editor.
## 8. **Pure Nim (C and JS backends).** No threads, no DOM, no filesystem.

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
      ## The lines on screen when the request went out (informational: a
      ## hunk list is a property of the whole file).
    visible*: bool
      ## The document is on screen. Providers that serve several documents
      ## (the native worker, the Desktop diff worker) serve visible ones first.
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
    baselineRefreshed*: bool
      ## With `vdrHunks`: the provider read HEAD again for this request and
      ## keeps it (the Desktop's diff worker) — the service's cache is fresh
      ## without the text ever crossing to the UI thread.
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
      ## Cache of `currentText` split into lines; valid only while
      ## `currentLinesVersion == documentVersion` (see `refreshCurrentLines`).
    currentLinesVersion*: uint64
    currentText*: string
    baselineLines*: seq[string]
    hasBaseline*: bool
    baselineStale*: bool
      ## Set by `invalidateBaseline`: the cached HEAD text may be out of date
      ## and the next request asks the provider to read it again.
    baselineFetchedAtMs*: int64
    baselineMaxAgeMs*: int64
      ## A cached baseline older than this is re-read on the next request.
    baselineFetchInFlight*: bool
    hunks*: seq[VcsDiffHunk]
    lineMarks*: Table[int, OverviewMarkerKind]
    lineMarksDirty: bool
    marksVersion*: int
      ## Bumped whenever the hunks change: a view that copies the marks copies
      ## them only when this moved.
    viewportFirstLine*: int
    viewportLastLine*: int
    visible*: bool
      ## Whether the document is on screen (see `VcsDiffRequest.visible`).
    debounceMs*: int64
    pendingDebounce*: bool
    debounceDeadlineMs*: int64
    inFlight*: bool
    inFlightVersion*: uint64
    inFlightSinceMs*: int64
    inFlightTimeoutMs*: int64
    queuedAfterInFlight*: bool
    lastNowMs*: int64
      ## The newest clock reading the service was given (edits, polls).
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
  DefaultVcsBaselineMaxAgeMs* = 5000'i64
    ## How long a cached HEAD baseline is trusted before the next request
    ## re-reads it (native re-reads it on every request; this bounds the
    ## Desktop cache the same way within a few seconds).
  DefaultVcsInFlightTimeoutMs* = 15000'i64
    ## A provider that has not answered after this long is presumed lost; the
    ## next due request is dispatched anyway.
  MaxMyersEditDistance* = 2048
    ## Guard against pathological O(D^2) blowup on huge binary/minified diffs:
    ## if two regions differ by more than this many lines, fall back cleanly in
    ## O(N) to a single replacement hunk. The trace kept for the backtrack is
    ## the `2d+1` live diagonals per step only (int32), so the worst case
    ## holds `(D+1)^2` int32s (about 16 MB at this bound) on a worker thread.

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
  ##
  ## Memory: step `d` only ever reads diagonals `-d-1 .. d+1` of the previous
  ## step, so the backtrack trace stores just the `2d+1` diagonals `-d .. d`
  ## of each step (as int32) instead of the whole `2*limit+1` vector — the
  ## trace is `(D+1)^2` entries for an edit distance `D`, not
  ## `(D+1) * (2*maxD+1)`.
  let n = a.len
  let m = b.len
  let limit = min(maxD, n + m)
  let offset = limit + 1
  var v = newSeq[int](2 * limit + 3)
  var trace: seq[seq[int32]] = @[]
  var foundD = -1

  for d in 0 .. limit:
    # Snapshot of the diagonals `-d .. d` as step `d-1` left them.
    var snap = newSeq[int32](2 * d + 1)
    for k in -d .. d:
      snap[k + d] = int32(v[offset + k])
    trace.add snap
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
    template prevAt(kk: int): int = int(prev[kk + d])
    let k = x - y
    var prevK: int
    if k == -d or (k != d and prevAt(k - 1) < prevAt(k + 1)):
      prevK = k + 1
    else:
      prevK = k - 1
    let prevX = prevAt(prevK)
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

proc computeLineDiffHunks*(baseLines, currentLines: openArray[string];
                           maxEditDistance = MaxMyersEditDistance): seq[VcsDiffHunk] =
  ## Compute exact 1-based VCS gutter hunks comparing `baseLines` (HEAD) against
  ## `currentLines` (live buffer). Matches `git diff -U0` hunk classification.
  ## An edit distance above `maxEditDistance` falls back to one `vlcModified`
  ## hunk over the changed middle (bounded time and memory).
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
  let (ok, ops) = myersEditScript(oldSlice, newSlice, max(0, maxEditDistance))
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
                          onChange: VcsGutterObserver = nil;
                          baselineMaxAgeMs = DefaultVcsBaselineMaxAgeMs;
                          inFlightTimeoutMs = DefaultVcsInFlightTimeoutMs): VcsGutterService =
  VcsGutterService(
    debounceMs: max(0'i64, debounceMs),
    baselineMaxAgeMs: max(0'i64, baselineMaxAgeMs),
    inFlightTimeoutMs: max(1'i64, inFlightTimeoutMs),
    visible: true,
    lineMarks: initTable[int, OverviewMarkerKind](),
    provider: provider,
    onChange: onChange
  )

proc notifyChange(svc: VcsGutterService) =
  if not svc.onChange.isNil:
    svc.onChange()

proc noteNow(svc: VcsGutterService; nowMs: int64) {.inline.} =
  if nowMs > svc.lastNowMs:
    svc.lastNowMs = nowMs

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
  inc svc.marksVersion

proc setCurrentText*(svc: VcsGutterService; text: string) =
  ## Replace the buffer text the next diff reads WITHOUT bumping the version:
  ## a front-end that defers reading its whole buffer until a debounced
  ## dispatch (`GutterServicesVM.textSource`) hands it over here.
  if svc.isNil: return
  svc.currentText = text
  svc.currentLinesVersion = 0

proc refreshCurrentLines*(svc: VcsGutterService) =
  ## Re-split `currentText` when the cached lines are behind the buffer, so
  ## every diff compares HEAD with the text as it is NOW.
  if svc.isNil: return
  if svc.currentLinesVersion != svc.documentVersion or
     svc.currentLinesVersion == 0:
    svc.currentLines = splitDocumentLines(svc.currentText)
    svc.currentLinesVersion = svc.documentVersion

proc markBaselineFresh(svc: VcsGutterService) =
  svc.hasBaseline = true
  svc.baselineStale = false
  svc.baselineFetchedAtMs = svc.lastNowMs

proc cacheBaseline(svc: VcsGutterService; baselineText: string) =
  svc.baselineLines = splitDocumentLines(baselineText)
  svc.markBaselineFresh()

proc wantsBaseline*(svc: VcsGutterService; nowMs: int64): bool =
  ## Whether the next request must ask the provider for the HEAD text: none
  ## cached, invalidated, or older than `baselineMaxAgeMs`.
  if svc.isNil: return false
  not svc.hasBaseline or svc.baselineStale or
    (svc.baselineMaxAgeMs > 0 and
     nowMs - svc.baselineFetchedAtMs >= svc.baselineMaxAgeMs)

proc releaseInFlight(svc: VcsGutterService) =
  ## The request out has answered (accepted or stale): free the slot and, when
  ## a newer version queued behind it, make that one due at once.
  svc.inFlight = false
  svc.baselineFetchInFlight = false
  if svc.queuedAfterInFlight:
    svc.queuedAfterInFlight = false
    svc.pendingDebounce = true
    svc.debounceDeadlineMs = 0

proc handleResponse*(svc: VcsGutterService; resp: VcsDiffResponse): bool =
  ## Apply an asynchronous provider response. Returns `true` if accepted,
  ## `false` if dropped because the file or documentVersion is stale.
  ##
  ## A HEAD baseline (`vdrBaselineText`) is cached even from a stale reply —
  ## it describes HEAD, not the buffer — so an edit made while `git show` ran
  ## does not cost a second `git show`; the hunks for the newer buffer come
  ## from the queued re-diff against that cache.
  if svc.isNil: return false
  if resp.filePath != svc.filePath:
    inc svc.staleResponsesDropped
    return false
  if svc.inFlight and resp.documentVersion == svc.inFlightVersion:
    svc.releaseInFlight()
  if resp.documentVersion < svc.documentVersion:
    inc svc.staleResponsesDropped
    if resp.kind == vdrBaselineText:
      svc.cacheBaseline(resp.baselineText)
    elif resp.kind == vdrHunks and resp.baselineRefreshed:
      svc.markBaselineFresh()
    # The newer version still needs its own diff: make sure one is due.
    if not svc.inFlight and not svc.pendingDebounce:
      svc.pendingDebounce = true
      svc.debounceDeadlineMs = 0
    svc.notifyChange()
    return false

  inc svc.completedDiffs
  case resp.kind
  of vdrHunks:
    svc.degradedReason = ""
    if resp.baselineRefreshed:
      svc.markBaselineFresh()
    svc.syncedVersion = resp.documentVersion
    svc.setHunks(resp.hunks)
    svc.notifyChange()
    return true
  of vdrBaselineText:
    svc.degradedReason = ""
    svc.cacheBaseline(resp.baselineText)
    svc.syncedVersion = resp.documentVersion
    svc.refreshCurrentLines()
    svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
    svc.notifyChange()
    return true
  of vdrNotTracked:
    svc.degradedReason = ""
    svc.hasBaseline = false
    svc.baselineStale = false
    svc.baselineLines.setLen(0)
    svc.syncedVersion = resp.documentVersion
    svc.setHunks(@[])
    svc.notifyChange()
    return true
  of vdrError:
    svc.degradedReason = resp.errorMessage
    svc.notifyChange()
    return true

proc dispatchNow(svc: VcsGutterService; nowMs: int64) =
  if svc.provider.isNil or svc.filePath.len == 0:
    return
  svc.pendingDebounce = false
  svc.queuedAfterInFlight = false
  svc.inFlight = true
  svc.inFlightVersion = svc.documentVersion
  svc.inFlightSinceMs = nowMs
  inc svc.requestsDispatched
  let needBaseline = svc.wantsBaseline(nowMs)
  svc.baselineFetchInFlight = needBaseline
  let req = VcsDiffRequest(
    filePath: svc.filePath,
    documentVersion: svc.documentVersion,
    currentText: svc.currentText,
    viewportFirstLine: svc.viewportFirstLine,
    viewportLastLine: svc.viewportLastLine,
    visible: svc.visible,
    needBaseline: needBaseline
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
  svc.noteNow(nowMs)
  svc.filePath = filePath
  inc svc.documentVersion
  svc.currentText = text
  svc.currentLinesVersion = 0
  svc.refreshCurrentLines()
  svc.degradedReason = ""
  svc.inFlight = false
  svc.baselineFetchInFlight = false
  svc.queuedAfterInFlight = false
  if hasBaseline:
    svc.cacheBaseline(baselineText)
    svc.syncedVersion = svc.documentVersion
    svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
    svc.pendingDebounce = false
    svc.notifyChange()
  else:
    svc.hasBaseline = false
    svc.baselineStale = false
    svc.baselineLines.setLen(0)
    svc.setHunks(@[])
    svc.pendingDebounce = true
    svc.debounceDeadlineMs = nowMs # immediate on first open tick
    svc.notifyChange()

proc setBaselineText*(svc: VcsGutterService; baselineText: string) =
  ## Supply or refresh the HEAD baseline directly and recompute hunks
  ## immediately in-memory, against the LIVE buffer.
  if svc.isNil: return
  svc.cacheBaseline(baselineText)
  svc.syncedVersion = svc.documentVersion
  svc.degradedReason = ""
  svc.refreshCurrentLines()
  svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
  svc.notifyChange()

proc invalidateBaseline*(svc: VcsGutterService; nowMs: int64) =
  ## HEAD may have moved (a save, the window regaining focus, a VCS refresh,
  ## a commit or checkout): re-read it on a request due now. The marks shown
  ## stay until that answer replaces them.
  if svc.isNil or svc.filePath.len == 0: return
  svc.noteNow(nowMs)
  svc.baselineStale = true
  if not svc.pendingDebounce or svc.debounceDeadlineMs > nowMs:
    svc.pendingDebounce = true
    svc.debounceDeadlineMs = nowMs

proc setViewport*(svc: VcsGutterService; firstLine1, lastLine1: int) =
  if svc.isNil: return
  svc.viewportFirstLine = max(1, firstLine1)
  svc.viewportLastLine = max(svc.viewportFirstLine, lastLine1)

proc applyLiveEditRange*(svc: VcsGutterService;
                         editStartLine, oldEndLine, newEndLine: int;
                         nowMs: int64) =
  ## O(hunks) live line-shift tracker + debounced async re-diff trigger, for
  ## a front-end that hands the text over later (`setCurrentText`).
  ##
  ## Runs synchronously on the editor thread in microseconds (< 0.1 ms even
  ## during rapid typing while a 2 s git provider is in flight):
  ## - Shifts hunks below `oldEndLine` by `delta = newEndLine - oldEndLine`.
  ## - Records optimistic added/modified/deleted feedback on the edited span.
  ## - Bumps `documentVersion` so any older in-flight provider response is
  ##   dropped when it arrives.
  ## - Schedules a debounced re-diff at `nowMs + svc.debounceMs`.
  if svc.isNil: return
  svc.noteNow(nowMs)
  inc svc.documentVersion
  inc svc.liveShiftEdits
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

proc applyLiveEdit*(svc: VcsGutterService; newText: string;
                    editStartLine, oldEndLine, newEndLine: int;
                    nowMs: int64) =
  ## `applyLiveEditRange` with the buffer's new text handed over at once.
  if svc.isNil: return
  svc.currentText = newText
  svc.applyLiveEditRange(editStartLine, oldEndLine, newEndLine, nowMs)

proc nextDeadlineMs*(svc: VcsGutterService): int64 =
  ## The earliest moment `poll` has work to do, or -1 when it has none. A
  ## front-end arms its next timer for this (never a fixed delay), so a
  ## debounce that falls due is always served.
  if svc.isNil or svc.filePath.len == 0: return -1
  if svc.pendingDebounce:
    return max(0'i64, svc.debounceDeadlineMs)
  if svc.queuedAfterInFlight and svc.inFlight:
    return svc.inFlightSinceMs + svc.inFlightTimeoutMs
  -1

proc poll*(svc: VcsGutterService; nowMs: int64) =
  ## Non-blocking pump invoked on editor frame ticks / timer wakeups.
  ## Dispatches debounced async diff requests once their deadline arrives.
  if svc.isNil: return
  svc.noteNow(nowMs)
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
      svc.refreshCurrentLines()
      svc.syncedVersion = svc.documentVersion
      svc.setHunks(computeLineDiffHunks(svc.baselineLines, svc.currentLines))
      inc svc.completedDiffs
      svc.notifyChange()
    else:
      svc.pendingDebounce = false
    return
  if svc.inFlight:
    if nowMs - svc.inFlightSinceMs < svc.inFlightTimeoutMs:
      # ONE REQUEST OUT AT A TIME: the newest version waits for the answer
      # and goes out the moment it arrives (`releaseInFlight`), so a slow git
      # is never asked the same question twice in parallel.
      svc.pendingDebounce = false
      svc.queuedAfterInFlight = true
      return
    # The provider never answered: give up on that request.
    svc.inFlight = false
    svc.baselineFetchInFlight = false
  svc.dispatchNow(nowMs)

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
