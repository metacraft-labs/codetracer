## view_vocabulary/editor_dom_frame.nim — the shared editor's DOM frame, as a
## value: what the desktop's shared-editor renderer (`ui/shared_editor`) draws
## for one viewport of an `EditingDocument`.
##
## The desktop has two editors behind one developer setting
## (`sharedEditor`, Editor-ViewModel.md §3.2): Monaco, the default, and the
## shared editing core — the one the terminal draws as cells and GPUI as
## elements — drawn here as DOM. Everything a frame says is decided in this
## module, with no DOM in it, so both Nim backends run the same derivation and
## a suite can hold a frame to a document without a browser:
##
##   * the LINE INDEX of the core's text (`LineIndex`), rebuilt once per
##     document version rather than once per question, which is what keeps a
##     file of hundreds of thousands of lines scrollable;
##   * the editor's DECORATIONS in the vocabulary the desktop speaks —
##     Monaco's `IModelDecorationOptions` subset `ui/editor`, `ui/flow` and
##     `ui/trace` set — held as the core's `decoration.DecorationSet` and
##     moved through each edit by the core's own mapping (`mapDecorationSet`
##     over the timeline's `delta`), so a breakpoint mark or a value chip
##     follows the text it was put on;
##   * FOLDING: the core keeps the folded heads (`EditorState.folded`, 0-based
##     lines); which lines a fold hides is the indentation rule the core's
##     `fold-all` uses, applied here;
##   * the VERTICAL LAYOUT: line tops with view zones (Monaco's block widgets:
##     the flow panel, a tracepoint's editor, a macro expansion) and folds
##     taken out, and its inverse for a pointer;
##   * each visible line as SPANS: the Monarch tokens (`lexical.tokenRuns`,
##     the runner the terminal and GPUI colour with, PLAT-47) cut at every
##     inline decoration's edge, with the injected `after` content in place;
##   * the COLUMN CONVERSIONS between the core's byte offsets and Monaco's
##     1-based UTF-16 columns, which is the unit every `ui/` caller of the
##     editor API speaks.
##
## NO MOCKS. Nothing here constructs a stand-in: the suites hand it a real
## `EditingDocument` and real token runs.

import std/[algorithm, strutils, tables]

import ../viewmodel/editing_core
import ../viewmodel/editor/[change_set, decoration, range_set,
                            document_version, brackets, folding, text_store]
from ../viewmodel/editor/selection import ColumnPolicy, DefaultColumnPolicy
import ../viewmodel/syntax/lexical
import ../viewmodel/syntax/token_class
from ../../common/flow_condition_types import isConditionMarkClass

export lexical.TokenRun, lexical.LexerId, token_class.TokenClass

# ---------------------------------------------------------------------------
# The line index
# ---------------------------------------------------------------------------

type
  LineIndex* = object
    ## Where each line of one version of the text starts. `starts[i]` is the
    ## byte offset of 0-based line `i`; there is always at least one line.
    starts*: seq[int]
      ## Empty when `hasStore`. Read through `startAt`: the entries from
      ## `shiftFrom` on are stored `shiftBy` short of the offset they stand
      ## for, so a keystroke shifts the lines after it without touching them.
    shiftFrom: int
    shiftBy: int
    textLen*: int
    version*: DocumentVersion
    built*: bool
    when true:
      store: TextStore
        ## PLAT-94 deliverable 4: on the native backends a view's index over
        ## the core's document handle IS the handle's rope (`storeOf`), so a
        ## keystroke moves it in O(1) and every question is O(log n),
        ## instead of shifting every later line start by the edit.
      hasStore: bool

proc buildLineIndex*(text: string; version: DocumentVersion): LineIndex =
  result.starts = newSeqOfCap[int](max(16, text.len div 32))
  result.starts.add 0
  for i in 0 ..< text.len:
    if text[i] == '\n':
      result.starts.add i + 1
  result.textLen = text.len
  result.version = version
  result.built = true

# The document a view reads: its flat text, or (PLAT-94) the core's handle,
# which reads a span or a byte from whichever form it holds — a native
# front end's frame must not build a rope-only document's flat text.
template viewLen(s: string): int = s.len
template viewByte(s: string; i: int): char = s[i]
template viewSlice(s: string; a, b: int): string = s[a ..< b]
template viewLen(s: SharedText): int = s.textLen
template viewByte(s: SharedText; i: int): char = s.byteOf(i)
template viewSlice(s: SharedText; a, b: int): string = s.sliceText(a, b)

proc buildLineIndex*(text: SharedText; version: DocumentVersion): LineIndex =
  ## A view's index over the core's document handle: natively the handle's
  ## rope, shared (PLAT-94 deliverable 4); on JavaScript the flat index.
  LineIndex(textLen: text.textLen, version: version, built: true,
            store: storeOf(text), hasStore: true)

var lineIndexWrites*: int
  ## Line starts an index update wrote, for a suite to count (a keystroke's
  ## work must be the edit's, not the document's).

func startAt(ix: LineIndex; i: int): int {.inline.} =
  ## Line `i`'s start in a flat index (the pending shift applied).
  ix.starts[i] + (if i >= ix.shiftFrom: ix.shiftBy else: 0)

