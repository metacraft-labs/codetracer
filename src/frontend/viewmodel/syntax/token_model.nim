## token_model.nim — Unified, renderer-neutral syntax highlighting token model.
##
## Exercisable 100% headlessly without C FFI, I/O, or a renderer. Compiles
## under C, JS, and WASM.
##
## Re-exports the single canonical `TokenClass` enum from
## `viewmodel/syntax/token_class.nim`, extends it with the exact 23 LSP semantic
## token types and 10 modifiers matching `nim-langserver` and
## `src/frontend/languages/nimSemanticTokens.js`, defines the 4-layer precedence
## lattice (`hlLexical < hlTreeSitter < hlInjection < hlSemantic`) and the
## `ResolvedSpan` the core answers with. A consumer reads `ResolvedSpan`s
## directly: the one in the product is `rich_html_bridge`, which colours
## fenced code blocks.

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
