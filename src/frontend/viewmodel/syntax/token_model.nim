## token_model.nim — Unified, renderer-neutral syntax highlighting token model.
##
## Shared by every CodeTracer front-end (TUI, GPUI, ZGUI, WebUI Monaco
## replacement) and exercisable 100% headlessly without C FFI, I/O, or a
## renderer. Compiles under C, JS, and WASM.
##
## Re-exports the single canonical `TokenClass` enum from
## `viewmodel/syntax/token_class.nim`, extends it with the exact 23 LSP semantic
## token types and 10 modifiers matching `nim-langserver` and
## `src/frontend/languages/nimSemanticTokens.js`, defines the 4-layer precedence
## lattice (`hlLexical < hlTreeSitter < hlInjection < hlSemantic`), and
## provides deterministic projection helpers for every front-end surface.

import std/[strutils, unicode]
import ./token_class

export token_class

type
  SemanticTokenType* = enum
    ## Exact 23 LSP semantic token types matching `nim-langserver` and
    ## `src/frontend/languages/nimSemanticTokens.js` (`SEMANTIC_TOKEN_TYPES`).
    ## Ordinal order IS the LSP legend wire index.
    sttNamespace = "namespace"
    sttType = "type"
    sttClass = "class"
    sttEnum = "enum"
    sttInterface = "interface"
    sttStruct = "struct"
    sttTypeParameter = "typeParameter"
    sttParameter = "parameter"
    sttVariable = "variable"
    sttProperty = "property"
    sttEnumMember = "enumMember"
    sttFunction = "function"
    sttMethod = "method"
    sttMacro = "macro"
    sttKeyword = "keyword"
    sttModifier = "modifier"
    sttComment = "comment"
    sttString = "string"
    sttNumber = "number"
    sttRegexp = "regexp"
    sttOperator = "operator"
    sttDecorator = "decorator"
    sttLabel = "label"

  SemanticModifier* = enum
    ## Exact 10 LSP semantic token modifiers matching `nim-langserver` and
    ## `src/frontend/languages/nimSemanticTokens.js` (`SEMANTIC_TOKEN_MODIFIERS`).
    ## Bit position `1 shl ord(m)` IS the LSP bitmask wire contract.
    smDeclaration = "declaration"
    smDefinition = "definition"
    smReadonly = "readonly"
    smStatic = "static"
    smDeprecated = "deprecated"
    smAbstract = "abstract"
    smAsync = "async"
    smModification = "modification"
    smDocumentation = "documentation"
    smDefaultLibrary = "defaultLibrary"

  HighlightLayer* = enum
    ## Precedence lattice for multi-layer highlighting composition.
    ## Higher ordinal wins on overlapping byte ranges.
    hlLexical       ## Tier 2 Monarch / lexical tokenizer fallback
    hlTreeSitter    ## Tier 1 root tree-sitter incremental CST / .scm query
    hlInjection     ## Nested embedded grammar (Markdown/Org/Nim doc/HTML/TS)
    hlSemantic      ## LSP `textDocument/semanticTokens/range` refinement

  ResolvedSpan* = object
    ## A single resolved highlight span over a half-open range `[startByte, endByte)`
    ## (and its corresponding cell range `[startCell, endCell)` when projected to
    ## a line). Every front-end projects directly from `ResolvedSpan`.
    startByte*: int
    endByte*: int
    startCell*: int
    endCell*: int
    class*: TokenClass
    hasSemantic*: bool
    semanticType*: SemanticTokenType
    modifiers*: set[SemanticModifier]
    layer*: HighlightLayer
    languageId*: string

  TuiSpan* = object
    ## Terminal projection of a `ResolvedSpan` (cell-addressed).
    startCell*: int
    endCell*: int
    class*: TokenClass
    hasSemantic*: bool
    semanticType*: SemanticTokenType
    modifiers*: set[SemanticModifier]
    layer*: HighlightLayer
    languageId*: string

  GpuiRun* = object
    ## GPUI / ZGUI text-run projection of a line's `ResolvedSpan`s.
    ## Concatenating `.text` across all runs reproduces the exact line text.
    text*: string
    startByte*: int
    endByte*: int
    startCell*: int
    endCell*: int
    class*: TokenClass
    hasSemantic*: bool
    semanticType*: SemanticTokenType
    modifiers*: set[SemanticModifier]
    layer*: HighlightLayer
    languageId*: string

  WebSpan* = object
    ## WebUI (Monaco replacement) projection carrying deterministic CSS classes
    ## plus byte/cell ranges and semantic metadata.
    startByte*: int
    endByte*: int
    startCell*: int
    endCell*: int
    cssClasses*: seq[string]
    class*: TokenClass
    hasSemantic*: bool
    semanticType*: SemanticTokenType
    modifiers*: set[SemanticModifier]
    layer*: HighlightLayer
    languageId*: string