proc spliceStarts(a: var seq[int]; at, deleteCount: int; items: openArray[int]) =
  ## `a[at ..< at + deleteCount]` replaced by `items`, in place.
  let grow = items.len - deleteCount
  if grow > 0:
    a.setLen(a.len + grow)
    for i in countdown(a.high, at + items.len): a[i] = a[i - grow]
  elif grow < 0:
    for i in at + items.len ..< a.len + grow: a[i] = a[i - grow]
    a.setLen(a.len + grow)
  for k, v in items: a[at + k] = v

proc updateLineIndex*(ix: var LineIndex; cs: ChangeSet; text: string;
                      version: DocumentVersion) =
  ## A flat index moved through `cs` onto `text`, in place: the starts the
  ## edit removed are replaced by those the changed span of the new text
  ## holds, and the starts after it are shifted lazily (`shiftFrom` /
  ## `shiftBy`), so a keystroke writes the starts it changed plus those
  ## between it and the previous keystroke's shift, not every later line.
  ## `buildLineIndex(text)` is the oracle (`test_editor_dom_frame.nim`).
  doAssert not ix.hasStore, "updateLineIndex moves a flat index; a store-backed one is rebuilt"
  let rs = cs.changedRangeSeq()
  if rs.len == 0:
    ix.version = version
    ix.textLen = text.len
    return
  var loA = rs[0].fromA
  var hiA = rs[0].toA
  var loB = rs[0].fromB
  var hiB = rs[0].toB
  for r in rs:
    loA = min(loA, r.fromA)
    hiA = max(hiA, r.toA)
    loB = min(loB, r.fromB)
    hiB = max(hiB, r.toB)
  let delta = text.len - ix.textLen
  # The first start after `loA` and the first after `hiA` (binary searches).
  proc firstAfter(ix: LineIndex; off: int): int =
    var lo = 0
    var hi = ix.starts.len
    while lo < hi:
      let mid = (lo + hi) div 2
      if off >= ix.startAt(mid): lo = mid + 1
      else: hi = mid
    lo
  let a = ix.firstAfter(loA)
  let b = ix.firstAfter(hiA)
  if ix.shiftBy == 0: ix.shiftFrom = b    # nothing pending
  # Make the shift start at `b`: the starts between it and `b` take theirs
  # now, and those after it take this edit's `delta` with it.
  if ix.shiftFrom < b:
    for i in ix.shiftFrom ..< min(b, ix.starts.len):
      ix.starts[i] += ix.shiftBy
      inc lineIndexWrites
  else:
    for i in b ..< min(ix.shiftFrom, ix.starts.len):
      ix.starts[i] += delta
      inc lineIndexWrites
  let from0 = max(ix.shiftFrom, b)
  let by0 = ix.shiftBy + delta
  var inserted: seq[int] = @[]
  for p in loB ..< min(hiB, text.len):
    if text[p] == '\n':
      inserted.add p + 1
  ix.starts.spliceStarts(a, b - a, inserted)
  lineIndexWrites += inserted.len
  ix.shiftFrom = from0 + inserted.len - (b - a)
  ix.shiftBy = by0
  if ix.shiftFrom >= ix.starts.len:
    ix.shiftFrom = ix.starts.len
    ix.shiftBy = 0
  ix.textLen = text.len
  ix.version = version
  ix.built = true

proc updatedLineIndex*[T](old: LineIndex; cs: ChangeSet; text: T;
                          version: DocumentVersion): LineIndex =
  ## `old` moved through `cs` onto `text`, as a new index (`old` is left as
  ## it was). Over the core's handle the index is the handle's rope, O(1);
  ## over a flat text, `updateLineIndex` on a copy.
  when T is SharedText:
    return buildLineIndex(text, version)
  else:
    result = old
    result.updateLineIndex(cs, text, version)

template storeBacked(ix: LineIndex): bool = ix.hasStore

func lineCount*(ix: LineIndex): int =
  if ix.hasStore: return ix.store.lineCount
  ix.starts.len

func storeLineStart(ix: LineIndex; line0: int): int =
  {.cast(noSideEffect).}:
    result = ix.store.offsetOf(textPos(line0, 0))

func lineStart*(ix: LineIndex; line0: int): int =
  ## The offset of 0-based `line0`, clamped to the document.
  if line0 <= 0: 0
  elif line0 >= ix.lineCount: ix.textLen
  elif ix.storeBacked: ix.storeLineStart(line0)
  else: ix.startAt(line0)

func lineEnd*(ix: LineIndex; line0: int): int =
  ## The offset just past 0-based `line0`'s last character (its newline
  ## excluded).
  if line0 < 0: return 0
  if line0 + 1 < ix.lineCount:
    (if ix.storeBacked: ix.storeLineStart(line0 + 1) else: ix.startAt(line0 + 1)) - 1
  else: ix.textLen

proc allStarts*(ix: LineIndex): seq[int] =
  ## Every line's start: the list a flat index holds, built from the store
  ## for one that has none (for a suite comparing two indexes).
  if not ix.storeBacked:
    for i in 0 ..< ix.starts.len: result.add ix.startAt(i)
    return
  for l in 0 ..< ix.lineCount: result.add ix.lineStart(l)

func lineOfOffset*(ix: LineIndex; offset: int): int =
  ## The 0-based line holding `offset` (binary search, or the store's).
  if ix.hasStore:
    {.cast(noSideEffect).}:
      return ix.store.posOf(clamp(offset, 0, ix.textLen)).line
  if ix.starts.len == 0: return 0
  let off = clamp(offset, 0, ix.textLen)
  var lo = 0
  var hi = ix.starts.high
  while lo < hi:
    let mid = (lo + hi + 1) div 2
    if ix.startAt(mid) <= off: lo = mid
    else: hi = mid - 1
  lo

