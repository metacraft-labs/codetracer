## syntax_highlight_vm.nim — Unified Headless Syntax Highlighting ViewModel.
##
## ONE shared, headless-exercisable syntax highlighting core for TUI, GPUI,
## ZGUI, and WebUI (Monaco replacement). Zero terminal, zero window, zero DOM,
## zero C FFI in this module (compiles under C, JS, and WASM).
##
## Architecture:
##   1. Owns a persistent O(log n) `Rope` + `VersionedDocument` timeline
##      (reconciling async results through `reconcile.nim` with `pkTreeSitter`
##      and `pkSemanticTokens`).
##   2. Drives an optional Tier 1 incremental Tree-sitter backend
##      (`SyntaxTier1Backend`, e.g., `ts_incremental.newTreeSitterBackend()`),
##      converting `ChangeSet`s to `SyntaxEdit`s in O(k * log n) with ZERO
##      whole-document string flattening.
##   3. Integrates Tier 2 Monarch lexical tokenizers (`viewmodel/syntax/lexical`)
##      seamlessly for both root languages and nested injected languages
##      (Python, Rust, C/C++, Go, JS/TS, JSON, YAML, Markdown, etc.).
##   4. Composes all 4 highlight layers deterministically:
##      `hlLexical < hlTreeSitter < hlInjection < hlSemantic`
##      strictly over `[viewportStartByte, viewportEndByte)` (`O(viewport)`).

import std/[algorithm, strutils, tables]
import ../editor/[rope, change_set, document_version, reconcile]
import ./lexical
import ./token_model
import ./semantic_layer
import ./injection_scanner
import ./syntax_backend

export token_model, semantic_layer, injection_scanner, syntax_backend

const
  LargeFileInjectionThreshold* = 128_000
    ## Above this size, root Tree-sitter files skip eager whole-file injection
    ## scans during edits and scan injections strictly around the viewport
    ## (`O(viewport)`), preserving zero-flatten incremental edit performance.
  TimelineMaterializeThreshold* = 512_000
    ## Maximum document size for maintaining a materialized string copy inside
    ## `VersionedDocument`. Larger documents use pure `Rope` + lightweight
    ## `ChangeSet` version history to guarantee zero 4 MB string allocations.
  MaxVersionSnapshots* = 64
  SyntaxTimelineDepth* = 256

type
  AsyncTreeSitterResult* = object
    computedAgainst*: DocumentVersion
    docLen*: int
    spans*: seq[ResolvedSpan]

  AsyncSemanticTokensResult* = object
    computedAgainst*: DocumentVersion
    docLen*: int
    rangeStartByte*: int
    rangeEndByte*: int
    rawData*: seq[int]
    legend*: SemanticTokenLegend

  SyntaxHighlightVM* = ref object
    path*: string
    uri*: string
    languageId*: string
    tabSize*: int
    rope*: Rope
    curVersion*: DocumentVersion
    timeline*: VersionedDocument
    timelineActive*: bool
    versionRopes: Table[int, Rope]
    versionOrder: seq[int]

    tier1*: SyntaxTier1Backend
    tsHandle*: SyntaxTreeHandle
    deferTreeSitter*: bool

    injections*: seq[InjectionRegion]
    asyncTreeSitterSpans*: seq[ResolvedSpan]
    hasAsyncTreeSitter*: bool

    semanticSpans*: seq[ResolvedSpan]
    semanticCache*: SemanticTokenCache
    stalenessReport*: StalenessReport

    fullParseCount*: int
    incrementalParseCount*: int
    lastParseStats*: SyntaxParseStats

func lexerIdForLanguage*(langId: string): LexerId =
  case normalizeLanguageId(langId)
  of "python": lxPython
  of "rust", "noir": lxRust
  of "c": lxC
  of "cpp": lxCpp
  of "go": lxGo
  of "javascript": lxJavaScript
  of "typescript": lxTypeScript
  of "java": lxJava
  of "ruby": lxRuby
  of "shell": lxShell
  of "json": lxJson
  of "yaml": lxYaml
  of "markdown": lxMarkdown
  of "ini": lxIni
  of "toml": lxToml
  of "nim": lxNim
  of "assembly": lxAsm
  else: lxNone

proc applyChangeSetToRope*(r: var Rope; cs: ChangeSet) =
  ## Apply `cs` directly to `r` in O(k * log n) — ZERO whole-document flattening!
  var pos = 0
  for s in cs.sections():
    case s.kind
    of skKeep:
      pos += s.keep
    of skReplace:
      r.replaceBytes(pos, pos + s.delete, s.insert)
      pos += s.insert.len

proc recordVersionRope(vm: SyntaxHighlightVM; v: DocumentVersion; r: Rope) =
  let ordV = v.ordinal
  vm.versionRopes[ordV] = r
  vm.versionOrder.add ordV
  while vm.versionOrder.len > MaxVersionSnapshots:
    let oldest = vm.versionOrder[0]
    vm.versionOrder.delete(0)
    vm.versionRopes.del(oldest)

proc tier1SupportsRoot(vm: SyntaxHighlightVM): bool =
  not vm.tier1.isNil and not vm.tier1.supportsLanguage.isNil and
    vm.tier1.supportsLanguage(vm.languageId)

proc shouldScanWholeDocInjections(vm: SyntaxHighlightVM): bool =
  if vm.languageId in ["markdown", "org", "asciidoc", "rst", "html"]:
    return vm.rope.len <= TimelineMaterializeThreshold
  vm.rope.len <= LargeFileInjectionThreshold

