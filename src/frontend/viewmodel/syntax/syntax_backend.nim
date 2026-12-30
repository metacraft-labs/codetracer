## syntax_backend.nim — Pure backend interface between `SyntaxHighlightVM` and
## incremental Tree-sitter / Tier 2 lexical engines.
##
## Keeping this interface free of C FFI lets `SyntaxHighlightVM` and
## `codetracer_embed.nim` compile cleanly on C, JS, and WASM without requiring
## `-ltree-sitter`, while native targets plug in the real incremental
## Tree-sitter engine (`ts_incremental.nim`).

import ../editor/[rope, change_set]
import ./token_model
import ./injection_scanner

type
  SyntaxPoint* = object
    row*: int     ## 0-based line
    col*: int     ## 0-based UTF-8 byte column within `row`

  SyntaxEdit* = object
    startByte*: int
    oldEndByte*: int
    newEndByte*: int
    startPoint*: SyntaxPoint
    oldEndPoint*: SyntaxPoint
    newEndPoint*: SyntaxPoint

  SyntaxByteRange* = object
    startByte*: int
    endByte*: int

  SyntaxParseStats* = object
    readBytes*: int
    readCallbacks*: int
    changedRangeCount*: int
    incremental*: bool
    injectionParseCount*: int

  SyntaxTreeHandle* = ref object of RootObj
    ## Opaque handle owned by the native incremental Tree-sitter backend.

  SyntaxTier1Backend* = ref object
    supportsLanguage*: proc(langId: string): bool {.closure.}
    parseFull*: proc(langId: string; doc: Rope;
                     injections: seq[InjectionRegion]): SyntaxTreeHandle {.closure.}
    applyEdits*: proc(handle: SyntaxTreeHandle; langId: string;
                      doc: Rope; edits: seq[SyntaxEdit];
                      injections: seq[InjectionRegion]): seq[SyntaxByteRange] {.closure.}
    queryViewport*: proc(handle: SyntaxTreeHandle; doc: Rope;
                         startByte, endByte: int): seq[ResolvedSpan] {.closure.}
    extractQueryInjections*: proc(handle: SyntaxTreeHandle; doc: Rope;
                                  startByte, endByte: int): seq[InjectionRegion] {.closure.}
    lastStats*: proc(handle: SyntaxTreeHandle): SyntaxParseStats {.closure.}

  SyntaxLexerHook* = proc(languageId: string; lines: openArray[string];
                          startByteOffsets: openArray[int];
                          entryContext: string): seq[ResolvedSpan] {.closure.}

proc pointAtOffset*(r: Rope; offset: int): SyntaxPoint =
  ## Compute `(row, byteCol)` at `offset` in `O(log n)` directly from `Rope`.
  let clamped = clamp(offset, 0, r.len)
  let row = r.lineOfOffset(clamped)
  let lineStart = r.lineStartOffset(row)
  SyntaxPoint(row: row, col: clamped - lineStart)

proc advancePoint(start: SyntaxPoint; inserted: string): SyntaxPoint =
  ## Compute the endpoint after inserting `inserted` starting at `start`.
  var nl = 0
  var lastNl = -1
  for i, ch in inserted:
    if ch == '\n':
      inc nl
      lastNl = i
  if nl == 0:
    SyntaxPoint(row: start.row, col: start.col + inserted.len)
  else:
    SyntaxPoint(row: start.row + nl, col: inserted.len - (lastNl + 1))

proc changeSetToSyntaxEdits*(oldRope, newRope: Rope;
                             cs: ChangeSet): seq[SyntaxEdit] =
  ## Convert `cs` into a sequence of `SyntaxEdit`s ordered right-to-left
  ## (reverse document order) so each edit's `startPoint` / `oldEndPoint`
  ## matches `oldRope` exactly without shifting earlier coordinates!
  ## Strictly `O(k * log n)` on `Rope` — zero full-document flattening.
  let ranges = cs.changedRangeSeq(individual = true)
  result = newSeqOfCap[SyntaxEdit](ranges.len)
  for i in countdown(ranges.high, 0):
    let r = ranges[i]
    let startPt = pointAtOffset(oldRope, r.fromA)
    let oldEndPt = pointAtOffset(oldRope, r.toA)
    let inserted = if r.toB > r.fromB: newRope.sliceBytes(r.fromB, r.toB)
                   else: ""
    let newEndPt = advancePoint(startPt, inserted)
    result.add SyntaxEdit(
      startByte: r.fromA,
      oldEndByte: r.toA,
      newEndByte: r.fromA + inserted.len,
      startPoint: startPt,
      oldEndPoint: oldEndPt,
      newEndPoint: newEndPt)
