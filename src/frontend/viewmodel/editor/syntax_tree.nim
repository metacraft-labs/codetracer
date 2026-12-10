## syntax_tree.nim — a parse of the document, as a value the editing core can
## read.
##
## Owns: the tree the syntax operations walk once a parse is fresh —
## `syntax-left` / `syntax-right`, the `syntax-node` / `function` /
## `argument` objects and `select-parent-syntax` / `select-child-syntax` —
## and the queries they ask of it. Nothing here parses.
##
## =========================================================================
## WHO BUILDS ONE, AND WHEN IT IS BELIEVED
## =========================================================================
##
## A parser is an asynchronous producer outside the model: it reads the text
## of one document version and answers later. `editing_core.installSyntaxTree`
## installs its tree only while that version is still the document's, through
## `editor_state.installParse`, which is what sets `EditorState.parse` to
## `pfFresh`; the next edit marks it stale again (`mapPositionTables`). A tree
## is evidence about every byte of the text it was computed from, so it is
## never mapped forward through an edit: a late one is dropped and counted.
##
## The terminal builds its trees from the tree-sitter parse it already runs
## to highlight the Edit pane (`tui/app/syntax/highlighter.syntaxTreeOf`).
## A suite builds one by hand with `addNode`.
##
## =========================================================================
## WHY NOT TREE-SITTER'S OWN TREE
## =========================================================================
##
## The editing core compiles to C, JavaScript and wasm32 and links no C
## library, so it cannot hold a `TSTree`. The tree is flattened into plain
## records instead: a byte span, the index of the enclosing node, the
## grammar's node type, and whether the node is NAMED — tree-sitter's
## distinction between a grammar category (`identifier`, `argument_list`)
## and an anonymous token (`(`, `,`, `proc`):
## https://tree-sitter.github.io/tree-sitter/using-parsers/2-basic-parsing.html#named-vs-anonymous-nodes
##
## The nodes are stored in PRE-ORDER — a node, then its children's subtrees in
## document order — which is the order a cursor walk produces them in
## (https://tree-sitter.github.io/tree-sitter/using-parsers/2-basic-parsing.html#walking-trees-with-tree-cursors)
## and what lets a node's children be read without a child table:
## its descendants are exactly the run of nodes after it whose parent is it
## or one of them. `addNode` refuses a node that would break the order.
##
## =========================================================================
## WHY A `ref`
## =========================================================================
##
## Every operation copies its `EditorState`, several times a keystroke; a
## tree of a 20,000-line file is hundreds of thousands of nodes. So the state
## holds the tree by reference, as it holds the text (`text_store.SharedText`).
## A tree is never written after it is built (`addNode` is for building
## one), so the copies of a state share one and `==` is a pointer comparison
## for them; it compares nodes only for two trees built separately.

import std/[strutils, tables]

type
  SyntaxNode* = object
    ## One node of the parse.
    first*, last*: int
      ## The bytes it covers, `[first, last)`.
    parent*: int
      ## The index of the enclosing node; `-1` for a root.
    kind*: int
      ## An index into the tree's node types (`kindOf`).
    named*: bool
      ## A grammar category rather than an anonymous token.

  SyntaxTreeObj = object
    nodes: seq[SyntaxNode]
    kinds: seq[string]
    kindIds: Table[string, int]
    textLen: int

  SyntaxTree* = ref SyntaxTreeObj
    ## A parse of a text of `textLen` bytes. Immutable once built; see the
    ## module header on why it is a reference.

  SyntaxTreeError* = object of ValueError
    ## A tree that does not describe a text: a node outside its parent or the
    ## text, a parent that is not an earlier node, a node out of pre-order, or
    ## a tree installed over a text of another length. Raised, never repaired:
    ## a clamped node would describe bytes nothing parsed.

  TreeSpan* = tuple[first, last: int]
    ## A byte range `[first, last)`. `NoTreeSpan` when a query finds nothing.

const NoTreeSpan*: TreeSpan = (-1, -1)

func newSyntaxTree*(textLen: int): SyntaxTree =
  ## An empty tree for a text of `textLen` bytes; `addNode` fills it.
  if textLen < 0:
    raise newException(SyntaxTreeError,
      "newSyntaxTree: a text cannot have " & $textLen & " bytes")
  SyntaxTree(nodes: @[], kinds: @[], kindIds: initTable[string, int](),
             textLen: textLen)

