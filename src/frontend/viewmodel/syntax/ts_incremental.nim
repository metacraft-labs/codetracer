## ts_incremental.nim — Native Incremental Tree-sitter, `.scm` Query &
## Multi-Range `InjectionTree` Engine for CodeTracer's Unified Syntax Core.
##
## Directly binds the full Tree-sitter incremental & query C API from
## `<tree_sitter/api.h>`:
##   - `ts_tree_edit` (`TSInputEdit`)
##   - `ts_parser_parse` with zero-flatten `Rope` `TSInput` chunk reader
##   - `ts_parser_set_included_ranges` (`TSRange*`) for disjoint nested injections
##   - `ts_tree_get_changed_ranges`
##   - `ts_query_new` / `ts_query_cursor_set_byte_range` / `ts_query_cursor_next_match`
##     with full predicate evaluation (`#eq?`, `#any-of?`, `#match?`, `#set!`)
##
## Links `libcodetracer_tui_grammars.a` + `-ltree-sitter`. Kept outside
## `codetracer_embed.nim` so JS/WASM and non-tree-sitter builds never link C FFI,
## while plugging seamlessly into `SyntaxHighlightVM` via `newTreeSitterBackend()`.

import std/[algorithm, os, strutils, tables]
import ../editor/rope
import ./token_model
import ./semantic_layer
import ./injection_scanner
import ./syntax_backend
import ./ts_queries

const
  repoRoot =
    currentSourcePath().parentDir().parentDir().parentDir().parentDir().parentDir()
  defaultCtGrammarArchive =
    repoRoot / "build/grammars/libcodetracer_tui_grammars.a"
  ctGrammarArchive* {.strdefine.} = defaultCtGrammarArchive

{.passl: ctGrammarArchive & " -ltree-sitter".}

# ---------------------------------------------------------------------------
# Raw Tree-sitter C API bindings (`<tree_sitter/api.h>`)
# ---------------------------------------------------------------------------

type
  TSLanguage* {.importc, header: "<tree_sitter/api.h>", incompleteStruct.} = object
  TSParser* {.importc, header: "<tree_sitter/api.h>", incompleteStruct.} = object
  TSTree* {.importc, header: "<tree_sitter/api.h>", incompleteStruct.} = object
  TSQuery* {.importc, header: "<tree_sitter/api.h>", incompleteStruct.} = object
  TSQueryCursor* {.importc, header: "<tree_sitter/api.h>", incompleteStruct.} = object

  TSNode* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
  TSTreeCursor* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object

  TSPoint* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    row*: uint32
    column*: uint32

  TSRange* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    start_point*: TSPoint
    end_point*: TSPoint
    start_byte*: uint32
    end_byte*: uint32

  TSInputEncoding* {.importc, header: "<tree_sitter/api.h>", size: sizeof(cint).} = enum
    TSInputEncodingUTF8 = 0
    TSInputEncodingUTF16LE = 1
    TSInputEncodingUTF16BE = 2
    TSInputEncodingCustom = 3

  ConstCString {.importc: "const char*".} = cstring

  TSReadFunc* = proc(payload: pointer; byte_index: uint32;
                     position: TSPoint; bytes_read: ptr uint32): ConstCString {.cdecl.}

  TSInput* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    payload*: pointer
    read*: TSReadFunc
    encoding*: TSInputEncoding
    decode*: pointer

  TSInputEdit* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    start_byte*: uint32
    old_end_byte*: uint32
    new_end_byte*: uint32
    start_point*: TSPoint
    old_end_point*: TSPoint
    new_end_point*: TSPoint

  TSQueryCapture* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    node*: TSNode
    index*: uint32

  TSQueryMatch* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    id*: uint32
    pattern_index*: uint16
    capture_count*: uint16
    captures*: ptr UncheckedArray[TSQueryCapture]

  TSQueryPredicateStepType* {.importc, header: "<tree_sitter/api.h>",
                              size: sizeof(cint).} = enum
    TSQueryPredicateStepTypeDone = 0
    TSQueryPredicateStepTypeCapture = 1
    TSQueryPredicateStepTypeString = 2

  TSQueryPredicateStep* {.importc, header: "<tree_sitter/api.h>", bycopy.} = object
    `type`*: TSQueryPredicateStepType
    value_id*: uint32

  TSQueryError* {.importc, header: "<tree_sitter/api.h>", size: sizeof(cint).} = enum
    TSQueryErrorNone = 0
    TSQueryErrorSyntax = 1
    TSQueryErrorNodeType = 2
    TSQueryErrorField = 3
    TSQueryErrorCapture = 4
    TSQueryErrorStructure = 5
    TSQueryErrorLanguage = 6

proc c_free(p: pointer) {.importc: "free", header: "<stdlib.h>".}

# Parser
proc ts_parser_new(): ptr TSParser {.importc, header: "<tree_sitter/api.h>".}
proc ts_parser_delete(self: ptr TSParser) {.importc, header: "<tree_sitter/api.h>".}
proc ts_parser_set_language(self: ptr TSParser; lang: ptr TSLanguage): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_parser_set_included_ranges(self: ptr TSParser; ranges: ptr TSRange;
                                   count: uint32): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_parser_parse(self: ptr TSParser; old_tree: ptr TSTree;
                     input: TSInput): ptr TSTree
  {.importc, header: "<tree_sitter/api.h>".}

