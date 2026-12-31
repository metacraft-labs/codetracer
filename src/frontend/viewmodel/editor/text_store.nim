## text_store.nim — the editor ViewModel's text storage, and the interface
## that keeps the choice of storage reversible.
##
## Owns: Editor-ViewModel.md §4. Everything above it — positions, anchors,
## change application, wrap invalidation — is written against THIS interface
## and never against the structure underneath it.
##
## =========================================================================
## THE INTERFACE — four categories, seven operations. Count them.
## =========================================================================
##
## §4 says the interface is "lengths, a line index, a slice, and a
## replace-range", and that "if more than that leaks upward, the choice has
## stopped being an implementation detail". So it is written here as a list
## somebody can count, and `test_editor_text_store.nim` counts it — a source
## scan over this file's PRIMITIVES section that fails by name on an eighth
## exported operation.
##
##   lengths          `len`          total bytes in the document
##                    `lineCount`    number of lines
##                    `lineLen`      bytes on one line, newline excluded
##   a line index     `offsetOf`     TextPos -> byte offset
##                    `posOf`        byte offset -> TextPos
##   a slice          `slice`        the text between two positions
##   a replace-range  `replaceRange` replace the text between two positions
##
## Construction (`toTextStore`) is not an operation on a store and is listed
## separately. Everything in the DERIVED section below is defined in terms of
## the seven and adds no capability — `text`, `lineText`, `insert`, `delete`,
## `==`. That is the difference between a convenience and a widening, and the
## scan enforces it by section.
##
## =========================================================================
## COORDINATES
## =========================================================================
##
## `TextPos.column` is a **byte** offset inside its line, not a grapheme
## cluster index and not a rune index. This is deliberate and it is the one
## place this module diverges from `isonim-tui`'s `Caret`, whose `column` IS a
## cluster index (`textarea.nim`, "column is a grapheme-cluster index inside
## the line").
##
## The reason is that cluster indices are not a storage concept. Turning one
## into a byte offset means segmenting the line under UAX #29, which is a
## per-call `seq` allocation (`width.nim`'s `graphemeClusters` decodes every
## rune of the line into two `seq`s before it yields), and putting it inside
## the store would charge every index operation for it. Cluster editing is
## composed ABOVE this interface instead: read the line with `lineText`,
## segment it once, and hand the resulting byte column back in. The suite does
## exactly that, on a ZWJ family, so "one backspace deletes one glyph" is a
## property this store is shown to support rather than one it re-implements.
##
## A position is clamped into the document by `offsetOf`: a line past the end
## resolves to the end, a column past the end of its line to the end of that
## line. An offset that lands INSIDE a UTF-8 code point is not clamped — it
## raises from `replaceRange`, because silently moving an edit is how a
## document acquires invalid bytes that surface three layers away.
##
## =========================================================================
## WHICH STRUCTURE, AND WHY THIS ONE
## =========================================================================
##
## A rope: `editor/rope.nim`, a uniform-depth tree over UTF-8 chunks with
## cached byte and newline summaries. PLAT-24 chose it by measurement against
## a ratio fixed before the measurement; the numbers, the corpus and the date
## are in Editor-ViewModel.md §4, and the measurement itself is
## `viewmodel/benchmarks/text_store_bench.nim`, which runs the incumbent
## `seq[string]` arm in the same process at the same load so the losing arm is
## something somebody has seen lose.
##
## The incumbent is still here, behind the same seven operations, as
## `editor/seq_line_store.nim`. It is not dead code: it is the measurement's
## other arm, it is the differential oracle the suite checks this store
## against, and it is the standing proof that the interface is narrow enough
## for the decision to be reversed.

import ./rope

export rope.RopeStats, rope.checkInvariants, rope.MaxLeafBytes,
       rope.MaxChildren