proc lineText*[T](ix: LineIndex; text: T; line0: int): string =
  if line0 < 0 or line0 >= ix.lineCount: return ""
  let a = ix.lineStart(line0)
  let b = ix.lineEnd(line0)
  if b <= a: "" else: viewSlice(text, a, b)

# ---------------------------------------------------------------------------
# Columns: the core's bytes and Monaco's UTF-16 units
# ---------------------------------------------------------------------------

func utf16Units(s: string; a, b: int): int =
  ## UTF-16 code units of the UTF-8 bytes `s[a ..< b]`.
  var i = a
  while i < b and i < s.len:
    let c = ord(s[i])
    let n = if c < 0x80: 1
            elif c < 0xE0: 2
            elif c < 0xF0: 3
            else: 4
    result += (if n == 4: 2 else: 1)
    i += n

func monacoColumnOf*(lineText: string; byteCol: int): int =
  ## The 1-based UTF-16 column of byte `byteCol` of `lineText`.
  utf16Units(lineText, 0, clamp(byteCol, 0, lineText.len)) + 1

func byteColumnOf*(lineText: string; monacoColumn: int): int =
  ## The byte offset within `lineText` of 1-based UTF-16 `monacoColumn`,
  ## clamped to the line (a column inside a surrogate pair lands after it).
  var units = 0
  let want = max(0, monacoColumn - 1)
  var i = 0
  while i < lineText.len and units < want:
    let c = ord(lineText[i])
    let n = if c < 0x80: 1
            elif c < 0xE0: 2
            elif c < 0xF0: 3
            else: 4
    units += (if n == 4: 2 else: 1)
    i += n
  min(i, lineText.len)

proc offsetOfPosition*(ix: LineIndex; text: string;
                       lineNumber, column: int): int =
  ## Monaco's `(lineNumber, column)` as a document byte offset.
  let line0 = clamp(lineNumber - 1, 0, ix.lineCount - 1)
  ix.lineStart(line0) + byteColumnOf(ix.lineText(text, line0), column)

proc positionOfOffset*(ix: LineIndex; text: string;
                       offset: int): tuple[lineNumber, column: int] =
  let line0 = ix.lineOfOffset(offset)
  let col = clamp(offset, 0, ix.textLen) - ix.lineStart(line0)
  (line0 + 1, monacoColumnOf(ix.lineText(text, line0), col))

# ---------------------------------------------------------------------------
# Decorations in the desktop's vocabulary, held by the core
# ---------------------------------------------------------------------------

type
  DecoOptions* = object
    ## The part of Monaco's `IModelDecorationOptions` the desktop sets.
    className*: string
      ## Whole-line (or range) background class, drawn in the overlay layer.
    isWholeLine*: bool
    inlineClassName*: string
      ## A class on the text of the range itself.
    glyphMarginClassName*: string
    linesDecorationsClassName*: string
    marginClassName*: string
    afterContent*: string
      ## Injected text at the range's end (`options.after.content`).
    afterClass*: string
    beforeContent*: string
    beforeClass*: string
    hoverMessage*: string
    showIfCollapsed*: bool
    stickiness*: int

  FacadeDecoration* = object
    id*: string
    coreId*: int
    options*: DecoOptions

  DecorationTable* = object
    ## The editor's decorations: options by id, ranges in the core's set.
    entries*: seq[FacadeDecoration]
    core*: DecorationSet
    nextId*: int
    version*: DocumentVersion
      ## The document version the ranges in `core` are positions of.
    mapped*: int
      ## How many edits the ranges have been moved through (a suite reads it
      ## to know the mapping ran rather than the ranges standing still).

  DecoRequest* = object
    ## One new decoration: a document byte range and its options.
    fromOffset*, toOffset*: int
    options*: DecoOptions

proc initDecorationTable*(version: DocumentVersion): DecorationTable =
  DecorationTable(core: decorationSet(@[]), nextId: 1, version: version)

proc payloadFor(o: DecoOptions; fromOff, toOff: int): DecorationPayload =
  if fromOff == toOff: linePayload(o.className)
  else: markPayload(o.inlineClassName)

proc deltaDecorations*(t: var DecorationTable; old: openArray[string];
                       added: openArray[DecoRequest]): seq[string] =
  ## Monaco's `deltaDecorations`: remove `old`, add `added`, answer the new
  ## ids in order.
  var keepEntries: seq[FacadeDecoration] = @[]
  var dropped: seq[int] = @[]
  for e in t.entries:
    if e.id in old: dropped.add e.coreId
    else: keepEntries.add e
  var ds: seq[Decoration] = @[]
  for d in t.core.payloads:
    if d.value.id notin dropped: ds.add d
  for req in added:
    let a = max(0, min(req.fromOffset, req.toOffset))
    let b = max(req.fromOffset, req.toOffset)
    let coreId = t.nextId
    inc t.nextId
    let id = "ct-shared-" & $coreId
    ds.add decoration(coreId, a, b, payloadFor(req.options, a, b))
    keepEntries.add FacadeDecoration(id: id, coreId: coreId,
                                     options: req.options)
    result.add id
  t.entries = keepEntries
  t.core = decorationSet(ds)

