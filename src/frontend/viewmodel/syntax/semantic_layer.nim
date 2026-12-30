## semantic_layer.nim — LSP `textDocument/semanticTokens/range` (and `/full`)
## decoder, bounded per-(uri, version, range) LRU cache, and deterministic
## multi-layer span overlay merger.
##
## Pure Nim (zero C FFI, zero I/O, compiles under C, JS, and WASM).
## Wire contract matches `src/frontend/languages/nimSemanticTokens.js` and
## `nim-langserver/semantic_tokens.nim` (23 token types, 10 modifiers).

import std/[algorithm, tables]
import ../editor/rope
import ./token_model

export token_model

const
  MaxSemanticCachePerUri* = 32
  MaxSemanticCacheUris* = 64

type
  SemanticTokenLegend* = object
    tokenTypes*: seq[string]
    tokenModifiers*: seq[string]

  DecodedSemanticToken* = object
    line*: int              ## 0-based line number
    startChar*: int         ## 0-based character offset on `line`
    length*: int            ## token length in characters (bytes for ASCII)
    startByte*: int         ## document-absolute byte offset (half-open)
    endByte*: int
    tokenType*: SemanticTokenType
    modifiers*: set[SemanticModifier]

  SemanticDecodeResult* = object
    ok*: bool
    error*: string
    tokens*: seq[DecodedSemanticToken]

  SemanticRangeKey* = object
    startLine*: int
    startCol*: int
    endLine*: int
    endCol*: int

  SemanticUriSlot = object
    version: int
    order: seq[SemanticRangeKey]
    entries: Table[SemanticRangeKey, seq[DecodedSemanticToken]]

  SemanticTokenCache* = object
    uriOrder: seq[string]
    byUri: Table[string, SemanticUriSlot]
    hits*: int
    misses*: int
    evictions*: int

func defaultNimSemanticLegend*(): SemanticTokenLegend =
  ## Exact 23 types & 10 modifiers matching `nimSemanticTokens.js`.
  result.tokenTypes = @SemanticTokenTypeNames
  result.tokenModifiers = @SemanticModifierNames

const DefaultNimSemanticLegend* = SemanticTokenLegend(
  tokenTypes: @SemanticTokenTypeNames,
  tokenModifiers: @SemanticModifierNames
)