type
  TextPos* = object
    ## A position in the document. `column` is a BYTE offset inside `line`.
    line*: int
    column*: int

  SharedText* = ref object
    ## A document's bytes, by reference, NEVER WRITTEN after they are
    ## installed. The editor state, the derived contexts and the commit hint
    ## all hold the same one, so a keystroke copies the document once (the
    ## edit's `apply`) instead of once per holder, and "is this the document
    ## the last edit produced?" is a pointer comparison instead of a scan.
    ##
    ## PLAT-94: on the native backends a handle holds its document in either
    ## form or both — a flat string and a rope (`editor/rope.nim`) — and
    ## builds the missing one on first use (`text`, `ropeOf`). A handle made
    ## from an edit of a rope-backed handle (`editedText`) has only the rope,
    ## so the edit costs O(log n), and the flat bytes are built only if
    ## something reads the whole text; `flatMaterialisations` counts that.
    ## The JavaScript handle has the same fields and the same two forms;
    ## only the reads of `flat` are spelled for that backend (`text`).
    flat: string
    hasFlat: bool
    tree: rope.Rope
    hasTree: bool
    flatFromBase: proc (): string {.closure.}
        ## Set on an edit's handle whose base had flat bytes: builds this
        ## handle's flat bytes as the edit applied to the base's (one block
        ## copy, as fast as the edit used to be), instead of from the rope.
        ## Cleared once used, so a handle keeps at most one base alive.
    building: rope.RopeBuilder
        ## The rope part-built by `buildTreeStep` (a host preparing the
        ## document in slices); `ropeOf` finishes it rather than starting
        ## over. Nil when no sliced build is under way.
    lineage: int
        ## Which document this handle is a version of: a new handle gets a
        ## new one, an edit's handle its base's (`continueLineage`). What
        ## the core keeps of a document is found by it (`sameDocument`),
        ## since an edit replaces the handle the core's memo is keyed by.

  TextStore* = object
    ## The editor ViewModel's document storage. A value: assignment copies,
    ## and the rope's nodes are shared structurally until one side writes.
    doc: rope.Rope

func textPos*(line, column: int): TextPos {.inline.} =
  TextPos(line: line, column: column)

func `<`*(a, b: TextPos): bool =
  if a.line != b.line: a.line < b.line else: a.column < b.column

func `<=`*(a, b: TextPos): bool =
  not (b < a)

var flatMaterialisations* = 0
  ## How many times a handle built its flat string from its rope: a whole-
  ## document copy. PLAT-94's keystroke budget is zero of them per key.

var lineages = 0
  ## The last lineage handed out: a new handle's is the next one.

when defined(js):
  # On JavaScript a string is an array, and the backend copies it into
  # anything it constructs or binds unless the value is a call, a literal,
  # a constructor or an operator expression (`needsNoCopy` and
  # `nodeKindsNeedNoCopy`, compiler/jsgen.nim:1272-1283 at the pinned
  # compiler). So
  # the handle takes the caller's array through `ensureMove`, which this
  # backend compiles to its bare argument (jsgen.nim:2532; no destructor
  # pass runs on JavaScript to check it) and which, being a call, a
  # constructor field takes as is (`genObjConstr`, jsgen.nim:2629):
  # `{flat: text, hasFlat: true, tree: {root: null}, hasTree: false, ...}`,
  # the omitted fields filled in declaration order. The flat text is read
  # through `ensuredFlat`, which builds it once (from the edit's base or the
  # rope) and returns the handle itself; `ropeOf` builds the real rope.
  func sharedText*(text: sink string): SharedText =
    ## A new handle over `text`, which is taken, not copied.
    {.cast(noSideEffect).}:
      inc lineages
      result = SharedText(flat: ensureMove(text), hasFlat: true)
      result.lineage = lineages

  proc materialiseShared(s: SharedText) =
    var built: string
    if s.flatFromBase != nil:
      built = s.flatFromBase()
      s.flatFromBase = nil
    else:
      built = rope.text(s.tree)
    # `built` is this call's own array, so the handle takes it rather than a
    # copy: a plain `s.flat = built` is a `nimCopy` of the whole document on
    # this backend, and `shallowCopy` is the assignment that binds the array
    # itself (`s.flat = built;` in the generated code).
    shallowCopy(s.flat, built)
    s.hasFlat = true
    inc flatMaterialisations

  func ensuredFlat*(s: SharedText): SharedText =
    ## `s` with its flat bytes built. For `text` only. A nil handle reads as
    ## the empty document. A handle is a reference, so returning it binds
    ## the same object (`result = s;`), and `text` reads its field.
    if s.isNil: return SharedText(hasFlat: true)
    if not s.hasFlat:
      {.cast(noSideEffect).}: materialiseShared(s)
    s

  template text*(s: SharedText): string = ensuredFlat(s).flat
    ## The whole document as one string: the handle's own array, built from
    ## the rope the first time a rope-only handle is asked. A FIELD, not a
    ## call's result: reading it (`len`, an index, an argument) shares the
    ## array, and binding it (`var t = st.doc`, `let`, a `result`) copies it,
    ## as a string's value semantics say. A call's result would be bound
    ## as is, and a caller's `t.add` would then edit the document. The body
    ## is the one expression, with this comment after it: a comment inside
    ## a template's body makes its expansion a statement list
    ## (evaltempl.nim:81-91, semstmts.nim:3021-3046), which `ensureMove`
    ## refuses as an argument (`operations.shared`).