proc rangeOf*(t: DecorationTable; id: string): tuple[found: bool;
                                                  fromOffset, toOffset: int] =
  for e in t.entries:
    if e.id == id:
      for d in t.core.payloads:
        if d.value.id == e.coreId:
          return (true, d.value.fromAnchor.pos, d.value.toAnchor.pos)
  (false, 0, 0)

proc mapThrough*(t: var DecorationTable; cs: ChangeSet;
                 version: DocumentVersion) =
  ## Move every range through `cs`, the change from `t.version` to `version`.
  if not cs.isIdentity:
    var st: MapStats
    t.core = mapDecorationSet(t.core, cs, st)
    inc t.mapped
    # A range the mapping dropped takes its options with it.
    var alive: seq[FacadeDecoration] = @[]
    for e in t.entries:
      for d in t.core.payloads:
        if d.value.id == e.coreId:
          alive.add e
          break
    t.entries = alive
  t.version = version

proc followDocument*(t: var DecorationTable; d: EditingDocument) =
  ## Bring the ranges to the document's current version through the
  ## timeline's change set since the version they were put on. When the
  ## timeline no longer knows that version (more than `TimelineDepth` edits
  ## in one go) the ranges are clamped to the document instead.
  let now = d.timeline.version
  if now == t.version: return
  if d.timeline.knows(t.version):
    t.mapThrough(d.timeline.delta(t.version), now)
  else:
    var ds: seq[Decoration] = @[]
    let n = d.state.doc.len
    for x in t.core.payloads:
      var y = x
      let a = min(x.value.fromAnchor.pos, n)
      let b = min(max(a, x.value.toAnchor.pos), n)
      y = decoration(x.value.id, a, b, x.payload)
      ds.add y
    t.core = decorationSet(ds)
    t.version = now

type
  LineDecorations* = object
    ## What the decorations put on one line.
    lineClasses*: seq[string]       ## overlay classes (whole line)
    rangeClasses*: seq[tuple[fromCol, toCol: int; cls: string]]
      ## overlay classes over byte columns `[fromCol, toCol)` of the line:
      ## Monaco's `className` on a range that is not whole-line, where the
      ## caller asks for it (`decorationsByLine`'s `ranges`)
    glyphClasses*: seq[string]
    lineDecoClasses*: seq[string]
    marginClasses*: seq[string]
    inline*: seq[tuple[fromCol, toCol: int; cls: string]]
      ## byte columns within the line, `toCol` exclusive
    after*: seq[tuple[col: int; text, cls: string]]
    before*: seq[tuple[col: int; text, cls: string]]
    hovers*: seq[tuple[fromCol, toCol: int; message: string]]

proc decorationsByLine*(t: DecorationTable; ix: LineIndex;
                        firstLine0, lastLine0: int;
                        ranges = false;
                        textWide: openArray[string] = []): Table[int, LineDecorations] =
  ## The decorations touching 0-based lines `firstLine0 .. lastLine0`, by line.
  ## `ranges`: a `className` on a range that is not whole-line covers that
  ## range of each line (`rangeClasses`), as Monaco draws it; otherwise the
  ## whole line.
  ## `textWide`: class names that cover their own range even where `ranges`
  ## is off — the branch marks, which sit behind the condition's text and not
  ## across the row (UI-Design-Decisions.md D-56). Every other class keeps
  ## the whole-line drawing an editor without `ranges` has always given it.
  result = initTable[int, LineDecorations]()
  var byCore = initTable[int, int]()
  for i, e in t.entries: byCore[e.coreId] = i
  for d in t.core.payloads:
    if not byCore.hasKey(d.value.id): continue
    let o = t.entries[byCore[d.value.id]].options
    let a = d.value.fromAnchor.pos
    let b = d.value.toAnchor.pos
    let la = ix.lineOfOffset(a)
    var lb = ix.lineOfOffset(b)
    # Monaco: a range ending at column 1 of a line does not touch that line
    # for whole-line purposes.
    if lb > la and b == ix.lineStart(lb): dec lb
    if lb < firstLine0 or la > lastLine0: continue
    for line0 in max(la, firstLine0) .. min(lb, lastLine0):
      var ld = result.getOrDefault(line0)
      let ls = ix.lineStart(line0)
      let le = ix.lineEnd(line0)
      if (ranges or o.className in textWide or isConditionMarkClass(o.className)) and o.className.len > 0 and
          not o.isWholeLine and a != b:
        let fc = max(a, ls) - ls
        let tc = min(b, le) - ls
        # Monaco draws a range that runs past a line's end to the line's end,
        # and nothing on a line it only touches at column 1.
        if tc > fc or (b > le and fc < le):
          ld.rangeClasses.add (fc, max(tc, fc), o.className)
      elif o.className.len > 0 and (o.isWholeLine or a != b or o.showIfCollapsed):
        ld.lineClasses.add o.className
      # The margin classes go on the range's FIRST line only, as Monaco's
      # glyph margin draws them.
      if line0 == la:
        if o.glyphMarginClassName.len > 0: ld.glyphClasses.add o.glyphMarginClassName
        if o.linesDecorationsClassName.len > 0:
          ld.lineDecoClasses.add o.linesDecorationsClassName
        if o.marginClassName.len > 0: ld.marginClasses.add o.marginClassName
      if o.inlineClassName.len > 0:
        let fc = if o.isWholeLine: 0 else: max(a, ls) - ls
        let tc = if o.isWholeLine: le - ls else: min(b, le) - ls
        if tc > fc: ld.inline.add (fc, tc, o.inlineClassName)
      if o.hoverMessage.len > 0:
        let fc = if o.isWholeLine: 0 else: max(a, ls) - ls
        let tc = if o.isWholeLine: le - ls else: min(b, le) - ls
        ld.hovers.add (fc, max(fc + 1, tc), o.hoverMessage)
      if o.afterContent.len > 0 and line0 == lb:
        ld.after.add (clamp(b, ls, le) - ls, o.afterContent, o.afterClass)
      if o.beforeContent.len > 0 and line0 == la:
        ld.before.add (clamp(a, ls, le) - ls, o.beforeContent, o.beforeClass)
      result[line0] = ld

