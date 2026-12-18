## viewmodels/folding_gutter_service.nim — Headless structural fold-range
## gutter service (CTFEAT-M5 / GS-AREQ1, GS-AREQ2, GS-AREQ3).
##
## Built directly on top of `editor/folding.nim` (`IndentScopes`) so every
## front-end shares one indentation-folding rule, extended with:
## - 1-based `GutterFoldRange` projection with `expanded`/`collapsed` state,
## - optional async LSP `textDocument/foldingRange` merging with generation-
##   stamped stale-response drop,
## - O(folds) live edit line-shift tracking preserving collapsed fold states
##   across edits above/below them,
## - O(1) per-line fold state lookup (`foldStateAt`) and hidden-line checks
##   (`isLineHidden`).
##
## Pure Nim (C and JS backends).

import std/[algorithm, sets, tables]
import ../editor/[folding, selection]
import ./vcs_gutter_service

type
  GutterFoldState* = enum
    gfsNone = "none"
    gfsExpanded = "expanded"
    gfsCollapsed = "collapsed"

  FoldRangeKind* = enum
    frkIndent = "indent"
    frkRegion = "region"
    frkComment = "comment"
    frkImports = "imports"

  GutterFoldRange* = object
    startLine1*: int
      ## 1-based head line (where the chevron renders).
    endLine1*: int
      ## 1-based inclusive end line (`> startLine1`).
    kind*: FoldRangeKind

  LspFoldRangeRequest* = object
    uri*: string
    documentVersion*: uint64
    text*: string

  LspFoldRangeReply* = object
    uri*: string
    documentVersion*: uint64
    ok*: bool
    ranges*: seq[GutterFoldRange]

  LspFoldRangeCallback* = proc(reply: LspFoldRangeReply) {.closure.}
  LspFoldRangeProvider* = proc(req: LspFoldRangeRequest;
                               onDone: LspFoldRangeCallback) {.closure.}

  FoldingGutterObserver* = proc() {.closure.}

  FoldingGutterService* = ref object
    uri*: string
    documentVersion*: uint64
    lspSyncedVersion*: uint64
    columnPolicy*: ColumnPolicy
    lineCount*: int
    ranges*: seq[GutterFoldRange]
    rangeByHead*: Table[int, GutterFoldRange]
    collapsedHeads*: HashSet[int]
    hiddenLineSpans*: seq[tuple[first1, last1: int]]
    hasLspRanges*: bool
    provider*: LspFoldRangeProvider
    debounceMs*: int64
    indentDirty*: bool
    pendingDebounce*: bool
    debounceDeadlineMs*: int64
    onChange*: FoldingGutterObserver
    staleResponsesDropped*: int

const
  DefaultFoldingDebounceMs* = 180'i64