proc `==`*(a, b: SyntaxTree): bool =
  ## Two references to one parse, or two parses with the same nodes over the
  ## same text. The reference comparison answers every case the editor
  ## meets — a state's copies share their tree — so the node comparison only
  ## runs for two parses built separately, as two suites' fixtures are; by
  ## reference alone, two states holding the same parse would differ.
  if system.`==`(a, b): return true
  if a.isNil or b.isNil: return false
  a.textLen == b.textLen and a.kinds == b.kinds and a.nodes == b.nodes

func len*(t: SyntaxTree): int =
  ## How many nodes the tree has; 0 for nil.
  if t.isNil: 0 else: t.nodes.len

func textLen*(t: SyntaxTree): int =
  ## The length of the text the tree describes.
  t.textLen

func node*(t: SyntaxTree; i: int): SyntaxNode =
  t.nodes[i]

func kindOf*(t: SyntaxTree; i: int): string =
  ## The grammar's type of node `i` (`argument_list`, `(`, …).
  t.kinds[t.nodes[i].kind]

func isAncestorOrSelf(t: SyntaxTree; ancestor, i: int): bool =
  var j = i
  while j >= 0:
    if j == ancestor: return true
    j = t.nodes[j].parent
  false

proc internKind*(t: SyntaxTree; kind: string): int =
  ## The index `kindOf` answers `kind` by, allocated the first time the tree
  ## meets it. A builder that meets one node type many times — a parse has a
  ## few hundred types and can have hundreds of thousands of nodes — interns
  ## it once and adds nodes by index, rather than hashing the name per node.
  if t.isNil:
    raise newException(SyntaxTreeError, "internKind: the tree is nil")
  result = t.kindIds.getOrDefault(kind, -1)
  if result < 0:
    result = t.kinds.len
    t.kinds.add kind
    t.kindIds[kind] = result

proc checkNode(t: SyntaxTree; first, last, parent: int) =
  ## Raise unless a node `[first, last)` under `parent` may be appended: see
  ## `addNode`.
  if t.isNil:
    raise newException(SyntaxTreeError, "addNode: the tree is nil")
  if first < 0 or last < first or last > t.textLen:
    raise newException(SyntaxTreeError,
      "addNode: [" & $first & ", " & $last & ") is not a range of a text of " &
      $t.textLen & " bytes")
  if parent < -1 or parent >= t.nodes.len:
    raise newException(SyntaxTreeError,
      "addNode: parent " & $parent & " is not a node of a tree of " &
      $t.nodes.len)
  if parent >= 0:
    let p = t.nodes[parent]
    if first < p.first or last > p.last:
      raise newException(SyntaxTreeError,
        "addNode: [" & $first & ", " & $last & ") is not inside its parent [" &
        $p.first & ", " & $p.last & ")")
    if not t.isAncestorOrSelf(parent, t.nodes.len - 1):
      raise newException(SyntaxTreeError,
        "addNode: parent " & $parent & " is neither the last node nor one " &
        "of its ancestors, so the nodes would not be in pre-order")

proc addNode*(t: SyntaxTree; first, last, parent, kind: int;
              named: bool): int =
  ## Append a node and return its index. Nodes arrive in pre-order: `parent`
  ## is `-1` (a root) or the last node added or one of its ancestors, and the
  ## node lies inside its parent and inside the text. `kind` is an index
  ## `internKind` returned.
  t.checkNode(first, last, parent)
  if kind < 0 or kind >= t.kinds.len:
    raise newException(SyntaxTreeError,
      "addNode: kind " & $kind & " is not one of the tree's " & $t.kinds.len &
      " interned node types")
  t.nodes.add SyntaxNode(first: first, last: last, parent: parent,
                         kind: kind, named: named)
  t.nodes.len - 1

proc addNode*(t: SyntaxTree; first, last, parent: int; kind: string;
              named: bool): int =
  ## As above, naming the node type, which is interned (`internKind`) only
  ## once the node is accepted, so a refused node leaves the tree as it was.
  ## For a builder that adds a few nodes, such as a suite's hand-built parse.
  t.checkNode(first, last, parent)
  t.addNode(first, last, parent, t.internKind(kind), named)