# ---------------------------------------------------------------------------
# Folding
# ---------------------------------------------------------------------------

type
  IndexedIndents = object
    ## The desktop's line index as a source of indents for `editor/folding`'s
    ## rule, measured lazily: a frame asks about the visible lines of what may
    ## be a large document.
    ##
    ## It REFERS to the index and the text; it never holds a copy. Building
    ## one per question is what a frame does (a fold chevron per visible line,
    ## the hidden ranges per layout), and a copy made each time cost a
    ## keystroke at 200,000 lines ~2.5 s on the desktop (codetracer-pm
    ## issues/2026-12-07-a-keystroke-in-a-200000-line-file-costs-2-5-s-in-the-desktop-editor.md).
    ## On C the fields are pointers to the caller's arguments, which outlive
    ## every use (a value is only ever passed down, never stored). On
    ## JavaScript a `ptr string` does not survive the backend, and a string
    ## and a seq are arrays the engine already shares by reference, so the
    ## value is built as a plain object literal that the backend does not
    ## copy into (see `indentsOf`).
    when defined(js):
      ix: LineIndex
      text: string
    else:
      ix: ptr LineIndex
      text: ptr string
    policy: ColumnPolicy

template indexOf(s: IndexedIndents): untyped =
  when defined(js): s.ix else: s.ix[]

template textOf(s: IndexedIndents): untyped =
  when defined(js): s.text else: s.text[]

func lineCount(s: IndexedIndents): int = s.indexOf.lineCount

proc indentOf(s: IndexedIndents; line: int): int =
  if line < 0 or line >= s.indexOf.lineCount: -1
  else: indentColumns(s.indexOf.lineText(s.textOf, line), s.policy)

when defined(js):
  # An object literal over the caller's arrays: the backend copies a string
  # or a seq stored into an object it constructs, and that copy is the one
  # this exists to avoid.
  proc indentsOf(ix: LineIndex; text: string;
                 policy: ColumnPolicy): IndexedIndents {.
    importjs: "({ix: #, text: #, policy: #})".}
else:
  # A template, so the pointers are to the CALLER's arguments: a routine's
  # own parameters may be copies on its stack, gone when it returns.
  template indentsOf(ix: LineIndex; text: string;
                     policy: ColumnPolicy): IndexedIndents =
    IndexedIndents(ix: unsafeAddr ix, text: unsafeAddr text, policy: policy)

proc foldEnd*(ix: LineIndex; text: string; head0: int;
              policy = DefaultColumnPolicy): int =
  ## The last 0-based line the fold at `head0` hides (`folding.scopeEnd`),
  ## or `head0` when nothing is below it.
  indentsOf(ix, text, policy).scopeEnd(head0)

proc isFoldable*(ix: LineIndex; text: string; line0: int;
                 policy = DefaultColumnPolicy): bool =
  ## Monaco's indentation folding (`folding.opensScope`).
  indentsOf(ix, text, policy).opensScope(line0)

proc hiddenRanges*(ix: LineIndex; text: string; folded: openArray[int];
                   policy = DefaultColumnPolicy): seq[tuple[first, last: int]] =
  ## The 0-based line ranges hidden by `folded` heads, merged and sorted.
  if folded.len == 0: return @[]
  hiddenRanges(indentsOf(ix, text, policy), folded)

type
  SharedIndents = object
    ## The same source of indents over the core's document handle (a ref:
    ## nothing to copy), reading a line from whichever form it holds.
    when defined(js):
      ix: LineIndex
    else:
      ix: ptr LineIndex
    text: SharedText
    policy: ColumnPolicy

template sharedIndexOf(s: SharedIndents): untyped =
  when defined(js): s.ix else: s.ix[]

func lineCount(s: SharedIndents): int = s.sharedIndexOf.lineCount

proc indentOf(s: SharedIndents; line: int): int =
  if line < 0 or line >= s.sharedIndexOf.lineCount: -1
  else: indentColumns(s.sharedIndexOf.lineText(s.text, line), s.policy)

when defined(js):
  # As `indentsOf`: an object literal, so the index's arrays are shared,
  # not copied into the value.
  proc sharedIndentsOf(ix: LineIndex; text: SharedText;
                       policy: ColumnPolicy): SharedIndents {.
    importjs: "({ix: #, text: #, policy: #})".}
else:
  template sharedIndentsOf(ix: LineIndex; text: SharedText;
                           policy: ColumnPolicy): SharedIndents =
    SharedIndents(ix: unsafeAddr ix, text: text, policy: policy)

proc foldEnd*(ix: LineIndex; text: SharedText; head0: int;
              policy = DefaultColumnPolicy): int =
  sharedIndentsOf(ix, text, policy).scopeEnd(head0)

