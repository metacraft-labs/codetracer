## find_vm.nim — PLAT-70 Part C: THE FIND SESSION every base drives
## (Find-And-Incremental-Search.md §3, §4).
##
## Owns: `FindVM` — one session per editor element (§3.6): open / closed,
## the direction, the case rule its base gives it, the ORIGIN taken once when
## it opens (every range of the selection, the vertical top, the horizontal
## left column, and the document version they were taken at), the match set
## of the query over the whole document (capped at `MatchesLimit`), the
## current match and whether the last move wrapped; the field's text and
## caret while it is open. And its operations: open with a seed (§4.1),
## typing (§3.3), the walk (§3.4), accept and cancel (§3.5), the toggles,
## Emacs's `C-w` (`yankWord`) and `M-s .` (`openSymbolAtCaret`), the closed
## walk (`F3` / `n` after the session closed) and CUA's `Ctrl+F3`
## (`nextSelectionMatch`, the one named operation of §4.2, because a macro
## row has no `if`). OQ-F5 (the user, 2026-11-20): the regular-expression
## toggle (`toggleRegex`, `Alt+R`) and Find in Selection (`toggleInSelection`,
## `Alt+L`), as VS Code's find widget has them — the scope is the
## session's, dropped when it closes, as VS Code drops its `searchScope`.
##
## Refuses to own:
##
## * **the pattern.** It is `EditorState.search` — the one pattern store
##   (§2 principle 2). While the session is open the field's text IS
##   `state.search.pattern`, written on every change; the only copy this
##   holds is the pattern the session REPLACED (`previousPattern`), for
##   `C-s C-s` / Vim's `/<CR>` on an empty field and for a cancel that
##   restores it, and it is dropped when the session closes (FS-2: *"No
##   FindVM field holds the pattern after close"*);
## * **the matcher.** `editor/find_match.matchesOf` (FS-1);
## * **drawing.** Each front-end paints the marks this answers
##   (`marksInWindow`) in its own medium: the terminal and GPUI in the editor
##   itself (§3.3: *"a change in the editor surface, not an overlay"*), the
##   desktop through Monaco's own widget;
## * **keys.** A front-end's router resolves a key to `find.*` and calls the
##   operation here; nothing in this module reads a key name (IR-1).
##
## Every operation takes the document it searches as `var EditingDocument`
## and the viewport as numbers: a value in, a value out, so the terminal's and
## GPUI's sessions are the same computation and a suite drives it with no
## front-end at all (`test_plat70c_find_vm.nim`, C and JS).

import std/[strutils, unicode]

import ../editing_core
import ../editor/change_set

export find_match

type
  FindCaseRule* = enum
    ## §3.1's per-base defaults for Match Case.
    fcrInsensitive = "insensitive"  ## CUA: VS Code's default
    fcrSensitive = "sensitive"      ## Vim's `noignorecase`, Kakoune's regex
    fcrSmart = "smart"
      ## Emacs's `case-fold-search` with `search-upper-case`: folding until
      ## the query has an upper-case letter.

  FindSeed* = enum
    ## What `open` puts in the field (§4.1).
    fsNone = "none"
      ## Vim's `/`, Kakoune's `/`, Emacs's `C-s`: the prompt opens empty.
    fsSelectionOrWord = "selection-or-word"
      ## `Ctrl+F` / `find.open` under CUA: a one-line selection, else the
      ## word at the caret, else the last pattern (VS Code's
      ## `seedSearchStringFromSelection: "always"`).

  FindSelect* = enum
    ## How a base shows the current match in the document.
    fselSpan = "span"
      ## The match selected (VS Code, isearch, Kakoune).
    fselCaretAtStart = "caret-at-start"
      ## The caret on the match's first character (Vim's `incsearch`: Vim's
      ## normal mode has no selection).

  FindOrigin* = object
    ## §3.1: where the find started — taken ONCE, when the session opens.
    selection*: EditorSelection
      ## Every range, not only the primary.
    top*: int
      ## The first line the pane showed (1-based).
    leftCol*: int
      ## The horizontal view's left column.
    version*: DocumentVersion
      ## The document's version at that moment, so a cancel maps the
      ## selection through any edit made while the session was open (§3.5).
    searchFrom*: int
      ## Where "the first match at or after the origin" is measured from: the
      ## selection's start, or — for `M-s .` — the end of the symbol it
      ## pulled in, so the first match is the NEXT occurrence.

  FindVM* = object
    open*: bool
    owner*: string
      ## The editor element the session belongs to (Base-Keymaps §5.3).
    modal*: bool
      ## The base is modal (Vim, Kakoune): `find.next` follows the session's
      ## direction, as `n` does; under CUA and Emacs it is absolute.
    direction*: SearchDirection
    caseRule*: FindCaseRule
    caseExplicit*: bool
      ## The case toggle was used in this session, so `fcrSmart` stops
      ## deciding (Emacs's `M-c`).
    select*: FindSelect
    origin*: FindOrigin
    matches*: seq[MatchSpan]
      ## The query's matches over the WHOLE document, in document order,
      ## recomputed on every change (CTUI-10's rule: never narrowed).
    capped*: bool
      ## `matches` stopped at `MatchesLimit`; the count reads `19999+`.
    scope*: seq[MatchSpan]
      ## Find in Selection (`toggleInSelection`): the ranges the search is
      ## confined to, empty when it is off. Taken from the selection when
      ## toggled on, mapped through edits made while the session is open.
    scopeVersion: DocumentVersion
    current*: MatchSpan
      ## The current match; `a = -1` for none.
    wrapped*: bool
      ## The last move wrapped (Vim's `search hit BOTTOM, continuing at TOP`).
    field*: string
      ## The field's text while open — `state.search.pattern` exactly.
    cursor*: int
      ## The field's caret, a byte offset into `field`.
    fieldSelected*: bool
      ## The seed is selected in the field, so the first typed character
      ## replaces it (§3.2).
    previousPattern: string
    previousOptions: MatchOptions
      ## The pattern and toggles the session replaced (see the header).
    windowCache: tuple[key: string; marks: seq[FindMark]]
    defaults*: FindDefaults
      ## The defaults the session opened with (`openFind`'s `defaults`).
    replaceShown*: bool
      ## The replace row is shown (`find.open-replace`, Ctrl+H).
    focus*: FindField
      ## Which field has the keyboard.
    replaceCursor*: int
      ## The replace field's caret, a byte offset into `memory.replaceText`.
    memory*: FindMemory
      ## What survives `close` (see `FindMemory`).
    scanPos: int
      ## THE BOUNDED SCAN: the next byte of the document the match set's
      ## scan reads (a line start); `scanDone` once it reached the end or
      ## the cap. `matches` holds what it found so far, in document order.
    scanDone: bool
    scanVersion: DocumentVersion
    pending: bool
      ## The current match is not decided yet: the keystroke's probe around
      ## the origin found none, so the scan decides it when it gets there
      ## (`continueScan`).
    selectOnResolve: bool
      ## Whether deciding a pending match selects it (typing) or only marks
      ## it current (opening, which does not move the caret, §3.2).

  FindDefaults* = object
    ## The session's defaults, built from the base (`findDefaultsFor`) at
    ## today's values (Editor-Configuration-Options.md §8.3): PARAMETERS a
    ## caller may pass to `openFind`, not settings — none is user-settable
    ## until the user approves one.
    caseRule*: FindCaseRule
      ## Match Case's starting state (`caseRuleFor`).
    wrap*: bool
      ## The walk wraps at the document's ends (on: VS Code's `find.loop`,
      ## Vim's `wrapscan`).
    regex*, wholeWord*, inSelection*: bool
      ## The toggles' starting states (all off). Regex stays sticky across
      ## sessions, as VS Code's `isRegex` is: on here only turns it on.
      ## `inSelection` takes the selection as the scope on open when the
      ## selection is not empty.
    matchesLimit*: int
      ## The match set's cap (`MatchesLimit`, VS Code's `MATCHES_LIMIT`).
    historyCap*: int
      ## How many queries the history keeps (`DefaultFindHistoryCap`).
    keystrokeScanUnits*: int
      ## How much a keystroke searches before it returns
      ## (`FindKeystrokeScanUnits`); the rest is `continueScan`'s.
    noMatchRestoresOrigin*: bool
      ## A query with no match puts the origin's selection back (Vim's
      ## `incsearch`). Off under CUA: VS Code leaves the selection where the
      ## last match put it (`FindModelBoundToEditorModel._moveToNextMatch`
      ## does nothing when there is no match, OQ-F8).
    emptyAcceptReusesPattern*: bool
      ## Accepting an empty field walks to the last pattern (Vim's `/<CR>`,
      ## Emacs's `C-s RET`). Off under CUA, whose accept is `Escape`: VS
      ## Code's `closeFindWidget` only hides the widget (OQ-F8).

  FindHistory* = object
    ## The remembered queries, oldest first, without duplicates (VS Code's
    ## `HistoryNavigator`, Vim's search history). A query is remembered when
    ## it is walked or accepted, not when the session is cancelled
    ## (Emacs's `isearch-abort` does not push onto the search ring).
    entries*: seq[string]
    browsing: int
      ## The entry the field shows while `history-previous` / `-next` walk
      ## it; `entries.len` (or more) when not browsing.
    draft: string
      ## The field's text when the walk began, given back past the newest.

  FindField* = enum
    ## Which of the widget's two fields has the keyboard (the
    ## `findInputFocus` / `replaceInputFocus` facts).
    ffFind = "find"
    ffReplace = "replace"

  FindMemory* = object
    ## What outlives a session, as VS Code's find widget keeps it between
    ## openings: the query history, the replace field's text, and Preserve
    ## Case. Never the pattern itself — that is `EditorState.search` (FS-2).
    history*: FindHistory
    replaceText*: string
    preserveCase*: bool

  FindScanStep* = object
    ## `continueScan`'s answer for one frame.
    more*: bool
      ## The scan has more to read: call again next frame.
    reveal*: FindReveal
      ## A pending current match was decided this frame: reveal it, as a
      ## typed character's reveal is.
    changed*: bool
      ## The count or the current match changed: redraw.

  FindMark* = object
    ## One painted highlight: a 1-based line and 1-based cell columns
    ## `[fromColumn, toColumn)` (`editing_core.selectionCells`' units), and
    ## whether it is the current match (drawn in the distinct style, §3.3).
    line*, fromColumn*, toColumn*: int
    current*: bool

  FindReveal* = object
    ## What a move asks of the view: the line to bring into view (0 for
    ## nothing) — vertically centred when it was off-screen (§3.3 step 3);
    ## the horizontal view follows the caret (Horizontal-Overflow §4.5).
    line*: int