proc discoverDocumentInjections(vm: SyntaxHighlightVM): seq[InjectionRegion] =
  if not vm.shouldScanWholeDocInjections():
    return @[]
  result = scanInjectionsInRange(vm.rope, vm.languageId, 0, vm.rope.len)
  # Also merge any tree-sitter `injections.scm` query captures if a root tree exists
  if not vm.tier1.isNil and not vm.tsHandle.isNil and
     not vm.tier1.extractQueryInjections.isNil:
    let qInjs = vm.tier1.extractQueryInjections(vm.tsHandle, vm.rope, 0, vm.rope.len)
    for qi in qInjs:
      var dup = false
      for ex in result:
        if ex.startByte == qi.startByte and ex.endByte == qi.endByte and
           ex.languageId == qi.languageId:
          dup = true
          break
      if not dup:
        result.add qi

proc initVmCommon(vm: SyntaxHighlightVM; initialTextIfSmall: string;
                  hasMaterialized: bool) =
  vm.curVersion = InitialVersion
  vm.timelineActive = vm.rope.len <= TimelineMaterializeThreshold
  if vm.timelineActive:
    let txt = if hasMaterialized: initialTextIfSmall else: vm.rope.text
    vm.timeline = initVersionedDocument(txt, InitialVersion)
  vm.versionRopes = initTable[int, Rope]()
  vm.versionOrder = @[]
  vm.recordVersionRope(vm.curVersion, vm.rope)
  vm.semanticCache = initSemanticTokenCache()
  vm.stalenessReport = initStalenessReport()

  if vm.shouldScanWholeDocInjections():
    vm.injections = scanInjectionsInRange(vm.rope, vm.languageId, 0, vm.rope.len)
  else:
    vm.injections = @[]

  if not vm.tier1.isNil and not vm.deferTreeSitter:
    if vm.tier1SupportsRoot() or vm.injections.len > 0:
      vm.tsHandle = vm.tier1.parseFull(vm.languageId, vm.rope, vm.injections)
      inc vm.fullParseCount
      if not vm.tier1.lastStats.isNil:
        vm.lastParseStats = vm.tier1.lastStats(vm.tsHandle)

proc newSyntaxHighlightVM*(path, text: string;
                           tier1: SyntaxTier1Backend = nil;
                           uri = "";
                           languageId = "";
                           deferTreeSitter = false;
                           tabSize = 4): SyntaxHighlightVM =
  let lang = if languageId.len > 0: normalizeLanguageId(languageId)
             else: languageIdForPath(path)
  result = SyntaxHighlightVM(
    path: path,
    uri: if uri.len > 0: uri else: "file://" & path,
    languageId: lang,
    tabSize: tabSize,
    rope: initRope(text),
    tier1: tier1,
    deferTreeSitter: deferTreeSitter)
  result.initVmCommon(text, hasMaterialized = true)

proc newSyntaxHighlightVM*(rope: Rope; path: string;
                           tier1: SyntaxTier1Backend = nil;
                           uri = "";
                           languageId = "";
                           deferTreeSitter = false;
                           tabSize = 4): SyntaxHighlightVM =
  ## Construct directly from an existing `Rope` without flattening it!
  let lang = if languageId.len > 0: normalizeLanguageId(languageId)
             else: languageIdForPath(path)
  result = SyntaxHighlightVM(
    path: path,
    uri: if uri.len > 0: uri else: "file://" & path,
    languageId: lang,
    tabSize: tabSize,
    rope: rope,
    tier1: tier1,
    deferTreeSitter: deferTreeSitter)
  result.initVmCommon("", hasMaterialized = false)

func version*(vm: SyntaxHighlightVM): DocumentVersion =
  if vm.timelineActive: vm.timeline.version else: vm.curVersion

func lineCount*(vm: SyntaxHighlightVM): int =
  vm.rope.newlineCount + 1

func docLen*(vm: SyntaxHighlightVM): int =
  vm.rope.len

# ---------------------------------------------------------------------------
# Synchronous incremental edits (ZERO full-document flattening!)
# ---------------------------------------------------------------------------

proc remapSpansForChangeSet(spans: seq[ResolvedSpan]; cs: ChangeSet):
    seq[ResolvedSpan] =
  ## Keep spans untouched by `cs` (shifted to their new byte positions) and
  ## drop spans whose interior was edited (`srTextDerived` semantics).
  if spans.len == 0 or cs.isIdentity:
    return spans
  result = newSeqOfCap[ResolvedSpan](spans.len)
  for sp in spans:
    if cs.touchesRegion(sp.startByte, sp.endByte):
      continue
    let mf = cs.mapPos(sp.startByte, sideAfter)
    let mt = cs.mapPos(sp.endByte, sideBefore)
    if mf.kind == mapSurvived and mt.kind == mapSurvived and mt.pos > mf.pos:
      var moved = sp
      moved.startByte = mf.pos
      moved.endByte = mt.pos
      moved.startCell = 0
      moved.endCell = 0
      result.add moved