else:
  func sharedText*(text: sink string): SharedText =
    ## A new handle over `text`, which is taken, not copied.
    {.cast(noSideEffect).}:
      inc lineages
      result = SharedText(flat: text, hasFlat: true, lineage: lineages)

when not defined(js):
  func text*(s: SharedText): lent string =
    ## The whole document as one string. Built from the rope the first time
    ## a rope-only handle is asked (a whole-document copy, counted); every
    ## later read is the same bytes.
    if not s.hasFlat:
      {.cast(noSideEffect).}:
        if s.flatFromBase != nil:
          s.flat = s.flatFromBase()
          s.flatFromBase = nil
        else:
          s.flat = rope.text(s.tree)
        s.hasFlat = true
        inc flatMaterialisations
        when defined(probeMat): writeStackTrace()
    s.flat

when true:
  func ropeOf*(s: SharedText): rope.Rope =
    ## The document as a rope, built from the flat string on first use (once
    ## per document opened; an edit hands its rope on, see `editedText`).
    if not s.hasTree:
      {.cast(noSideEffect).}:
        if s.building != nil:
          s.tree = rope.finish(s.building, s.flat)
          s.building = nil
        else:
          s.tree = rope.initRope(s.flat)
        s.hasTree = true
    s.tree

  proc buildTreeStep*(s: SharedText; budget: int): bool =
    ## Build the handle's rope by about `budget` bytes more (`ropeOf` in
    ## slices), resuming where the last step stopped. True once the rope
    ## exists. A handle is never written, so the bytes a step resumes over
    ## are the ones the earlier steps cut.
    if s.hasTree: return true
    if s.building == nil: s.building = rope.newRopeBuilder()
    if rope.buildStep(s.building, s.flat, budget):
      s.tree = rope.finish(s.building, s.flat)
      s.building = nil
      s.hasTree = true
    s.hasTree

  func hasFlatText*(s: SharedText): bool = s.hasFlat
    ## Whether `text` is free: the flat bytes exist.

  func textLen*(s: SharedText): int =
    ## The document's byte length, from whichever form the handle holds.
    if s.hasFlat: s.flat.len else: rope.len(s.tree)

  proc sliceText*(s: SharedText; a, b: int): string =
    ## Bytes `a ..< b` of the document, from whichever form the handle holds:
    ## a caret's line read from a rope-only handle without building the flat
    ## text (PLAT-94).
    if s.hasFlat: s.flat[a ..< b] else: rope.sliceBytes(s.tree, a, b)

  proc byteOf*(s: SharedText; i: int): char =
    ## The byte at `i`, from whichever form the handle holds.
    if s.hasFlat: s.flat[i] else: char(rope.byteAt(s.tree, i))

  func hasRopeText*(s: SharedText): bool = s.hasTree
    ## Whether the rope exists (an edit can then be applied to it).

  func sharedRope*(r: sink rope.Rope): SharedText =
    ## A new handle over a rope, without the flat bytes: a new document
    ## until `continueLineage` says otherwise.
    result = SharedText(tree: r, hasTree: true)
    result.lineage = sharedText("").lineage

  func sharedRope*(r: sink rope.Rope;
                   flatFromBase: proc (): string {.closure.}): SharedText =
    ## The same, with a cheaper way to build the flat bytes if they are read.
    result = SharedText(tree: r, hasTree: true, flatFromBase: flatFromBase)
    result.lineage = sharedText("").lineage

  func continueLineage*(edited, base: SharedText) =
    ## `edited` is a version of `base`'s document (an edit made it).
    {.cast(noSideEffect).}: edited.lineage = base.lineage

  func sameDocument*(a, b: SharedText): bool =
    ## Whether the two handles are versions of one document.
    not a.isNil and not b.isNil and a.lineage == b.lineage

proc toTextStore*(text: string): TextStore =
  ## Construction. Not one of the seven.
  TextStore(doc: rope.initRope(text))

when true:
  proc storeOf*(s: SharedText): TextStore =
    ## Construction over a document handle's rope (PLAT-94): the store shares
    ## the rope's nodes, so it costs nothing once the rope exists, and a
    ## view's line index answers in O(log n) from it. Not one of the seven.
    TextStore(doc: s.ropeOf)