const
  NoMatchesText* = "no matches"
  NoSelectionScopeText* = "find in selection: select the text to search first"
    ## `toggleInSelection` with nothing selected (VS Code stays off silently).
  NoPreviousPatternText* = "no previous search pattern"
    ## Vim's `E35`.
  WrappedForwardText* = "search hit BOTTOM, continuing at TOP"
  WrappedBackwardText* = "search hit TOP, continuing at BOTTOM"
  DefaultFindHistoryCap* = 50
    ## The history's default length (Editor-Configuration-Options §8.3).
  FindKeystrokeScanUnits* = 524_288
    ## How much of the document a keystroke in the field searches before it
    ## returns (the probe around the origin and the scan from the top
    ## together), in `continueScan`'s units: bytes of a literal search, a
    ## regular expression's bytes costing `FindRegexUnitCost` each. Measured
    ## by `benchmarks/editor_core_bench.nim` against the keystroke budget
    ## (a quarter of a 60 Hz frame); a document this small is searched whole
    ## within the keystroke, as before the scan was bounded.
  FindFrameScanUnits* = 524_288
    ## What a front-end passes `continueScan` each frame while `scanning`.
  FindRegexUnitCost* = 16
    ## A regular expression's byte, in scan units: nim-regex reads a byte
    ## several times slower than the literal matcher does.
  FindScanChunkBytes = 65_536
    ## The most one matcher call reads (a chunk ends at a line's end).
  HighlightMarginLines* = 50
    ## With the match set capped, only the matches in and near the viewport
    ## are highlighted (§3.1): this many lines above and below it.

func noSpan(): MatchSpan = MatchSpan(a: -1, b: -1)

func hasCurrent*(f: FindVM): bool = f.current.a >= 0

func caseRuleFor*(model: BaseKeymap): FindCaseRule =
  case model
  of bkCua: fcrInsensitive
  of bkEmacs: fcrSmart
  of bkVim, bkKakoune: fcrSensitive

func findDefaultsFor*(model: BaseKeymap): FindDefaults =
  ## Today's defaults for `model` (Editor-Configuration-Options §8.3): the
  ## base's case rule, wrap-around on, regex, whole word and in-selection
  ## off, `MatchesLimit`, a history of `DefaultFindHistoryCap`.
  FindDefaults(caseRule: caseRuleFor(model), wrap: true, regex: false,
               wholeWord: false, inSelection: false,
               matchesLimit: MatchesLimit, historyCap: DefaultFindHistoryCap,
               keystrokeScanUnits: FindKeystrokeScanUnits,
               noMatchRestoresOrigin: model != bkCua,
               emptyAcceptReusesPattern: model != bkCua)

func keystrokeUnits(f: FindVM): int =
  if f.defaults.keystrokeScanUnits > 0: f.defaults.keystrokeScanUnits
  else: FindKeystrokeScanUnits

func limitOf(f: FindVM): int =
  if f.defaults.matchesLimit > 0: f.defaults.matchesLimit else: MatchesLimit

func selectFor*(model: BaseKeymap): FindSelect =
  if model == bkVim: fselCaretAtStart else: fselSpan

func hasUpper(s: string): bool =
  for r in s.runes:
    if r.isUpper: return true
  false

# ---------------------------------------------------------------------------
# The match set
# ---------------------------------------------------------------------------

proc mapScope(f: var FindVM; d: EditingDocument) =
  ## The scope follows edits made while the session is open (§3.5's rule for
  ## the origin, applied to the scope).
  if f.scope.len == 0 or d.version == f.scopeVersion: return
  if d.timeline.knows(f.scopeVersion):
    var xs: seq[SelectionRange] = @[]
    for r in f.scope: xs.add spanRange(r.a, r.b)
    let mapped = mapSelection(editorSelection(xs, 0),
                              d.timeline.delta(f.scopeVersion))
    f.scope = @[]
    for r in mapped.ranges:
      if not r.isEmpty: f.scope.add MatchSpan(a: r.rangeFrom, b: r.rangeTo)
  f.scopeVersion = d.version

# ---------------------------------------------------------------------------
# The line index (a match's line without a scan from the top)
# ---------------------------------------------------------------------------

proc lineIndexOf(f: var FindVM; d: EditingDocument; offset: int): int =
  ## The 0-based line `offset` is on, from the core's derived line index
  ## (O(log n)). The session used to keep its own index of every line start,
  ## rebuilt by a scan of the whole document on the first keystroke after any
  ## edit: ~10 ms a key at 1,000,000 lines (PLAT-94, `find-type/1M`).
  d.posOfOffset(offset).line

func revealOf(d: EditingDocument; span: MatchSpan): FindReveal =
  if span.a < 0: FindReveal() else:
    FindReveal(line: caretPosOf(d.state.doc, span.a).line + 1)

proc revealOf(f: var FindVM; d: EditingDocument; span: MatchSpan): FindReveal =
  if span.a < 0: FindReveal() else:
    FindReveal(line: f.lineIndexOf(d, span.a) + 1)

func revealTop*(top, rows, line: int): int =
  ## The pane's top after revealing `line`: unchanged when it is already in
  ## view, else the line vertically centred (§3.3 step 3).
  if line <= 0 or rows <= 0: return top
  if line >= top and line <= top + rows - 1: return top
  max(1, line - (rows - 1) div 2)

func currentIndex*(f: FindVM): int =
  ## The current match's index in `matches`, or -1 (none, past the cap, or
  ## not reached by the scan yet).
  if not f.hasCurrent: return -1
  var lo = 0
  var hi = f.matches.high
  while lo <= hi:
    let mid = (lo + hi) div 2
    if f.matches[mid].a == f.current.a: return mid
    if f.matches[mid].a < f.current.a: lo = mid + 1 else: hi = mid - 1
  -1