proc applyChangeSet*(vm: SyntaxHighlightVM; cs: ChangeSet): seq[SyntaxByteRange] =
  ## Apply `cs` to `vm.rope` in O(k * log n), advance document version, update
  ## incremental Tree-sitter trees via `ts_tree_edit` + `ts_parser_parse` over
  ## `Rope`, and remap/drop active overlay spans.
  result = @[]
  if cs.isIdentity:
    return
  let oldRope = vm.rope # O(1) persistent snapshot!
  applyChangeSetToRope(vm.rope, cs)

  if vm.timelineActive:
    if vm.rope.len > TimelineMaterializeThreshold:
      vm.timelineActive = false
      vm.curVersion = DocumentVersion(vm.timeline.version.ordinal + 1)
    else:
      vm.curVersion = vm.timeline.applyChanges(cs)
      vm.timeline.keepRecent(SyntaxTimelineDepth)
  else:
    vm.curVersion = DocumentVersion(vm.curVersion.ordinal + 1)

  vm.recordVersionRope(vm.curVersion, vm.rope)
  vm.semanticCache.invalidate(vm.uri, vm.curVersion.ordinal)
  vm.semanticSpans = remapSpansForChangeSet(vm.semanticSpans, cs)
  if vm.hasAsyncTreeSitter:
    vm.asyncTreeSitterSpans = remapSpansForChangeSet(vm.asyncTreeSitterSpans, cs)

  if vm.shouldScanWholeDocInjections():
    vm.injections = scanInjectionsInRange(vm.rope, vm.languageId, 0, vm.rope.len)
  else:
    vm.injections = @[]

  if not vm.tier1.isNil and not vm.deferTreeSitter:
    if vm.tier1SupportsRoot() or vm.injections.len > 0:
      if vm.tsHandle.isNil:
        vm.tsHandle = vm.tier1.parseFull(vm.languageId, vm.rope, vm.injections)
        inc vm.fullParseCount
      else:
        let edits = changeSetToSyntaxEdits(oldRope, vm.rope, cs)
        result = vm.tier1.applyEdits(vm.tsHandle, vm.languageId, vm.rope,
                                     edits, vm.injections)
        inc vm.incrementalParseCount
      if not vm.tier1.lastStats.isNil:
        vm.lastParseStats = vm.tier1.lastStats(vm.tsHandle)

proc syncFromTimeline*(vm: SyntaxHighlightVM; timeline: VersionedDocument) =
  ## Synchronize `vm` incrementally from a `VersionedDocument` timeline
  ## (such as `EditingDocument.timeline`).
  if vm.version == timeline.version and vm.rope.len == timeline.text.len:
    return
  if timeline.knows(vm.version) and vm.version < timeline.version:
    let delta = timeline.delta(vm.version)
    if delta.length == vm.rope.len:
      discard vm.applyChangeSet(delta)
      return
  # Fallback: full re-sync when timeline gap was forgotten or doc reloaded
  vm.rope = initRope(timeline.text)
  vm.curVersion = timeline.version
  vm.timelineActive = vm.rope.len <= TimelineMaterializeThreshold
  if vm.timelineActive:
    vm.timeline = timeline
  vm.recordVersionRope(vm.curVersion, vm.rope)
  vm.semanticCache.invalidate(vm.uri, vm.curVersion.ordinal)
  vm.semanticSpans.setLen(0)
  vm.injections =
    if vm.shouldScanWholeDocInjections():
      scanInjectionsInRange(vm.rope, vm.languageId, 0, vm.rope.len)
    else:
      @[]
  if not vm.tier1.isNil and not vm.deferTreeSitter:
    if vm.tier1SupportsRoot() or vm.injections.len > 0:
      vm.tsHandle = vm.tier1.parseFull(vm.languageId, vm.rope, vm.injections)
      inc vm.fullParseCount
      if not vm.tier1.lastStats.isNil:
        vm.lastParseStats = vm.tier1.lastStats(vm.tsHandle)

proc syncFromEditingDocument*[T](vm: SyntaxHighlightVM; doc: T) =
  ## Synchronize `vm` from any `EditingDocument`-shaped value carrying `.timeline`.
  vm.syncFromTimeline(doc.timeline)

# ---------------------------------------------------------------------------
# Synchronous & Asynchronous Semantic Token & Tree-sitter Reconciliation
# ---------------------------------------------------------------------------

proc applySemanticTokensRange*(vm: SyntaxHighlightVM;
                               rawData: openArray[int];
                               rangeStartByte = 0;
                               rangeEndByte = -1;
                               legend = DefaultNimSemanticLegend): bool =
  ## Decode and install an LSP `textDocument/semanticTokens/range` payload for
  ## the CURRENT document version (with bounded LRU cache lookup/population).
  let effEnd = if rangeEndByte < 0: vm.rope.len else: min(rangeEndByte, vm.rope.len)
  let rKey = SemanticRangeKey(
    startLine: vm.rope.lineOfOffset(max(0, rangeStartByte)),
    startCol: 0,
    endLine: vm.rope.lineOfOffset(max(0, effEnd)),
    endCol: 0)
  var decodedTokens: seq[DecodedSemanticToken]
  if not vm.semanticCache.get(vm.uri, vm.version.ordinal, rKey, decodedTokens):
    let dec = decodeLspSemanticTokens(rawData, vm.rope, legend,
                                      rangeStartByte, effEnd)
    if not dec.ok:
      return false
    decodedTokens = dec.tokens
    vm.semanticCache.put(vm.uri, vm.version.ordinal, rKey, decodedTokens)

  var newSpans = semanticTokensToResolvedSpans(decodedTokens, vm.languageId)
  # If a semantic token falls inside a nested injection region (e.g. a Markdown
  # fenced Nim block), attribute its languageId to the deepest containing injection!
  if vm.injections.len > 0:
    for idx in 0 ..< newSpans.len:
      var bestDepth = -1
      for reg in vm.injections:
        if newSpans[idx].startByte >= reg.startByte and
           newSpans[idx].endByte <= reg.endByte and reg.depth > bestDepth:
          bestDepth = reg.depth
          newSpans[idx].languageId = reg.languageId
  # Replace any previous semantic spans inside [rangeStartByte, effEnd), keeping
  # semantic spans outside that range untouched!
  var kept: seq[ResolvedSpan] = @[]
  for sp in vm.semanticSpans:
    if sp.endByte <= rangeStartByte or sp.startByte >= effEnd:
      kept.add sp
  vm.semanticSpans = mergeHighlightLayers(kept, newSpans)
  vm.stalenessReport.record(pkSemanticTokens, roApplied, drNotDropped)
  true