const
  SemanticTokenTypeCount* =
    ord(high(SemanticTokenType)) - ord(low(SemanticTokenType)) + 1
  SemanticModifierCount* =
    ord(high(SemanticModifier)) - ord(low(SemanticModifier)) + 1

  SemanticTokenTypeNames*: array[SemanticTokenTypeCount, string] = [
    "namespace", "type", "class", "enum", "interface", "struct",
    "typeParameter", "parameter", "variable", "property", "enumMember",
    "function", "method", "macro", "keyword", "modifier", "comment",
    "string", "number", "regexp", "operator", "decorator", "label"
  ]

  SemanticModifierNames*: array[SemanticModifierCount, string] = [
    "declaration", "definition", "readonly", "static", "deprecated",
    "abstract", "async", "modification", "documentation", "defaultLibrary"
  ]

func parseSemanticTokenType*(name: string): tuple[ok: bool, kind: SemanticTokenType] =
  for t in SemanticTokenType:
    if $t == name:
      return (true, t)
  (false, sttVariable)

func parseSemanticModifier*(name: string): tuple[ok: bool, kind: SemanticModifier] =
  for m in SemanticModifier:
    if $m == name:
      return (true, m)
  (false, smDeclaration)

func modifierBitmask*(mods: set[SemanticModifier]): int =
  for m in mods:
    result = result or (1 shl ord(m))

func decodeModifierBitmask*(mask: int): set[SemanticModifier] =
  for m in SemanticModifier:
    if (mask and (1 shl ord(m))) != 0:
      result.incl m

func semanticTypeToTokenClass*(stt: SemanticTokenType;
                               mods: set[SemanticModifier] = {}): TokenClass =
  ## Project an LSP `SemanticTokenType` + modifiers into the shared `TokenClass`
  ## palette used across TUI, GPUI, ZGUI, and WebUI themes.
  case stt
  of sttNamespace: tcNamespace
  of sttType, sttClass, sttEnum, sttInterface, sttStruct, sttTypeParameter:
    tcTypeIdentifier
  of sttParameter, sttVariable: tcVariable
  of sttProperty: tcIdentifier
  of sttEnumMember: tcType
  of sttFunction, sttMethod: tcIdentifier
  of sttMacro: tcTag
  of sttKeyword: tcKeyword
  of sttModifier: tcKeywordType
  of sttComment:
    if smDocumentation in mods: tcCommentDoc else: tcComment
  of sttString: tcString
  of sttNumber: tcNumber
  of sttRegexp: tcRegexp
  of sttOperator: tcOperator
  of sttDecorator: tcAttributeName
  of sttLabel: tcMetatag