proc showCurrent(f: FindVM; d: var EditingDocument) =
  ## Select the current match in the document as the base shows one.
  if not f.hasCurrent: return
  case f.select
  of fselSpan: d.selectSpan(f.current.a, f.current.b)
  of fselCaretAtStart: d.selectSpan(f.current.a, f.current.a)

# ---------------------------------------------------------------------------
# The bounded scan (large documents)
#
# A keystroke must not search a million lines. The match set is built by a
# scan in line-aligned chunks: the keystroke runs it for
# `FindKeystrokeScanUnits`, and a front-end runs it on for
# `FindFrameScanUnits` each frame (`continueScan`) until it reaches the end
# or the cap. Meanwhile the count reads `n+` (as the cap's `19999+` does) and
# the window's highlights are computed over the window's own text, as they
# are past the cap. The current match is looked for first, by a probe of the
# lines around the origin, so the match the user is looking for is selected
# at once; when the probe finds none, the scan decides it as it passes the
# origin (forward) or reaches the end (wrapped).
#
# A chunk is whole lines, `[line start, just past a line break)`, the last
# one running to the document's end: its pieces are exactly the pieces the
# matcher itself searches (a literal never matches a line break, a regular
# expression is searched line by line), except the empty piece after its
# final line break, whose empty match is the next chunk's — so the chunks'
# matches are the document's matches (`test_find_bounded_scan` holds them
# equal to `matchesOf`'s). A pattern that can match a line break — a regular
# expression `isMultilineSource` answers for, or a literal with a line feed
# in it — is searched whole, within the keystroke, as before.
# ---------------------------------------------------------------------------

func chunkable(st: SearchState): bool =
  if st.options.regex: not isMultilineSource(st.pattern)
  else: '\n' notin st.pattern

func unitCost(st: SearchState): int =
  if st.options.regex: FindRegexUnitCost else: 1

func chunkEnd(doc: string; a, want: int): int =
  ## The end of the chunk that starts at `a` and wants `want` bytes: just
  ## past the line break at or after `a + want`, or the document's end.
  if a + want >= doc.len: return doc.len
  let b = doc.find('\n', a + max(0, want - 1))
  if b < 0: doc.len else: b + 1

proc searchChunk(f: FindVM; d: EditingDocument; a, e: int;
                 limit: int): seq[MatchSpan] =
  ## The matches beginning in chunk `[a, e)` — in its overlap with each range
  ## of Find in Selection's scope, or the whole document's one range.
  template doc: untyped = d.state.doc
  let st = d.state.search
  result = @[]
  let ranges = if f.scope.len > 0: f.scope
               else: @[MatchSpan(a: 0, b: doc.len)]
  for r in ranges:
    let x = max(r.a, a)
    let y = min(r.b, e)
    if y < x or (y == x and not (r.a == 0 and r.b == 0)): continue
    let scope = if x == 0 and y == doc.len and f.scope.len == 0: @[]
                else: @[MatchSpan(a: x, b: y)]
    for m in matchesOf(doc, st.pattern, st.options,
                       limit = limit - result.len, scope = scope):
      # A chunk ending just past a line break has an empty last piece; an
      # empty match there belongs to the next chunk's first line.
      if m.a == y and y < r.b: continue
      result.add m
    if result.len >= limit: return

proc scanSome(f: var FindVM; d: EditingDocument; units: int) =
  ## Run the match set's scan on for about `units`.
  if f.scanDone: return
  template doc: untyped = d.state.doc
  let st = d.state.search
  if not chunkable(st):
    f.matches = matchesOf(doc, st.pattern, st.options, limit = f.limitOf,
                          scope = f.scope)
    f.capped = f.matches.len >= f.limitOf
    f.scanPos = doc.len
    f.scanDone = true
    return
  let cost = unitCost(st)
  var left = units
  while not f.scanDone and left > 0:
    let a = f.scanPos
    let b = chunkEnd(doc, a, clamp(left div cost, 1, FindScanChunkBytes))
    for m in f.searchChunk(d, a, b, f.limitOf - f.matches.len):
      f.matches.add m
    left -= max(1, b - a) * cost
    f.scanPos = b
    if f.matches.len >= f.limitOf:
      f.capped = true
      f.scanDone = true
    elif b >= doc.len:
      f.scanDone = true

proc restartScan(f: var FindVM; d: EditingDocument) =
  ## The query, its toggles or the document changed: the match set starts
  ## over (CTUI-10's rule: never narrowed incrementally).
  f.mapScope(d)
  f.matches = @[]
  f.capped = false
  f.scanPos = 0
  f.scanVersion = d.version
  f.scanDone = d.state.search.pattern.len == 0
  f.windowCache = ("", @[])

func scanning*(f: FindVM): bool =
  ## The match set is still being built: a front-end calls `continueScan`
  ## each frame while this holds.
  f.open and not f.scanDone

proc firstAtOrAfter(f: FindVM; start: int): int =
  ## The index of the first known match beginning at or after `start`.
  var lo = 0
  var hi = f.matches.len
  while lo < hi:
    let mid = (lo + hi) div 2
    if f.matches[mid].a < start: lo = mid + 1 else: hi = mid
  lo

proc decide(f: var FindVM; d: var EditingDocument; span: MatchSpan;
            wrapped: bool): FindReveal =
  f.pending = false
  f.current = span
  f.wrapped = wrapped
  if span.a < 0:
    return FindReveal()
  if f.selectOnResolve: f.showCurrent(d)
  f.revealOf(d, span)

proc resolvePending(f: var FindVM; d: var EditingDocument): FindReveal =
  ## Decide a pending current match from what the scan has found: the
  ## first at or after the origin (forward) or the last before it
  ## (backward), else — once the scan is done — the wrapped one.
  if not f.pending: return FindReveal()
  let st = d.state.search
  let start = f.origin.searchFrom
  let forward = f.direction == sdForward
  if forward:
    let i = f.firstAtOrAfter(start)
    if i < f.matches.len: return f.decide(d, f.matches[i], false)
  elif f.scanPos >= start or f.scanDone:
    let i = f.firstAtOrAfter(start) - 1
    if i >= 0: return f.decide(d, f.matches[i], false)
  if not f.scanDone: return FindReveal()
  if f.capped:
    # Past the cap the set is not the document's: ask the walk.
    let w = nextMatchOf(d.state.doc, st.pattern, st.options, start, forward,
                        scope = f.scope)
    if w.found and (f.defaults.wrap or not w.wrapped):
      return f.decide(d, w.span, w.wrapped)
  elif f.matches.len > 0 and f.defaults.wrap:
    return f.decide(d, (if forward: f.matches[0] else: f.matches[^1]), true)
  f.decide(d, noSpan(), false)

proc probe(f: var FindVM; d: EditingDocument; units: int): MatchSpan =
  ## The keystroke's look for the current match: the lines around the
  ## origin in the session's direction, about `units` of them.
  template doc: untyped = d.state.doc
  let st = d.state.search
  let start = clamp(f.origin.searchFrom, 0, doc.len)
  let want = clamp(units div unitCost(st), 1, high(int) div 2)
  result = noSpan()
  if f.direction == sdForward:
    var a = start
    while a > 0 and doc[a - 1] != '\n': dec a
    let b = chunkEnd(doc, a, start - a + want)
    for m in f.searchChunk(d, a, b, high(int)):
      if m.a >= start: return m
  else:
    var a = max(0, start - want)
    while a > 0 and doc[a - 1] != '\n': dec a
    let b = chunkEnd(doc, a, start - a)
    for m in f.searchChunk(d, a, b, high(int)):
      if m.a < start: result = m
      else: break

proc research(f: var FindVM; d: var EditingDocument;
              select: bool): FindReveal =
  ## §3.3 steps 1–3 within a keystroke's budget: the match set started over
  ## and scanned for `FindKeystrokeScanUnits`; the first match at or after
  ## the ORIGIN in the session's direction (not after the previous current
  ## match) made current — selected and revealed when `select` — or, when
  ## neither the scan nor the probe around the origin reached it, left
  ## pending for `continueScan`. With none (yet), the origin's selection is
  ## put back.
  let st = d.state.search
  f.restartScan(d)
  f.wrapped = false
  f.current = noSpan()
  f.pending = st.pattern.len > 0
  f.selectOnResolve = select
  if f.pending:
    let budget = f.keystrokeUnits
    if chunkable(st) and d.state.doc.len * unitCost(st) > budget:
      let m = f.probe(d, budget div 2)
      if m.a >= 0: discard f.decide(d, m, false)
      f.scanSome(d, budget div 2)
    else:
      f.scanSome(d, high(int))
    discard f.resolvePending(d)
  if f.hasCurrent:
    if select: f.showCurrent(d)
    return f.revealOf(d, f.current)
  if select and f.defaults.noMatchRestoresOrigin:
    d.state.selection = f.origin.selection
  result = FindReveal()