proc applyAsyncTreeSitterResult*(vm: SyntaxHighlightVM;
                                 res: AsyncTreeSitterResult): ReconcileOutcome =
  ## Reconcile an out-of-order asynchronous Tree-sitter highlight result
  ## through `reconcile.reconcile` (`pkTreeSitter`, `srTextDerived`), updating
  ## `vm.stalenessReport` with exact `roApplied` / `roMapped` / `roDropped` counts.
  if not vm.timelineActive:
    return roDropped
  if res.computedAgainst > vm.timeline.version:
    raise newException(VersionError,
      "applyAsyncTreeSitterResult: future version " & $res.computedAgainst &
      " > " & $vm.timeline.version)
  if not vm.timeline.knows(res.computedAgainst):
    vm.stalenessReport.record(pkTreeSitter, roDropped, drVersionForgotten)
    return roDropped

  if res.computedAgainst == vm.timeline.version:
    let pr = producerResult(pkTreeSitter, res.computedAgainst, res.docLen,
                            0, res.docLen)
    let verdict = reconcile(vm.timeline, pr, vm.stalenessReport)
    vm.asyncTreeSitterSpans = res.spans
    vm.hasAsyncTreeSitter = true
    return verdict.outcome

  var surviving: seq[ResolvedSpan] = @[]
  var anyMapped = false
  var anyDropped = false
  for sp in res.spans:
    if sp.endByte <= sp.startByte or sp.endByte > res.docLen or sp.startByte < 0:
      continue
    let pr = producerResult(pkTreeSitter, res.computedAgainst, res.docLen,
                            sp.startByte, sp.endByte)
    let verdict = reconcile(vm.timeline, pr, vm.stalenessReport)
    case verdict.outcome
    of roApplied, roMapped:
      var moved = sp
      moved.startByte = verdict.value.evidenceFrom
      moved.endByte = verdict.value.evidenceTo
      moved.startCell = 0
      moved.endCell = 0
      if moved.endByte > moved.startByte:
        surviving.add moved
        anyMapped = true
    of roDropped:
      anyDropped = true

  vm.asyncTreeSitterSpans = mergeHighlightLayers(@[], surviving)
  vm.hasAsyncTreeSitter = true
  if anyMapped: roMapped
  elif anyDropped: roDropped
  else: roMapped

proc applyAsyncSemanticTokensResult*(vm: SyntaxHighlightVM;
                                     res: AsyncSemanticTokensResult):
    ReconcileOutcome =
  ## Reconcile an out-of-order LSP `textDocument/semanticTokens/range` result
  ## through `reconcile.reconcile` (`pkSemanticTokens`, `srTextDerived`),
  ## decoding against the `Rope` snapshot at `res.computedAgainst` and counting
  ## every token's fate in `vm.stalenessReport`.
  if not vm.timelineActive:
    return roDropped
  if res.computedAgainst > vm.timeline.version:
    raise newException(VersionError,
      "applyAsyncSemanticTokensResult: future version " & $res.computedAgainst &
      " > " & $vm.timeline.version)
  if not vm.timeline.knows(res.computedAgainst):
    vm.stalenessReport.record(pkSemanticTokens, roDropped, drVersionForgotten)
    return roDropped

  let legend = if res.legend.tokenTypes.len > 0: res.legend
               else: DefaultNimSemanticLegend
  let srcRope =
    if vm.versionRopes.hasKey(res.computedAgainst.ordinal):
      vm.versionRopes[res.computedAgainst.ordinal]
    else:
      vm.rope
  let effEnd = if res.rangeEndByte < 0: srcRope.len
               else: min(res.rangeEndByte, srcRope.len)
  let dec = decodeLspSemanticTokens(res.rawData, srcRope, legend,
                                    res.rangeStartByte, effEnd)
  if not dec.ok:
    vm.stalenessReport.record(pkSemanticTokens, roDropped, drEvidenceEdited)
    return roDropped

  if res.computedAgainst == vm.timeline.version:
    let pr = producerResult(pkSemanticTokens, res.computedAgainst, res.docLen,
                            max(0, res.rangeStartByte), min(res.docLen, effEnd))
    let verdict = reconcile(vm.timeline, pr, vm.stalenessReport)
    let freshSpans = semanticTokensToResolvedSpans(dec.tokens, vm.languageId)
    var kept: seq[ResolvedSpan] = @[]
    for sp in vm.semanticSpans:
      if sp.endByte <= res.rangeStartByte or sp.startByte >= effEnd:
        kept.add sp
    vm.semanticSpans = mergeHighlightLayers(kept, freshSpans)
    return verdict.outcome

  var surviving: seq[ResolvedSpan] = @[]
  var anyMapped = false
  var anyDropped = false
  for tok in dec.tokens:
    if tok.endByte <= tok.startByte or tok.endByte > res.docLen:
      continue
    let pr = producerResult(pkSemanticTokens, res.computedAgainst, res.docLen,
                            tok.startByte, tok.endByte)
    let verdict = reconcile(vm.timeline, pr, vm.stalenessReport)
    case verdict.outcome
    of roApplied, roMapped:
      if verdict.value.evidenceTo > verdict.value.evidenceFrom:
        surviving.add ResolvedSpan(
          startByte: verdict.value.evidenceFrom,
          endByte: verdict.value.evidenceTo,
          class: semanticTypeToTokenClass(tok.tokenType, tok.modifiers),
          hasSemantic: true,
          semanticType: tok.tokenType,
          modifiers: tok.modifiers,
          layer: hlSemantic,
          languageId: vm.languageId)
        anyMapped = true
    of roDropped:
      anyDropped = true

  vm.semanticSpans = mergeHighlightLayers(vm.semanticSpans, surviving)
  if anyMapped: roMapped
  elif anyDropped: roDropped
  else: roMapped