func captureNameToTokenClass*(capture: string): TokenClass =
  ## Map standard Tree-sitter `.scm` highlight capture names (e.g.,
  ## `@keyword.function`, `@type.builtin`, `@variable.parameter`, `@comment.doc`)
  ## into `TokenClass`.
  if capture.len == 0:
    return tcPlain
  let c = if capture[0] == '@': capture[1 .. ^1] else: capture
  if c.startsWith("comment.documentation") or c.startsWith("comment.doc"):
    return tcCommentDoc
  if c.startsWith("comment"):
    return tcComment
  if c.startsWith("string.escape"):
    return tcStringEscape
  if c.startsWith("string.regexp") or c == "regexp":
    return tcRegexp
  if c.startsWith("string") or c == "character":
    return tcString
  if c.startsWith("number") or c == "float" or c == "integer":
    return tcNumber
  if c == "boolean" or c == "constant.builtin":
    return tcKeyword
  if c.startsWith("constant"):
    return tcType
  if c == "keyword.type":
    return tcKeywordType
  if c.startsWith("keyword") or c in ["conditional", "repeat", "exception",
                                       "include", "storageclass", "preproc"]:
    return tcKeyword
  if c == "type.builtin":
    return tcKeywordType
  if c.startsWith("type") or c == "constructor":
    return tcTypeIdentifier
  if c.startsWith("namespace") or c.startsWith("module"):
    return tcNamespace
  if c.startsWith("attribute") or c.startsWith("decorator"):
    return tcAttributeName
  if c == "function.macro":
    return tcTag
  if c.startsWith("function") or c.startsWith("method"):
    return tcIdentifier
  if c.startsWith("variable.parameter") or c == "parameter" or
     c.startsWith("variable.builtin"):
    return tcVariable
  if c.startsWith("variable") or c.startsWith("property") or c == "field":
    return tcIdentifier
  if c.startsWith("operator"):
    return tcOperator
  if c.startsWith("punctuation.bracket"):
    return tcBracket
  if c.startsWith("punctuation"):
    return tcPunctuation
  if c.startsWith("tag"):
    return tcTag
  if c.startsWith("label"):
    return tcMetatag
  if c.startsWith("markup.heading") or c.startsWith("title"):
    return tcMetatag
  if c.startsWith("markup.raw") or c.startsWith("markup.inline"):
    return tcString
  tcPlain

func captureNameToSemanticHint*(capture: string):
    tuple[hasSemantic: bool, stt: SemanticTokenType, mods: set[SemanticModifier]] =
  ## Optional semantic hint derived from fine-grained `.scm` capture names
  ## (not marked `hlSemantic`, so real LSP tokens always outrank it).
  let c = if capture.len > 0 and capture[0] == '@': capture[1 .. ^1] else: capture
  if c == "function.definition":
    return (true, sttFunction, {smDefinition})
  if c == "function.call" or c == "function":
    return (true, sttFunction, {})
  if c == "function.builtin":
    return (true, sttFunction, {smDefaultLibrary})
  if c == "function.method":
    return (true, sttMethod, {})
  if c == "function.macro":
    return (true, sttMacro, {})
  if c == "variable.parameter" or c == "parameter":
    return (true, sttParameter, {})
  if c == "variable.definition":
    return (true, sttVariable, {smDefinition})
  if c == "type.parameter":
    return (true, sttTypeParameter, {})
  if c == "type.definition":
    return (true, sttType, {smDefinition})
  if c == "type.builtin":
    return (true, sttType, {smDefaultLibrary})
  if c == "property" or c == "field":
    return (true, sttProperty, {})
  if c == "namespace" or c == "module":
    return (true, sttNamespace, {})
  if c == "attribute":
    return (true, sttDecorator, {})
  if c == "label":
    return (true, sttLabel, {})
  (false, sttVariable, {})

type CellWidth* = proc (glyph: string): int {.nimcall.}
  ## How many cells one glyph takes. The ViewModel layer owns no width table:
  ## the front end that draws cells hands in its renderer's
  ## (`isonim_tui/text/width.displayWidth`, which GPUI's editor shares).

proc syntaxCellOffsetAtByte*(line: string; byteOffset: int; tabSize: int;
                             width: CellWidth): int =
  ## Display cell offset for `byteOffset` within `line`, matching the editor's
  ## column policy (tabs expand to next `tabSize` stop; other glyphs take
  ## `width`'s cells, at least one; pure ASCII fast path allocates nothing).
  if byteOffset <= 0:
    return 0
  let stop = min(byteOffset, line.len)
  var asciiPlain = true
  for i in 0 ..< stop:
    let ch = line[i]
    if ord(ch) >= 0x80 or ch == '\t':
      asciiPlain = false
      break
  if asciiPlain:
    return stop
  var bytes = 0
  for r in runes(line):
    if bytes >= stop:
      break
    let s = $r
    bytes += s.len
    if r == Rune('\t') and tabSize > 0:
      result = (result div tabSize + 1) * tabSize
    else:
      result += max(1, width(s))