proc pickFromOrigin(f: var FindVM; d: var EditingDocument): FindReveal =
  f.research(d, select = true)

proc continueScan*(f: var FindVM; d: var EditingDocument;
                   budgetUnits = FindFrameScanUnits): FindScanStep =
  ## ONE FRAME of the bounded scan: read on for about `budgetUnits`
  ## (`FindFrameScanUnits` unless the front-end passes its own), decide a
  ## pending current match if it was reached, and say whether there is more.
  ## A document edited since the scan began starts it over. A no-op when
  ## nothing is being scanned.
  if not f.open: return FindScanStep()
  if d.version != f.scanVersion and d.state.search.pattern.len > 0:
    let cur = f.current
    f.restartScan(d)
    f.current = cur
  if f.scanDone: return FindScanStep()
  let before = f.matches.len
  f.scanSome(d, budgetUnits)
  result.reveal = f.resolvePending(d)
  result.changed = f.matches.len != before or result.reveal.line > 0 or
                   f.scanDone
  result.more = not f.scanDone

proc applyCase(f: FindVM; d: var EditingDocument) =
  if f.caseRule == fcrSmart and not f.caseExplicit:
    d.state.search.options.caseSensitive = hasUpper(d.state.search.pattern)

# ---------------------------------------------------------------------------
# Opening
# ---------------------------------------------------------------------------

proc wordAtCaret*(d: EditingDocument): tuple[a, b: int] =
  ## The word at the caret — the `select-inner-word` span, without changing
  ## the selection — or `(-1, -1)` when the caret is not on a word.
  let r = applyOperation(d.state, "select-inner-word", OpArgs(), d.settings,
                         d.viewportRows)
  let m = r.state.selection.mainRange
  let a = m.rangeFrom
  let b = min(m.rangeTo, d.state.doc.len)
  if b > a and isWholeWordText(d.state.doc[a ..< b]): (a, b) else: (-1, -1)

func selectionText*(d: EditingDocument): string =
  ## The main selection's text ("" for a caret) — what §4.1's seed and Find
  ## in Files' seed (§5.2, `search_results_vm.findInFilesSeed`) start from.
  let m = d.state.selection.mainRange
  if m.isEmpty: "" else: d.state.doc[m.rangeFrom ..< min(m.rangeTo, d.state.doc.len)]

func scopeOfSelection*(d: EditingDocument): seq[MatchSpan] =
  ## The scope Find in Selection takes (VS Code's `toggleSearchScope`): every
  ## non-empty range of the selection, a range ending at the start of a later
  ## line ended at the previous line's end instead.
  result = @[]
  template doc: untyped = d.state.doc
  for r in d.state.selection.ranges:
    var a = r.rangeFrom
    var b = min(r.rangeTo, doc.len)
    if b > a and doc[b - 1] == '\n':
      dec b
    if b > a: result.add MatchSpan(a: a, b: b)

proc seedOf(d: EditingDocument; seed: FindSeed): string =
  ## §4.1, in its order. A seed taken from the text is escaped when the
  ## regular-expression toggle is on, as VS Code escapes it.
  let options = d.state.search.options
  case seed
  of fsNone: ""
  of fsSelectionOrWord:
    let t = selectionText(d)
    if t.len > 0:
      if '\n' notin t: return literalPattern(t, options)
      return d.state.search.pattern
    let w = wordAtCaret(d)
    if w.a >= 0: literalPattern(d.state.doc[w.a ..< w.b], options)
    else: d.state.search.pattern

proc openFind*(f: var FindVM; d: var EditingDocument; model: BaseKeymap;
           owner: string; backward: bool; seed: FindSeed;
           top, leftCol: int; replace = false;
           defaults = findDefaultsFor(model)): FindReveal =
  ## `find.open` / `find.open-backward` (§3.2), and `find.open-replace` with
  ## `replace` (the replace row shown, VS Code's Ctrl+H): the origin taken,
  ## the field seeded (and selected, so typing replaces it), the seed's
  ## matches highlighted and the match at or after the caret made current.
  ## **Opening does not move the caret.** `defaults` are the caller's
  ## (`findDefaultsFor` unless it passes others).
  let caseSensitive = d.state.search.options.caseSensitive
  let regex = d.state.search.options.regex or defaults.regex
  let memory = f.memory
  f = FindVM(open: true, owner: owner, modal: isModal(model),
             direction: (if backward: sdBackward else: sdForward),
             caseRule: defaults.caseRule, select: selectFor(model),
             defaults: defaults, replaceShown: replace, focus: ffFind,
             memory: memory)
  f.memory.history.browsing = f.memory.history.entries.len
  f.replaceCursor = f.memory.replaceText.len
  f.previousPattern = d.state.search.pattern
  f.previousOptions = d.state.search.options
  f.origin = FindOrigin(selection: d.state.selection, top: top,
                        leftCol: leftCol, version: d.version,
                        searchFrom: (if backward:
                                       d.state.selection.mainRange.rangeTo
                                     else:
                                       d.state.selection.mainRange.rangeFrom))
  let text = seedOf(d, seed)
  f.field = text
  f.cursor = text.len
  f.fieldSelected = text.len > 0
  d.state.search.direction = f.direction
  d.state.search.pattern = text
  d.state.search.options = MatchOptions(
    caseSensitive: (case f.caseRule
                    of fcrInsensitive: false
                    of fcrSensitive: true
                    of fcrSmart: caseSensitive),
    wholeWord: defaults.wholeWord,
    # The toggle outlives the session, as VS Code's `isRegex` does.
    regex: regex)
  if defaults.inSelection:
    f.scope = scopeOfSelection(d)
    f.scopeVersion = d.version
  f.applyCase(d)
  f.research(d, select = false)

proc openSymbolAtCaret*(f: var FindVM; d: var EditingDocument;
                        model: BaseKeymap; owner: string;
                        top, leftCol: int): FindReveal =
  ## Emacs's `M-s .` (`isearch-forward-symbol-at-point`, §4.5): the macro
  ## `[select-inner-word, find.open-with-selection-whole-word]` — the session
  ## opened on the symbol at the caret with whole word set, its next
  ## occurrence current.
  let w = wordAtCaret(d)
  if w.a < 0:
    return f.openFind(d, model, owner, backward = false, fsNone, top, leftCol)
  discard f.openFind(d, model, owner, backward = false, fsNone, top, leftCol)
  f.origin.searchFrom = w.b
  f.field = literalPattern(d.state.doc[w.a ..< w.b], d.state.search.options)
  f.cursor = f.field.len
  f.fieldSelected = false
  d.state.search.pattern = f.field
  d.state.search.options.wholeWord = true
  f.applyCase(d)
  f.pickFromOrigin(d)

# ---------------------------------------------------------------------------
# Typing (§3.3)
# ---------------------------------------------------------------------------

proc setQuery*(f: var FindVM; d: var EditingDocument; text: string;
               cursor = -1): FindReveal =
  ## Every change to the query — typing, deleting, pasting: the pattern
  ## store written, the match set recomputed, the first match at or after
  ## the origin selected and revealed.
  f.field = text
  f.cursor = if cursor < 0: text.len else: clamp(cursor, 0, text.len)
  f.fieldSelected = false
  d.state.search.pattern = text
  f.applyCase(d)
  f.pickFromOrigin(d)

proc runeStartBefore(s: string; i: int): int =
  var j = i - 1
  while j > 0 and (ord(s[j]) and 0xC0) == 0x80: dec j
  max(0, j)

func runeEndAfter(s: string; i: int): int =
  var j = i + 1
  while j < s.len and (ord(s[j]) and 0xC0) == 0x80: inc j
  min(j, s.len)