# ---------------------------------------------------------------------------
# Tier 2 Monarch lexical highlighting helper (for root & injected regions)
# ---------------------------------------------------------------------------

proc lexLinesToSpans(langId: string; layer: HighlightLayer;
                     lines: openArray[string];
                     lineStartBytes: openArray[int];
                     entryContext = ""): seq[ResolvedSpan] =
  result = @[]
  let lexer = lexerIdForLanguage(langId)
  if lexer == lxNone:
    return
  var ctx = if entryContext.len > 0: entryContext else: initialContext(lexer)
  for idx in 0 ..< lines.len:
    let line = lines[idx]
    let baseByte = lineStartBytes[idx]
    let toks = monacoLineTokens(lexer, line, ctx)
    for ti, t in toks:
      let stop = if ti + 1 < toks.len: min(toks[ti + 1].start, line.len)
                 else: line.len
      if stop <= t.start:
        continue
      let cls = classForMonacoToken(t.tokenType)
      if cls == tcPlain:
        continue
      result.add ResolvedSpan(
        startByte: baseByte + t.start,
        endByte: baseByte + stop,
        class: cls,
        layer: layer,
        languageId: langId)

proc lexCssRegionInViewport(doc: Rope; reg: InjectionRegion;
                            vpStart, vpEnd: int): seq[ResolvedSpan] =
  ## Lightweight structural CSS lexer for injected `<style>` / ```css blocks
  ## (supports multi-line `/* ... */` comments, selectors, properties, hex/px
  ## values, strings, and `@rules`/`!important`).
  result = @[]
  var inComment = false
  var inBraces = false
  for sub in reg.subRanges:
    if sub.endByte <= sub.startByte:
      continue
    let slice = doc.sliceBytes(sub.startByte, sub.endByte)
    let n = slice.len
    var i = 0
    while i < n:
      let absI = sub.startByte + i
      if inComment:
        let closeC = slice.find("*/", i)
        let stop = if closeC >= 0: closeC + 2 else: n
        let s = max(vpStart, absI)
        let e = min(vpEnd, sub.startByte + stop)
        if e > s:
          result.add ResolvedSpan(startByte: s, endByte: e, class: tcComment,
                                  layer: hlInjection, languageId: "css")
        inComment = closeC < 0
        i = stop
        continue
      if i + 1 < n and slice[i] == '/' and slice[i + 1] == '*':
        inComment = true
        continue
      let ch = slice[i]
      if ch == '{':
        inBraces = true
        inc i
        continue
      if ch == '}':
        inBraces = false
        inc i
        continue
      if ch in {'"', '\''}:
        let q = ch
        var j = i + 1
        while j < n and slice[j] != q:
          if slice[j] == '\\' and j + 1 < n: inc j
          inc j
        if j < n: inc j
        let s = max(vpStart, absI)
        let e = min(vpEnd, sub.startByte + j)
        if e > s:
          result.add ResolvedSpan(startByte: s, endByte: e, class: tcString,
                                  layer: hlInjection, languageId: "css")
        i = j
        continue
      if ch == '#' and inBraces:
        var j = i + 1
        while j < n and slice[j] in {'0'..'9', 'a'..'f', 'A'..'F'}: inc j
        if j > i + 1:
          let s = max(vpStart, absI)
          let e = min(vpEnd, sub.startByte + j)
          if e > s:
            result.add ResolvedSpan(startByte: s, endByte: e, class: tcNumber,
                                    layer: hlInjection, languageId: "css")
          i = j
          continue
      if ch in {'0'..'9'} and inBraces:
        var j = i
        while j < n and slice[j] in {'0'..'9', '.', '%', 'a'..'z', 'A'..'Z'}: inc j
        let s = max(vpStart, absI)
        let e = min(vpEnd, sub.startByte + j)
        if e > s:
          result.add ResolvedSpan(startByte: s, endByte: e, class: tcNumber,
                                  layer: hlInjection, languageId: "css")
        i = j
        continue
      if ch in {'@', '!'}:
        var j = i + 1
        while j < n and slice[j] in {'a'..'z', 'A'..'Z', '-', '_'}: inc j
        if j > i + 1:
          let s = max(vpStart, absI)
          let e = min(vpEnd, sub.startByte + j)
          if e > s:
            result.add ResolvedSpan(startByte: s, endByte: e, class: tcKeyword,
                                    layer: hlInjection, languageId: "css")
          i = j
          continue
      if ch in {'a'..'z', 'A'..'Z', '-', '_', '.', '#'}:
        var j = i + 1
        while j < n and slice[j] in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}: inc j
        var cls = tcPlain
        if not inBraces:
          cls = if ch in {'.', '#'}: tcType else: tcTag
        else:
          var k = j
          while k < n and slice[k] in {' ', '\t'}: inc k
          if k < n and slice[k] == ':':
            cls = tcVariable
          else:
            cls = tcKeyword
        if cls != tcPlain:
          let s = max(vpStart, absI)
          let e = min(vpEnd, sub.startByte + j)
          if e > s:
            result.add ResolvedSpan(startByte: s, endByte: e, class: cls,
                                    layer: hlInjection, languageId: "css")
        i = j
        continue
      inc i