iterator childrenOf*(t: SyntaxTree; i: int): int =
  ## The indices of node `i`'s children, in document order — the nodes after
  ## it whose parent is it, read off the pre-order (see the module header).
  var j = i + 1
  while j < t.nodes.len and t.nodes[j].parent >= i:
    if t.nodes[j].parent == i:
      yield j
    inc j

func strictlyContains(x, y, a, b: int): bool {.inline.} =
  x <= a and b <= y and (x < a or b < y)

func parentSpan*(t: SyntaxTree; a, b: int): TreeSpan =
  ## The smallest NAMED node that strictly contains `[a, b)`: where
  ## `select-parent-syntax` takes a range next. `NoTreeSpan` when no node is
  ## larger than the range.
  result = NoTreeSpan
  var best = high(int)
  for n in t.nodes:
    if n.named and strictlyContains(n.first, n.last, a, b) and
       n.last - n.first < best:
      best = n.last - n.first
      result = (n.first, n.last)

func childSpan*(t: SyntaxTree; a, b: int): TreeSpan =
  ## The first, outermost non-empty NAMED node strictly inside `[a, b)`:
  ## where `select-child-syntax` takes a range that no expansion produced
  ## (Helix's `shrink_selection` without a history does the same).
  result = NoTreeSpan
  for n in t.nodes:
    if n.named and n.last > n.first and strictlyContains(a, b, n.first, n.last):
      if result.first < 0 or n.first < result.first or
         (n.first == result.first and n.last > result.last):
        result = (n.first, n.last)

func enclosingStart*(t: SyntaxTree; pos: int): int =
  ## Where `syntax-left` lands: the start of the innermost named node that
  ## begins BEFORE `pos` and reaches it. Repeated, it climbs: from a node's
  ## start the node no longer qualifies, so its parent's start is next —
  ## Helix's `move_parent_node_start`, Emacs's `backward-up-list`. -1 when no
  ## node begins before `pos`.
  result = -1
  var best = high(int)
  for n in t.nodes:
    if n.named and n.first < pos and pos <= n.last and n.last - n.first < best:
      best = n.last - n.first
      result = n.first

func enclosingEnd*(t: SyntaxTree; pos: int): int =
  ## Where `syntax-right` lands: the end of the innermost named node that
  ## contains `pos` and ends AFTER it — `enclosingStart`'s mirror. -1 when
  ## none does.
  result = -1
  var best = high(int)
  for n in t.nodes:
    if n.named and n.first <= pos and pos < n.last and n.last - n.first < best:
      best = n.last - n.first
      result = n.last

func hasChildren(t: SyntaxTree; i: int): bool =
  i + 1 < t.nodes.len and t.nodes[i + 1].parent == i

func innermostWhere(
    t: SyntaxTree; pos: int;
    accept: proc (t: SyntaxTree; i: int): bool {.noSideEffect.}): int =
  ## The smallest named node holding `pos` (`first <= pos < last`) that
  ## `accept` takes, or -1.
  result = -1
  var best = high(int)
  for i, n in t.nodes:
    if n.named and n.first <= pos and pos < n.last and
       n.last - n.first < best and accept(t, i):
      best = n.last - n.first
      result = i

func innerSpanOf*(t: SyntaxTree; i: int): TreeSpan =
  ## The "inner" of node `i`, for the `select-inner-` forms: between its
  ## first and last child when both are tokens (the delimiters of
  ## `(a, b)`, `{ … }`, `"…"`), else the extent of its named children, else
  ## the node itself.
  var firstChild, lastChild = -1
  var namedFrom, namedTo = -1
  for c in t.childrenOf(i):
    if firstChild < 0: firstChild = c
    lastChild = c
    if t.nodes[c].named:
      if namedFrom < 0: namedFrom = t.nodes[c].first
      namedTo = t.nodes[c].last
  if firstChild >= 0 and lastChild != firstChild and
     not t.nodes[firstChild].named and not t.nodes[lastChild].named:
    return (t.nodes[firstChild].last, t.nodes[lastChild].first)
  if namedFrom >= 0:
    return (namedFrom, namedTo)
  (t.nodes[i].first, t.nodes[i].last)