# Tree
proc ts_tree_delete(self: ptr TSTree) {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_root_node(self: ptr TSTree): TSNode
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_edit(self: ptr TSTree; edit: ptr TSInputEdit)
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_get_changed_ranges(old_tree, new_tree: ptr TSTree;
                                length: ptr uint32): ptr UncheckedArray[TSRange]
  {.importc, header: "<tree_sitter/api.h>".}

# Node & Cursor
proc ts_node_type(self: TSNode): cstring {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_is_named(self: TSNode): bool {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_start_byte(self: TSNode): uint32 {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_end_byte(self: TSNode): uint32 {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_child_count(self: TSNode): uint32 {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_new(node: TSNode): TSTreeCursor
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_delete(self: ptr TSTreeCursor)
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_current_node(self: ptr TSTreeCursor): TSNode
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_first_child(self: ptr TSTreeCursor): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_next_sibling(self: ptr TSTreeCursor): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_parent(self: ptr TSTreeCursor): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_first_child_for_byte(self: ptr TSTreeCursor;
                                              goal_byte: uint32): int64
  {.importc, header: "<tree_sitter/api.h>".}

# Query
proc ts_query_new(lang: ptr TSLanguage; source: cstring; source_len: uint32;
                  error_offset: ptr uint32; error_type: ptr TSQueryError): ptr TSQuery
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_delete(self: ptr TSQuery) {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_capture_name_for_id(self: ptr TSQuery; index: uint32;
                                  length: ptr uint32): cstring
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_string_value_for_id(self: ptr TSQuery; index: uint32;
                                  length: ptr uint32): cstring
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_predicates_for_pattern(self: ptr TSQuery; pattern_index: uint32;
                                     step_count: ptr uint32):
    ptr UncheckedArray[TSQueryPredicateStep]
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_cursor_new(): ptr TSQueryCursor
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_cursor_delete(self: ptr TSQueryCursor)
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_cursor_set_byte_range(self: ptr TSQueryCursor;
                                    start_byte, end_byte: uint32): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_cursor_exec(self: ptr TSQueryCursor; query: ptr TSQuery;
                          node: TSNode)
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_query_cursor_next_match(self: ptr TSQueryCursor;
                                match: ptr TSQueryMatch): bool
  {.importc, header: "<tree_sitter/api.h>".}

# Vendored grammar symbols from `libcodetracer_tui_grammars.a`
proc tree_sitter_nim(): ptr TSLanguage {.importc.}
proc tree_sitter_aiken(): ptr TSLanguage {.importc.}
proc tree_sitter_cairo(): ptr TSLanguage {.importc.}
proc tree_sitter_cadence(): ptr TSLanguage {.importc.}
proc tree_sitter_circom(): ptr TSLanguage {.importc.}
proc tree_sitter_leo(): ptr TSLanguage {.importc.}
proc tree_sitter_masm(): ptr TSLanguage {.importc.}
proc tree_sitter_move_on_aptos(): ptr TSLanguage {.importc.}
proc tree_sitter_sway(): ptr TSLanguage {.importc.}
proc tree_sitter_tolk(): ptr TSLanguage {.importc.}
proc tree_sitter_toml(): ptr TSLanguage {.importc.}

# ---------------------------------------------------------------------------
# Language registry & compiled query cache
# ---------------------------------------------------------------------------

proc tsLanguageFor*(langId: string): ptr TSLanguage =
  case normalizeLanguageId(langId)
  of "nim": tree_sitter_nim()
  of "aiken": tree_sitter_aiken()
  of "cairo": tree_sitter_cairo()
  of "cadence": tree_sitter_cadence()
  of "circom": tree_sitter_circom()
  of "leo": tree_sitter_leo()
  of "masm": tree_sitter_masm()
  of "move": tree_sitter_move_on_aptos()
  of "sway": tree_sitter_sway()
  of "tolk": tree_sitter_tolk()
  of "toml": tree_sitter_toml()
  else: nil

proc supportsTreeSitterLanguage*(langId: string): bool =
  tsLanguageFor(langId) != nil

type
  CompiledQuery = object
    raw: ptr TSQuery
    captureNames: Table[uint32, string]
    compileError: string

var
  highlightQueryCache: Table[string, CompiledQuery]
  injectionQueryCache: Table[string, CompiledQuery]

proc compileQuery(lang: ptr TSLanguage; scm: string): CompiledQuery =
  if lang == nil or scm.len == 0:
    return CompiledQuery(raw: nil)
  var errOff: uint32 = 0
  var errType: TSQueryError = TSQueryErrorNone
  let q = ts_query_new(lang, scm.cstring, uint32(scm.len),
                       addr errOff, addr errType)
  if q == nil:
    return CompiledQuery(
      raw: nil,
      compileError: "TSQuery compile error " & $errType & " at byte " & $errOff)
  result = CompiledQuery(raw: q, captureNames: initTable[uint32, string]())

proc getHighlightQuery*(langId: string): ptr TSQuery =
  let norm = normalizeLanguageId(langId)
  if not highlightQueryCache.hasKey(norm):
    let scm = highlightsQueryFor(norm)
    let lang = tsLanguageFor(norm)
    highlightQueryCache[norm] = compileQuery(lang, scm)
  highlightQueryCache[norm].raw

proc getHighlightQueryError*(langId: string): string =
  let norm = normalizeLanguageId(langId)
  discard getHighlightQuery(norm)
  highlightQueryCache[norm].compileError

proc getInjectionQuery*(langId: string): ptr TSQuery =
  let norm = normalizeLanguageId(langId)
  if not injectionQueryCache.hasKey(norm):
    let scm = injectionsQueryFor(norm)
    let lang = tsLanguageFor(norm)
    injectionQueryCache[norm] = compileQuery(lang, scm)
  injectionQueryCache[norm].raw

proc getInjectionQueryError*(langId: string): string =
  let norm = normalizeLanguageId(langId)
  discard getInjectionQuery(norm)
  injectionQueryCache[norm].compileError

proc captureName(q: ptr TSQuery; idx: uint32): string =
  var n: uint32 = 0
  let p = ts_query_capture_name_for_id(q, idx, addr n)
  if p == nil or n == 0: return ""
  result = newString(int(n))
  copyMem(addr result[0], p, int(n))

proc stringValue(q: ptr TSQuery; idx: uint32): string =
  var n: uint32 = 0
  let p = ts_query_string_value_for_id(q, idx, addr n)
  if p == nil or n == 0: return ""
  result = newString(int(n))
  copyMem(addr result[0], p, int(n))

# ---------------------------------------------------------------------------
# Zero-flatten Rope TSInput reader with instrumentation
# ---------------------------------------------------------------------------

const
  RopeReadChunkBytes* = 1024

type
  RopeReaderCtx = object
    rope: ptr Rope
    buf: string
    readBytes: int
    readCallbacks: int

proc ropeTsRead(payload: pointer; byteIndex: uint32;
                position: TSPoint; bytesRead: ptr uint32): ConstCString {.cdecl.} =
  discard position
  let ctx = cast[ptr RopeReaderCtx](payload)
  let idx = int(byteIndex)
  let docLen = ctx.rope[].len
  if idx < 0 or idx >= docLen:
    bytesRead[] = 0'u32
    return ConstCString(nil)
  let stop = min(docLen, idx + RopeReadChunkBytes)
  ctx.buf = ctx.rope[].sliceBytes(idx, stop)
  let n = ctx.buf.len
  if n == 0:
    bytesRead[] = 0'u32
    return ConstCString(nil)
  ctx.readBytes += n
  inc ctx.readCallbacks
  bytesRead[] = uint32(n)
  ConstCString(ctx.buf.cstring)

proc makeRopeInput(ctx: ptr RopeReaderCtx): TSInput =
  zeroMem(addr result, sizeof(TSInput))
  result.payload = ctx
  result.read = ropeTsRead
  result.encoding = TSInputEncodingUTF8
  result.decode = nil

proc toTsPoint(p: SyntaxPoint): TSPoint =
  TSPoint(row: uint32(max(0, p.row)), column: uint32(max(0, p.col)))

proc toTsEdit(e: SyntaxEdit): TSInputEdit =
  TSInputEdit(
    start_byte: uint32(max(0, e.startByte)),
    old_end_byte: uint32(max(0, e.oldEndByte)),
    new_end_byte: uint32(max(0, e.newEndByte)),
    start_point: toTsPoint(e.startPoint),
    old_end_point: toTsPoint(e.oldEndPoint),
    new_end_point: toTsPoint(e.newEndPoint))

proc toTsRange(doc: Rope; sub: ByteSubRange): TSRange =
  let sp = pointAtOffset(doc, sub.startByte)
  let ep = pointAtOffset(doc, sub.endByte)
  TSRange(
    start_point: toTsPoint(sp),
    end_point: toTsPoint(ep),
    start_byte: uint32(max(0, sub.startByte)),
    end_byte: uint32(max(0, sub.endByte)))

# ---------------------------------------------------------------------------
# Predicate evaluator for `.scm` queries (`#eq?`, `#any-of?`, `#match?`, `#set!`)
# ---------------------------------------------------------------------------

proc matchSimpleRegex(text, pattern: string): bool =
  ## Fast, zero-dependency predicate matcher for standard `.scm` `#match?`
  ## patterns (prefix anchors `^##`, identifier classes `^[A-Z][A-Z0-9_]+$`,
  ## `^[A-Z]`, and literal substring fallback).
  if pattern == "^##":
    return text.startsWith("##")
  if pattern == "^[A-Z][A-Z0-9_]+$":
    if text.len < 2 or text[0] notin {'A'..'Z'}:
      return false
    for i in 1 ..< text.len:
      if text[i] notin {'A'..'Z', '0'..'9', '_'}:
        return false
    return true
  if pattern == "^[A-Z]":
    return text.len > 0 and text[0] in {'A'..'Z'}
  if pattern.startsWith("^") and pattern.endsWith("$"):
    return text == pattern[1 ..< pattern.len - 1]
  if pattern.startsWith("^"):
    return text.startsWith(pattern[1 .. ^1])
  if pattern.endsWith("$"):
    return text.endsWith(pattern[0 ..< pattern.len - 1])
  pattern in text

proc captureText(doc: Rope; match: TSQueryMatch; captureIdx: uint32): string =
  for i in 0 ..< int(match.capture_count):
    let cap = match.captures[i]
    if cap.index == captureIdx:
      let s = int(ts_node_start_byte(cap.node))
      let e = int(ts_node_end_byte(cap.node))
      if e > s and s >= 0 and e <= doc.len:
        return doc.sliceBytes(s, e)
  ""

proc evaluatePredicates(q: ptr TSQuery; match: TSQueryMatch; doc: Rope;
                        setProps: var seq[(string, string)]): bool =
  ## Evaluate all predicates attached to `match.pattern_index`. Returns `false`
  ## if any filtering predicate fails; populates `setProps` for `#set!` directives.
  var stepCount: uint32 = 0
  let steps = ts_query_predicates_for_pattern(q, uint32(match.pattern_index),
                                             addr stepCount)
  if steps == nil or stepCount == 0:
    return true
  var i = 0
  let n = int(stepCount)
  while i < n:
    # Collect one predicate up to TSQueryPredicateStepTypeDone
    var start = i
    while i < n and steps[i].`type` != TSQueryPredicateStepTypeDone:
      inc i
    let count = i - start
    inc i # skip Done
    if count <= 0:
      continue
    if steps[start].`type` != TSQueryPredicateStepTypeString:
      continue
    let op = stringValue(q, steps[start].value_id)
    case op
    of "any-of?", "not-any-of?":
      if count >= 3 and steps[start + 1].`type` == TSQueryPredicateStepTypeCapture:
        let txt = captureText(doc, match, steps[start + 1].value_id)
        var matched = false
        for k in start + 2 ..< start + count:
          if steps[k].`type` == TSQueryPredicateStepTypeString and
             stringValue(q, steps[k].value_id) == txt:
            matched = true
            break
        if (op == "any-of?" and not matched) or
           (op == "not-any-of?" and matched):
          return false
    of "eq?", "not-eq?":
      if count == 3 and steps[start + 1].`type` == TSQueryPredicateStepTypeCapture:
        let lhs = captureText(doc, match, steps[start + 1].value_id)
        let rhs =
          if steps[start + 2].`type` == TSQueryPredicateStepTypeString:
            stringValue(q, steps[start + 2].value_id)
          else:
            captureText(doc, match, steps[start + 2].value_id)
        let eq = lhs == rhs
        if (op == "eq?" and not eq) or (op == "not-eq?" and eq):
          return false
    of "match?", "not-match?", "lua-match?", "not-lua-match?":
      if count == 3 and
         steps[start + 1].`type` == TSQueryPredicateStepTypeCapture and
         steps[start + 2].`type` == TSQueryPredicateStepTypeString:
        let txt = captureText(doc, match, steps[start + 1].value_id)
        let pat = stringValue(q, steps[start + 2].value_id)
        let matched = matchSimpleRegex(txt, pat)
        let negated = op.startsWith("not-")
        if (not negated and not matched) or (negated and matched):
          return false
    of "set!":
      if count >= 3 and
         steps[start + 1].`type` == TSQueryPredicateStepTypeString and
         steps[start + 2].`type` == TSQueryPredicateStepTypeString:
        setProps.add (stringValue(q, steps[start + 1].value_id),
                      stringValue(q, steps[start + 2].value_id))
    else:
      discard
  true

# ---------------------------------------------------------------------------
# Viewport-bounded highlight extraction (`O(viewport)`)
# ---------------------------------------------------------------------------

const
  FallbackComments = ["comment", "line_comment", "block_comment",
                      "documentation_comment", "block_documentation_comment",
                      "doc_comment", "definition_comment", "module_comment"]
  FallbackStrings = ["string", "string_literal", "long_string_literal",
                     "raw_string_literal", "char_literal", "char",
                     "interpreted_string_literal", "string_content",
                     "string_inner", "byte_string", "generalized_string",
                     "generalized_string_literal", "string_fragment",
                     "hex_string", "quoted_string"]
  FallbackNumbers = ["integer_literal", "float_literal",
                     "custom_numeric_literal", "integer", "float", "decimal",
                     "number", "num_literal", "number_literal"]
  FallbackTypes = ["type_identifier", "primitive_type", "builtin_type",
                   "type", "constructor"]
  FallbackIdents = ["identifier", "accent_quoted", "field_identifier",
                    "function_identifier", "variable_identifier"]
  FallbackPunct = ["(", ")", "[", "]", "{", "}", ",", ";", ".", ":",
                   "::", "|", "@", "#"]
  FallbackOps = ["+", "-", "*", "/", "%", "=", "==", "!=", "<", ">",
                 "<=", ">=", "&", "^", "->", "=>", "..", "...", "+=",
                 "-=", "*=", "/=", ":=", "&&", "||", "!", "|>", "<-",
                 "?", "~", "**", "<<", ">>"]

func isKwShaped(s: string): bool =
  if s.len == 0: return false
  for ch in s:
    if ch notin {'a'..'z', '_'}: return false
  true

func fallbackClassForNode(nodeType: string; named: bool): TokenClass =
  if nodeType in FallbackComments: return tcComment
  if nodeType in FallbackStrings: return tcString
  if nodeType in FallbackNumbers: return tcNumber
  if nodeType in FallbackTypes: return tcType
  if nodeType in FallbackIdents: return tcIdentifier
  if named: return tcPlain
  if nodeType in ["(", ")", "[", "]", "{", "}"]: return tcBracket
  if nodeType in FallbackPunct: return tcPunctuation
  if nodeType in FallbackOps: return tcOperator
  if isKwShaped(nodeType): return tcKeyword
  tcPlain

proc leafSpansInRange(tree: ptr TSTree; langId: string; layer: HighlightLayer;
                      startByte, endByte: int): seq[ResolvedSpan] =
  ## Strictly viewport-bounded `TSTreeCursor` walk (`O(viewport)`): skips every
  ## subtree outside `[startByte, endByte)`.
  result = @[]
  if tree == nil or endByte <= startByte:
    return
  var c = ts_tree_cursor_new(ts_tree_root_node(tree))
  defer: ts_tree_cursor_delete(addr c)

  proc visit(cur: ptr TSTreeCursor; sByte, eByte: int; lang: string;
             lyr: HighlightLayer; acc: var seq[ResolvedSpan]) =
    let node = ts_tree_cursor_current_node(cur)
    let ns = int(ts_node_start_byte(node))
    let ne = int(ts_node_end_byte(node))
    if ne <= sByte or ns >= eByte:
      return
    if ts_node_child_count(node) == 0:
      let cls = fallbackClassForNode($ts_node_type(node), ts_node_is_named(node))
      if cls != tcPlain:
        let cs = max(ns, sByte)
        let ce = min(ne, eByte)
        if ce > cs:
          acc.add ResolvedSpan(
            startByte: cs, endByte: ce,
            class: cls, layer: lyr, languageId: lang)
      return
    # Jump directly to first child overlapping `sByte` in O(log branching)
    let idx = ts_tree_cursor_goto_first_child_for_byte(cur, uint32(max(0, sByte)))
    if idx < 0:
      return
    while true:
      let child = ts_tree_cursor_current_node(cur)
      if int(ts_node_start_byte(child)) >= eByte:
        break
      visit(cur, sByte, eByte, lang, lyr, acc)
      if not ts_tree_cursor_goto_next_sibling(cur):
        break
    discard ts_tree_cursor_goto_parent(cur)

  visit(addr c, startByte, endByte, langId, layer, result)
  result = coalesceResolvedSpans(result)

proc tomlSpansInRange(tree: ptr TSTree; layer: HighlightLayer;
                      startByte, endByte: int): seq[ResolvedSpan] =
  ## Viewport-bounded TOML structural highlighter (TOML hides string bodies
  ## inside anonymous grammar rules, so strings/keys are classified by node).
  result = @[]
  if tree == nil or endByte <= startByte:
    return
  var c = ts_tree_cursor_new(ts_tree_root_node(tree))
  defer: ts_tree_cursor_delete(addr c)

  proc emit(acc: var seq[ResolvedSpan]; s, e: int; cls: TokenClass;
            sByte, eByte: int; lyr: HighlightLayer) =
    let cs = max(s, sByte)
    let ce = min(e, eByte)
    if ce > cs and cls != tcPlain:
      acc.add ResolvedSpan(startByte: cs, endByte: ce, class: cls,
                           layer: lyr, languageId: "toml")

  proc visit(cur: ptr TSTreeCursor; inHeader: bool; sByte, eByte: int;
             lyr: HighlightLayer; acc: var seq[ResolvedSpan]) =
    let n = ts_tree_cursor_current_node(cur)
    let ns = int(ts_node_start_byte(n))
    let ne = int(ts_node_end_byte(n))
    if ne <= sByte or ns >= eByte:
      return
    let t = $ts_node_type(n)
    let keyCls = if inHeader: tcMetatag else: tcType
    case t
    of "comment":
      acc.emit(ns, ne, tcComment, sByte, eByte, lyr)
    of "string", "quoted_key":
      let baseCls = if t == "quoted_key": keyCls
                    elif inHeader: tcMetatag else: tcString
      var at = ns
      if ts_tree_cursor_goto_first_child(cur):
        while true:
          let ch = ts_tree_cursor_current_node(cur)
          if $ts_node_type(ch) == "escape_sequence":
            let es = int(ts_node_start_byte(ch))
            let ee = int(ts_node_end_byte(ch))
            acc.emit(at, es, baseCls, sByte, eByte, lyr)
            acc.emit(es, ee, tcStringEscape, sByte, eByte, lyr)
            at = ee
          if not ts_tree_cursor_goto_next_sibling(cur): break
        discard ts_tree_cursor_goto_parent(cur)
      acc.emit(at, ne, baseCls, sByte, eByte, lyr)
    of "bare_key":
      acc.emit(ns, ne, keyCls, sByte, eByte, lyr)
    of "integer", "float", "local_date", "local_time",
       "local_date_time", "offset_date_time":
      acc.emit(ns, ne, tcNumber, sByte, eByte, lyr)
    of "boolean":
      acc.emit(ns, ne, tcKeyword, sByte, eByte, lyr)
    of "table", "table_array_element":
      if ts_tree_cursor_goto_first_child(cur):
        var hdr = true
        while true:
          let ch = ts_tree_cursor_current_node(cur)
          let ct = $ts_node_type(ch)
          visit(cur, hdr, sByte, eByte, lyr, acc)
          if hdr and (ct == "]" or ct == "]]"): hdr = false
          if not ts_tree_cursor_goto_next_sibling(cur): break
        discard ts_tree_cursor_goto_parent(cur)
    of "[", "]", "[[", "]]":
      acc.emit(ns, ne, if inHeader: tcMetatag else: tcBracket, sByte, eByte, lyr)
    of "=", ",", ".", "{", "}":
      acc.emit(ns, ne, if inHeader: tcMetatag else: tcPunctuation, sByte, eByte, lyr)
    else:
      if ts_tree_cursor_goto_first_child(cur):
        while true:
          visit(cur, inHeader, sByte, eByte, lyr, acc)
          if not ts_tree_cursor_goto_next_sibling(cur): break
        discard ts_tree_cursor_goto_parent(cur)

  visit(addr c, false, startByte, endByte, layer, result)
  result = coalesceResolvedSpans(result)

type
  RawCapture = object
    startByte: int
    endByte: int
    fullLen: int
    patternIdx: int
    span: ResolvedSpan

proc querySpansInRange(tree: ptr TSTree; doc: Rope; langId: string;
                       layer: HighlightLayer;
                       startByte, endByte: int): seq[ResolvedSpan] =
  ## Execute the language's compiled `.scm` highlight query STRICTLY over
  ## `[startByte, endByte)` via `ts_query_cursor_set_byte_range`.
  if tree == nil or endByte <= startByte:
    return @[]
  let norm = normalizeLanguageId(langId)
  if norm == "toml":
    return tomlSpansInRange(tree, layer, startByte, endByte)
  let q = getHighlightQuery(norm)
  if q == nil:
    return leafSpansInRange(tree, norm, layer, startByte, endByte)

  let cursor = ts_query_cursor_new()
  defer: ts_query_cursor_delete(cursor)
  discard ts_query_cursor_set_byte_range(cursor, uint32(max(0, startByte)),
                                         uint32(max(0, endByte)))
  ts_query_cursor_exec(cursor, q, ts_tree_root_node(tree))

  var captures: seq[RawCapture] = @[]
  var match: TSQueryMatch
  while ts_query_cursor_next_match(cursor, addr match):
    var setProps: seq[(string, string)] = @[]
    if not evaluatePredicates(q, match, doc, setProps):
      continue
    for i in 0 ..< int(match.capture_count):
      let cap = match.captures[i]
      let ns = int(ts_node_start_byte(cap.node))
      let ne = int(ts_node_end_byte(cap.node))
      if ne <= startByte or ns >= endByte or ne <= ns:
        continue
      let cname = captureName(q, cap.index)
      if cname == "spell" or cname == "error" or cname.len == 0:
        continue
      var cls = captureNameToTokenClass(cname)
      if cls == tcPlain:
        continue
      # Nim doc-comments (`##`) are distinguished as `tcCommentDoc`
      if cls == tcComment and norm == "nim" and ne - ns >= 2 and
         doc.sliceBytes(ns, min(ne, ns + 2)) == "##":
        cls = tcCommentDoc
      let hint = captureNameToSemanticHint(cname)
      let cs = max(ns, startByte)
      let ce = min(ne, endByte)
      captures.add RawCapture(
        startByte: cs,
        endByte: ce,
        fullLen: ne - ns,
        patternIdx: int(match.pattern_index),
        span: ResolvedSpan(
          startByte: cs,
          endByte: ce,
          class: cls,
          hasSemantic: hint.hasSemantic,
          semanticType: hint.stt,
          modifiers: hint.mods,
          layer: layer,
          languageId: norm))

  if captures.len == 0:
    return @[]

  # Resolve overlapping captures in O(C log C) using coordinate compression:
  # narrower (more specific) AST nodes beat broader enclosing containers;
  # for identical span width, later `.scm` pattern index wins!
  var boundaries = newSeqOfCap[int](captures.len * 2)
  for cap in captures:
    boundaries.add cap.startByte
    boundaries.add cap.endByte
  boundaries.sort()
  var uniq = newSeqOfCap[int](boundaries.len)
  for b in boundaries:
    if uniq.len == 0 or uniq[^1] != b:
      uniq.add b

  # Sort captures by startByte ascending for bounded scan per interval
  captures.sort(proc(a, b: RawCapture): int =
    result = cmp(a.startByte, b.startByte)
    if result == 0: result = cmp(a.endByte, b.endByte))

  var resolved = newSeqOfCap[ResolvedSpan](uniq.len)
  var active: seq[int] = @[]
  var nextCap = 0
  for i in 0 ..< uniq.len - 1:
    let segA = uniq[i]
    let segB = uniq[i + 1]
    if segB <= segA: continue
    while nextCap < captures.len and captures[nextCap].startByte <= segA:
      if captures[nextCap].endByte > segA:
        active.add nextCap
      inc nextCap
    # Prune expired captures and pick winner for [segA, segB)
    var bestIdx = -1
    var writePos = 0
    for k in 0 ..< active.len:
      let ci = active[k]
      if captures[ci].endByte > segA:
        active[writePos] = ci
        inc writePos
        if bestIdx < 0:
          bestIdx = ci
        else:
          let cur = captures[ci]
          let best = captures[bestIdx]
          # Narrower fullLen wins; ties broken by higher patternIdx
          if cur.fullLen < best.fullLen or
             (cur.fullLen == best.fullLen and cur.patternIdx > best.patternIdx):
            bestIdx = ci
    active.setLen(writePos)
    if bestIdx >= 0:
      var sp = captures[bestIdx].span
      sp.startByte = segA
      sp.endByte = segB
      resolved.add sp
  coalesceResolvedSpans(resolved)

proc extractTsQueryInjections*(tree: ptr TSTree; doc: Rope; langId: string;
                               startByte, endByte: int): seq[InjectionRegion] =
  ## Run the language's `injections.scm` query over `[startByte, endByte)` to
  ## discover `@injection.content` + `@injection.language` / `#set! injection.language`.
  result = @[]
  if tree == nil or endByte <= startByte:
    return
  let norm = normalizeLanguageId(langId)
  let q = getInjectionQuery(norm)
  if q == nil:
    return

  let cursor = ts_query_cursor_new()
  defer: ts_query_cursor_delete(cursor)
  discard ts_query_cursor_set_byte_range(cursor, uint32(max(0, startByte)),
                                         uint32(max(0, endByte)))
  ts_query_cursor_exec(cursor, q, ts_tree_root_node(tree))

  var match: TSQueryMatch
  while ts_query_cursor_next_match(cursor, addr match):
    var setProps: seq[(string, string)] = @[]
    if not evaluatePredicates(q, match, doc, setProps):
      continue
    var injLang = ""
    for (k, v) in setProps:
      if k == "injection.language":
        injLang = normalizeLanguageId(v)
    var contentStart = -1
    var contentEnd = -1
    for i in 0 ..< int(match.capture_count):
      let cap = match.captures[i]
      let cname = captureName(q, cap.index)
      let ns = int(ts_node_start_byte(cap.node))
      let ne = int(ts_node_end_byte(cap.node))
      if cname == "injection.language" and ne > ns:
        injLang = normalizeLanguageId(doc.sliceBytes(ns, ne))
      elif cname == "injection.content" and ne > ns:
        contentStart = ns
        contentEnd = ne
    if injLang.len > 0 and contentEnd > contentStart:
      result.add InjectionRegion(
        languageId: injLang,
        startByte: contentStart,
        endByte: contentEnd,
        depth: 1,
        kind: ikTreeSitterQuery,
        closed: true,
        subRanges: @[ByteSubRange(startByte: contentStart, endByte: contentEnd)])

# ---------------------------------------------------------------------------
# InjectionTree + IncrementalTsDoc (owns root TSTree + child TSTrees)
# ---------------------------------------------------------------------------

type
  ChildInjectionTree* = object
    region*: InjectionRegion
    tree*: ptr TSTree

  IncrementalTsDoc* = ref object of SyntaxTreeHandle
    langId*: string
    rootTree*: ptr TSTree
    childTrees*: seq[ChildInjectionTree]
    stats*: SyntaxParseStats

proc freeDocTrees(doc: IncrementalTsDoc) =
  if doc.rootTree != nil:
    ts_tree_delete(doc.rootTree)
    doc.rootTree = nil
  for i in 0 ..< doc.childTrees.len:
    if doc.childTrees[i].tree != nil:
      ts_tree_delete(doc.childTrees[i].tree)
      doc.childTrees[i].tree = nil
  doc.childTrees.setLen(0)

when defined(gcDestructors):
  proc `=destroy`(d: typeof(IncrementalTsDoc()[])) =
    if d.rootTree != nil:
      ts_tree_delete(d.rootTree)
    for c in d.childTrees:
      if c.tree != nil:
        ts_tree_delete(c.tree)

proc parseSingleTree(langId: string; doc: Rope;
                     oldTree: ptr TSTree;
                     subRanges: seq[ByteSubRange];
                     readBytes: var int;
                     readCallbacks: var int): ptr TSTree =
  let lang = tsLanguageFor(langId)
  if lang == nil:
    return nil
  let parser = ts_parser_new()
  defer: ts_parser_delete(parser)
  if not ts_parser_set_language(parser, lang):
    return nil
  if subRanges.len > 0:
    var tsRanges = newSeqOfCap[TSRange](subRanges.len)
    for sub in subRanges:
      if sub.endByte > sub.startByte and sub.endByte <= doc.len:
        tsRanges.add toTsRange(doc, sub)
    if tsRanges.len == 0:
      return nil
    if not ts_parser_set_included_ranges(parser, addr tsRanges[0],
                                         uint32(tsRanges.len)):
      return nil
  var ropeCopy = doc
  var ctx = RopeReaderCtx(rope: addr ropeCopy)
  let input = makeRopeInput(addr ctx)
  result = ts_parser_parse(parser, oldTree, input)
  readBytes += ctx.readBytes
  readCallbacks += ctx.readCallbacks

proc buildChildTrees(doc: Rope; injections: seq[InjectionRegion];
                     readBytes, readCallbacks, injCount: var int):
    seq[ChildInjectionTree] =
  ## Parse each tree-sitter-backed injection block using
  ## `ts_parser_set_included_ranges` over its exact host `subRanges`.
  ## Each block gets its own isolated `TSTree` so syntax errors / unclosed
  ## strings in block #1 NEVER corrupt block #2!
  result = @[]
  for reg in injections:
    let norm = normalizeLanguageId(reg.languageId)
    if not supportsTreeSitterLanguage(norm):
      continue
    if reg.subRanges.len == 0:
      continue
    let childTree = parseSingleTree(norm, doc, nil, reg.subRanges,
                                    readBytes, readCallbacks)
    if childTree != nil:
      inc injCount
      result.add ChildInjectionTree(region: reg, tree: childTree)

proc parseFullTsDoc*(langId: string; doc: Rope;
                     injections: seq[InjectionRegion]): IncrementalTsDoc =
  let norm = normalizeLanguageId(langId)
  # Pre-compile the language's `.scm` highlight query once during parseFull so
  # the first viewport query is strictly O(viewport) with zero one-time compile cost.
  if supportsTreeSitterLanguage(norm):
    discard getHighlightQuery(norm)
  var readBytes = 0
  var readCallbacks = 0
  var injCount = 0
  let rootTree =
    if supportsTreeSitterLanguage(norm):
      parseSingleTree(norm, doc, nil, @[], readBytes, readCallbacks)
    else:
      nil
  let children = buildChildTrees(doc, injections, readBytes, readCallbacks,
                                 injCount)
  IncrementalTsDoc(
    langId: norm,
    rootTree: rootTree,
    childTrees: children,
    stats: SyntaxParseStats(
      readBytes: readBytes,
      readCallbacks: readCallbacks,
      changedRangeCount: 0,
      incremental: false,
      injectionParseCount: injCount))

proc applyEditsTsDoc*(tsDoc: IncrementalTsDoc; langId: string; doc: Rope;
                      edits: seq[SyntaxEdit];
                      injections: seq[InjectionRegion]): seq[SyntaxByteRange] =
  ## Incrementally update `tsDoc` using `ts_tree_edit` + `ts_parser_parse` over
  ## `Rope` (ZERO full-document string flattening!) and return `ts_tree_get_changed_ranges`.
  result = @[]
  let norm = normalizeLanguageId(langId)
  tsDoc.langId = norm
  var readBytes = 0
  var readCallbacks = 0
  var injCount = 0
  var wasIncremental = false

  if supportsTreeSitterLanguage(norm):
    if tsDoc.rootTree != nil and edits.len > 0:
      for e in edits:
        var te = toTsEdit(e)
        ts_tree_edit(tsDoc.rootTree, addr te)
      let newTree = parseSingleTree(norm, doc, tsDoc.rootTree, @[],
                                    readBytes, readCallbacks)
      if newTree != nil:
        var count: uint32 = 0
        let rawChanged = ts_tree_get_changed_ranges(tsDoc.rootTree, newTree,
                                                    addr count)
        if rawChanged != nil:
          for i in 0 ..< int(count):
            result.add SyntaxByteRange(
              startByte: int(rawChanged[i].start_byte),
              endByte: int(rawChanged[i].end_byte))
          c_free(rawChanged)
        ts_tree_delete(tsDoc.rootTree)
        tsDoc.rootTree = newTree
        wasIncremental = true
    elif tsDoc.rootTree == nil:
      tsDoc.rootTree = parseSingleTree(norm, doc, nil, @[],
                                       readBytes, readCallbacks)

  # Rebuild affected injection child trees (skipping when there are no injections
  # so pure large-file edits do zero extra work!)
  for i in 0 ..< tsDoc.childTrees.len:
    if tsDoc.childTrees[i].tree != nil:
      ts_tree_delete(tsDoc.childTrees[i].tree)
      tsDoc.childTrees[i].tree = nil
  tsDoc.childTrees.setLen(0)
  if injections.len > 0:
    tsDoc.childTrees = buildChildTrees(doc, injections, readBytes, readCallbacks,
                                       injCount)

  tsDoc.stats = SyntaxParseStats(
    readBytes: readBytes,
    readCallbacks: readCallbacks,
    changedRangeCount: result.len,
    incremental: wasIncremental,
    injectionParseCount: injCount)

proc clipSpansToSubRanges(spans: seq[ResolvedSpan];
                          subRanges: seq[ByteSubRange]): seq[ResolvedSpan] =
  ## Clip Tree-sitter child spans to the disjoint `subRanges` of a line-prefixed
  ## injection (e.g. `> ` blockquote fences or `## ` Nim doc-comments) so
  ## multi-line tokens such as `#[ ... ]#` comments or triple-quoted strings
  ## NEVER bleed across the host-language line prefixes!
  if spans.len == 0 or subRanges.len <= 1:
    return spans
  result = newSeqOfCap[ResolvedSpan](spans.len)
  var ri = 0
  for sp in spans:
    while ri < subRanges.len and subRanges[ri].endByte <= sp.startByte:
      inc ri
    var j = ri
    while j < subRanges.len and subRanges[j].startByte < sp.endByte:
      let s = max(sp.startByte, subRanges[j].startByte)
      let e = min(sp.endByte, subRanges[j].endByte)
      if e > s:
        var clipped = sp
        clipped.startByte = s
        clipped.endByte = e
        result.add clipped
      inc j

proc queryViewportTsDoc*(tsDoc: IncrementalTsDoc; doc: Rope;
                         startByte, endByte: int): seq[ResolvedSpan] =
  ## Extract root + nested tree-sitter highlights STRICTLY over `[startByte, endByte)`.
  result = @[]
  if tsDoc.isNil or endByte <= startByte:
    return
  if tsDoc.rootTree != nil:
    result = querySpansInRange(tsDoc.rootTree, doc, tsDoc.langId,
                               hlTreeSitter, startByte, endByte)

  # Overlay child injection trees in increasing depth order so deeper injections
  # (e.g., Nim -> Markdown -> Nim at depth 2) cleanly override outer layers!
  if tsDoc.childTrees.len > 0:
    var ordered = newSeqOfCap[int](tsDoc.childTrees.len)
    for i, child in tsDoc.childTrees:
      if child.region.endByte > startByte and child.region.startByte < endByte:
        ordered.add i
    ordered.sort(proc(a, b: int): int =
      cmp(tsDoc.childTrees[a].region.depth, tsDoc.childTrees[b].region.depth))
    for idx in ordered:
      let child = tsDoc.childTrees[idx]
      let lo = max(startByte, child.region.startByte)
      let hi = min(endByte, child.region.endByte)
      if hi > lo and child.tree != nil:
        var childSpans = querySpansInRange(child.tree, doc,
                                           child.region.languageId,
                                           hlInjection, lo, hi)
        if child.region.subRanges.len > 1:
          childSpans = clipSpansToSubRanges(childSpans, child.region.subRanges)
        if childSpans.len > 0:
          result = mergeHighlightLayers(result, childSpans)

proc newTreeSitterBackend*(): SyntaxTier1Backend =
  ## Construct the native incremental Tree-sitter `SyntaxTier1Backend` to plug
  ## into `SyntaxHighlightVM`.
  SyntaxTier1Backend(
    supportsLanguage: proc(langId: string): bool =
      supportsTreeSitterLanguage(langId),
    parseFull: proc(langId: string; doc: Rope;
                    injections: seq[InjectionRegion]): SyntaxTreeHandle =
      parseFullTsDoc(langId, doc, injections),
    applyEdits: proc(handle: SyntaxTreeHandle; langId: string;
                     doc: Rope; edits: seq[SyntaxEdit];
                     injections: seq[InjectionRegion]): seq[SyntaxByteRange] =
      if handle.isNil: return @[]
      applyEditsTsDoc(IncrementalTsDoc(handle), langId, doc, edits, injections),
    queryViewport: proc(handle: SyntaxTreeHandle; doc: Rope;
                        startByte, endByte: int): seq[ResolvedSpan] =
      if handle.isNil: return @[]
      queryViewportTsDoc(IncrementalTsDoc(handle), doc, startByte, endByte),
    extractQueryInjections: proc(handle: SyntaxTreeHandle; doc: Rope;
                                 startByte, endByte: int): seq[InjectionRegion] =
      if handle.isNil: return @[]
      let td = IncrementalTsDoc(handle)
      if td.rootTree == nil: return @[]
      extractTsQueryInjections(td.rootTree, doc, td.langId, startByte, endByte),
    lastStats: proc(handle: SyntaxTreeHandle): SyntaxParseStats =
      if handle.isNil: return SyntaxParseStats()
      IncrementalTsDoc(handle).stats
  )