proc lexRegionInViewport(doc: Rope; reg: InjectionRegion;
                         vpStart, vpEnd: int): seq[ResolvedSpan] =
  ## Lex a non-Tree-sitter injected block (e.g., Python/Rust/JS/CSS/Markdown
  ## inside a Markdown/Org/AsciiDoc/reST/HTML/Nim doc-comment) over its
  ## intersection with `[vpStart, vpEnd)` using Monarch Tier 2 (`lexical.nim`).
  let norm = normalizeLanguageId(reg.languageId)
  if norm == "css":
    return lexCssRegionInViewport(doc, reg, vpStart, vpEnd)
  let lexer = lexerIdForLanguage(norm)
  if lexer == lxNone:
    return @[]
  var ctx = initialContext(lexer)
  result = @[]
  for sub in reg.subRanges:
    if sub.endByte <= sub.startByte:
      continue
    let slice = doc.sliceBytes(sub.startByte, sub.endByte)
    var pos = 0
    while pos < slice.len:
      var nl = slice.find('\n', pos)
      let lineEnd = if nl < 0: slice.len else: nl
      let cleanEnd = if lineEnd > pos and slice[lineEnd - 1] == '\r': lineEnd - 1
                     else: lineEnd
      let absStart = sub.startByte + pos
      let absEnd = sub.startByte + cleanEnd
      let lineText = slice[pos ..< cleanEnd]
      let toks = monacoLineTokens(lexer, lineText, ctx)
      if absEnd > vpStart and absStart < vpEnd:
        for ti, t in toks:
          let stop = if ti + 1 < toks.len: min(toks[ti + 1].start, lineText.len)
                     else: lineText.len
          if stop <= t.start: continue
          let cls = classForMonacoToken(t.tokenType)
          if cls == tcPlain: continue
          let s = max(vpStart, absStart + t.start)
          let e = min(vpEnd, absStart + stop)
          if e > s:
            result.add ResolvedSpan(
              startByte: s, endByte: e,
              class: cls,
              layer: hlInjection,
              languageId: norm)
      if nl < 0: break
      pos = nl + 1

proc lexHostMarkupStructural(langId: string; lines: openArray[string];
                             lineStartBytes: openArray[int]): seq[ResolvedSpan] =
  ## Structural host-layer highlighting for markup formats that lack a Monarch
  ## grammar (Org, AsciiDoc, reST, HTML) so headings, directives, and fence
  ## delimiters outside injected blocks are highlighted cleanly.
  result = @[]
  case langId
  of "org":
    for idx, line in lines:
      let t = line.strip()
      let low = t.toLowerAscii()
      let b = lineStartBytes[idx]
      if t.startsWith("*"):
        result.add ResolvedSpan(startByte: b, endByte: b + line.len,
                                class: tcMetatag, layer: hlLexical,
                                languageId: "org")
      elif low.startsWith("#+"):
        result.add ResolvedSpan(startByte: b, endByte: b + line.len,
                                class: tcKeyword, layer: hlLexical,
                                languageId: "org")
  of "asciidoc":
    for idx, line in lines:
      let t = line.strip()
      let b = lineStartBytes[idx]
      if t.startsWith("="):
        result.add ResolvedSpan(startByte: b, endByte: b + line.len,
                                class: tcMetatag, layer: hlLexical,
                                languageId: "asciidoc")
      elif (t.startsWith("[source") and t.endsWith("]")) or t == "----":
        result.add ResolvedSpan(startByte: b, endByte: b + line.len,
                                class: tcKeyword, layer: hlLexical,
                                languageId: "asciidoc")
  of "rst":
    for idx, line in lines:
      let t = line.strip()
      let b = lineStartBytes[idx]
      if t.startsWith(".. "):
        result.add ResolvedSpan(startByte: b, endByte: b + line.len,
                                class: tcKeyword, layer: hlLexical,
                                languageId: "rst")
  of "html":
    var inHtmlComment = false
    for idx, line in lines:
      let b = lineStartBytes[idx]
      var i = 0
      while i < line.len:
        if inHtmlComment:
          let closeCmt = line.find("-->", i)
          if closeCmt < 0:
            result.add ResolvedSpan(startByte: b + i, endByte: b + line.len,
                                    class: tcComment, layer: hlLexical,
                                    languageId: "html")
            break
          else:
            result.add ResolvedSpan(startByte: b + i, endByte: b + closeCmt + 3,
                                    class: tcComment, layer: hlLexical,
                                    languageId: "html")
            inHtmlComment = false
            i = closeCmt + 3
            continue
        let cmtStart = line.find("<!--", i)
        let lt = line.find('<', i)
        if cmtStart >= 0 and (lt < 0 or cmtStart <= lt):
          let closeCmt = line.find("-->", cmtStart + 4)
          if closeCmt < 0:
            result.add ResolvedSpan(startByte: b + cmtStart, endByte: b + line.len,
                                    class: tcComment, layer: hlLexical,
                                    languageId: "html")
            inHtmlComment = true
            break
          else:
            result.add ResolvedSpan(startByte: b + cmtStart, endByte: b + closeCmt + 3,
                                    class: tcComment, layer: hlLexical,
                                    languageId: "html")
            i = closeCmt + 3
            continue
        if lt < 0: break
        let gt = line.find('>', lt)
        if gt < 0: break
        result.add ResolvedSpan(startByte: b + lt, endByte: b + gt + 1,
                                class: tcTag, layer: hlLexical,
                                languageId: "html")
        i = gt + 1
  else:
    discard

# ---------------------------------------------------------------------------
# Viewport-bounded highlight resolution (`O(viewport)`)
# ---------------------------------------------------------------------------