proc setReplace*(f: var FindVM; text: string; cursor = -1) =
  ## The replace field's text (typing, deleting, pasting into it). Nothing
  ## is searched again: the replacement is read when a match is replaced.
  f.memory.replaceText = text
  f.replaceCursor = if cursor < 0: text.len else: clamp(cursor, 0, text.len)

proc focusField*(f: var FindVM; field: FindField) =
  ## Give the keyboard to the find or the replace field (Tab / Shift+Tab
  ## between them, a click in one). The replace field only while it is shown.
  f.focus = if field == ffReplace and not f.replaceShown: ffFind else: field
  f.fieldSelected = false

proc typeText*(f: var FindVM; d: var EditingDocument; s: string): FindReveal =
  ## Characters typed into the field that has the keyboard: a selected seed
  ## is replaced.
  if f.focus == ffReplace:
    let t = f.memory.replaceText
    f.setReplace(t[0 ..< f.replaceCursor] & s & t[f.replaceCursor .. ^1],
                 f.replaceCursor + s.len)
    return f.revealOf(d, f.current)
  f.memory.history.browsing = f.memory.history.entries.len
  if f.fieldSelected:
    return f.setQuery(d, s)
  let text = f.field[0 ..< f.cursor] & s & f.field[f.cursor .. ^1]
  f.setQuery(d, text, f.cursor + s.len)

proc deleteBackward*(f: var FindVM; d: var EditingDocument): FindReveal =
  if f.focus == ffReplace:
    let t = f.memory.replaceText
    if f.replaceCursor > 0:
      let a = runeStartBefore(t, f.replaceCursor)
      f.setReplace(t[0 ..< a] & t[f.replaceCursor .. ^1], a)
    return f.revealOf(d, f.current)
  f.memory.history.browsing = f.memory.history.entries.len
  if f.fieldSelected:
    return f.setQuery(d, "")
  if f.cursor <= 0: return f.revealOf(d, f.current)
  let a = runeStartBefore(f.field, f.cursor)
  f.setQuery(d, f.field[0 ..< a] & f.field[f.cursor .. ^1], a)

proc deleteForward*(f: var FindVM; d: var EditingDocument): FindReveal =
  if f.focus == ffReplace:
    let t = f.memory.replaceText
    if f.replaceCursor < t.len:
      f.setReplace(t[0 ..< f.replaceCursor] &
                   t[runeEndAfter(t, f.replaceCursor) .. ^1], f.replaceCursor)
    return f.revealOf(d, f.current)
  f.memory.history.browsing = f.memory.history.entries.len
  if f.fieldSelected:
    return f.setQuery(d, "")
  if f.cursor >= f.field.len: return f.revealOf(d, f.current)
  let b = runeEndAfter(f.field, f.cursor)
  f.setQuery(d, f.field[0 ..< f.cursor] & f.field[b .. ^1], f.cursor)

proc moveFieldCursor*(f: var FindVM; delta: int) =
  ## `input.move-left` / `-right` in the field that has the keyboard (by
  ## rune).
  if f.focus == ffReplace:
    let t = f.memory.replaceText
    if delta < 0 and f.replaceCursor > 0:
      f.replaceCursor = runeStartBefore(t, f.replaceCursor)
    elif delta > 0 and f.replaceCursor < t.len:
      f.replaceCursor = runeEndAfter(t, f.replaceCursor)
    return
  f.fieldSelected = false
  if delta < 0 and f.cursor > 0:
    f.cursor = runeStartBefore(f.field, f.cursor)
  elif delta > 0 and f.cursor < f.field.len:
    f.cursor = runeEndAfter(f.field, f.cursor)

proc fieldHome*(f: var FindVM) =
  if f.focus == ffReplace:
    f.replaceCursor = 0
    return
  f.fieldSelected = false
  f.cursor = 0

proc fieldEnd*(f: var FindVM) =
  if f.focus == ffReplace:
    f.replaceCursor = f.memory.replaceText.len
    return
  f.fieldSelected = false
  f.cursor = f.field.len

# ---------------------------------------------------------------------------
# History (remembered queries)
# ---------------------------------------------------------------------------

proc remember*(f: var FindVM; entry: string) =
  ## Put `entry` (a query) at the newest end of the history, dropping an
  ## older copy of it and the oldest entries past the cap
  ## (`defaults.historyCap`).
  if entry.len == 0: return
  var h = f.memory.history.entries
  let i = h.find(entry)
  if i >= 0: h.delete(i)
  h.add entry
  let cap = if f.defaults.historyCap > 0: f.defaults.historyCap
            else: DefaultFindHistoryCap
  if h.len > cap: h = h[h.len - cap .. ^1]
  f.memory.history.entries = h
  f.memory.history.browsing = h.len

proc historyStep(f: var FindVM; d: var EditingDocument;
                 older: bool): FindReveal =
  var h = f.memory.history
  if h.entries.len == 0 or f.focus != ffFind: return f.revealOf(d, f.current)
  if h.browsing >= h.entries.len:
    if not older: return f.revealOf(d, f.current)
    h.draft = f.field
    h.browsing = h.entries.len
  # Skip an entry equal to what the field already shows, as VS Code's
  # history navigator does when the field holds the newest query.
  var i = h.browsing
  while true:
    i = if older: i - 1 else: i + 1
    if i < 0:
      return f.revealOf(d, f.current)
    if i >= h.entries.len or h.entries[i] != f.field: break
  h.browsing = i
  f.memory.history = h
  let text = if i >= h.entries.len: h.draft else: h.entries[i]
  f.setQuery(d, text)

proc historyPrevious*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `input.history-previous` in the find field (Up; Emacs `M-p`): the field
  ## shows the next older remembered query, searched as if typed.
  f.historyStep(d, older = true)

proc historyNext*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `input.history-next` (Down; Emacs `M-n`): the next newer one, and past
  ## the newest the text the field held before the walk began.
  f.historyStep(d, older = false)

proc toggleCase*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `find.toggle-case` (`Alt+C`, Emacs `M-c`): the store's toggle flipped,
  ## the search run again from the origin.
  f.caseExplicit = true
  d.state.search.options.caseSensitive = not d.state.search.options.caseSensitive
  f.pickFromOrigin(d)

proc toggleWholeWord*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `find.toggle-whole-word` (`Alt+W`).
  d.state.search.options.wholeWord = not d.state.search.options.wholeWord
  f.pickFromOrigin(d)

proc toggleRegex*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `find.toggle-regex` (`Alt+R`, Emacs `M-r`): the field's text read as a
  ## regular expression, or literally again; the search run from the
  ## origin. A pattern that does not compile matches nowhere and the count
  ## says why (`patternError`).
  d.state.search.options.regex = not d.state.search.options.regex
  f.pickFromOrigin(d)

proc toggleInSelection*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `find.toggle-in-selection` (`Alt+L`): on, the search is confined to the
  ## selection's ranges (`scopeOfSelection`), the first match in them made
  ## current; off, the whole document again. With nothing selected it stays
  ## off, as VS Code's does (`hasScope` reads whether it took).
  if f.scope.len > 0:
    f.scope = @[]
  else:
    f.scope = scopeOfSelection(d)
    f.scopeVersion = d.version
    if f.scope.len > 0:
      f.origin.searchFrom = f.scope[0].a
  f.pickFromOrigin(d)

func hasScope*(f: FindVM): bool = f.scope.len > 0

func focusedInputId*(f: FindVM): string =
  ## The scope-path id of the field that has the keyboard — the element a
  ## front-end's router path ends in, so `findInputFocus` /
  ## `replaceInputFocus` (`context_keys`) follow the session.
  if f.focus == ffReplace: "replace-query" else: "find-query"


# ---------------------------------------------------------------------------
# Walking (§3.4)
# ---------------------------------------------------------------------------