func syntaxNodeAt*(t: SyntaxTree; pos: int): int =
  ## The `syntax-node` object: the innermost named node holding `pos` that
  ## has children — an expression, a list, a block — so that `inner` and
  ## `around` differ. A leaf (an identifier) is the `word` object's business.
  t.innermostWhere(pos, proc (t: SyntaxTree; i: int): bool = t.hasChildren(i))

const FunctionWords = ["function", "method", "proc", "func", "lambda",
                       "closure", "iterator", "template", "macro", "converter",
                       "constructor", "fn"]
  ## Words the grammars' function-like node types are built from: tree-sitter
  ## grammars name them `function_definition`, `function_item`,
  ## `proc_declaration`, `method_declaration`, `lambda`,
  ## `closure_expression`, `template_definition`, … The vendored grammars
  ## have no shared vocabulary for "a function", so the type's own words are
  ## what is read.

const NotFunctionWords = ["call", "invocation", "modifier", "parameter",
                          "argument", "identifier"]
  ## Node types that mention a function without being one: a call
  ## (`function_call`, Java's `method_invocation`, Rust's
  ## `macro_invocation`), a part of one (`lambda_parameters`), or a name.

func isFunctionKind*(kind: string): bool =
  ## Whether a node type names a function-like construct. A name, a type, a
  ## call or a keyword that merely mentions one (`function_identifier`,
  ## `function_type`, `function_call`) is not one.
  let k = kind.toLowerAscii
  if k.endsWith("name") or k.endsWith("type") or k.endsWith("keyword"):
    return false
  for w in NotFunctionWords:
    if w in k: return false
  for w in FunctionWords:
    if w in k: return true
  false

func isArgumentListKind*(kind: string): bool =
  ## Whether a node type is a list of arguments or parameters
  ## (`argument_list`, `arguments`, `parameter_list`, `parameters`,
  ## `parameter_declaration_list`, …).
  let k = kind.toLowerAscii
  "argument" in k or "parameter" in k

func functionAt*(t: SyntaxTree; pos: int): int =
  ## The `function` object: the innermost function-like node holding `pos`.
  t.innermostWhere(pos, proc (t: SyntaxTree; i: int): bool =
    t.hasChildren(i) and isFunctionKind(t.kindOf(i)))

func functionInnerOf*(t: SyntaxTree; i: int): TreeSpan =
  ## A function's inner: its body, which every vendored grammar puts last —
  ## the inside of the body when the body is delimited (`{ … }`).
  var body = -1
  for c in t.childrenOf(i):
    if t.nodes[c].named: body = c
  if body < 0: return t.innerSpanOf(i)
  if t.hasChildren(body):
    let inner = t.innerSpanOf(body)
    if inner != (t.nodes[body].first, t.nodes[body].last):
      return inner
  (t.nodes[body].first, t.nodes[body].last)

func argumentAt*(t: SyntaxTree; pos: int): int =
  ## The `argument` object: the innermost named node holding `pos` whose
  ## parent is an argument or parameter list.
  t.innermostWhere(pos, proc (t: SyntaxTree; i: int): bool =
    let p = t.nodes[i].parent
    p >= 0 and isArgumentListKind(t.kindOf(p)))

func argumentAroundOf*(t: SyntaxTree; i: int): TreeSpan =
  ## An argument with its separator: up to the next argument when there is
  ## one, else back to the end of the previous one, else the argument alone —
  ## what `d a a` deletes so that the list stays well-formed.
  let p = t.nodes[i].parent
  var prevEnd = -1
  var nextStart = -1
  var seen = false
  for c in t.childrenOf(p):
    if not t.nodes[c].named: continue
    if c == i:
      seen = true
    elif not seen:
      prevEnd = t.nodes[c].last
    elif nextStart < 0:
      nextStart = t.nodes[c].first
  if nextStart >= 0: (t.nodes[i].first, nextStart)
  elif prevEnd >= 0: (prevEnd, t.nodes[i].last)
  else: (t.nodes[i].first, t.nodes[i].last)