proc viewportHighlights*(vm: SyntaxHighlightVM; firstLine, rowCount: int;
                         width: CellWidth = nil):
    seq[seq[ResolvedSpan]] =
  ## Resolve unified 4-layer highlights for 1-based lines
  ## `firstLine ..< firstLine + rowCount`.
  ##
  ## Complexity: O(log n) line lookups on `Rope` + O(viewport) Tree-sitter
  ## query execution (`ts_query_cursor_set_byte_range`) + O(viewport) overlay
  ## merging. ZERO whole-document flattening!
  if rowCount <= 0:
    return @[]
  let totalLines = vm.lineCount
  let startLine0 = max(0, firstLine - 1)
  let actualRows = min(rowCount, max(0, totalLines - startLine0))
  result = newSeq[seq[ResolvedSpan]](rowCount)
  if actualRows <= 0:
    return

  var lineStarts = newSeq[int](actualRows)
  var lineEnds = newSeq[int](actualRows)
  var lineTexts = newSeq[string](actualRows)

  let vpStartByte = vm.rope.lineStartOffset(startLine0)
  let vpEndByte =
    if startLine0 + actualRows < totalLines:
      vm.rope.lineStartOffset(startLine0 + actualRows)
    else:
      vm.rope.len

  # Slice the viewport bytes ONCE from Rope (`O(log n + viewportBytes)`)
  let vpSlice = vm.rope.sliceBytes(vpStartByte, vpEndByte)
  var localAt = 0
  for i in 0 ..< actualRows:
    let absStart = vpStartByte + localAt
    var nl = vpSlice.find('\n', localAt)
    let rawEnd = if nl < 0: vpSlice.len else: nl
    let cleanEnd = if rawEnd > localAt and vpSlice[rawEnd - 1] == '\r':
                     rawEnd - 1
                   else:
                     rawEnd
    lineStarts[i] = absStart
    lineEnds[i] = vpStartByte + cleanEnd
    lineTexts[i] = vpSlice[localAt ..< cleanEnd]
    localAt = if nl < 0: vpSlice.len else: nl + 1

  var combined: seq[ResolvedSpan] = @[]

  # Layer 1 & 2: Root Tree-sitter (or Async TS) OR Tier 2 Monarch lexical
  if vm.hasAsyncTreeSitter:
    for sp in vm.asyncTreeSitterSpans:
      if sp.endByte > vpStartByte and sp.startByte < vpEndByte:
        var clipped = sp
        clipped.startByte = max(sp.startByte, vpStartByte)
        clipped.endByte = min(sp.endByte, vpEndByte)
        combined.add clipped
  elif not vm.tier1.isNil and not vm.tsHandle.isNil:
    combined = vm.tier1.queryViewport(vm.tsHandle, vm.rope,
                                      vpStartByte, vpEndByte)
  elif not vm.deferTreeSitter:
    if vm.languageId == "css":
      let fullReg = InjectionRegion(
        languageId: "css",
        startByte: 0,
        endByte: vm.rope.len,
        depth: 0,
        kind: ikHtmlStyle,
        closed: true,
        subRanges: @[ByteSubRange(startByte: 0, endByte: vm.rope.len)])
      combined = lexCssRegionInViewport(vm.rope, fullReg, vpStartByte, vpEndByte)
      for idx in 0 ..< combined.len:
        combined[idx].layer = hlLexical
    else:
      let lexSpans = lexLinesToSpans(vm.languageId, hlLexical,
                                     lineTexts, lineStarts)
      if lexSpans.len > 0:
        combined = lexSpans
      else:
        combined = lexHostMarkupStructural(vm.languageId, lineTexts, lineStarts)

  # If root is a markup language (Markdown/Org/AsciiDoc/reST/HTML) AND we also
  # had a Tree-sitter handle for its child blocks, make sure host prose outside
  # injected blocks gets its Tier 2 Monarch / structural highlighting too!
  if not vm.tier1SupportsRoot() and not vm.hasAsyncTreeSitter and
     not vm.deferTreeSitter:
    let hostBase =
      if lexerIdForLanguage(vm.languageId) != lxNone:
        lexLinesToSpans(vm.languageId, hlLexical, lineTexts, lineStarts)
      else:
        lexHostMarkupStructural(vm.languageId, lineTexts, lineStarts)
    if hostBase.len > 0:
      combined = mergeHighlightLayers(hostBase, combined)

  # Layer 3: Nested injections inside viewport
  # For large Tier-1 files that skipped eager whole-doc scanning, scan ONLY
  # around the viewport (`O(viewport)`)!
  var activeInjections = vm.injections
  if not vm.shouldScanWholeDocInjections():
    let localInjs = scanInjectionsInRange(vm.rope, vm.languageId,
                                          vpStartByte, vpEndByte)
    if localInjs.len > 0:
      activeInjections = localInjs
      if not vm.tier1.isNil and not vm.deferTreeSitter:
        let tmpHandle = vm.tier1.parseFull("__viewport_inj__", vm.rope,
                                           localInjs)
        let injTsSpans = vm.tier1.queryViewport(tmpHandle, vm.rope,
                                                vpStartByte, vpEndByte)
        if injTsSpans.len > 0:
          combined = mergeHighlightLayers(combined, injTsSpans)

  # Overlay non-Tree-sitter injected languages (Python, Rust, JS, CSS, Markdown
  # inside Nim doc-comments, etc.) ordered by ascending depth so deeper
  # injections (depth 2) override shallower ones (depth 1)!
  if activeInjections.len > 0:
    var ordered = newSeqOfCap[int](activeInjections.len)
    for i, reg in activeInjections:
      if reg.endByte > vpStartByte and reg.startByte < vpEndByte:
        let hasTs = not vm.tier1.isNil and not vm.tier1.supportsLanguage.isNil and
                    vm.tier1.supportsLanguage(reg.languageId)
        if not hasTs:
          ordered.add i
    ordered.sort(proc(a, b: int): int =
      cmp(activeInjections[a].depth, activeInjections[b].depth))
    for idx in ordered:
      let reg = activeInjections[idx]
      var injSpans = lexRegionInViewport(vm.rope, reg, vpStartByte, vpEndByte)
      # Carve out any deeper nested injection regions (using their exact
      # `subRanges` so line-prefixed blocks preserve outer `> ` / `## ` tokens)
      # so a shallower non-TS layer (e.g., depth-1 Markdown inside a Nim `##`
      # doc-comment or ````markdown fence) never clobbers a deeper Tree-sitter
      # or lexical injection (e.g., depth-2 Nim or Python).
      if injSpans.len > 0:
        for other in activeInjections:
          if other.depth > reg.depth and
             other.endByte > reg.startByte and other.startByte < reg.endByte:
            for osub in other.subRanges:
              if osub.endByte <= osub.startByte:
                continue
              var carved: seq[ResolvedSpan] = @[]
              for sp in injSpans:
                if osub.endByte <= sp.startByte or osub.startByte >= sp.endByte:
                  carved.add sp
                else:
                  if osub.startByte > sp.startByte:
                    var l = sp
                    l.endByte = osub.startByte
                    carved.add l
                  if osub.endByte < sp.endByte:
                    var r = sp
                    r.startByte = osub.endByte
                    carved.add r
              injSpans = carved
      if injSpans.len > 0:
        combined = mergeHighlightLayers(combined, injSpans)

  # Layer 4: LSP semantic token overlay (`hlSemantic`)
  if vm.semanticSpans.len > 0:
    var vpSem: seq[ResolvedSpan] = @[]
    for sp in vm.semanticSpans:
      if sp.endByte > vpStartByte and sp.startByte < vpEndByte:
        var clipped = sp
        clipped.startByte = max(sp.startByte, vpStartByte)
        clipped.endByte = min(sp.endByte, vpEndByte)
        vpSem.add clipped
    if vpSem.len > 0:
      combined = mergeHighlightLayers(combined, vpSem)

  # Project document-absolute spans onto each viewport line with exact line-local
  # byte and cell coordinates!
  var spanIdx = 0
  for i in 0 ..< actualRows:
    let ls = lineStarts[i]
    let le = lineEnds[i]
    if le <= ls:
      result[i] = @[]
      continue
    while spanIdx < combined.len and combined[spanIdx].endByte <= ls:
      inc spanIdx
    var j = spanIdx
    var lineSpans: seq[ResolvedSpan] = @[]
    while j < combined.len and combined[j].startByte < le:
      let sp = combined[j]
      let a = max(sp.startByte, ls) - ls
      let b = min(sp.endByte, le) - ls
      if b > a:
        var localSp = sp
        localSp.startByte = a
        localSp.endByte = b
        if width.isNil:
          # No width handed in: a byte-only caller (rich HTML), no cells.
          localSp.startCell = 0
          localSp.endCell = 0
        else:
          localSp.startCell = syntaxCellOffsetAtByte(lineTexts[i], a, vm.tabSize, width)
          localSp.endCell = syntaxCellOffsetAtByte(lineTexts[i], b, vm.tabSize, width)
        lineSpans.add localSp
      inc j
    result[i] = coalesceResolvedSpans(lineSpans)