proc step*(f: var FindVM; d: var EditingDocument; next: bool): FindReveal =
  ## `find.next` / `find.previous` with the session open: the current match
  ## moved forward / backward from the current one (from the origin when
  ## there is none), wrapping at the ends, selected and revealed. Under a
  ## modal base `next` is ONWARD in the session's direction (`n` after `?`
  ## walks backward); under CUA and Emacs it is absolute.
  let st = d.state.search
  if st.pattern.len == 0:
    if f.previousPattern.len == 0: return FindReveal()
    # `C-s C-s` on an empty field: the last pattern (§4.1).
    return f.setQuery(d, f.previousPattern)
  f.remember(st.pattern)
  f.pending = false
  let forward = if f.modal: (f.direction == sdForward) == next else: next
  let start =
    if f.hasCurrent: (if forward: f.current.a + 1 else: f.current.a)
    else: f.origin.searchFrom
  let w = nextMatchOf(d.state.doc, st.pattern, st.options, start, forward,
                      scope = f.scope)
  if w.found and w.wrapped and not f.defaults.wrap:
    # Wrap-around off: the walk stops at the end, the current match kept.
    return f.revealOf(d, f.current)
  f.wrapped = w.wrapped
  if not w.found:
    f.current = noSpan()
    return FindReveal()
  f.current = w.span
  f.showCurrent(d)
  f.revealOf(d, f.current)

proc walkClosed*(d: var EditingDocument; model: BaseKeymap;
                 next: bool): tuple[reveal: FindReveal; wrapped: bool;
                                    message: string] =
  ## `find.next` / `find.previous` with no session open (§3.4): the last
  ## pattern walked from the selection — so `F3` after the widget closed and
  ## Vim's `n` continue the search. With no pattern, CUA's `F3` first seeds
  ## from the word at the caret (VS Code); the others report Vim's `E35`.
  if d.state.search.pattern.len == 0:
    let w = wordAtCaret(d)
    if model != bkCua or w.a < 0:
      return (FindReveal(), false, NoPreviousPatternText)
    d.state.search.pattern = literalPattern(d.state.doc[w.a ..< w.b],
                                            d.state.search.options)
    d.state.search.options.wholeWord = false
  let st = d.state.search
  let forward = if isModal(model): (st.direction == sdForward) == next
                else: next
  let m = d.state.selection.mainRange
  let start = if forward: min(m.rangeFrom + 1, d.state.doc.len)
              else: m.rangeFrom
  let w = nextMatchOf(d.state.doc, st.pattern, st.options, start, forward)
  if not w.found:
    return (FindReveal(), false, NoMatchesText)
  case selectFor(model)
  of fselSpan: d.selectSpan(w.span.a, w.span.b)
  of fselCaretAtStart: d.selectSpan(w.span.a, w.span.a)
  (revealOf(d, w.span), w.wrapped,
   (if not w.wrapped: ""
    elif forward: WrappedForwardText else: WrappedBackwardText))

proc nextSelectionMatch*(d: var EditingDocument; backward: bool;
                         nowMs: int64): tuple[reveal: FindReveal;
                                              message: string] =
  ## CUA's `Ctrl+F3` / `Ctrl+Shift+F3` (§4.2), VS Code's
  ## `nextSelectionMatchFindAction`: ONE NAMED OPERATION over the
  ## vocabulary's primitives, because its first step is conditional —
  ##
  ## ```text
  ## [ if empty selection: select-inner-word, search-selection-whole-word
  ##   else:                search-selection ;
  ##   search-forward | search-backward ; search-next ]
  ## ```
  ##
  ## — then the match the caret landed on selected (VS Code selects it).
  ## The find widget is not opened.
  let wasEmpty = d.state.selection.mainRange.isEmpty
  if wasEmpty:
    if wordAtCaret(d).a < 0:
      return (FindReveal(), "find: no word at the caret")
    discard d.applyNamed("select-inner-word", OpArgs(), nowMs)
    discard d.applyNamed("search-selection-whole-word", OpArgs(), nowMs)
  else:
    discard d.applyNamed("search-selection", OpArgs(), nowMs)
  discard d.applyNamed((if backward: "search-backward" else: "search-forward"),
                       OpArgs(), nowMs)
  # From the selection's START, so the occurrence selected now is left
  # behind in both directions (the motion searches from the head).
  let m = d.state.selection.mainRange
  d.selectSpan(m.rangeTo, m.rangeFrom)
  if d.applyNamed("move-search-next", OpArgs(), nowMs) == eoIgnored:
    return (FindReveal(), NoMatchesText)
  let at = d.state.selection.mainRange.head
  let n = matchLengthAt(d.state.doc, d.state.search.pattern,
                        d.state.search.options, at)
  if n > 0: d.selectSpan(at, at + n)
  (FindReveal(line: caretPosOf(d.state.doc, at).line + 1), "")

# ---------------------------------------------------------------------------
# Emacs: `C-w` (§4.5)
# ---------------------------------------------------------------------------

proc yankWord*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `find.yank-word` — `isearch-yank-word-or-char`: the text from the end
  ## of the current match (the first time, from the caret) through the end
  ## of the next word, appended to the query. "A word" is the editor's: the
  ## `group-right` motion, taken until it has crossed a word.
  template doc: untyped = d.state.doc
  let start = if f.hasCurrent: f.current.b
              else: d.state.selection.mainRange.head
  if start >= doc.len: return f.revealOf(d, f.current)
  var probe = d.state
  probe.selection = caretSelection(start)
  var stop = start
  while stop < doc.len:
    let r = applyOperation(probe, "move-group-right", OpArgs(), d.settings,
                           d.viewportRows)
    let p = r.state.selection.mainRange.head
    if p <= stop: break
    stop = p
    probe = r.state
    var crossed = false
    for ru in doc[start ..< stop].runes:
      if ru.isWordRune: crossed = true
    if crossed: break
  if stop <= start: return f.revealOf(d, f.current)
  # The origin stays where the session opened, so the grown query's first
  # match at or after it is the match it grew from.
  f.setQuery(d, f.field & literalPattern(doc[start ..< stop],
                                         d.state.search.options))

# ---------------------------------------------------------------------------
# Leaving (§3.5)
# ---------------------------------------------------------------------------

proc close(f: var FindVM) =
  ## Popped: nothing of the session survives but the pattern in the store
  ## and the `memory` (history, replace text, Preserve Case).
  let memory = f.memory
  f = FindVM(memory: memory)
  f.memory.history.browsing = f.memory.history.entries.len

func isClosedSession*(f: FindVM): bool =
  ## Nothing of a session is held: what `close` leaves (FS-2).
  f == FindVM(memory: f.memory)

proc accept*(f: var FindVM; d: var EditingDocument): FindReveal =
  ## `find.accept` (and CUA's `find.close`): close and KEEP the current match
  ## selected. The pattern stays the editor's. An empty field reuses the last
  ## pattern and walks to it (Vim's `/<CR>`, Emacs's `C-s RET` on an empty
  ## query) where the base's defaults say so (`emptyAcceptReusesPattern`;
  ## not CUA's `Escape`, which only closes, as VS Code's does).
  result = FindReveal()
  f.remember(f.field)
  if f.field.len == 0 and f.previousPattern.len > 0 and
     f.defaults.emptyAcceptReusesPattern:
    d.state.search.pattern = f.previousPattern
    d.state.search.options = f.previousOptions
    let w = nextMatchOf(d.state.doc, f.previousPattern, f.previousOptions,
                        f.origin.searchFrom + (if f.direction == sdForward: 1
                                               else: 0),
                        forward = f.direction == sdForward)
    if w.found:
      f.current = w.span
      f.showCurrent(d)
      result = f.revealOf(d, w.span)
  f.close()

proc cancel*(f: var FindVM; d: var EditingDocument):
    tuple[top, leftCol: int] =
  ## `find.cancel` (Emacs `C-g`, Vim and Kakoune `Escape`, the palette's
  ## **Find: Cancel and Return**): close and restore the ORIGIN exactly —
  ## every range of the selection (mapped through any edit made meanwhile,
  ## §3.5), and both scroll offsets, which are answered for the front-end to
  ## set on its view. The pattern stays (an empty field's cancel leaves the
  ## previous one).
  var sel = f.origin.selection
  if d.version != f.origin.version and d.timeline.knows(f.origin.version):
    sel = mapSelection(sel, d.timeline.delta(f.origin.version))
  d.state.selection = sel
  if f.field.len == 0:
    d.state.search.pattern = f.previousPattern
    d.state.search.options = f.previousOptions
  result = (f.origin.top, f.origin.leftCol)
  f.close()

# ---------------------------------------------------------------------------
# Replace (VS Code's replace row: Replace, Replace All, Preserve Case)
# ---------------------------------------------------------------------------