# ===========================================================================
# PRIMITIVES — the seven. Nothing else exported above the DERIVED marker.
# ===========================================================================

func len*(s: TextStore): int =
  ## Total byte length of the document.
  rope.len(s.doc)

func lineCount*(s: TextStore): int =
  ## Number of lines. A document always has at least one, and a trailing
  ## newline means a final empty line — the same convention `seq[string]`
  ## gets from `split('\n')`.
  rope.newlineCount(s.doc) + 1

proc lineLen*(s: TextStore; line: int): int =
  ## Bytes on `line`, the terminating newline excluded.
  if line < 0 or line >= s.lineCount: return 0
  let start = rope.lineStartOffset(s.doc, line)
  let stop =
    if line == s.lineCount - 1: rope.len(s.doc)
    else: rope.lineStartOffset(s.doc, line + 1) - 1
  max(0, stop - start)

proc offsetOf*(s: TextStore; pos: TextPos): int =
  ## The line index, forward. Clamps a position into the document.
  ##
  ## Column 0 short-circuits: a descent for the line's start answers it, and
  ## the second descent that would establish the line's END is only needed
  ## when a column has to be clamped against it. Both stores answer a
  ## line-start position without measuring the line, so the comparison the
  ## benchmark takes is between two stores doing the same work.
  let last = s.lineCount - 1
  let line = clamp(pos.line, 0, last)
  let start = rope.lineStartOffset(s.doc, line)
  if pos.column <= 0: return start
  let stop =
    if line == last: rope.len(s.doc)
    else: rope.lineStartOffset(s.doc, line + 1) - 1
  start + min(pos.column, max(0, stop - start))

proc posOf*(s: TextStore; offset: int): TextPos =
  ## The line index, backward.
  let off = clamp(offset, 0, rope.len(s.doc))
  let line = rope.lineOfOffset(s.doc, off)
  TextPos(line: line, column: off - rope.lineStartOffset(s.doc, line))

proc slice*(s: TextStore; a, b: TextPos): string =
  ## The text between two positions, `b` exclusive.
  let lo = s.offsetOf(a)
  let hi = s.offsetOf(b)
  rope.sliceBytes(s.doc, min(lo, hi), max(lo, hi))

proc replaceRange*(s: var TextStore; a, b: TextPos; text: string) =
  ## Replace `[a, b)` with `text`. Raises `ValueError` when a resolved offset
  ## falls inside a UTF-8 code point.
  var lo = s.offsetOf(a)
  var hi = if a == b: lo else: s.offsetOf(b)
  if lo > hi: swap(lo, hi)
  let loByte = rope.byteAt(s.doc, lo)
  if loByte >= 0 and (uint8(loByte) and 0xC0'u8) == 0x80'u8:
    raise newException(ValueError,
      "text store: offset " & $lo & " is inside a UTF-8 code point")
  if hi != lo:
    let hiByte = rope.byteAt(s.doc, hi)
    if hiByte >= 0 and (uint8(hiByte) and 0xC0'u8) == 0x80'u8:
      raise newException(ValueError,
        "text store: offset " & $hi & " is inside a UTF-8 code point")
  rope.replaceBytes(s.doc, lo, hi, text)

# ===========================================================================
# DERIVED — defined in terms of the seven above. Adds no capability.
# ===========================================================================

proc text*(s: TextStore): string =
  ## The whole document. `slice` over the whole range.
  s.slice(textPos(0, 0), textPos(s.lineCount - 1, high(int)))

proc lineText*(s: TextStore; line: int): string =
  ## One line without its newline. `slice` over one line's extent.
  s.slice(textPos(line, 0), textPos(line, s.lineLen(line)))

proc insert*(s: var TextStore; at: TextPos; text: string) =
  s.replaceRange(at, at, text)

proc delete*(s: var TextStore; a, b: TextPos) =
  s.replaceRange(a, b, "")

proc `==`*(a, b: TextStore): bool =
  a.text == b.text

proc `$`*(s: TextStore): string =
  s.text

# ===========================================================================
# STRUCTURAL CHECK — not an operation on text, and not derived from one.
# ===========================================================================

proc invariants*(s: TextStore; st: var RopeStats): string =
  ## The structural check the suite asserts on: "" when the tree is a sound,
  ## balanced rope, otherwise the first violation by name. Exposed here
  ## because a store that behaves correctly while degenerating into a list is
  ## exactly the outcome PLAT-24's risk section names.
  rope.checkInvariants(s.doc, st)