proc viewportLines*(vm: SyntaxHighlightVM; firstLine, rowCount: int): seq[string] =
  ## Slice 1-based lines `[firstLine ..< firstLine + rowCount)` from `vm.rope`
  ## in O(log n + viewportBytes).
  result = newSeq[string](max(0, rowCount))
  if rowCount <= 0: return
  let totalLines = vm.lineCount
  let startLine0 = max(0, firstLine - 1)
  let actualRows = min(rowCount, max(0, totalLines - startLine0))
  if actualRows <= 0: return
  let vpStart = vm.rope.lineStartOffset(startLine0)
  let vpEnd = if startLine0 + actualRows < totalLines:
                vm.rope.lineStartOffset(startLine0 + actualRows)
              else:
                vm.rope.len
  let slice = vm.rope.sliceBytes(vpStart, vpEnd)
  var at = 0
  for i in 0 ..< actualRows:
    let nl = slice.find('\n', at)
    let rawEnd = if nl < 0: slice.len else: nl
    let cleanEnd = if rawEnd > at and slice[rawEnd - 1] == '\r': rawEnd - 1
                   else: rawEnd
    result[i] = slice[at ..< cleanEnd]
    at = if nl < 0: slice.len else: nl + 1

proc viewportTuiSpans*(vm: SyntaxHighlightVM; firstLine, rowCount: int;
    width: CellWidth): seq[seq[TuiSpan]] =
  let resolved = vm.viewportHighlights(firstLine, rowCount, width)
  result = newSeq[seq[TuiSpan]](resolved.len)
  for i, spans in resolved:
    result[i] = toTuiSpans(spans)

proc viewportGpuiRuns*(vm: SyntaxHighlightVM; firstLine, rowCount: int;
    width: CellWidth): seq[seq[GpuiRun]] =
  let resolved = vm.viewportHighlights(firstLine, rowCount, width)
  let lines = vm.viewportLines(firstLine, rowCount)
  result = newSeq[seq[GpuiRun]](resolved.len)
  for i in 0 ..< resolved.len:
    result[i] = toGpuiRuns(lines[i], resolved[i], vm.tabSize, width)

proc viewportWebSpans*(vm: SyntaxHighlightVM; firstLine, rowCount: int;
    width: CellWidth): seq[seq[WebSpan]] =
  let resolved = vm.viewportHighlights(firstLine, rowCount, width)
  result = newSeq[seq[WebSpan]](resolved.len)
  for i, spans in resolved:
    result[i] = toWebCssClasses(spans)