proc togglePreserveCase*(f: var FindVM) =
  ## `find.toggle-preserve-case` (`Alt+P` in the replace field): a
  ## replacement takes the case of the text it replaces
  ## (`preserveCaseOf`).
  f.memory.preserveCase = not f.memory.preserveCase

func firstRune(s: string): string =
  if s.len == 0: "" else: s[0 ..< runeEndAfter(s, 0)]

func withFirst(s, first: string): string =
  if s.len == 0: s else: first & s[runeEndAfter(s, 0) .. ^1]

func hasUpperRune(s: string): bool =
  for r in s.runes:
    if r.isUpper: return true
  false

func preserveCaseOf*(matched, replacement: string): string =
  ## Preserve Case, as VS Code's `buildReplaceStringWithCasePreserved`: when
  ## both have the same number of `-` (or `_`) separated parts, part by part;
  ## else the replacement upper-cased for an all-upper-case match, lower-cased
  ## for an all-lower-case one, its first letter upper-cased for a
  ## capitalised match and lower-cased for one that starts lower-case.
  if matched.len == 0 or replacement.len == 0: return replacement
  for sep in ["-", "_"]:
    let other = if sep == "-": "_" else: "-"
    let parts = matched.split(sep)
    let reps = replacement.split(sep)
    let otherParts = matched.split(other)
    let otherReps = replacement.split(other)
    let splits = parts.len > 1 and reps.len == parts.len
    let otherSplits = otherParts.len > 1 and otherReps.len == otherParts.len
    if splits and not otherSplits:
      var pieces: seq[string] = @[]
      for i in 0 ..< parts.len: pieces.add preserveCaseOf(parts[i], reps[i])
      return pieces.join(sep)
  if unicode.toUpper(matched) == matched: return unicode.toUpper(replacement)
  if unicode.toLower(matched) == matched: return unicode.toLower(replacement)
  let first = firstRune(matched)
  if hasUpperRune(first):
    return withFirst(replacement, unicode.toUpper(firstRune(replacement)))
  if unicode.toUpper(first) != first:
    return withFirst(replacement, unicode.toLower(firstRune(replacement)))
  replacement

func expandReplacement*(replacement, doc: string;
                        groups: openArray[MatchSpan]): string =
  ## A regular expression's replacement as VS Code's `ReplacePattern` reads
  ## it: `$&` and `$0` the whole match, `$1` … `$99` a group (nothing for one
  ## that took no part or does not exist), `$$` a dollar, `\n` a line feed,
  ## `\t` a tab, `\\` a backslash; anything else as written. `groups` is
  ## `groupsOf`'s entry for the match.
  template text(i: int): string =
    (if i < groups.len and groups[i].a >= 0: doc[groups[i].a ..< groups[i].b]
     else: "")
  result = ""
  var i = 0
  while i < replacement.len:
    let c = replacement[i]
    if c == '\\' and i + 1 < replacement.len:
      case replacement[i + 1]
      of 'n': result.add '\n'
      of 't': result.add '\t'
      of '\\': result.add '\\'
      else:
        result.add c
        result.add replacement[i + 1]
      i += 2
    elif c == '$' and i + 1 < replacement.len:
      let n = replacement[i + 1]
      if n == '$':
        result.add '$'
        i += 2
      elif n == '&':
        result.add text(0)
        i += 2
      elif n in {'0' .. '9'}:
        var g = ord(n) - ord('0')
        var used = 2
        if i + 2 < replacement.len and replacement[i + 2] in {'0' .. '9'}:
          let two = g * 10 + ord(replacement[i + 2]) - ord('0')
          if two < groups.len:
            g = two
            used = 3
        result.add text(g)
        i += used
      else:
        result.add c
        inc i
    else:
      result.add c
      inc i

proc replacementFor(f: FindVM; d: EditingDocument;
                    groups: openArray[MatchSpan]): string =
  ## The text one match is replaced with: the replace field's, expanded
  ## for a regular expression, its case taken from the match with Preserve
  ## Case.
  template doc: untyped = d.state.doc
  result = f.memory.replaceText
  if d.state.search.options.regex:
    result = expandReplacement(result, doc, groups)
  if f.memory.preserveCase and groups.len > 0:
    result = preserveCaseOf(doc[groups[0].a ..< groups[0].b], result)

proc commitIsolated(d: var EditingDocument; edits: seq[Edit];
                    nowMs: int64): bool =
  ## Apply `edits` as ONE undo step that merges with neither the edit before
  ## it nor the one after (the history's grouping window broken on both
  ## sides). Returns whether the text moved (a read-only document refuses).
  d.state.history = d.state.history.isolate()
  result = d.applyChangeSet(changeSetOrdered(d.state.doc.len, edits), nowMs)
  d.state.history = d.state.history.isolate()

func onCurrent(f: FindVM; d: EditingDocument): bool =
  ## The selection is the current match, as the base shows one — what VS
  ## Code's Replace checks before it replaces rather than moves.
  if not f.hasCurrent: return false
  let m = d.state.selection.mainRange
  case f.select
  of fselSpan: m.rangeFrom == f.current.a and m.rangeTo == f.current.b
  of fselCaretAtStart: m.head == f.current.a

proc replaceOne*(f: var FindVM; d: var EditingDocument;
                 nowMs: int64): FindReveal =
  ## `find.replace-one` (the Replace button, `Enter` in the replace field,
  ## `Ctrl+Shift+1`), as VS Code's `FindModel.replace`: the match at or after
  ## the selection's start is looked up; when the selection IS that match it
  ## is replaced — one undo step — and the next match after the replacement
  ## made current; otherwise the walk only moves to that match and nothing is
  ## replaced.
  ##
  ## The lookup starts at the selection, not at the current match: a click
  ## elsewhere while the widget is open restarts the walk at the click, as
  ## in VS Code (`findModel.ts`, `replace()`:
  ## `_getNextMatch(selection.getStartPosition(), …)`). Until 2026-12-10 the
  ## walk stepped on from the current match instead.
  if not f.open: return FindReveal()
  let st = d.state.search
  if st.pattern.len == 0: return f.revealOf(d, f.current)
  f.remember(st.pattern)
  if not f.onCurrent(d):
    f.pending = false
    let w = nextMatchOf(d.state.doc, st.pattern, st.options,
                        d.state.selection.mainRange.rangeFrom,
                        forward = true, scope = f.scope)
    if not w.found or (w.wrapped and not f.defaults.wrap):
      # No match ahead (wrap-around off): the current match is kept.
      return f.revealOf(d, f.current)
    f.current = w.span
    f.wrapped = w.wrapped
    if not f.onCurrent(d):
      f.showCurrent(d)
      return f.revealOf(d, f.current)
  let span = f.current
  let groups = groupsOf(d.state.doc, st.pattern, st.options, [span])
  let text = f.replacementFor(d, groups[0])
  if not d.commitIsolated(@[Edit(fromPos: span.a, toPos: span.b,
                                 insert: text)], nowMs):
    return f.revealOf(d, f.current)
  let after = span.a + text.len
  f.origin.searchFrom = after
  f.restartScan(d)
  f.scanSome(d, f.keystrokeUnits)
  f.wrapped = false
  f.current = noSpan()
  let w = nextMatchOf(d.state.doc, st.pattern, st.options, after,
                      forward = true, scope = f.scope)
  if w.found and (f.defaults.wrap or not w.wrapped):
    f.current = w.span
    f.wrapped = w.wrapped
    f.showCurrent(d)
    return f.revealOf(d, f.current)
  d.selectSpan(after, after)
  FindReveal()

proc replaceAll*(f: var FindVM; d: var EditingDocument; nowMs: int64): int =
  ## `find.replace-all` (Replace All, `Ctrl+Alt+Enter`): EVERY match — in the
  ## scope with Find in Selection, past the highlight cap too — replaced as
  ## ONE change, so one undo puts them all back. Returns how many.
  if not f.open: return 0
  let st = d.state.search
  if st.pattern.len == 0: return 0
  let spans = matchesOf(d.state.doc, st.pattern, st.options, limit = high(int),
                        scope = f.scope)
  if spans.len == 0: return 0
  f.remember(st.pattern)
  let groups = groupsOf(d.state.doc, st.pattern, st.options, spans)
  var edits = newSeqOfCap[Edit](spans.len)
  for i, m in spans:
    edits.add Edit(fromPos: m.a, toPos: m.b,
                   insert: f.replacementFor(d, groups[i]))
  if not d.commitIsolated(edits, nowMs): return 0
  f.restartScan(d)
  f.scanSome(d, f.keystrokeUnits)
  f.current = noSpan()
  f.wrapped = false
  spans.len