func tokenClassCssSlug*(cls: TokenClass): string =
  case cls
  of tcPlain: "plain"
  of tcKeyword: "keyword"
  of tcType: "type"
  of tcString: "string"
  of tcNumber: "number"
  of tcComment: "comment"
  of tcIdentifier: "identifier"
  of tcOperator: "operator"
  of tcPunctuation: "punctuation"
  of tcStringEscape: "string-escape"
  of tcBracket: "bracket"
  of tcTag: "tag"
  of tcTypeIdentifier: "type-identifier"
  of tcKeywordType: "keyword-type"
  of tcCommentDoc: "comment-doc"
  of tcRegexp: "regexp"
  of tcVariable: "variable"
  of tcNamespace: "namespace"
  of tcAttributeName: "attribute-name"
  of tcMetatag: "metatag"
  of tcFunction: "function"
  of tcKeywordOperator: "keyword-operator"

func coalesceResolvedSpans*(spans: openArray[ResolvedSpan]): seq[ResolvedSpan] =
  ## Drop empty spans and merge adjacent spans whose classification, semantic
  ## metadata, layer, and language all agree.
  result = @[]
  for sp in spans:
    if sp.endByte <= sp.startByte:
      continue
    if result.len > 0 and
       result[^1].endByte == sp.startByte and
       result[^1].endCell == sp.startCell and
       result[^1].class == sp.class and
       result[^1].hasSemantic == sp.hasSemantic and
       (not sp.hasSemantic or result[^1].semanticType == sp.semanticType) and
       result[^1].modifiers == sp.modifiers and
       result[^1].layer == sp.layer and
       result[^1].languageId == sp.languageId:
      result[^1].endByte = sp.endByte
      result[^1].endCell = sp.endCell
    else:
      result.add sp

func toTuiSpans*(spans: openArray[ResolvedSpan]): seq[TuiSpan] =
  ## Project `ResolvedSpan`s to terminal cell spans (dropping `tcPlain` spans
  ## without semantic metadata, and coalescing adjacent identical spans).
  result = @[]
  for sp in spans:
    if sp.endCell <= sp.startCell:
      continue
    if sp.class == tcPlain and not sp.hasSemantic:
      continue
    if result.len > 0 and
       result[^1].endCell == sp.startCell and
       result[^1].class == sp.class and
       result[^1].hasSemantic == sp.hasSemantic and
       (not sp.hasSemantic or result[^1].semanticType == sp.semanticType) and
       result[^1].modifiers == sp.modifiers and
       result[^1].layer == sp.layer and
       result[^1].languageId == sp.languageId:
      result[^1].endCell = sp.endCell
    else:
      result.add TuiSpan(
        startCell: sp.startCell,
        endCell: sp.endCell,
        class: sp.class,
        hasSemantic: sp.hasSemantic,
        semanticType: sp.semanticType,
        modifiers: sp.modifiers,
        layer: sp.layer,
        languageId: sp.languageId)