proc isFoldable*(ix: LineIndex; text: SharedText; line0: int;
                 policy = DefaultColumnPolicy): bool =
  sharedIndentsOf(ix, text, policy).opensScope(line0)

proc hiddenRanges*(ix: LineIndex; text: SharedText; folded: openArray[int];
                   policy = DefaultColumnPolicy): seq[tuple[first, last: int]] =
  if folded.len == 0: return @[]
  hiddenRanges(sharedIndentsOf(ix, text, policy), folded)

func isHidden*(hidden: openArray[tuple[first, last: int]]; line0: int): bool =
  for r in hidden:
    if line0 < r.first: return false
    if line0 <= r.last: return true
  false

# ---------------------------------------------------------------------------
# Vertical layout
# ---------------------------------------------------------------------------

type
  ZoneSpec* = object
    ## A view zone (Monaco's block widget): `heightPx` of content after
    ## 1-based `afterLine` (0 = above the first line).
    id*: int
    afterLine*: int
    heightPx*: int
    order*: int
      ## Among zones after one line, the lower `order` is drawn first (then
      ## the older zone): the unified diff orders its own blocks — the
      ## removed lines, a collapsed region's band — after the view's.
    showInHidden*: bool
      ## Monaco's `IViewZone.showInHiddenAreas`: shown whatever is hidden
      ## (the diff's collapsed-region bands sit right above hidden lines).

  VerticalLayout* = object
    ## Line tops, with folds and zones accounted for. Built per frame from the
    ## index, the hidden ranges and the zones; every query is O(log n) or
    ## O(zones).
    lineHeight*: int
    lineCount*: int
    hidden*: seq[tuple[first, last: int]]
    zones*: seq[ZoneSpec]   ## sorted by `afterLine`
    hiddenBefore*: seq[int]
      ## hiddenBefore[k] = lines hidden by ranges `0 ..< k`
    rowsOf*: seq[int]
      ## Soft wrap: rowsOf[line0] display rows of each line (`wrapRowsOf`);
      ## empty when no line wraps — every line is one row.
    extraBefore*: seq[int]
      ## extraBefore[line0]: the extra rows (rows - 1) of the VISIBLE lines
      ## before `line0`; len lineCount + 1. Empty with `rowsOf`.

func zoneHidden*(hidden: openArray[tuple[first, last: int]];
                 lineCount, afterLine: int): bool =
  ## Monaco's rule (`ViewZones._computeWhitespaceProps`): a zone is shown when
  ## the line AFTER its anchor is visible — the anchor itself for the last
  ## line — so a zone under a fold's head goes with the fold, and one after
  ## the last line of a hidden run stays, above the next visible line.
  if afterLine <= 0: return false
  hidden.isHidden(min(afterLine, max(1, lineCount) - 1))

func zoneAnchor*(hidden: openArray[tuple[first, last: int]]; afterLine: int): int =
  ## Where a shown zone is drawn: after its anchor, or after the last visible
  ## line above it when the anchor is hidden (0: above the first line).
  result = afterLine
  for r in hidden:
    if result >= 1 and r.first <= result - 1 and result - 1 <= r.last:
      result = r.first

proc verticalLayout*(lineCount, lineHeight: int;
                     hidden: seq[tuple[first, last: int]];
                     zones: openArray[ZoneSpec];
                     rowsOf: seq[int] = @[]): VerticalLayout =
  ## `rowsOf`: soft wrap's display rows per line (empty: one each). A line of
  ## k rows is k line heights tall; a hidden line takes none.
  result.lineHeight = max(1, lineHeight)
  result.lineCount = max(1, lineCount)
  result.hidden = hidden
  if rowsOf.len > 0:
    result.rowsOf = rowsOf
    result.extraBefore = newSeq[int](result.lineCount + 1)
    var acc = 0
    for l0 in 0 ..< result.lineCount:
      result.extraBefore[l0] = acc
      if l0 < rowsOf.len and rowsOf[l0] > 1 and not hidden.isHidden(l0):
        acc += rowsOf[l0] - 1
    result.extraBefore[result.lineCount] = acc
  result.zones = @[]
  for z in zones:
    var placed = z
    if not z.showInHidden and zoneHidden(hidden, lineCount, z.afterLine):
      placed.heightPx = 0
    else: placed.afterLine = zoneAnchor(hidden, z.afterLine)
    result.zones.add placed
  result.zones.sort(proc (a, b: ZoneSpec): int =
    if a.afterLine != b.afterLine: cmp(a.afterLine, b.afterLine)
    elif a.order != b.order: cmp(a.order, b.order)
    else: cmp(a.id, b.id))
  result.hiddenBefore = @[0]
  for r in hidden:
    result.hiddenBefore.add result.hiddenBefore[^1] + (r.last - r.first + 1)

func visibleIndexOf*(v: VerticalLayout; line0: int): int =
  ## How many VISIBLE lines precede 0-based `line0`.
  var hiddenAbove = 0
  for k, r in v.hidden:
    if r.first > line0 - 1: break
    if r.last < line0: hiddenAbove = v.hiddenBefore[k + 1]
    else:
      hiddenAbove = v.hiddenBefore[k] + (line0 - r.first)
      break
  line0 - hiddenAbove

func zonePxBefore*(v: VerticalLayout; line1: int): int =
  ## Height of the zones placed above 1-based `line1` (after lines < line1),
  ## counting only zones whose anchor line is not hidden.
  for z in v.zones:
    if z.afterLine >= line1: break
    if z.afterLine >= 1 and v.hidden.isHidden(z.afterLine - 1): continue
    result += z.heightPx

