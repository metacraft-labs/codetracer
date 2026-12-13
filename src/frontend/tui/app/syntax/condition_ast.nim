## LAYER RULE — `src/frontend/tui/app/` is the SDK-CONSUMING half of the TUI.
## See `app/cli.nim`'s header for the rule and
## `src/frontend/tui/tests/test_tui_facade_boundary.nim` for the walk that
## enforces it. This module reaches `isonim_tui`, `codetracer_embed`,
## `./highlighter`, and `std/*` and nothing else.
##
## app/syntax/condition_ast.nim — Tree-sitter AST condition-expression
## extractor over CodeTracer's bundled tree-sitter grammars.
##
## Parses source text with the real compiled grammar from
## `build/grammars/libcodetracer_tui_grammars.a`, locates conditional headers
## (`if` / `elif` / `else if` / `while` / `when` / `if_conditional`), extracts
## their exact AST `condition` subtrees, and recursively splits compound binary
## boolean expressions (`&&`, `||`, `and`, `or`) into `AstCondNode` trees for
## `codetracer_embed.computeFileConditionHighlights`.
##
## Languages without a bundled grammar return `@[]` so
## `computeFileConditionHighlights` seamlessly falls back to the hardened
## language-aware multi-line parser.

import std/strutils

import isonim_tui
import codetracer_embed

import ./highlighter

# ---------------------------------------------------------------------------
# Tree-sitter C API declarations for AST field & child traversal
# ---------------------------------------------------------------------------

type
  CondTSPoint {.importc: "TSPoint", header: "<tree_sitter/api.h>", bycopy.} = object
    row*: uint32
    column*: uint32

  CondTSCursor {.importc: "TSTreeCursor", header: "<tree_sitter/api.h>", bycopy.} = object

proc ts_tree_cursor_new(node: TSNode): CondTSCursor
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_delete(self: ptr CondTSCursor)
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_current_node(self: ptr CondTSCursor): TSNode
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_current_field_name(self: ptr CondTSCursor): cstring
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_first_child(self: ptr CondTSCursor): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_next_sibling(self: ptr CondTSCursor): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_tree_cursor_goto_parent(self: ptr CondTSCursor): bool
  {.importc, header: "<tree_sitter/api.h>".}

proc ts_node_type(node: TSNode): cstring
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_is_named(node: TSNode): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_is_null(node: TSNode): bool
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_start_byte(node: TSNode): uint32
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_end_byte(node: TSNode): uint32
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_start_point(node: TSNode): CondTSPoint
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_child_count(node: TSNode): uint32
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_child(node: TSNode; index: uint32): TSNode
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_named_child_count(node: TSNode): uint32
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_named_child(node: TSNode; index: uint32): TSNode
  {.importc, header: "<tree_sitter/api.h>".}
proc ts_node_child_by_field_name(node: TSNode; name: cstring;
                                 nameLength: uint32): TSNode
  {.importc, header: "<tree_sitter/api.h>".}

# ---------------------------------------------------------------------------
# Grammar resolution
# ---------------------------------------------------------------------------

proc grammarForLanguageOrPath*(langOrPath: string): GrammarId =
  ## Map a file path or language identifier to one of CodeTracer's bundled
  ## tree-sitter grammars. Returns `giNone` for TOML (no conditionals) or any
  ## language without a compiled grammar in the bundle.
  let byPath = grammarForPath(langOrPath)
  if byPath != giNone:
    return if byPath == giToml: giNone else: byPath
  case normalizeLanguageId(langOrPath)
  of "nim": giNim
  of "aiken": giAiken
  of "cairo": giCairo
  of "cadence": giCadence
  of "circom": giCircom
  of "leo": giLeo
  of "masm": giMasm
  of "move": giMoveOnAptos
  of "sway": giSway
  of "tolk": giTolk
  else: giNone

# ---------------------------------------------------------------------------
# AST helpers
# ---------------------------------------------------------------------------

proc nodeKind(n: TSNode): string {.inline.} =
  if ts_node_is_null(n): "" else: $ts_node_type(n)

proc nodeText(n: TSNode; source: string): string {.inline.} =
  let s = int(ts_node_start_byte(n))
  let e = int(ts_node_end_byte(n))
  if s >= 0 and e <= source.len and e > s:
    source[s ..< e]
  else:
    ""

proc isCommentNode(kind: string): bool {.inline.} =
  kind in ["comment", "line_comment", "block_comment",
           "documentation_comment", "doc_comment"]

proc isParenWrapper(kind: string): bool {.inline.} =
  kind in ["parenthesized_expression", "paren_expr", "parenthesized",
           "parenthesized_condition", "condition_clause"]