proc selectAllMatches*(f: var FindVM; d: var EditingDocument): int =
  ## `find.select-all-matches` (`Alt+Enter`): every match selected — the
  ## current one the primary — and the session closed with that selection
  ## (VS Code's `selectAllMatches`). Returns how many; 0 leaves the session
  ## open and the selection as it was.
  if not f.open or f.matches.len == 0: return 0
  var ranges: seq[SelectionRange] = @[]
  var primary = 0
  for i, m in f.matches:
    if m.a == f.current.a: primary = i
    ranges.add spanRange(m.a, m.b)
  d.state.selection = editorSelection(ranges, primary)
  f.remember(d.state.search.pattern)
  result = f.matches.len
  f.close()

# ---------------------------------------------------------------------------
# What the user sees
# ---------------------------------------------------------------------------

func countText*(f: FindVM; d: EditingDocument): string =
  ## §3.3 step 5: `3 of 17`, `19999+` past the cap, `no matches` — or why a
  ## regular expression matches nowhere (`patternError`). While the bounded
  ## scan is still counting the total reads as the cap's does, `n+` (`? of
  ## n+` before the current match's place is known, `? of ?` before any
  ## match is counted).
  if d.state.search.pattern.len == 0: return ""
  let refused = patternError(d.state.search.pattern, d.state.search.options)
  if refused.len > 0: return refused
  let counting = f.open and not f.scanDone
  if counting and f.matches.len == 0:
    return (if f.hasCurrent or f.pending: "? of ?" else: "")
  if f.matches.len == 0: return NoMatchesText
  let total = if f.capped: $f.limitOf & "+"
              elif counting: $f.matches.len & "+"
              else: $f.matches.len
  let i = f.currentIndex
  if i < 0: (if f.hasCurrent or f.pending: "? of " & total else: total)
  else: $(i + 1) & " of " & total

func wrapText*(f: FindVM): string =
  if not f.wrapped: ""
  elif f.direction == sdForward: WrappedForwardText
  else: WrappedBackwardText

func togglesText*(f: FindVM; d: EditingDocument): string =
  ## The OQ-F5 toggles that are on, as VS Code's widget marks them: `.*` for
  ## a regular expression, `in selection` for Find in Selection, `AB` for
  ## Preserve Case while the replace field is shown — bracketed, "" when none
  ## is on.
  var on: seq[string] = @[]
  if d.state.search.options.regex: on.add ".*"
  if f.hasScope: on.add "in selection"
  if f.replaceShown and f.memory.preserveCase: on.add "AB"
  if on.len == 0: "" else: "[" & on.join(" ") & "]"

func statusText*(f: FindVM; d: EditingDocument): string =
  ## The terminal's status-line form of the field: the count, the wrap and
  ## the OQ-F5 toggles that are on.
  result = f.countText(d)
  let w = f.wrapText
  if w.len > 0:
    result.add (if result.len > 0: "  " else: "") & w
  let t = f.togglesText(d)
  if t.len > 0:
    result.add (if result.len > 0: "  " else: "") & t

func closedHighlightActive*(d: EditingDocument): bool =
  ## With no session open, the highlights stay while the selection is ON a
  ## match (§4.2: *"drawn until the selection moves off a match"*): the
  ## selection is exactly one, or the caret sits at one's start (Vim's `*`).
  let st = d.state.search
  if st.pattern.len == 0: return false
  let m = d.state.selection.mainRange
  let n = matchLengthAt(d.state.doc, st.pattern, st.options, m.rangeFrom)
  n > 0 and (m.isEmpty or m.rangeTo - m.rangeFrom == n)

proc spansIn*(f: var FindVM; d: EditingDocument; a, b: int): seq[MatchSpan] =
  ## The matches overlapping bytes `[a, b)` (`a` a line start, `b` a line
  ## start or the end): taken from the match set when the scan has finished
  ## below the cap, else computed over those lines' own text — while the
  ## bounded scan runs, past the cap (§3.1), and with the session closed.
  ## What a front-end that paints byte ranges (the desktop) draws; the
  ## cell-column form is `marksInWindow`.
  let st = d.state.search
  result = @[]
  if st.pattern.len == 0 or b < a: return
  if f.open and f.scanDone and not f.capped:
    var i = f.firstAtOrAfter(a)
    if i > 0 and f.matches[i - 1].b > a: dec i
    while i < f.matches.len and f.matches[i].a < b:
      if f.matches[i].b > a: result.add f.matches[i]
      inc i
    return
  # The window's own text, as one scope range: the regular expression's
  # line-by-line search sees the same lines it would over the document.
  var winScope = @[MatchSpan(a: a, b: b)]
  if f.open and f.scope.len > 0:
    winScope = @[]
    for r in f.scope:
      let x = max(r.a, a)
      let y = min(r.b, b)
      if y > x: winScope.add MatchSpan(a: x, b: y)
  if winScope.len > 0:
    result = matchesOf(d.state.doc, st.pattern, st.options, scope = winScope)

proc marksInWindow*(f: var FindVM; d: EditingDocument;
                    firstLine, rows: int): seq[FindMark] =
  ## THE HIGHLIGHTS (§3.3 step 4) on lines `firstLine ..< firstLine + rows`:
  ## every match as a mark, the current one flagged. With the session
  ## closed, the store's pattern's matches while `closedHighlightActive`.
  ## Past the cap only the matches in and near the window are drawn (§3.1),
  ## so the window's are computed over the window's text when capped.
  if rows <= 0: return @[]
  let st = d.state.search
  if st.pattern.len == 0: return @[]
  if not f.open and not closedHighlightActive(d): return @[]
  let lastLine = firstLine + rows - 1
  let key = $d.version & "|" & st.pattern & "|" & $st.options.caseSensitive &
            $st.options.wholeWord & $st.options.regex & "|" & $f.scope & "|" &
            $firstLine & "|" & $rows & "|" &
            $f.open & "|" & $f.current.a & "|" &
            $d.state.selection.mainRange.rangeFrom
  if f.windowCache.key == key:
    return f.windowCache.marks
  template doc: untyped = d.state.doc
  let first = max(1, firstLine - HighlightMarginLines)
  let lines = d.lineCount
  if first > lines: return @[]
  # The window's line starts, from the core's line index (O(log n) each):
  # its lines, and the line after its last when there is one.
  var starts: seq[int] = @[]
  for l in first - 1 .. min(lines - 1, lastLine + HighlightMarginLines):
    starts.add d.lineStartOffset(l)
  let winA = starts[0]
  let winB = if lastLine + HighlightMarginLines < lines: starts[^1]
             else: doc.len
  let spans = f.spansIn(d, winA, winB)
  var current = f.current
  if not f.open:
    let m = d.state.selection.mainRange
    current = MatchSpan(a: m.rangeFrom, b: m.rangeFrom + matchLengthAt(doc,
                          st.pattern, st.options, m.rangeFrom))
  result = @[]
  var li = 0
  for s in spans:
    # The line `s.a` is on: `starts` is ascending, and so are the spans.
    while li + 1 < starts.len and starts[li + 1] <= s.a: inc li
    var line = first + li
    var at = s.a
    var lj = li
    while at < s.b:
      let lineStart = starts[lj]
      let lineEnd = if lj + 1 < starts.len: starts[lj + 1] - 1 else: doc.len
      let stop = min(s.b, lineEnd)
      if line >= firstLine and line <= lastLine:
        let text = doc[lineStart ..< lineEnd]
        let fromCol = columnAt(text, at - lineStart, d.viewPolicy)
        let toCol = if s.b > lineEnd: columnAt(text, text.len, d.viewPolicy) + 1
                    else: columnAt(text, stop - lineStart, d.viewPolicy)
        if toCol > fromCol:
          result.add FindMark(line: line, fromColumn: fromCol + 1,
                              toColumn: toCol + 1,
                              current: s.a == current.a and current.a >= 0)
      if s.b <= lineEnd or lj + 1 >= starts.len: break
      inc lj
      inc line
      at = starts[lj]
  f.windowCache = (key, result)