func rowsOfLine*(v: VerticalLayout; line1: int): int =
  ## How many display rows 1-based `line1` is drawn on (1 without wrap).
  let line0 = line1 - 1
  if line0 >= 0 and line0 < v.rowsOf.len: max(1, v.rowsOf[line0]) else: 1

func extraRowsBefore(v: VerticalLayout; line0: int): int =
  if v.extraBefore.len == 0: 0
  else: v.extraBefore[clamp(line0, 0, v.extraBefore.len - 1)]

func topOfLine*(v: VerticalLayout; line1: int): int =
  ## Monaco's `getTopForLineNumber`.
  let line0 = clamp(line1 - 1, 0, v.lineCount - 1)
  (v.visibleIndexOf(line0) + v.extraRowsBefore(line0)) * v.lineHeight +
    v.zonePxBefore(line0 + 1)

func zoneTop*(v: VerticalLayout; zone: ZoneSpec): int =
  ## Where zone `zone` starts: below the line it is drawn after.
  var z = zone
  for o in v.zones:
    if o.id == zone.id: z = o
  if z.afterLine <= 0:
    var px = 0
    for o in v.zones:
      if o.afterLine > 0 or o.id == z.id: break
      px += o.heightPx
    return px
  result = v.topOfLine(z.afterLine) + v.lineHeight * v.rowsOfLine(z.afterLine)
  for o in v.zones:
    if o.afterLine != z.afterLine: continue
    if o.id == z.id: break
    result += o.heightPx

func contentHeight*(v: VerticalLayout): int =
  let hiddenTotal = if v.hiddenBefore.len > 0: v.hiddenBefore[^1] else: 0
  result = (v.lineCount - hiddenTotal + v.extraRowsBefore(v.lineCount)) *
           v.lineHeight
  for z in v.zones:
    if z.afterLine >= 1 and v.hidden.isHidden(z.afterLine - 1): continue
    result += z.heightPx

func nextVisible*(v: VerticalLayout; line0: int): int =
  ## `line0`, or the first visible line after it.
  result = line0
  for r in v.hidden:
    if result < r.first: break
    if result <= r.last: result = r.last + 1
  result = min(result, v.lineCount - 1)

func lineAtY*(v: VerticalLayout; y: int): int =
  ## The 1-based line under content y (Monaco's `getPositionAt` row half):
  ## a y inside a zone answers the zone's anchor line.
  var lo = 0
  var hi = v.lineCount - 1
  while lo < hi:
    let mid = (lo + hi + 1) div 2
    if v.topOfLine(mid + 1) <= y: lo = mid
    else: hi = mid - 1
  if v.hidden.isHidden(lo):
    # a hidden line shares its top with the next visible one; answer the head
    var head = lo
    while head > 0 and v.hidden.isHidden(head): dec head
    lo = head
  lo + 1

func visibleLines*(v: VerticalLayout; scrollTop, height: int): seq[int] =
  ## The 1-based visible lines whose box intersects `[scrollTop,
  ## scrollTop + height)`, in order.
  if v.lineCount <= 0: return
  var line0 = v.lineAtY(max(0, scrollTop)) - 1
  line0 = v.nextVisible(line0)
  let bottom = scrollTop + max(0, height)
  while line0 < v.lineCount:
    if v.hidden.isHidden(line0):
      line0 = v.nextVisible(line0)
      if v.hidden.isHidden(line0): break
      continue
    let top = v.topOfLine(line0 + 1)
    if top >= bottom: break
    result.add line0 + 1
    inc line0

# ---------------------------------------------------------------------------
# Spans
# ---------------------------------------------------------------------------

type
  SpanKind* = enum
    skText      ## a run of the line's own text
    skInjected  ## decoration content that is not part of the text

  FrameSpan* = object
    kind*: SpanKind
    text*: string
    fromCol*: int
      ## byte column of the span's first byte in the line (skText), or the
      ## column it is injected at (skInjected)
    tokenClass*: TokenClass
    classes*: seq[string]
      ## inline decoration classes on a text span; the injected class on an
      ## injected one