proc isBinaryLogicalNode(kind: string): bool {.inline.} =
  kind in ["binary_expression", "infix_expression", "binary_operator",
           "logical_expression", "boolean_operator", "logical_op_chain",
           "and_expression", "or_expression", "and_expr", "or_expr",
           "logical_and_expression", "logical_or_expression", "binary_operation"]

proc unwrapTransparentNode(n: TSNode): TSNode =
  ## Unwrap parenthesized expressions (`(x)`) AND single-child grammar
  ## precedence wrappers (such as Nim's `expression -> infix_expression ->
  ## assign_expr -> or_expr -> and_expr`) while preserving unary operators
  ## like `not ready` or `!paused` (which have 2 children: operator + operand).
  result = n
  while not ts_node_is_null(result):
    let k = nodeKind(result)
    if isParenWrapper(k):
      let namedCount = int(ts_node_named_child_count(result))
      var inner: TSNode
      var found = 0
      for i in 0 ..< namedCount:
        let ch = ts_node_named_child(result, uint32(i))
        if not isCommentNode(nodeKind(ch)):
          inner = ch
          inc found
      if found == 1:
        result = inner
        continue
      break
    # Single-child precedence wrapper: exactly 1 non-comment child (named),
    # no unary operator sibling.
    let totalCount = int(ts_node_child_count(result))
    var nonCommentCount = 0
    var onlyChild: TSNode
    for i in 0 ..< totalCount:
      let ch = ts_node_child(result, uint32(i))
      if not isCommentNode(nodeKind(ch)):
        inc nonCommentCount
        onlyChild = ch
    if nonCommentCount == 1 and ts_node_is_named(onlyChild):
      result = onlyChild
      continue
    break

proc logicalOpKind(opText: string): tuple[isLogical: bool, kind: AstCondNodeKind] =
  let t = opText.strip()
  if t == "&&" or t == "and":
    (true, acnkAnd)
  elif t == "||" or t == "or":
    (true, acnkOr)
  else:
    (false, acnkAtom)

proc extractBinaryOpText(n: TSNode; source: string): string =
  ## Read the operator token of a binary/infix AST node across all bundled
  ## grammar conventions (`operator` field, `operator_name` field, or the
  ## non-comment child sitting between left and right operands).
  for fieldName in ["operator", "operator_name"]:
    let opNode = ts_node_child_by_field_name(n, cstring(fieldName), uint32(fieldName.len))
    if not ts_node_is_null(opNode):
      return nodeText(opNode, source).strip()
  let count = int(ts_node_child_count(n))
  for i in 0 ..< count:
    let ch = ts_node_child(n, uint32(i))
    let txt = nodeText(ch, source).strip()
    if txt in ["&&", "||", "and", "or"]:
      return txt
  ""

proc buildAstCondNode(rawNode: TSNode; source: string): AstCondNode =
  let n = unwrapTransparentNode(rawNode)
  if ts_node_is_null(n):
    return nil
  let s = int(ts_node_start_byte(n))
  let e = int(ts_node_end_byte(n))
  if e <= s or s < 0 or e > source.len:
    return nil

  let k = nodeKind(n)
  if isBinaryLogicalNode(k):
    let opText = extractBinaryOpText(n, source)
    let (isLog, logKind) = logicalOpKind(opText)
    if isLog:
      # Collect operand children: either named fields (`left`/`right`, `lhs`/`rhs`)
      # or all non-comment named children that are not the operator node itself.
      var operands: seq[TSNode] = @[]
      let opByField = ts_node_child_by_field_name(n, "operator", 8)
      let opByName = ts_node_child_by_field_name(n, "operator_name", 13)
      let opStart =
        if not ts_node_is_null(opByField): int(ts_node_start_byte(opByField))
        elif not ts_node_is_null(opByName): int(ts_node_start_byte(opByName))
        else: -1
      let opEnd =
        if not ts_node_is_null(opByField): int(ts_node_end_byte(opByField))
        elif not ts_node_is_null(opByName): int(ts_node_end_byte(opByName))
        else: -1

      let namedCount = int(ts_node_named_child_count(n))
      for i in 0 ..< namedCount:
        let ch = ts_node_named_child(n, uint32(i))
        let ck = nodeKind(ch)
        if isCommentNode(ck):
          continue
        let cs = int(ts_node_start_byte(ch))
        let ce = int(ts_node_end_byte(ch))
        if cs == opStart and ce == opEnd:
          continue
        if nodeText(ch, source).strip() == opText and ck in ["operator", "infix_operator", "logical_op"]:
          continue
        operands.add(ch)

      if operands.len >= 2:
        var children: seq[AstCondNode] = @[]
        for opnd in operands:
          let childAst = buildAstCondNode(opnd, source)
          if childAst.isNil:
            continue
          # Flatten same-precedence chains (`a && b && c` -> 3 flat children).
          if childAst.kind == logKind:
            for grand in childAst.children:
              children.add(grand)
          else:
            children.add(childAst)
        if children.len >= 2:
          return AstCondNode(
            kind: logKind,
            startByte: s,
            endByte: e,
            children: children,
          )

  AstCondNode(kind: acnkAtom, startByte: s, endByte: e)