proc newFoldingGutterService*(provider: LspFoldRangeProvider = nil;
                              policy = DefaultColumnPolicy;
                              debounceMs = DefaultFoldingDebounceMs;
                              onChange: FoldingGutterObserver = nil): FoldingGutterService =
  FoldingGutterService(
    columnPolicy: policy,
    rangeByHead: initTable[int, GutterFoldRange](),
    collapsedHeads: initHashSet[int](),
    provider: provider,
    debounceMs: max(0'i64, debounceMs),
    onChange: onChange
  )

proc notifyChange(svc: FoldingGutterService) =
  if not svc.onChange.isNil:
    svc.onChange()

proc rebuildHiddenSpans(svc: FoldingGutterService) =
  svc.hiddenLineSpans.setLen(0)
  var raw: seq[tuple[first1, last1: int]] = @[]
  for head1 in svc.collapsedHeads:
    if svc.rangeByHead.hasKey(head1):
      let r = svc.rangeByHead[head1]
      if r.endLine1 > r.startLine1:
        raw.add (r.startLine1 + 1, r.endLine1)
  if raw.len == 0: return
  raw.sort proc(a, b: tuple[first1, last1: int]): int =
    result = cmp(a.first1, b.first1)
    if result == 0: result = cmp(a.last1, b.last1)
  for sp in raw:
    if svc.hiddenLineSpans.len > 0 and sp.first1 <= svc.hiddenLineSpans[^1].last1 + 1:
      svc.hiddenLineSpans[^1].last1 = max(svc.hiddenLineSpans[^1].last1, sp.last1)
    else:
      svc.hiddenLineSpans.add sp

proc setRanges(svc: FoldingGutterService; ranges: seq[GutterFoldRange]) =
  svc.ranges = ranges
  svc.ranges.sort proc(a, b: GutterFoldRange): int =
    result = cmp(a.startLine1, b.startLine1)
    if result == 0: result = cmp(b.endLine1, a.endLine1)
  svc.rangeByHead.clear()
  for r in svc.ranges:
    if r.startLine1 >= 1 and r.endLine1 > r.startLine1 and
       not svc.rangeByHead.hasKey(r.startLine1):
      svc.rangeByHead[r.startLine1] = r
  # Prune collapsed heads that no longer name a valid fold range.
  if svc.collapsedHeads.len > 0:
    var validCollapsed = initHashSet[int](max(4, svc.collapsedHeads.len * 2))
    for h in svc.collapsedHeads:
      if svc.rangeByHead.hasKey(h):
        validCollapsed.incl(h)
    svc.collapsedHeads = validCollapsed
    svc.rebuildHiddenSpans()
  elif svc.hiddenLineSpans.len > 0:
    svc.hiddenLineSpans.setLen(0)

proc computeIndentFoldRanges*(lines: openArray[string];
                              policy = DefaultColumnPolicy): seq[GutterFoldRange] =
  ## Derive 1-based fold ranges using the shared `editor/folding.nim` rule.
  let scopes = indentScopesOf(lines, policy)
  for head0 in scopes.foldableLines:
    let r = scopes.foldRangeAt(head0)
    if r.last > r.head:
      result.add GutterFoldRange(
        startLine1: r.head + 1,
        endLine1: r.last + 1,
        kind: frkIndent
      )

proc openDocument*(svc: FoldingGutterService; uri, text: string; nowMs: int64) =
  if svc.isNil: return
  svc.uri = uri
  inc svc.documentVersion
  svc.collapsedHeads.clear()
  svc.hasLspRanges = false
  let lines = splitDocumentLines(text)
  svc.lineCount = lines.len
  svc.setRanges(computeIndentFoldRanges(lines, svc.columnPolicy))
  if not svc.provider.isNil:
    svc.pendingDebounce = true
    svc.debounceDeadlineMs = nowMs
  else:
    svc.pendingDebounce = false
  svc.notifyChange()

proc applyLiveEditRange*(svc: FoldingGutterService;
                         editStartLine, oldEndLine, newEndLine: int;
                         nowMs: int64) =
  ## Shift fold ranges & collapsed heads immediately in O(folds) without
  ## splitting or rescanning the full document on every keystroke; defer full
  ## indentation/LSP recomputation to debounced `poll()`, which is handed the
  ## text then.
  if svc.isNil: return
  inc svc.documentVersion
  let startL = max(1, editStartLine)
  let oldEnd = max(startL, oldEndLine)
  let delta = newEndLine - oldEnd
  svc.lineCount = max(1, svc.lineCount + delta)

  if delta != 0 and svc.ranges.len > 0:
    # Fast-path: if the edit is strictly after every existing fold range,
    # no fold range or collapsed head moves at all!
    var anyAffected = false
    for r in svc.ranges:
      if r.endLine1 >= startL:
        anyAffected = true
        break
    if anyAffected:
      if svc.collapsedHeads.len > 0:
        var shifted = initHashSet[int](max(4, svc.collapsedHeads.len * 2))
        for h in svc.collapsedHeads:
          if h < startL:
            shifted.incl(h)
          elif h > oldEnd:
            shifted.incl(max(1, h + delta))
        svc.collapsedHeads = shifted

      var moved = newSeqOfCap[GutterFoldRange](svc.ranges.len)
      for r in svc.ranges:
        var nr = r
        if nr.endLine1 < startL:
          moved.add nr
        elif nr.startLine1 > oldEnd:
          nr.startLine1 = max(1, nr.startLine1 + delta)
          nr.endLine1 = max(nr.startLine1 + 1, nr.endLine1 + delta)
          moved.add nr
        elif nr.startLine1 < startL and nr.endLine1 >= startL:
          nr.endLine1 = max(nr.startLine1 + 1, nr.endLine1 + delta)
          if nr.endLine1 > nr.startLine1:
            moved.add nr
      svc.setRanges(moved)

  svc.indentDirty = true
  svc.pendingDebounce = true
  svc.debounceDeadlineMs = nowMs + svc.debounceMs
  svc.notifyChange()

proc applyLiveEdit*(svc: FoldingGutterService; newText: string;
                    editStartLine, oldEndLine, newEndLine: int;
                    nowMs: int64) =
  ## `applyLiveEditRange`; the text is read at the debounced `poll`.
  discard newText
  svc.applyLiveEditRange(editStartLine, oldEndLine, newEndLine, nowMs)

proc applyLspFoldRanges*(svc: FoldingGutterService; reply: LspFoldRangeReply): bool =
  if svc.isNil: return false
  if reply.uri != svc.uri or reply.documentVersion < svc.documentVersion:
    inc svc.staleResponsesDropped
    return false
  if not reply.ok:
    return false
  svc.lspSyncedVersion = reply.documentVersion
  svc.hasLspRanges = true
  svc.setRanges(reply.ranges)
  svc.notifyChange()
  true

proc nextDeadlineMs*(svc: FoldingGutterService): int64 =
  ## The earliest moment `poll` has work to do, or -1 when it has none.
  if svc.isNil or not svc.pendingDebounce: -1
  else: max(0'i64, svc.debounceDeadlineMs)

proc isDue*(svc: FoldingGutterService; nowMs: int64): bool =
  not svc.isNil and svc.pendingDebounce and nowMs >= svc.debounceDeadlineMs

proc poll*(svc: FoldingGutterService; currentText: string; nowMs: int64) =
  if svc.isNil or not svc.pendingDebounce: return
  if nowMs < svc.debounceDeadlineMs: return
  svc.pendingDebounce = false
  if svc.indentDirty and not svc.hasLspRanges:
    svc.indentDirty = false
    let lines = splitDocumentLines(currentText)
    svc.lineCount = lines.len
    if lines.len <= 20_000:
      svc.setRanges(computeIndentFoldRanges(lines, svc.columnPolicy))
      svc.notifyChange()
  if not svc.provider.isNil:
    let req = LspFoldRangeRequest(
      uri: svc.uri,
      documentVersion: svc.documentVersion,
      text: currentText
    )
    let selfRef = svc
    svc.provider(req, proc(reply: LspFoldRangeReply) =
      discard selfRef.applyLspFoldRanges(reply)
    )

proc isFoldable*(svc: FoldingGutterService; line1: int): bool =
  not svc.isNil and svc.rangeByHead.len > 0 and svc.rangeByHead.hasKey(line1)

proc isFolded*(svc: FoldingGutterService; line1: int): bool =
  not svc.isNil and svc.collapsedHeads.len > 0 and line1 in svc.collapsedHeads

proc foldStateAt*(svc: FoldingGutterService; line1: int): GutterFoldState =
  if svc.isNil or svc.rangeByHead.len == 0 or not svc.rangeByHead.hasKey(line1):
    return gfsNone
  if svc.collapsedHeads.len > 0 and line1 in svc.collapsedHeads: gfsCollapsed else: gfsExpanded

proc foldEndLineAt*(svc: FoldingGutterService; line1: int): int =
  if svc.isNil or svc.rangeByHead.len == 0 or not svc.rangeByHead.hasKey(line1):
    return 0
  svc.rangeByHead[line1].endLine1

proc isLineHidden*(svc: FoldingGutterService; line1: int): bool =
  if svc.isNil: return false
  for sp in svc.hiddenLineSpans:
    if line1 >= sp.first1 and line1 <= sp.last1:
      return true
    if sp.first1 > line1:
      break
  false

proc foldLine*(svc: FoldingGutterService; line1: int): bool =
  if svc.isNil or not svc.rangeByHead.hasKey(line1): return false
  if line1 in svc.collapsedHeads: return false
  svc.collapsedHeads.incl(line1)
  svc.rebuildHiddenSpans()
  svc.notifyChange()
  true

proc unfoldLine*(svc: FoldingGutterService; line1: int): bool =
  if svc.isNil or line1 notin svc.collapsedHeads: return false
  svc.collapsedHeads.excl(line1)
  svc.rebuildHiddenSpans()
  svc.notifyChange()
  true

proc toggleFold*(svc: FoldingGutterService; line1: int): bool =
  if svc.isNil or not svc.rangeByHead.hasKey(line1): return false
  if line1 in svc.collapsedHeads:
    svc.collapsedHeads.excl(line1)
  else:
    svc.collapsedHeads.incl(line1)
  svc.rebuildHiddenSpans()
  svc.notifyChange()
  true

proc foldAll*(svc: FoldingGutterService) =
  if svc.isNil: return
  for r in svc.ranges:
    svc.collapsedHeads.incl(r.startLine1)
  svc.rebuildHiddenSpans()
  svc.notifyChange()

proc unfoldAll*(svc: FoldingGutterService) =
  if svc.isNil or svc.collapsedHeads.len == 0: return
  svc.collapsedHeads.clear()
  svc.rebuildHiddenSpans()
  svc.notifyChange()