proc toGpuiRuns*(line: string; spans: openArray[ResolvedSpan];
                 tabSize: int; width: CellWidth): seq[GpuiRun] =
  ## Project `ResolvedSpan`s over `line` into contiguous text runs covering
  ## 100% of `line` (plain gaps filled with `tcPlain`). Shared by GPUI and ZGUI.
  result = @[]
  if line.len == 0:
    return
  var at = 0
  for sp in spans:
    let s = clamp(sp.startByte, 0, line.len)
    let e = clamp(sp.endByte, s, line.len)
    if e <= s or e <= at:
      continue
    let effStart = max(s, at)
    if effStart > at:
      let gapStartCell = syntaxCellOffsetAtByte(line, at, tabSize, width)
      let gapEndCell = syntaxCellOffsetAtByte(line, effStart, tabSize, width)
      result.add GpuiRun(
        text: line[at ..< effStart],
        startByte: at,
        endByte: effStart,
        startCell: gapStartCell,
        endCell: gapEndCell,
        class: tcPlain,
        hasSemantic: false,
        modifiers: {},
        layer: hlLexical,
        languageId: sp.languageId)
    let startCell = if effStart == s and sp.endCell > sp.startCell: sp.startCell
                    else: syntaxCellOffsetAtByte(line, effStart, tabSize, width)
    let endCell = if effStart == s and sp.endCell > sp.startCell: sp.endCell
                  else: syntaxCellOffsetAtByte(line, e, tabSize, width)
    result.add GpuiRun(
      text: line[effStart ..< e],
      startByte: effStart,
      endByte: e,
      startCell: startCell,
      endCell: endCell,
      class: sp.class,
      hasSemantic: sp.hasSemantic,
      semanticType: sp.semanticType,
      modifiers: sp.modifiers,
      layer: sp.layer,
      languageId: sp.languageId)
    at = e
  if at < line.len:
    let lang = if spans.len > 0: spans[^1].languageId else: ""
    result.add GpuiRun(
      text: line[at .. ^1],
      startByte: at,
      endByte: line.len,
      startCell: syntaxCellOffsetAtByte(line, at, tabSize, width),
      endCell: syntaxCellOffsetAtByte(line, line.len, tabSize, width),
      class: tcPlain,
      hasSemantic: false,
      modifiers: {},
      layer: hlLexical,
      languageId: lang)

func cssClassesForSpan*(sp: ResolvedSpan): seq[string] =
  ## Deterministic CSS class list for WebUI (Monaco replacement) rendering.
  result = @["ct-tok-" & tokenClassCssSlug(sp.class)]
  if sp.hasSemantic:
    result.add "ct-sem-" & $sp.semanticType
  for m in SemanticModifier:
    if m in sp.modifiers:
      result.add "ct-mod-" & $m
  if sp.layer == hlInjection:
    result.add "ct-layer-injection"
  elif sp.layer == hlSemantic:
    result.add "ct-layer-semantic"
  if sp.languageId.len > 0:
    result.add "ct-lang-" & sp.languageId

func toWebCssClasses*(spans: openArray[ResolvedSpan]): seq[WebSpan] =
  ## Project `ResolvedSpan`s to WebUI CSS-classified spans.
  result = newSeqOfCap[WebSpan](spans.len)
  for sp in spans:
    if sp.endByte <= sp.startByte:
      continue
    if sp.class == tcPlain and not sp.hasSemantic:
      continue
    result.add WebSpan(
      startByte: sp.startByte,
      endByte: sp.endByte,
      startCell: sp.startCell,
      endCell: sp.endCell,
      cssClasses: cssClassesForSpan(sp),
      class: sp.class,
      hasSemantic: sp.hasSemantic,
      semanticType: sp.semanticType,
      modifiers: sp.modifiers,
      layer: sp.layer,
      languageId: sp.languageId)

func toWebSemanticTokens*(lineSpans: openArray[seq[ResolvedSpan]]): seq[int] =
  ## Encode resolved semantic spans (in line-local byte coordinates) into the
  ## exact 5-int delta-encoded LSP / Monaco wire format matching
  ## `src/frontend/languages/nimSemanticTokens.js`.
  result = @[]
  var prevLine = 0
  var prevStart = 0
  for lineIdx, spans in lineSpans:
    for sp in spans:
      if not sp.hasSemantic or sp.endByte <= sp.startByte:
        continue
      let deltaLine = lineIdx - prevLine
      let deltaStart = if deltaLine == 0: sp.startByte - prevStart
                       else: sp.startByte
      let length = sp.endByte - sp.startByte
      result.add deltaLine
      result.add deltaStart
      result.add length
      result.add ord(sp.semanticType)
      result.add modifierBitmask(sp.modifiers)
      prevLine = lineIdx
      prevStart = sp.startByte