const
  ConditionalContainerKinds = [
    "if", "if_stmt", "if_expr", "if_statement", "if_expression",
    "elif_branch", "elif_clause", "elsif", "elseif_clause",
    "when_stmt", "while_stmt", "while_statement", "while_expression",
    "do_while_statement",
  ]
  ConditionalKeywords = ["if", "elif", "elsif", "elseif", "while", "when"]

proc isConditionalContainer(kind: string): bool {.inline.} =
  for candidate in ConditionalContainerKinds:
    if kind == candidate:
      return true
  false

proc visitConditionNodes(cursor: ptr CondTSCursor; source: string;
                         outHeaders: var seq[AstCondHeader]) =
  let node = ts_tree_cursor_current_node(cursor)
  let kind = nodeKind(node)

  # Leo's `if_conditional` node IS the condition expression itself.
  if kind == "if_conditional":
    let root = buildAstCondNode(node, source)
    if not root.isNil:
      let headerLine = int(ts_node_start_point(node).row) + 1
      outHeaders.add(AstCondHeader(headerLine: headerLine, root: root, negated: false))
    return

  if isConditionalContainer(kind):
    # First inspect direct children via cursor so we capture EVERY `"condition"`
    # field (including Nim's repeated `elif` conditions inside one `if_stmt`)
    # as well as grammars without field names (Aiken `if`, Circom `if_statement`).
    var sawFieldCondition = false
    var lastKwLine = int(ts_node_start_point(node).row) + 1
    var pendingKw = false
    if ts_tree_cursor_goto_first_child(cursor):
      while true:
        let child = ts_tree_cursor_current_node(cursor)
        let fNameC = ts_tree_cursor_current_field_name(cursor)
        let fName = if fNameC.isNil: "" else: $fNameC
        let ck = nodeKind(child)
        let isNamed = ts_node_is_named(child)

        if not isNamed and ck in ConditionalKeywords:
          lastKwLine = int(ts_node_start_point(child).row) + 1
          pendingKw = true
        elif fName == "condition":
          sawFieldCondition = true
          pendingKw = false
          let root = buildAstCondNode(child, source)
          if not root.isNil:
            outHeaders.add(AstCondHeader(
              headerLine: lastKwLine,
              root: root,
              negated: false,
            ))
        elif not sawFieldCondition and pendingKw and isNamed and
             not isCommentNode(ck) and ck notin ["block", "compound_statement", "statement_list"]:
          pendingKw = false
          let root = buildAstCondNode(child, source)
          if not root.isNil:
            outHeaders.add(AstCondHeader(
              headerLine: lastKwLine,
              root: root,
              negated: false,
            ))
        else:
          # Recurse into nested bodies, `else` blocks, nested `if` expressions, etc.
          visitConditionNodes(cursor, source, outHeaders)

        if not ts_tree_cursor_goto_next_sibling(cursor):
          break
      discard ts_tree_cursor_goto_parent(cursor)
    return

  if ts_tree_cursor_goto_first_child(cursor):
    while true:
      visitConditionNodes(cursor, source, outHeaders)
      if not ts_tree_cursor_goto_next_sibling(cursor):
        break
    discard ts_tree_cursor_goto_parent(cursor)

proc extractTreeSitterConditions*(sourceText: string;
                                  languageId: string): seq[AstCondHeader] =
  ## Extract all conditional AST headers and split compound boolean condition
  ## trees from `sourceText` using CodeTracer's bundled tree-sitter grammar for
  ## `languageId`. Returns `@[]` when `languageId` has no compiled grammar.
  result = @[]
  if sourceText.len == 0:
    return
  let grammar = grammarForLanguageOrPath(languageId)
  if grammar == giNone:
    return
  let parser = newParser()
  parser.setLanguage(languageFor(grammar))
  let tree = parser.parseString(sourceText)
  var cursor = ts_tree_cursor_new(tree.rootNode.raw)
  try:
    visitConditionNodes(addr cursor, sourceText, result)
  finally:
    ts_tree_cursor_delete(addr cursor)

proc installTreeSitterConditionExtractor*() =
  ## Wire the bundled tree-sitter AST condition extractor into the shared
  ## ViewModel condition-highlight planner.
  registerAstConditionExtractor(extractTreeSitterConditions)