proc lineSpans*(lineText: string; runs: openArray[TokenRun];
                deco: LineDecorations;
                breaks: openArray[int] = []): seq[FrameSpan] =
  ## The line as spans: each token run cut at every inline decoration edge
  ## and at every injection column, with the injected content in place.
  ## The text spans concatenate to exactly `lineText`. `breaks`: soft wrap's
  ## row starts, so no span crosses a row.
  var cuts: seq[int] = @[0, lineText.len]
  for b in breaks: cuts.add clamp(b, 0, lineText.len)
  var at = 0
  for r in runs:
    cuts.add at
    at += r.text.len
  for i in deco.inline:
    cuts.add clamp(i.fromCol, 0, lineText.len)
    cuts.add clamp(i.toCol, 0, lineText.len)
  for a in deco.after: cuts.add clamp(a.col, 0, lineText.len)
  for b in deco.before: cuts.add clamp(b.col, 0, lineText.len)
  cuts.sort()
  var uniq: seq[int] = @[]
  for c in cuts:
    if uniq.len == 0 or uniq[^1] != c: uniq.add c
  # token class at a byte column
  var runStarts: seq[(int, TokenClass)] = @[]
  at = 0
  for r in runs:
    runStarts.add (at, r.class)
    at += r.text.len
  proc classAt(col: int): TokenClass =
    result = tcPlain
    for (s, c) in runStarts:
      if s <= col: result = c
      else: break
  proc injectAt(col: int; into: var seq[FrameSpan]) =
    for b in deco.before:
      if clamp(b.col, 0, lineText.len) == col:
        into.add FrameSpan(kind: skInjected, text: b.text, fromCol: col,
                           tokenClass: tcPlain, classes: @[b.cls])
  proc injectAfter(col: int; into: var seq[FrameSpan]) =
    for a in deco.after:
      if clamp(a.col, 0, lineText.len) == col:
        into.add FrameSpan(kind: skInjected, text: a.text, fromCol: col,
                           tokenClass: tcPlain, classes: @[a.cls])
  for k in 0 ..< uniq.len:
    let a = uniq[k]
    injectAfter(a, result)
    injectAt(a, result)
    if k + 1 >= uniq.len: break
    let b = uniq[k + 1]
    if b <= a: continue
    var cls: seq[string] = @[]
    for i in deco.inline:
      if i.fromCol <= a and b <= i.toCol and i.cls notin cls: cls.add i.cls
    result.add FrameSpan(kind: skText, text: lineText[a ..< b], fromCol: a,
                         tokenClass: classAt(a), classes: cls)

func textOfSpans*(spans: openArray[FrameSpan]): string =
  ## The line's own text back out of its spans (injected content excluded).
  for s in spans:
    if s.kind == skText: result.add s.text

# ---------------------------------------------------------------------------
# Brackets
# ---------------------------------------------------------------------------

proc matchingBracket*(text: string; offset: int;
                      limit = 200_000): tuple[found: bool; a, b: int] =
  ## Monaco's bracket matching at the caret: the bracket at `offset`, else the
  ## one just before it, and its partner, as document offsets. The editing
  ## core's `brackets.bracketPairAt`, which the `matching-bracket` motion
  ## shares its scan with.
  let p = bracketPairAt(text, offset, CodeBracketPairs, limit)
  (p.found, p.a, p.b)

# ---------------------------------------------------------------------------
# Word at a position (Monaco's `getWordAtPosition`)
# ---------------------------------------------------------------------------

const DefaultWordSeparators* = "`~!@#$%^&*()-=+[{]}\\|;:'\",.<>/?"
  ## Monaco's `editor.wordSeparators` default (the desktop passes
  ## `UsualWordSeparators`, the same set).

proc wordAt*(lineText: string; byteCol: int;
             separators = DefaultWordSeparators): tuple[found: bool; a, b: int] =
  ## The word touching byte column `byteCol` of `lineText`, as byte columns.
  proc isWord(c: char): bool = c notin Whitespace and c notin separators
  var a = clamp(byteCol, 0, lineText.len)
  var b = a
  if (a >= lineText.len or not isWord(lineText[a])) and
     (a == 0 or not isWord(lineText[a - 1])):
    return (false, 0, 0)
  while a > 0 and isWord(lineText[a - 1]): dec a
  while b < lineText.len and isWord(lineText[b]): inc b
  (b > a, a, b)

# ---------------------------------------------------------------------------
# The unified diff's line diff (`ui/shared_diff_editor`)
# ---------------------------------------------------------------------------

type
  DiffHunk* = object
    ## One change: old lines `[oldFrom, oldTo)` became new lines
    ## `[newFrom, newTo)`, 0-based.
    oldFrom*, oldTo*, newFrom*, newTo*: int

proc splitLinesKeep*(s: string): seq[string] =
  result = @[]
  var cur = ""
  for c in s:
    if c == '\n':
      result.add cur
      cur = ""
    else:
      cur.add c
  result.add cur

proc lineDiff*(a, b: seq[string]): seq[DiffHunk] =
  ## The changes between two line lists, by a longest common subsequence of
  ## whole lines. A pair too large for the table (over 4M cells) is one hunk.
  let n = a.len
  let m = b.len
  if n * m > 4_000_000:
    if a != b: result.add DiffHunk(oldFrom: 0, oldTo: n, newFrom: 0, newTo: m)
    return
  var dp = newSeq[seq[int32]](n + 1)
  for i in 0 .. n: dp[i] = newSeq[int32](m + 1)
  for i in countdown(n - 1, 0):
    for j in countdown(m - 1, 0):
      dp[i][j] = if a[i] == b[j]: dp[i + 1][j + 1] + 1
                 else: max(dp[i + 1][j], dp[i][j + 1])
  var i = 0
  var j = 0
  var cur = DiffHunk(oldFrom: -1)
  proc flush(h: var DiffHunk; res: var seq[DiffHunk]; i, j: int) =
    if h.oldFrom >= 0:
      h.oldTo = i
      h.newTo = j
      res.add h
      h = DiffHunk(oldFrom: -1)
  while i < n or j < m:
    if i < n and j < m and a[i] == b[j]:
      flush(cur, result, i, j)
      inc i
      inc j
    elif j < m and (i >= n or dp[i][j + 1] >= dp[i + 1][j]):
      if cur.oldFrom < 0: cur = DiffHunk(oldFrom: i, newFrom: j)
      inc j
    else:
      if cur.oldFrom < 0: cur = DiffHunk(oldFrom: i, newFrom: j)
      inc i
  flush(cur, result, i, j)