func utf16UnitsToByteOffset(line: string; utf16Units: int): int =
  ## Convert a 0-based LSP UTF-16 code-unit column into a UTF-8 byte offset
  ## within `line`. Fast-paths ASCII without allocating.
  if utf16Units <= 0 or line.len == 0:
    return 0
  var asciiOnly = true
  let checkLen = min(utf16Units, line.len)
  for i in 0 ..< checkLen:
    if ord(line[i]) >= 0x80:
      asciiOnly = false
      break
  if asciiOnly:
    return checkLen
  var units = 0
  var i = 0
  while i < line.len and units < utf16Units:
    let b = uint8(line[i])
    if b < 0x80'u8:
      inc i
      inc units
    elif (b and 0xE0'u8) == 0xC0'u8:
      i = min(line.len, i + 2)
      inc units
    elif (b and 0xF0'u8) == 0xE0'u8:
      i = min(line.len, i + 3)
      inc units
    else:
      # 4-byte UTF-8 => surrogate pair (2 UTF-16 code units)
      i = min(line.len, i + 4)
      units += 2
  i

func decodeModifiersWithLegend(mask: int; legend: SemanticTokenLegend):
    set[SemanticModifier] =
  for bit in 0 ..< legend.tokenModifiers.len:
    if (mask and (1 shl bit)) != 0:
      let parsed = parseSemanticModifier(legend.tokenModifiers[bit])
      if parsed.ok:
        result.incl parsed.kind

proc decodeLspSemanticTokens*(rawData: openArray[int];
                              doc: Rope;
                              legend = DefaultNimSemanticLegend;
                              rangeStartByte = 0;
                              rangeEndByte = -1): SemanticDecodeResult =
  ## Decode a 5-int delta-encoded LSP `textDocument/semanticTokens/range` (or
  ## `/full`) `data` array directly against a `Rope` using O(log n) line
  ## lookups (zero whole-document flattening).
  if rawData.len mod 5 != 0:
    return SemanticDecodeResult(
      ok: false,
      error: "semantic tokens payload length " & $rawData.len &
             " is not a multiple of 5")
  let effEnd = if rangeEndByte < 0: doc.len else: min(rangeEndByte, doc.len)
  let totalLines = doc.newlineCount + 1
  result.ok = true
  result.tokens = newSeqOfCap[DecodedSemanticToken](rawData.len div 5)

  var curLine = 0
  var curChar = 0
  var cachedLineIdx = -1
  var cachedLineStart = 0
  var cachedLineText = ""

  var i = 0
  while i < rawData.len:
    let deltaLine = rawData[i]
    let deltaStart = rawData[i + 1]
    let length = rawData[i + 2]
    let typeIdx = rawData[i + 3]
    let modMask = rawData[i + 4]
    i += 5

    if deltaLine < 0 or deltaStart < 0 or length <= 0:
      continue
    curLine += deltaLine
    if deltaLine > 0:
      curChar = deltaStart
    else:
      curChar += deltaStart

    if curLine < 0 or curLine >= totalLines:
      continue
    if typeIdx < 0 or typeIdx >= legend.tokenTypes.len:
      continue
    let parsedType = parseSemanticTokenType(legend.tokenTypes[typeIdx])
    if not parsedType.ok:
      continue

    if curLine != cachedLineIdx:
      cachedLineIdx = curLine
      cachedLineStart = doc.lineStartOffset(curLine)
      let nextStart = if curLine + 1 < totalLines:
                        doc.lineStartOffset(curLine + 1) - 1
                      else:
                        doc.len
      cachedLineText = doc.sliceBytes(cachedLineStart, max(cachedLineStart, nextStart))

    let localStart = utf16UnitsToByteOffset(cachedLineText, curChar)
    let localEnd = utf16UnitsToByteOffset(cachedLineText, curChar + length)
    let absStart = cachedLineStart + localStart
    let absEnd = cachedLineStart + localEnd
    if absEnd <= absStart:
      continue
    if absEnd <= rangeStartByte or absStart >= effEnd:
      continue
    let clampedStart = max(absStart, rangeStartByte)
    let clampedEnd = min(absEnd, effEnd)
    if clampedEnd <= clampedStart:
      continue

    result.tokens.add DecodedSemanticToken(
      line: curLine,
      startChar: curChar,
      length: length,
      startByte: clampedStart,
      endByte: clampedEnd,
      tokenType: parsedType.kind,
      modifiers: decodeModifiersWithLegend(modMask, legend))

proc semanticTokensToResolvedSpans*(tokens: openArray[DecodedSemanticToken];
                                    languageId = ""): seq[ResolvedSpan] =
  ## Convert decoded document-absolute LSP semantic tokens into `hlSemantic`
  ## `ResolvedSpan`s (byte-addressed; cell offsets are computed on viewport
  ## line projection).
  result = newSeqOfCap[ResolvedSpan](tokens.len)
  for tok in tokens:
    if tok.endByte <= tok.startByte:
      continue
    result.add ResolvedSpan(
      startByte: tok.startByte,
      endByte: tok.endByte,
      startCell: 0,
      endCell: 0,
      class: semanticTypeToTokenClass(tok.tokenType, tok.modifiers),
      hasSemantic: true,
      semanticType: tok.tokenType,
      modifiers: tok.modifiers,
      layer: hlSemantic,
      languageId: languageId)

# ---------------------------------------------------------------------------
# Bounded per-(uri, version, range) LRU cache
# ---------------------------------------------------------------------------

proc initSemanticTokenCache*(): SemanticTokenCache =
  SemanticTokenCache(
    uriOrder: @[],
    byUri: initTable[string, SemanticUriSlot]())

proc invalidate*(cache: var SemanticTokenCache; uri: string; version: int) =
  if cache.byUri.hasKey(uri):
    if cache.byUri[uri].version != version:
      cache.byUri[uri] = SemanticUriSlot(
        version: version,
        order: @[],
        entries: initTable[SemanticRangeKey, seq[DecodedSemanticToken]]())

proc get*(cache: var SemanticTokenCache; uri: string; version: int;
          rangeKey: SemanticRangeKey;
          outTokens: var seq[DecodedSemanticToken]): bool =
  if not cache.byUri.hasKey(uri):
    inc cache.misses
    return false
  let slot = cache.byUri[uri]
  if slot.version != version or not slot.entries.hasKey(rangeKey):
    inc cache.misses
    return false
  # Touch LRU order
  var s = slot
  let idx = s.order.find(rangeKey)
  if idx >= 0 and idx < s.order.high:
    s.order.delete(idx)
    s.order.add rangeKey
    cache.byUri[uri] = s
  inc cache.hits
  outTokens = s.entries[rangeKey]
  true

proc put*(cache: var SemanticTokenCache; uri: string; version: int;
          rangeKey: SemanticRangeKey;
          tokens: seq[DecodedSemanticToken]) =
  if not cache.byUri.hasKey(uri):
    if cache.uriOrder.len >= MaxSemanticCacheUris:
      let oldestUri = cache.uriOrder[0]
      cache.uriOrder.delete(0)
      cache.byUri.del(oldestUri)
      inc cache.evictions
    cache.uriOrder.add uri
    cache.byUri[uri] = SemanticUriSlot(
      version: version,
      order: @[],
      entries: initTable[SemanticRangeKey, seq[DecodedSemanticToken]]())
  elif cache.byUri[uri].version != version:
    cache.byUri[uri] = SemanticUriSlot(
      version: version,
      order: @[],
      entries: initTable[SemanticRangeKey, seq[DecodedSemanticToken]]())

  var slot = cache.byUri[uri]
  let existing = slot.order.find(rangeKey)
  if existing >= 0:
    slot.order.delete(existing)
  elif slot.order.len >= MaxSemanticCachePerUri:
    let oldest = slot.order[0]
    slot.order.delete(0)
    slot.entries.del(oldest)
    inc cache.evictions
  slot.order.add rangeKey
  slot.entries[rangeKey] = tokens
  cache.byUri[uri] = slot

proc clear*(cache: var SemanticTokenCache) =
  cache.uriOrder.setLen(0)
  cache.byUri.clear()

# ---------------------------------------------------------------------------
# Deterministic multi-layer interval-splitting merger
# ---------------------------------------------------------------------------

proc splitByOverlay(base: ResolvedSpan; ov: ResolvedSpan;
                    into: var seq[ResolvedSpan]) =
  ## Split `base` around `ov` when `ov` takes precedence over `base` on their
  ## intersection `[max(base.start, ov.start), min(base.end, ov.end))`.
  if ov.endByte <= base.startByte or ov.startByte >= base.endByte:
    into.add base
    return
  if ov.startByte > base.startByte:
    var left = base
    left.endByte = ov.startByte
    left.endCell = 0
    left.startCell = 0
    into.add left
  if ov.endByte < base.endByte:
    var right = base
    right.startByte = ov.endByte
    right.startCell = 0
    right.endCell = 0
    into.add right

proc mergeHighlightLayers*(baseSpans, overlaySpans: openArray[ResolvedSpan]):
    seq[ResolvedSpan] =
  ## Deterministically merge `overlaySpans` onto `baseSpans` respecting the
  ## `HighlightLayer` precedence lattice:
  ##   `hlLexical < hlTreeSitter < hlInjection < hlSemantic`
  ##
  ## - Higher-layer spans split and override lower-layer spans ONLY on their
  ##   exact intersecting byte interval; untouched outer portions of the base
  ##   span remain intact.
  ## - Same-layer overlay spans override the base on their intersecting interval
  ##   (enabling later / more specific `.scm` captures to refine earlier ones).
  ## - Lower-layer overlay spans only fill gaps not covered by higher-layer base
  ##   spans.
  ## - When `hlSemantic` refines a syntactic span whose `languageId` is known
  ##   and the semantic span has empty `languageId`, the host `languageId` is
  ##   preserved.
  if overlaySpans.len == 0:
    result = @[]
    for sp in baseSpans:
      if sp.endByte > sp.startByte:
        result.add sp
    result.sort(proc(a, b: ResolvedSpan): int =
      result = cmp(a.startByte, b.startByte)
      if result == 0: result = cmp(a.endByte, b.endByte))
    return coalesceResolvedSpans(result)

  if baseSpans.len == 0:
    result = @[]
    for sp in overlaySpans:
      if sp.endByte > sp.startByte:
        result.add sp
    result.sort(proc(a, b: ResolvedSpan): int =
      result = cmp(a.startByte, b.startByte)
      if result == 0: result = cmp(a.endByte, b.endByte))
    return coalesceResolvedSpans(result)

  # Normalize and sort inputs
  var current: seq[ResolvedSpan] = @[]
  for sp in baseSpans:
    if sp.endByte > sp.startByte:
      current.add sp
  current.sort(proc(a, b: ResolvedSpan): int =
    result = cmp(a.startByte, b.startByte)
    if result == 0: result = cmp(a.endByte, b.endByte))

  var overlays: seq[ResolvedSpan] = @[]
  for sp in overlaySpans:
    if sp.endByte > sp.startByte:
      overlays.add sp
  overlays.sort(proc(a, b: ResolvedSpan): int =
    result = cmp(a.startByte, b.startByte)
    if result == 0: result = cmp(a.endByte, b.endByte))

  for ovRaw in overlays:
    var ov = ovRaw
    var next: seq[ResolvedSpan] = newSeqOfCap[ResolvedSpan](current.len + 2)
    var ovPieces: seq[ResolvedSpan] = @[ov]

    for b in current:
      if b.endByte <= ov.startByte or b.startByte >= ov.endByte:
        next.add b
        continue
      if ord(ov.layer) >= ord(b.layer):
        # Overlay wins on the intersection; preserve base outside intersection
        if ov.languageId.len == 0 and b.languageId.len > 0:
          for p in ovPieces.mitems:
            if p.languageId.len == 0:
              p.languageId = b.languageId
        splitByOverlay(b, ov, next)
      else:
        # Base outranks overlay; carve base out of overlay pieces
        next.add b
        var carved: seq[ResolvedSpan] = @[]
        for p in ovPieces:
          splitByOverlay(p, b, carved)
        ovPieces = carved

    for p in ovPieces:
      if p.endByte > p.startByte:
        next.add p
    current = next

  current.sort(proc(a, b: ResolvedSpan): int =
    result = cmp(a.startByte, b.startByte)
    if result == 0: result = cmp(a.endByte, b.endByte))
  coalesceResolvedSpans(current)
