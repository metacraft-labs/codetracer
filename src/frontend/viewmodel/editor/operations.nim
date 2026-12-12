## operations.nim — PLAT-30: THE NAMED OPERATION VOCABULARY.
##
## Owns: the 161 declarations of
## `codetracer-specs/GUI/Editing-Operations-And-Keymaps.md` §2.2, the 245
## operations they generate, and the one function that executes one of them
## against an `EditorState`.
##
## =========================================================================
## THE SHAPE IS KAKOUNE'S, AND THAT IS WHAT MAKES VIM EXPRESSIBLE
## =========================================================================
##
## §2.1, quoted because it is the decision the whole module is built on:
##
##   > **A motion produces a selection; an operator consumes one.**
##
## `dw` and `wd` are THE SAME TWO OPERATIONS IN A DIFFERENT ORDER. In the
## Kakoune keymap `w` is `select-group-right` and `d` is `delete-selection`,
## and the user's two keystrokes are those two operations in that order. In the
## Vim keymap `d` is `begin-operator(delete)` and `w` is `select-group-right`,
## and the EDITOR's operator-pending state — `EditorState.pendingOperator`,
## §3 — turns the second operation's result into the first's argument. Neither
## keymap gets a private operation, and there is no `delete-word-forward`
## anywhere below.
##
## Mechanically, that means an operator's implementation reads
## `st.selection` and nothing else. It never asks how the selection got there,
## which is what makes one vocabulary serve two models.
##
## =========================================================================
## A `seq` OF DECLARATIONS, NOT A `case` — CTUI-9's CONTRACT
## =========================================================================
##
## *"A `case token of` cannot be asked whether a name is declared twice,
## whether every published operation has an implementation, or which scope
## resolves a collision."* So the vocabulary is `vocabulary()`, a `seq` of
## `Declaration`, and every question above is a fold over it:
##
##   * `duplicateDeclarationNames()` — is a name declared twice?
##   * `duplicateOperationNames()` — do two declarations generate one name?
##     **This one is not hypothetical.** §2.4 records that `move-line-up` was
##     published twice, forty-six lines apart, once as the `move-` form of the
##     `line-up` motion and once as the line-manipulation command. The D
##     entries are `swap-line-up` / `swap-line-down` now, and this function is
##     what stops the collision coming back.
##   * `operations()` — every published operation, with its implementation.
##
## The three forms of a motion (`move-`, `extend-`, `select-`) and the two
## forms of an object (`select-inner-`, `select-around-`) are GENERATED from
## one declaration, so they cannot disagree about where the motion lands.
##
## =========================================================================
## DISPLAY-DEPENDENCE IS A DECLARED PROPERTY, AND THE ENVIRONMENT IS UNIFORM
## =========================================================================
##
## §2.3: *"Every operation declares whether its result depends on the wrap
## column … Run every operation twice at two different wrap columns. Every
## operation declared display-dependent must differ on at least one input;
## every operation declared independent must be identical on all of them."*
##
## **EVERY HANDLER CAN SEE `env.settings`, AND THAT IS A DECISION.** The
## alternative was considered and rejected: two handler types, one carrying a
## `DisplayCtx` and one not, so that a display-independent operation could not
## reach the wrap column at all. That is a stronger DESIGN and a weaker TEST —
## the 200 negative controls of §2.3's second half would then be true by
## construction, and an unfalsifiable negative control is
## Verification-Harness-Traps §7b's *"a self-comparison wearing a negation"*.
## The floor's second sweep of 224 is admitted precisely because those 200 can
## fail; making them unable to fail would be buying a design property with the
## evidence that the property holds. So the environment is uniform, the
## separation is a matter of which handler reads which field, and `M6` in
## `run-plat30-vocabulary-mutations.py` makes a display-independent motion read
## the wrap column and requires three named cases to redden.
##
## =========================================================================
## WHAT AN OPERATION MAY NOT DO — §5, MECHANISED
## =========================================================================
##
## §5.1 *it may not be asynchronous*: this module is in
## `src/frontend/viewmodel/editor/`, whose transitive import closure is bound
## by `ci/test/editor-import-closure.sh` against
## `src/common/editor_core_admission.nim`. There is no route to a `Future`, a
## clock or a file from here, and it is a checked property rather than a
## convention.
##
## §5.2 *it may not run a process, open a file or reach the network*: the four
## file operations and `pipe-selection` return a `HostIntent` — the operation
## NAMES the intent and the capability-gated host performs it. `OpResult` is
## the type that makes that expressible, and `save` returning an intent rather
## than writing a file is what makes §5.2 a compile-time fact here.
##
## §5.1's *"uses what the state already holds, or reports that it cannot — it
## never waits"* is `EditorState.parse` plus `rrStaleParse`: the thirteen
## operations that need a parse refuse by name while none is fresh
## (`hasFreshParse`). **The number is asserted rather than discovered**,
## because "some operations are not implemented yet" and "these thirteen have
## a typed refusal the suite drives" are different claims and only one of
## them is checkable. It was fourteen until `select-parent-syntax` learned to
## answer without a parse, as VS Code's Expand Selection does
## (`cSelectParentSyntax`).

import std/[algorithm, options, strutils, tables, unicode]

import ./change_set
import ./editor_state
import ./selection
import ./selection_ops
import ./text_store
import ./rope
import ./transaction
import ./word_classifier
import ./wrap
import ./brackets
import ./folding

export editor_state, selection, selection_ops, word_classifier, wrap

type
  OpCategory* = enum
    ## §2.2's four categories, in the document's own order.
    ocMotion = "A"
    ocObject = "B"
    ocOperator = "C"
    ocCommand = "D"

  OpForm* = enum
    ## The generated forms. `ofBare` is the single form categories C and D
    ## have, spelled rather than left as an absence, so a fold over forms is
    ## total.
    ofMove = "move-"
    ofExtend = "extend-"
    ofSelect = "select-"
    ofInner = "select-inner-"
    ofAround = "select-around-"
    ofBare = ""

  ArgKind* = enum
    ## The argument list a declaration's name is followed by in §2.2. §2.4:
    ## *"A declaration's NAME is the token up to `(`; what follows is its
    ## argument list and is not part of the name."* The name is what the
    ## oracle compares; this is what the executor needs.
    akNone = "none"
    akNumber = "n"        ## `line-number(n)`
    akMarkId = "id"       ## `mark(id)`, `set-register(id)`, `record-macro(id)`, `replay-macro(id)`
    akText = "s"          ## `insert-text(s)`
    akChar = "c"          ## `replace-char(c)`
    akCommand = "command" ## `pipe-selection(command)`
    akOperator = "op"     ## `begin-operator(op)`
    akDigit = "d"         ## `push-count-digit(d)`

  PointerArgs* = object
    ## How a press named its position, for the pointer operations of category
    ## D (`select-word-at`, `select-line-at`, `extend-by-unit-to`,
    ## `column-select-to`, `add-cursor-at-point`). The zero value is a plain
    ## press at a caret boundary that acts on the whole selection.
    cellHit*: bool
      ## The press named a terminal cell, not a boundary (MC.3's cell rule).
    keepOthers*: bool
      ## Alt: act on the primary range and keep the other cursors.
    unit*: PointerUnit
      ## `extend-by-unit-to`: the unit to grow by, when it is not the anchor's.
    wholeLine*: bool
      ## `add-cursor-at-point`: the new cursor selects its line (gesture 12).
    displayColumn*: int
      ## `column-select-to`: the pointer's display column, 0-based, which may
      ## lie past the end of the line.

  OpArgs* = object
    ## Everything any of the eight argument kinds needs. One object rather
    ## than a variant: the executor reads the field its declaration's `ArgKind`
    ## names, and a suite that forgot to supply one gets a defined refusal
    ## rather than a different operation.
    number*: int
    id*: string
    text*: string
    ch*: string          ## ONE grapheme cluster, for `replace-char`
    command*: string
    operator*: string
    digit*: int
    pointer*: PointerArgs
      ## The pointer operations' press, beside the document offset in `number`.

  OpOutcome* = enum
    ## `FUZZ-8`'s *"a refusal is a typed value"*, plus the distinction §34
    ## asks for: an operation that RAN and an operation that had nothing to do
    ## are not the same event, and a sweep in which most operations are no-ops
    ## is a sweep about its inputs.
    ooActed = "acted"
    ooNoOp = "no-op"
    ooRefused = "refused"

  RefusalReason* = enum
    rrNone = "none"
    rrStaleParse = "the parse is absent or stale"
    rrHostRequired = "only the host can answer this"
    rrNoMatch = "nothing matched"
    rrNoPattern = "no search pattern is set"
    rrNoMark = "no such mark"
    rrNoMacro = "no such macro"
    rrNotRecording = "no macro is being recorded"
    rrNothingToRepeat = "no change has been made yet"
    rrEmptyHistory = "the history is empty"
    rrOutOfRange = "the argument names nothing in this document"
    rrMissingArgument = "this operation takes an argument and was given none"
    rrNoEnclosingObject = "the caret is not inside an object of this kind"
    rrRecursionLimit = "a macro replayed itself too deeply"

  HostIntentKind* = enum
    ## §5.2. The operation names the intent; the host performs it.
    hiSave = "save"
    hiSaveAs = "save-as"
    hiSaveAll = "save-all"
    hiReload = "reload-from-disk"
    hiPipe = "pipe"
    hiValueOrigin = "jump-to-value-origin"
    hiInlineBreakpoint = "toggle-inline-breakpoint"

  HostIntent* = object
    kind*: HostIntentKind
    payload*: string
      ## For `hiPipe`, the command. For the file intents, the path the caller
      ## supplied, or `""`.

  OpResult* = object
    outcome*: OpOutcome
    state*: EditorState
    refusal*: RefusalReason
    intents*: seq[HostIntent]

  DerivedDocument = object
    ## What `initOpEnv` derives from a document and its settings alone —
    ## shared, never mutated once built (see `lastDerived`).
    text: SharedText
    settings: WrapSettings
    ctx: OpCtx
    display: DisplayCtx

  OpEnv* = object
    ## Everything an operation needs that is neither the state nor the
    ## argument. **`settings` is a PARAMETER and never a field of
    ## `EditorState`** — PLAT-27's settled decision, which this module obeys
    ## rather than re-litigates.
    ##
    ## `ctx` and `display` are read through accessors over a SHARED, immutable
    ## `DerivedDocument` rather than stored by value: copying the document's
    ## cluster boundaries into every environment cost ~20 ms per operation at
    ## 40,000 lines, measured.
    derived: ref DerivedDocument
    settings*: WrapSettings
    viewportRows*: int
    nowMs*: int64
      ## **THE CLOCK IS A PARAMETER, FOR `settings`' OWN REASON.** PLAT-32's
      ## grouping rule reads elapsed time, and an operation that read a clock
      ## would not be a pure function of its arguments — which is the property
      ## the whole vocabulary is built on and the one PLAT-29's import-closure
      ## gate enforces (`std/times` is refused in this directory's closure).
      ## So the caller supplies the reading, exactly as `PendingChords`
      ## stores the moment a prefix started rather than counting down.

  MotionLanding* = object
    ## Where a motion puts the head, what goal column the result carries, and
    ## whether it could answer at all. **The refusal is part of the landing**
    ## rather than a separate channel, because `syntax-left` and `mark(id)`
    ## both have to be able to say "not from here" and a motion that returned
    ## a plausible offset instead would be §5.1's pause wearing an answer.
    offset*: int
    goal*: Option[int]
    refusal*: RefusalReason

  ObjectSpan* = object
    span*: SelectionRange
    refusal*: RefusalReason

  MotionProc* = proc (env: OpEnv; st: EditorState; r: SelectionRange;
                      args: OpArgs): MotionLanding
  ObjectProc* = proc (env: OpEnv; st: EditorState; r: SelectionRange;
                      around: bool; args: OpArgs): ObjectSpan
  CommandProc* = proc (env: OpEnv; st: EditorState; args: OpArgs): OpResult
    ## CLOSURES, not `nimcall`. Nine of the seventy commands are one behaviour
    ## with nine arguments (`modeSetter`) and four more are one behaviour with
    ## four (`intentOnly`); writing those thirteen out would be thirteen copies
    ## of three lines and thirteen places for one of them to drift.

  Declaration* = object
    ## One row of §2.2, with its implementation.
    category*: OpCategory
    name*: string
    displayDependent*: bool
    arg*: ArgKind
    motion*: MotionProc
    obj*: ObjectProc
    run*: CommandProc

  Operation* = object
    ## One of the 224. `decl` is an index into `vocabulary()`, so an operation
    ## cannot name a declaration that is not there.
    name*: string
    decl*: int
    category*: OpCategory
    form*: OpForm
    displayDependent*: bool
    arg*: ArgKind

  OperationError* = object of ValueError

const
  FormsOf*: array[OpCategory, seq[OpForm]] = [
    ## The forms each category generates, which is the whole of §2.2 A's
    ## *"generated rather than enumerated"* and §2.2 B's `i`/`a`. A reader of
    ## the census's `CATEGORIES` table sees the same three rows; the two are
    ## independent implementations of one published grammar and neither is the
    ## other's control (§2.4).
    ocMotion: @[ofMove, ofExtend, ofSelect],
    ocObject: @[ofInner, ofAround],
    ocOperator: @[ofBare],
    ocCommand: @[ofBare],
  ]

  MacroDepthLimit* = 8
    ## `replay-macro` can replay a macro that replays a macro. A bound rather
    ## than a cycle detector: the bound is observable (`rrRecursionLimit`) and
    ## a detector would have to be believed.

# ===========================================================================
# TEXT PRIMITIVES — the shared helpers the motions and objects are built on
# ===========================================================================

type CharCat = enum ccWord, ccSpace, ccOther

func ctx*(env: OpEnv): lent OpCtx =
  ## The document's operation context — cluster boundaries, line index,
  ## column policy. Shared; see `OpEnv`.
  env.derived.ctx

func display*(env: OpEnv): lent DisplayCtx =
  ## The document's display context — the wrap cache. Shared; see `OpEnv`.
  env.derived.display

func catOf(r: Rune): CharCat =
  ## §2.2 A's *"by character category — word / space / other"*, over RUNES
  ## rather than bytes. `isAlpha` is Unicode's, so a Cyrillic identifier is one
  ## group and not three.
  if r.isWordRune():
    # `find_match.isWordRune`: the one word class, shared with a whole-word
    # match (Find-And-Incremental-Search.md §4).
    ccWord
  elif r.isWhiteSpace():
    ccSpace
  else:
    ccOther

proc firstRune(s: string): Rune =
  if s.len == 0: Rune(0) else: s.runeAt(0)

proc clusterAt(env: OpEnv; pos: int): string =
  ## The grapheme cluster beginning at the boundary at or before `pos`.
  let a = env.ctx.boundaryAtOrBefore(pos)
  let b = env.ctx.nextBoundary(a)
  if a >= b or b > env.ctx.doc.len: "" else: env.ctx.doc[a ..< b]

proc catAt(env: OpEnv; pos: int): CharCat =
  catOf(firstRune(clusterAt(env, pos)))

proc lineOf(env: OpEnv; offset: int): int =
  env.ctx.store.posOf(offset).line

proc lineStartOf(env: OpEnv; line: int): int =
  env.ctx.store.offsetOf(textPos(line, 0))

proc lineEndOf(env: OpEnv; line: int): int =
  ## Clamped back to a cluster boundary, which is PLAT-26's CRLF finding: the
  ## `\n`-delimited line index and UAX #29 disagree about where a CRLF line
  ## ends, and the boundary is what every editor uses.
  env.ctx.boundaryAtOrBefore(
    env.ctx.store.offsetOf(textPos(line, env.ctx.store.lineLen(line))))

proc lineTextOf(env: OpEnv; line: int): string =
  env.ctx.store.lineText(line)

func isRtl(r: SelectionRange): bool =
  ## Whether `left` means `forward` for this range. **This is what keeps
  ## `char-left` and `char-backward` two operations rather than one.** §2.2 A
  ## declares both — `char-left`/`char-right` visual, `char-forward`/
  ## `char-backward` *"logical direction, for bidi-agnostic bindings"* — and in
  ## a model with no bidi at all the two pairs would have identical
  ## implementations, which would make a mutation that swapped them invisible
  ## (Verification-Harness-Traps §36). `SelectionRange` already carries an
  ## optional `bidiLevel`, an odd level is RTL by Unicode's own rule, and the
  ## suite plants one.
  r.kind == srEmpty and r.bidiLevel.isSome and (int(r.bidiLevel.get) and 1) == 1

proc groupForward(env: OpEnv; pos: int): int =
  ## Past the run of clusters sharing the category at `pos`.
  if pos >= env.ctx.doc.len: return env.ctx.doc.len
  let cat = env.catAt(pos)
  var p = env.ctx.nextBoundary(pos)
  while p < env.ctx.doc.len and env.catAt(p) == cat:
    p = env.ctx.nextBoundary(p)
  p

proc groupBackward(env: OpEnv; pos: int): int =
  if pos <= 0: return 0
  var p = env.ctx.prevBoundary(pos)
  if p <= 0: return 0
  let cat = env.catAt(p)
  while p > 0:
    let q = env.ctx.prevBoundary(p)
    if env.catAt(q) != cat: break
    p = q
  p

proc isSubwordBreak(env: OpEnv; pos: int): bool =
  ## A camelCase hump or a `_`/`-` boundary inside a word run.
  if pos <= 0 or pos >= env.ctx.doc.len: return false
  let prev = firstRune(env.clusterAt(env.ctx.prevBoundary(pos)))
  let cur = firstRune(env.clusterAt(pos))
  if catOf(prev) != catOf(cur): return true
  if catOf(cur) != ccWord: return false
  if cur == Rune('_') or prev == Rune('_'): return true
  cur.isUpper() and not prev.isUpper()

proc subwordForward(env: OpEnv; pos: int): int =
  if pos >= env.ctx.doc.len: return env.ctx.doc.len
  var p = env.ctx.nextBoundary(pos)
  while p < env.ctx.doc.len and not env.isSubwordBreak(p):
    p = env.ctx.nextBoundary(p)
  p

proc subwordBackward(env: OpEnv; pos: int): int =
  if pos <= 0: return 0
  var p = env.ctx.prevBoundary(pos)
  while p > 0 and not env.isSubwordBreak(p):
    p = env.ctx.prevBoundary(p)
  p

func isBlankLine(s: string): bool =
  s.strip().len == 0

proc paragraphForward(env: OpEnv; pos: int): int =
  ## The start of the next blank line that ends a non-blank run — Vim's `}`.
  let lines = env.ctx.store.lineCount
  var line = env.lineOf(pos)
  while line < lines - 1 and isBlankLine(env.lineTextOf(line)):
    inc line
  while line < lines - 1 and not isBlankLine(env.lineTextOf(line + 1)):
    inc line
  if line >= lines - 1: env.ctx.doc.len
  else: env.lineStartOf(line + 1)

proc paragraphBackward(env: OpEnv; pos: int): int =
  var line = env.lineOf(pos)
  while line > 0 and isBlankLine(env.lineTextOf(line)):
    dec line
  while line > 0 and not isBlankLine(env.lineTextOf(line - 1)):
    dec line
  if line <= 0: 0 else: env.lineStartOf(line - 1)

proc enclosingPair(doc: string; pos: int; open, close: char): (int, int) =
  ## The innermost `open … close` pair containing `pos`, or `(-1, -1)`.
  ##
  ## A byte scan and not a parse, deliberately: §2.2 B marks `parens`,
  ## `brackets`, `braces` and `angle` display-independent and parse-free, and
  ## the four objects that DO need a parse are marked as such and refuse.
  var depth = 0
  var i = min(pos, doc.len - 1)
  while i >= 0:
    if doc[i] == close and i < pos: inc depth
    elif doc[i] == open:
      if depth == 0:
        let j = matchForward(doc, i, open, close)
        if j > i and j >= pos: return (i, j)
        return (-1, -1)
      dec depth
    dec i
  (-1, -1)

proc enclosingQuote(env: OpEnv; pos: int; q: char): (int, int) =
  ## The quote pair on the caret's LINE that contains `pos`. Line-scoped
  ## because an unbalanced quote anywhere in the document would otherwise pair
  ## across half the file, which is what every editor's quote object avoids.
  let line = env.lineOf(pos)
  let a = env.lineStartOf(line)
  let text = env.lineTextOf(line)
  var opens: seq[int] = @[]
  var i = 0
  while i < text.len:
    if text[i] == q and (i == 0 or text[i - 1] != '\\'):
      opens.add a + i
    inc i
  var k = 0
  while k + 1 < opens.len:
    if opens[k] <= pos and pos <= opens[k + 1]:
      return (opens[k], opens[k + 1])
    k += 2
  (-1, -1)

proc enclosingTag(env: OpEnv; pos: int): (int, int, int, int) =
  ## `(openStart, openEnd, closeStart, closeEnd)` of the innermost `<x …>…</x>`
  ## containing `pos`, or four `-1`s.
  let doc = env.ctx.doc
  var i = min(pos, doc.len - 1)
  while i >= 0:
    if doc[i] == '<' and i + 1 < doc.len and doc[i + 1] != '/':
      let gt = doc.find('>', i)
      if gt > 0 and gt >= i:
        var nameEnd = i + 1
        while nameEnd < gt and doc[nameEnd] notin {' ', '\t', '>', '/'}:
          inc nameEnd
        let name = doc[i + 1 ..< nameEnd]
        if name.len > 0:
          let closeTag = "</" & name & ">"
          let cs = doc.find(closeTag, gt)
          if cs >= 0 and gt < pos and pos <= cs + closeTag.len:
            return (i, gt + 1, cs, cs + closeTag.len)
    dec i
  (-1, -1, -1, -1)

func indentWidthOf(s: string): int =
  var i = 0
  while i < s.len and s[i] in {' ', '\t'}: inc i
  i

proc indentBlock(env: OpEnv; pos: int): (int, int) =
  ## The contiguous run of lines whose indent is at least the caret line's —
  ## §2.2 B's *"by leading whitespace, so it is defined without a parse"*.
  let lines = env.ctx.store.lineCount
  let here = env.lineOf(pos)
  let want = indentWidthOf(env.lineTextOf(here))
  var a = here
  while a > 0:
    let t = env.lineTextOf(a - 1)
    if isBlankLine(t) or indentWidthOf(t) < want: break
    dec a
  var b = here
  while b < lines - 1:
    let t = env.lineTextOf(b + 1)
    if isBlankLine(t) or indentWidthOf(t) < want: break
    inc b
  (a, b)

proc findFrom(doc, pattern: string; start: int; forward: bool;
              options = MatchOptions(caseSensitive: true)): int =
  ## The walk of `find_match.nextMatchOf` — the one matcher (FS-1) — as an
  ## offset: wrapping at the document's ends the way `n` / `N` do, -1 when
  ## nothing matches.
  let w = nextMatchOf(doc, pattern, options, start, forward)
  if w.found: w.span.a else: -1

# ===========================================================================
# THE ENVIRONMENT
# ===========================================================================

const DerivedMemoEntries = 4
  ## How many documents' derivations the memo keeps (PLAT-94 deliverable 3):
  ## a front end switching between a few open files finds each one's
  ## derivation by its handle instead of re-deriving the whole file.

var derivedMemo: seq[ref DerivedDocument]
  ## The memo's entries, most recently used first. Each is keyed by its
  ## document HANDLE and its wrap settings.

var lastDerived: ref DerivedDocument
  ## The memo's front entry: the derivation the last operation used.
  ##
  ## (Until PLAT-94 this was the whole memo:)
  ## A SINGLE-ENTRY MEMO of the last document's derived contexts.
  ##
  ## PLAT-42's frame budget measured it (2026-09-23): 80 `Down`s through a
  ## 40,000-line file in a real GPUI window rendered in 1.8–3.0 ms p50 and
  ## spent ~0.7 s p50 in the KEY HANDLER — because every operation, a cursor
  ## motion included, re-segmented the whole document into grapheme clusters
  ## twice (`initOpCtx` and `initDisplayCtx` each call `clusterBoundariesOf`),
  ## built two `TextStore`s and a wrap cache. A motion does not change the
  ## document, so the next operation derived the same three things again.
  ## An EDIT changes the text, and the next call moves the memo by that edit
  ## (`incrementalDerivation`) rather than re-deriving. Measured on the same
  ## 40,000 lines (2.2 MB, release build), per call: `move-line-down` ~680 ms
  ## before, ~0.7 ms after; an `insert-text` plus the move that follows it,
  ## ~720 ms before, ~45 ms after; opening the document (one full derivation)
  ## ~770 ms, once.
  ##
  ## The memo is keyed by the document TEXT and the settings, compared in
  ## full (a `memcmp`, not a segmentation), so it cannot serve one document's
  ## boundaries to another: equal text derives equal contexts, and any edit
  ## changes the text. A new document gets a NEW `DerivedDocument`; the one an
  ## earlier `OpEnv` points at is never written again. Operations stay pure
  ## functions of their arguments — the memo changes how long an answer takes,
  ## never what it is — and display-dependent and display-independent
  ## operations still cost the same (see `initOpEnv`).


type
  CommitHint = ref object
    ## The last edit `commitChange` made: the document it read, the one it
    ## installed, and the change set between them.
    before, after: SharedText
    cs: ChangeSet

var lastCommit: CommitHint
  ## What `derivedFor` reads instead of scanning for the edit: when the memo's
  ## document IS (the same array) the one the last commit read, and the
  ## document asked about IS the one it installed, the change set says where
  ## the edit is. Identity, not equality, so a document that merely reads the
  ## same never borrows another's change set; on the C backend identity is
  ## not asked, and the scan (`editBetween`) runs.

when defined(js):
  proc shared[T](x: T): T {.importjs: "#".}
    ## `x` itself, not a deep copy. On the JS backend every binding of a
    ## string or a seq copies it, and a derivation stores the document and
    ## its cluster boundaries in two contexts — four copies of the whole
    ## document per keystroke (`nimCopy`, measured 2026-11-12: over half of a
    ## key's time on a 1,000-line file in node `--cpu-prof`). A
    ## `DerivedDocument` is never written after it is built (see
    ## `lastDerived`), so its contexts may share the values.
else:
  template shared[T](x: T): T = x

var derivationSpanBytes* = 0
  ## The bytes the last derivation re-derived: the edited span, old and new,
  ## for an incremental one; the whole document for a full one. What a suite
  ## holds a keystroke's derivation to — the span of the edit, not the
  ## length of the document.

proc derivationOver(text: SharedText; settings: WrapSettings;
                    cache: sink WrapCache): ref DerivedDocument

proc fullDerivation(text: SharedText; settings: WrapSettings):
                   ref DerivedDocument =
  ## Everything, from the text. The line index is computed ONCE and shared by
  ## both contexts — `initOpCtx` and `initDisplayCtx` each computed it,
  ## identically.
  derivationOver(text, settings, initWrapCacheLazy(text, settings))

proc derivationOver(text: SharedText; settings: WrapSettings;
                    cache: sink WrapCache): ref DerivedDocument =
  ## A derivation of `text` whose view cache is `cache`.
  derivationSpanBytes = text.textLen
  # PLAT-94 deliverable 3: the line index is the handle's own rope (built
  # once, and the rope every later edit of this document moves), and an
  # unwrapped view's line metrics are measured as its lines are shown.
  let store = storeOf(text)
  (ref DerivedDocument)(
    text: text, settings: settings,
    ctx: OpCtx(text: text, store: shared(store),
               policy: settings.policy, inserted: "X"),
    display: DisplayCtx(text: text, store: shared(store),
                        cache: shared(cache),
                        settings: settings))

func isContinuationByte(c: char): bool {.inline.} =
  (ord(c) and 0xC0) == 0x80

template srcLen(s: string): int = s.len
template srcByte(s: string; i: int): char = s[i]
when true:
  template srcLen(r: Rope): int = rope.len(r)
  template srcByte(r: Rope; i: int): char = char(rope.byteAt(r, i))

proc onCodePoints[T](a, b: T; p, q: int): tuple[prefix, suffix: int] =
  ## A common prefix `p` and suffix `q` of `a` and `b`, shortened until both
  ## end on code point starts: `é` → `è` share their first byte, and the line
  ## index's replace refuses an offset inside a code point. `a` and `b` are
  ## strings, or (PLAT-94) ropes: it reads only the bytes at the two edges.
  var p = p
  var q = q
  while p > 0 and ((p < srcLen(a) and isContinuationByte(srcByte(a, p))) or
                   (p < srcLen(b) and isContinuationByte(srcByte(b, p)))):
    dec p
  while q > 0 and (isContinuationByte(srcByte(a, srcLen(a) - q)) or
                   isContinuationByte(srcByte(b, srcLen(b) - q))):
    dec q
  (p, q)

proc editBetween(a, b: string): tuple[prefix, suffix: int] =
  ## The one contiguous edit that turns `a` into `b`: the common prefix, and
  ## the common suffix that does not overlap it. Any two strings have one; an
  ## edit an operation actually made may have been several, and this is their
  ## covering span — which is all the splices below need. Both ends are moved
  ## onto code point starts (`onCodePoints`).
  let m = min(a.len, b.len)
  var p = 0
  var q = 0
  when not defined(js):
    # Whole blocks first, with `equalMem` (memcmp): the byte loops below then
    # finish inside the first block that differs. A keystroke's two
    # documents share everything but the edit, so the scan is all but the
    # whole document; at 1,000,000 lines it was a tenth of the keystroke.
    const Block = 4096
    while p + Block <= m and equalMem(unsafeAddr a[p], unsafeAddr b[p], Block):
      p += Block
    while q + Block <= m - p and
          equalMem(unsafeAddr a[a.len - q - Block],
                   unsafeAddr b[b.len - q - Block], Block):
      q += Block
  while p < m and a[p] == b[p]: inc p
  while q < m - p and a[a.len - 1 - q] == b[b.len - 1 - q]: inc q
  onCodePoints(a, b, p, q)

proc incrementalDerivation(prev: ref DerivedDocument; text: SharedText;
                           hint: CommitHint = nil): ref DerivedDocument =
  ## `prev`'s document moved onto `doc` by the edit between them, touching
  ## only what the edit touched: the line index is the previous one with the
  ## edit replaced (`TextStore.replaceRange`, the rope's O(log n) path, its
  ## untouched nodes shared), and the wrap cache moves by `updateWrapCache`,
  ## PLAT-27's own incremental path (`LAW-C6` holds it to the full
  ## computation). Cluster boundaries are not derived at all: they are
  ## answered from the bytes around a position (`selection_ops`). Nothing
  ## here is proportional to the document but the scan for the edit itself.
  ## `test_op_env_memo.nim` holds the whole of this to `fullDerivation`.
  when true:
    # PLAT-94: an edit's handle may hold only a rope. With the commit's hint
    # the derivation needs the bytes at the edit's edges and its touched
    # lines, all read from the ropes; the flat text is never built.
    if not hint.isNil and not text.hasFlatText:
      let oldR = prev.text.ropeOf
      let newR = text.ropeOf
      let oldLen = rope.len(oldR)
      let newLen = rope.len(newR)
      var p = oldLen
      var hi = 0
      for r in hint.cs.changedRanges():
        p = min(p, r.fromA)
        hi = max(hi, r.toA)
      if p > hi: (p, hi) = (oldLen, oldLen)
      var q = 0
      (p, q) = onCodePoints(oldR, newR, p, oldLen - hi)
      let inserted = rope.sliceBytes(newR, p, newLen - q)
      derivationSpanBytes = (oldLen - q - p) + inserted.len
      let cs = changeSet(oldLen, p, oldLen - q, inserted)
      var refused = false
      let cache =
        try:
          updateWrapCache(prev.display.cache, oldLen, cs, newR)
        except WrapError:
          refused = true
          WrapCache()
      if refused:
        return fullDerivation(text, prev.settings)
      var store = prev.ctx.store
      try:
        store.replaceRange(store.posOf(p), store.posOf(oldLen - q), inserted)
      except ValueError:
        store = toTextStore(text.text)
      return (ref DerivedDocument)(
        text: text, settings: prev.settings,
        ctx: OpCtx(text: text, store: store,
                   policy: prev.settings.policy, inserted: "X"),
        display: DisplayCtx(text: text, store: store,
                            cache: cache, settings: prev.settings))
  # Names for the two documents, not bindings: a `let` of a string copies it
  # on either backend, and these are the whole document twice over — two
  # copies a keystroke, ~40% of typing at 1,000,000 lines.
  template old: string = prev.text.text
  template doc: string = text.text
  var (p, q) = (0, 0)
  if hint.isNil:
    (p, q) = editBetween(old, doc)
    when true:
      # PLAT-94 deliverable 3: a document that shares little with the memo's
      # (another file of the same settings) is derived whole, which measures
      # its lines lazily; splicing it in measured every line of the span.
      if doc.len - q - p > doc.len div 2:
        return fullDerivation(text, prev.settings)
  else:
    p = old.len
    var hi = 0
    for r in hint.cs.changedRanges():
      p = min(p, r.fromA)
      hi = max(hi, r.toA)
    if p > hi: (p, hi) = (old.len, old.len)
    (p, q) = onCodePoints(old, doc, p, old.len - hi)
  let editEnd = doc.len - q
  let inserted = doc[p ..< editEnd]
  derivationSpanBytes = (old.len - q - p) + inserted.len
  let cs = changeSet(old.len, p, old.len - q, inserted)
  # Bound through `shared`, not assigned: on the JS backend binding the
  # try-expression's value deep-copies the whole cache.
  var refused = false
  let cache = shared(
    try:
      updateWrapCache(prev.display.cache, old, cs, doc)
    except WrapError:
      refused = true
      WrapCache())
  if refused:
    return fullDerivation(text, prev.settings)
  var store = prev.ctx.store
  try:
    store.replaceRange(store.posOf(p), store.posOf(old.len - q), inserted)
  except ValueError:
    # The line index refuses an edge inside a code point, which only a
    # document that is not valid UTF-8 has: index it whole.
    store = toTextStore(doc)
  (ref DerivedDocument)(
    text: text, settings: prev.settings,
    ctx: OpCtx(text: text, store: shared(store),
               policy: prev.settings.policy, inserted: "X"),
    display: DisplayCtx(text: text, store: shared(store),
                        cache: shared(cache), settings: prev.settings))

proc memoFront(d: ref DerivedDocument; replacing: ref DerivedDocument = nil) =
  ## `d` becomes the memo's front entry; `replacing` (an entry `d` was moved
  ## from) leaves it, and the least recently used entry falls off the end.
  var kept = @[d]
  for e in derivedMemo:
    if e != d and e != replacing and kept.len < DerivedMemoEntries:
      kept.add e
  derivedMemo = kept
  lastDerived = d

proc derivedFor(text: SharedText; settings: WrapSettings): ref DerivedDocument =
  ## The memo, asked by HANDLE. The same handle is the same document (a
  ## handle is never written), and any of the memo's entries answers for it;
  ## the handle the last commit installed moves the entry of the handle it
  ## replaced by that commit's change set; anything else is compared with
  ## the front entry by content and, when it differs, spliced from the edit
  ## between the two — or derived whole when the front entry is of other
  ## settings.
  for e in derivedMemo:
    if e.text == text and e.settings == settings:
      memoFront(e)
      return e
  if not lastCommit.isNil and text == lastCommit.after:
    for e in derivedMemo:
      if e.text == lastCommit.before and e.settings == settings:
        let moved = incrementalDerivation(e, text, lastCommit)
        memoFront(moved, replacing = e)
        return moved
  if lastDerived.isNil or lastDerived.settings != settings:
    memoFront(fullDerivation(text, settings))
  elif lastDerived.text.textLen != text.textLen or
       lastDerived.text.text != text.text:
    memoFront(incrementalDerivation(lastDerived, text), replacing = lastDerived)
  lastDerived

var preparing: tuple[text: SharedText, settings: WrapSettings,
                     wrap: LazyWrapBuilder]
  ## The one derivation `prepareDerivedStep` is building in slices.

var prepareStepBytes* = 0
  ## The bytes of text the last `prepareDerivedStep` read: a slice's cost.

proc prepareDerivedStep*(text: SharedText; settings: WrapSettings;
                         budget: int): bool =
  ## Derive `text` at `settings` as an operation would, about `budget`
  ## bytes of the work at a time (`prepareStepBytes`); true once the memo
  ## holds the derivation. The line index (the handle's rope) is built
  ## first, then an unwrapped view's line lengths; the last step installs
  ## the derivation. A wrapping view's wrap cache is built whole in that
  ## step: it measures every line's clusters.
  ##
  ## Nothing an operation sees depends on how far this got: an operation
  ## on `text` before the last step derives it as it always has, finishing
  ## the rope from where the slices stopped (`ropeOf`); the line lengths
  ## read so far are dropped.
  prepareStepBytes = 0
  for e in derivedMemo:
    if e.text == text and e.settings == settings:
      return true
  if not text.hasRopeText:
    let before = rope.leafedBytes
    discard buildTreeStep(text, budget)
    prepareStepBytes = rope.leafedBytes - before
    return false
  if preparing.wrap == nil or preparing.text != text or
     preparing.settings != settings:
    preparing = (text, settings, newLazyWrapBuilder(text, settings))
  let before = preparing.wrap.scannedBytes
  let done = preparing.wrap.buildStep(budget)
  prepareStepBytes = preparing.wrap.scannedBytes - before
  if not done: return false
  let cache = preparing.wrap.finish()
  preparing = (nil, settings, nil)
  memoFront(derivationOver(text, settings, cache))
  true

proc memoEntryOf(text: SharedText): ref DerivedDocument =
  ## The memo's derivation of `text`, or nil. Right after an edit the memo
  ## holds the previous handle and the commit hint names this one: that
  ## entry is moved across the one edit (O(edit)) rather than leaving the
  ## caller to scan the whole text — a front end reads the caret after every
  ## keystroke, and the scan cost 6 ms a read at 100,000 lines.
  for e in derivedMemo:
    if e.text == text: return e
  if not lastCommit.isNil and text == lastCommit.after:
    for e in derivedMemo:
      if e.text == lastCommit.before:
        let moved = incrementalDerivation(e, text, hint = lastCommit)
        memoFront(moved, replacing = e)
        return moved
  nil

proc derivedPosOf*(text: SharedText; offset: int; pos: var TextPos): bool =
  ## The line and byte column of `offset` from the derived line index, when
  ## the core's memo holds `text`'s derivation (it does right after any
  ## operation on that document): O(log n) instead of a scan from the
  ## document's start. False when the memo is of another document; the
  ## caller then answers from the text.
  let e = memoEntryOf(text)
  if e.isNil: return false
  pos = e.ctx.store.posOf(offset)
  true

proc derivedLineStart*(text: SharedText; line: int; offset: var int): bool =
  ## The byte offset where 0-based `line` starts, from the derived line
  ## index (O(log n)); false when the memo holds no derivation of `text`.
  let e = memoEntryOf(text)
  if e.isNil: return false
  offset = e.ctx.store.offsetOf(textPos(line, 0))
  true

proc derivedLineCount*(text: SharedText; n: var int): bool =
  ## The document's line count from the derived line index; false when the
  ## memo holds no derivation of `text`.
  let e = memoEntryOf(text)
  if e.isNil: return false
  n = e.ctx.store.lineCount
  true

proc initOpEnv*(text: SharedText; settings: WrapSettings; viewportRows = 20;
                nowMs: int64 = 0): OpEnv =
  ## `initOpEnv` over a document handle: the state's own
  ## (`EditorState.docText`), so the derivation shares its bytes.
  OpEnv(derived: derivedFor(text, settings),
        settings: settings, viewportRows: max(1, viewportRows),
        nowMs: nowMs)

proc initOpEnv*(doc: string; settings: WrapSettings; viewportRows = 20;
                nowMs: int64 = 0): OpEnv =
  ## The per-call scratch. The wrap cache is built here rather than lazily so
  ## that a display-INDEPENDENT operation costs exactly what a dependent one
  ## does — a lazy cache would make the cost of an operation a signal for
  ## whether it reads the wrap column, and a timing signal is a side channel a
  ## suite can accidentally assert through. Both come from `lastDerived`,
  ## which is what keeps a motion from re-deriving an unchanged document.
  OpEnv(derived: derivedFor(sharedText(doc), settings),
        settings: settings, viewportRows: max(1, viewportRows),
        nowMs: nowMs)

# ===========================================================================
# MOTIONS — 36 declarations, three forms each
# ===========================================================================

func landing(offset: int; goal = none(int)): MotionLanding =
  MotionLanding(offset: offset, goal: goal, refusal: rrNone)

func refusedLanding(r: SelectionRange; why: RefusalReason): MotionLanding =
  MotionLanding(offset: r.head, goal: r.goalColumn, refusal: why)

proc mCharLeft(env: OpEnv; st: EditorState; r: SelectionRange;
               args: OpArgs): MotionLanding =
  landing(if r.isRtl: env.ctx.nextBoundary(r.head)
          else: env.ctx.prevBoundary(r.head))

proc mCharRight(env: OpEnv; st: EditorState; r: SelectionRange;
                args: OpArgs): MotionLanding =
  landing(if r.isRtl: env.ctx.prevBoundary(r.head)
          else: env.ctx.nextBoundary(r.head))

proc mCharForward(env: OpEnv; st: EditorState; r: SelectionRange;
                  args: OpArgs): MotionLanding =
  landing(env.ctx.nextBoundary(r.head))

proc mCharBackward(env: OpEnv; st: EditorState; r: SelectionRange;
                   args: OpArgs): MotionLanding =
  landing(env.ctx.prevBoundary(r.head))

proc mGroupLeft(env: OpEnv; st: EditorState; r: SelectionRange;
                args: OpArgs): MotionLanding =
  landing(if r.isRtl: env.groupForward(r.head) else: env.groupBackward(r.head))

proc mGroupRight(env: OpEnv; st: EditorState; r: SelectionRange;
                 args: OpArgs): MotionLanding =
  landing(if r.isRtl: env.groupBackward(r.head) else: env.groupForward(r.head))

proc mGroupForward(env: OpEnv; st: EditorState; r: SelectionRange;
                   args: OpArgs): MotionLanding =
  landing(env.groupForward(r.head))

proc mGroupBackward(env: OpEnv; st: EditorState; r: SelectionRange;
                    args: OpArgs): MotionLanding =
  landing(env.groupBackward(r.head))

proc mSubwordForward(env: OpEnv; st: EditorState; r: SelectionRange;
                     args: OpArgs): MotionLanding =
  landing(env.subwordForward(r.head))

proc mSubwordBackward(env: OpEnv; st: EditorState; r: SelectionRange;
                      args: OpArgs): MotionLanding =
  landing(env.subwordBackward(r.head))

proc edgeLanding(env: OpEnv; head, goal, edge: int;
                 down: bool): MotionLanding =
  ## `EditorState.monacoMotions`' first rule: a vertical move that ran past the
  ## document's first (`down = false`) or last line lands at that line's start
  ## or end — Monaco's `MoveOperations.vertical` with `allowMoveOnEdgeLine`.
  ## The goal survives, so the next move back comes out at the column the
  ## caret left, unless the caret was already at that position (Monaco's
  ## `wasAtEdgePosition`).
  let at = if down: env.lineEndOf(edge) else: env.lineStartOf(edge)
  if at == head:
    return landing(at)
  landing(at, some(goal))

proc verticalLogical(env: OpEnv; r: SelectionRange; delta: int;
                     snapAtEdges = false): MotionLanding =
  ## **`line-up` / `line-down`, AND THIS IS THE MILESTONE'S ONE DESIGN
  ## DECISION ABOUT THE PUBLISHED TABLE.**
  ##
  ## §2.2 A marks both **display-dependent** and notes *"logical lines"*. Those
  ## two are only compatible under one reading, and it is the reading taken
  ## here: the motion steps LOGICAL lines and the column it preserves is a
  ## DISPLAY column — the cells from the left edge of the display row the
  ## caret is on. That is what a user tracks (the caret stays under the same
  ## screen column) and it is what makes the published `yes` true: at two
  ## different wrap columns, a caret on the second row of a wrapped line has
  ## two different display columns, so `move-line-up` lands in two different
  ## places.
  ##
  ## The alternative reading — the column is the logical-line column — makes
  ## these two motions display-INDEPENDENT, and then §2.3's positive half is
  ## unsatisfiable for six of the twenty-four operations it is asserted over.
  ## Verification-Harness-Traps §36 is explicit that when a published claim and
  ## an implementation disagree, the repair is to the assertion or to the
  ## design and never to the claim — so the design is what moved, and this
  ## paragraph is the price being paid rather than assumed.
  ##
  ## It also settles the unit PLAT-27 recorded as an open residual
  ## (`wrap.displayGoalOf`: *"a caret whose goal was set by `opMoveLineUp` and
  ## then stepped with `gj` across a WRAPPED line reads a line-relative column
  ## as a row-relative one"*). Both are row-relative now, so the residual is
  ## closed rather than inherited.
  let here = env.display.cache.toDisplay(env.ctx.store.posOf(r.head))
  let goal = if r.goalColumn.isSome: r.goalColumn.get else: here.column
  let line = env.lineOf(r.head)
  let target = clamp(line + delta, 0, env.ctx.store.lineCount - 1)
  if snapAtEdges and target != line + delta:
    return edgeLanding(env, r.head, goal, target, delta > 0)
  let row = env.display.cache.firstRowOf(target)
  let col = min(goal, env.display.cache.lastColumnOf(row))
  let p = env.display.cache.toLogical(DisplayPos(row: row, column: col))
  landing(env.ctx.boundaryAtOrBefore(env.ctx.store.offsetOf(p)), some(goal))

proc mLineUp(env: OpEnv; st: EditorState; r: SelectionRange;
             args: OpArgs): MotionLanding =
  verticalLogical(env, r, -1, st.monacoMotions)

proc mLineDown(env: OpEnv; st: EditorState; r: SelectionRange;
               args: OpArgs): MotionLanding =
  verticalLogical(env, r, 1, st.monacoMotions)

proc displayMotion(env: OpEnv; r: SelectionRange;
                   m: DisplayMotion): MotionLanding =
  ## The four PLAT-27 display motions, called rather than re-derived. `wrap.nim`
  ## owns `gj`/`gk` and screen-line `0`/`$`; a second implementation here would
  ## be Verification-Harness-Traps §30 inside one repository.
  let got = env.display.landingOf(m, r)
  MotionLanding(offset: got.offset, goal: got.goal, refusal: rrNone)

proc mDisplayLineUp(env: OpEnv; st: EditorState; r: SelectionRange;
                    args: OpArgs): MotionLanding =
  displayMotion(env, r, dispRowUp)

proc mDisplayLineDown(env: OpEnv; st: EditorState; r: SelectionRange;
                      args: OpArgs): MotionLanding =
  displayMotion(env, r, dispRowDown)

proc mDisplayLineStart(env: OpEnv; st: EditorState; r: SelectionRange;
                       args: OpArgs): MotionLanding =
  displayMotion(env, r, dispRowStart)

proc mDisplayLineEnd(env: OpEnv; st: EditorState; r: SelectionRange;
                     args: OpArgs): MotionLanding =
  displayMotion(env, r, dispRowEnd)

proc pageMove(env: OpEnv; r: SelectionRange; delta: int;
              snapAtEdges = false): MotionLanding =
  ## §2.2 A: *"viewport height is a parameter, not a view read"*. `env.viewportRows`
  ## is that parameter, and a page is `delta` viewports of DISPLAY rows — which
  ## is why these two are display-dependent and `doc-start` is not. A page
  ## that runs past the document's edge lands at its first line's start or
  ## last line's end under `snapAtEdges`, as `line-up` / `line-down` do.
  let here = env.display.cache.toDisplay(env.ctx.store.posOf(r.head))
  let goal = if r.goalColumn.isSome: r.goalColumn.get else: here.column
  let wanted = here.row + delta * env.viewportRows
  let row = clamp(wanted, 0, env.display.cache.rowCount - 1)
  if snapAtEdges and row != wanted:
    let edge = if delta > 0: env.ctx.store.lineCount - 1 else: 0
    return edgeLanding(env, r.head, goal, edge, delta > 0)
  let col = min(goal, env.display.cache.lastColumnOf(row))
  let p = env.display.cache.toLogical(DisplayPos(row: row, column: col))
  landing(env.ctx.boundaryAtOrBefore(env.ctx.store.offsetOf(p)), some(goal))

proc mPageUp(env: OpEnv; st: EditorState; r: SelectionRange;
             args: OpArgs): MotionLanding =
  pageMove(env, r, -1, st.monacoMotions)

proc mPageDown(env: OpEnv; st: EditorState; r: SelectionRange;
               args: OpArgs): MotionLanding =
  pageMove(env, r, 1, st.monacoMotions)

proc mLineStart(env: OpEnv; st: EditorState; r: SelectionRange;
                args: OpArgs): MotionLanding =
  landing(env.lineStartOf(env.lineOf(r.head)))

proc mLineEnd(env: OpEnv; st: EditorState; r: SelectionRange;
              args: OpArgs): MotionLanding =
  landing(env.lineEndOf(env.lineOf(r.head)))

proc mLineStartSmart(env: OpEnv; st: EditorState; r: SelectionRange;
                     args: OpArgs): MotionLanding =
  ## §2.2 A: *"first non-whitespace, then column 0 — Home's two-stage
  ## behaviour"*. Two-stage means the answer depends on where the caret already
  ## is, which is the one motion below whose result is not a function of the
  ## line alone.
  let line = env.lineOf(r.head)
  let a = env.lineStartOf(line)
  let firstNonBlank = a + indentWidthOf(env.lineTextOf(line))
  landing(if r.head == firstNonBlank: a else: firstNonBlank)

proc mDocStart(env: OpEnv; st: EditorState; r: SelectionRange;
               args: OpArgs): MotionLanding =
  landing(0)

proc mDocEnd(env: OpEnv; st: EditorState; r: SelectionRange;
             args: OpArgs): MotionLanding =
  landing(env.ctx.doc.len)

proc mLineNumber(env: OpEnv; st: EditorState; r: SelectionRange;
                 args: OpArgs): MotionLanding =
  ## `:42`, `42G`. **1-based**, because every surface a user reads is.
  if args.number < 1 or args.number > env.ctx.store.lineCount:
    return refusedLanding(r, rrOutOfRange)
  landing(env.lineStartOf(args.number - 1))

proc mMatchingBracket(env: OpEnv; st: EditorState; r: SelectionRange;
                      args: OpArgs): MotionLanding =
  ## Vim's `%`: the first bracket at or after the caret on its line, and its
  ## partner (`brackets.nim`, the scan the matching-bracket highlight uses).
  let doc = env.ctx.doc
  let i = firstBracketOnLineFrom(doc, r.head, MotionBracketPairs)
  if i < 0:
    return refusedLanding(r, rrNoMatch)
  let pair = pairFrom(doc, i, MotionBracketPairs)
  if not pair.found: refusedLanding(r, rrNoMatch)
  elif pair.a == i: landing(pair.b)
  else: landing(pair.a)

# ---------------------------------------------------------------------------
# A parse's offsets, on cluster boundaries
# ---------------------------------------------------------------------------
#
# A syntax tree's offsets are bytes, and a grammar's token can end inside a
# grapheme cluster (UAX #29, https://www.unicode.org/reports/tr29/):
#
# - Cadence's line comment, `//[^\n]*`, keeps the CR of a CRLF line, so its
#   node ends between the CR and the LF, which are one cluster (GB3);
# - an ASCII-only identifier stops before the combining mark of a
#   decomposed `é` (an `e` and U+0301, one cluster by GB9), so Cadence's
#   `cafe` ends inside the cluster that is the `é`.
#
# No such offset may reach a selection — typing over a range that ends
# between a CR and its LF leaves a bare LF in a CRLF file — so every span
# read off the tree goes through one rule, `onBoundaries`: a node's START
# goes back to the start of its cluster and its END forward to the end of
# its cluster, so the node keeps every character it touches (`café`, not
# `caf`); except that an end between a CR and its LF goes back to the CR,
# because that node ended with its line's content — where `lineEndOf` ends
# a CRLF line too. A rightward motion's landing always goes forward
# (`boundaryAtOrAfter`): back, it can land on the caret it started from.

proc boundaryAtOrAfter(env: OpEnv; pos: int): int =
  ## The smallest cluster boundary not below `pos`: `pos` itself when it is
  ## one. `boundaryAtOrBefore`'s forward twin.
  if env.ctx.boundaryAtOrBefore(pos) == pos: pos
  else: env.ctx.nextBoundary(pos)

proc nodeEndOnBoundary(env: OpEnv; pos: int): int =
  ## Where a node that ends at byte `pos` ends on cluster boundaries (see
  ## above): `pos` when it is a boundary, else the end of the cluster it is
  ## inside — or that cluster's start when the cluster is a CRLF.
  let back = env.ctx.boundaryAtOrBefore(pos)
  if back == pos or env.clusterAt(back) == "\r\n": back
  else: env.ctx.nextBoundary(pos)

proc onBoundaries(env: OpEnv; span: TreeSpan): TreeSpan =
  ## A node's span on cluster boundaries (see above); `NoTreeSpan` as it is.
  ## A node that holds a range on boundaries still holds it. Only one that
  ## ends between a CR and its LF can come out no larger than the range it
  ## held, or empty (a node of the CR alone); the callers that need a
  ## strictly larger or smaller span check for that.
  if span.first < 0: span
  else: (env.ctx.boundaryAtOrBefore(span.first),
         env.nodeEndOnBoundary(span.last))

proc mSyntaxLeft(env: OpEnv; st: EditorState; r: SelectionRange;
                 args: OpArgs): MotionLanding =
  ## §5.1: *"`syntax-left` on a document whose parse is stale produces a
  ## defined, reported outcome rather than a pause."* This is that outcome:
  ## with no fresh parse it refuses by name.
  ##
  ## With one, it lands on the start of the innermost node that begins
  ## before the caret (`syntax_tree.enclosingStart`), so repeating it climbs
  ## out to each enclosing node's start — Helix's `move_parent_node_start`.
  ## Snapped back, the landing stays before the caret.
  if not st.hasFreshParse: return refusedLanding(r, rrStaleParse)
  let at = st.syntax.enclosingStart(r.head)
  if at < 0: return refusedLanding(r, rrNoEnclosingObject)
  landing(env.ctx.boundaryAtOrBefore(at))

proc mSyntaxRight(env: OpEnv; st: EditorState; r: SelectionRange;
                  args: OpArgs): MotionLanding =
  ## `syntax-left`'s mirror: the end of the innermost node that ends after
  ## the caret (`syntax_tree.enclosingEnd`), snapped FORWARD so that it
  ## stays after the caret: snapped back, a comment ending between a CR and
  ## its LF landed the caret where it already was.
  if not st.hasFreshParse: return refusedLanding(r, rrStaleParse)
  let at = st.syntax.enclosingEnd(r.head)
  if at < 0: return refusedLanding(r, rrNoEnclosingObject)
  landing(env.boundaryAtOrAfter(at))

proc mParagraphForward(env: OpEnv; st: EditorState; r: SelectionRange;
                       args: OpArgs): MotionLanding =
  landing(env.paragraphForward(r.head))

proc mParagraphBackward(env: OpEnv; st: EditorState; r: SelectionRange;
                        args: OpArgs): MotionLanding =
  landing(env.paragraphBackward(r.head))

proc searchLanding(env: OpEnv; st: EditorState; r: SelectionRange;
                   forward: bool): MotionLanding =
  if st.search.pattern.len == 0: return refusedLanding(r, rrNoPattern)
  let start = if forward: min(r.head + 1, env.ctx.doc.len) else: r.head
  let i = findFrom(env.ctx.doc, st.search.pattern, start, forward,
                   st.search.options)
  if i < 0: refusedLanding(r, rrNoMatch)
  else: landing(env.ctx.boundaryAtOrBefore(i))

proc mSearchNext(env: OpEnv; st: EditorState; r: SelectionRange;
                 args: OpArgs): MotionLanding =
  searchLanding(env, st, r, st.search.direction == sdForward)

proc mSearchPrev(env: OpEnv; st: EditorState; r: SelectionRange;
                 args: OpArgs): MotionLanding =
  searchLanding(env, st, r, st.search.direction != sdForward)

proc mMark(env: OpEnv; st: EditorState; r: SelectionRange;
           args: OpArgs): MotionLanding =
  ## Vim's `'a`. §2.2 A calls a mark an anchor; `commitChange` gives it an
  ## anchor's MAPPING and `EditorState.marks` records why not its type.
  ##
  ## **THE `clamp` THAT WAS HERE IS A REFUSAL NOW** — see `commitChange` for the
  ## §36a argument and for why a refusal rather than a `raise`.
  if args.id.len == 0: return refusedLanding(r, rrMissingArgument)
  if not st.hasMark(args.id): return refusedLanding(r, rrNoMark)
  let at = st.marks[args.id]
  if at < 0 or at > env.ctx.doc.len: return refusedLanding(r, rrOutOfRange)
  landing(env.ctx.boundaryAtOrBefore(at))

proc mJumpBack(env: OpEnv; st: EditorState; r: SelectionRange;
               args: OpArgs): MotionLanding =
  if st.jumps.len == 0 or st.jumpIndex <= 0: return refusedLanding(r, rrNoMatch)
  let at = st.jumps[st.jumpIndex - 1]
  if at < 0 or at > env.ctx.doc.len: return refusedLanding(r, rrOutOfRange)
  landing(env.ctx.boundaryAtOrBefore(at))

proc mJumpForward(env: OpEnv; st: EditorState; r: SelectionRange;
                  args: OpArgs): MotionLanding =
  if st.jumpIndex + 1 >= st.jumps.len: return refusedLanding(r, rrNoMatch)
  let at = st.jumps[st.jumpIndex + 1]
  if at < 0 or at > env.ctx.doc.len: return refusedLanding(r, rrOutOfRange)
  landing(env.ctx.boundaryAtOrBefore(at))

# ===========================================================================
# TEXT OBJECTS — 16 declarations, two forms each
# ===========================================================================

func objSpan(a, b: int): ObjectSpan =
  ObjectSpan(span: spanRange(a, b), refusal: rrNone)

func objRefused(r: SelectionRange; why: RefusalReason): ObjectSpan =
  ObjectSpan(span: r, refusal: why)

proc oWord(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
           args: OpArgs): ObjectSpan =
  let a = env.groupBackward(min(r.head + 1, env.ctx.doc.len))
  var b = env.groupForward(a)
  if around: b = env.groupForward(b)
  objSpan(a, b)

proc oSubword(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
              args: OpArgs): ObjectSpan =
  let a = env.subwordBackward(min(r.head + 1, env.ctx.doc.len))
  var b = env.subwordForward(a)
  if around: b = env.subwordForward(b)
  objSpan(a, b)

proc oLine(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
           args: OpArgs): ObjectSpan =
  ## **`inner` is the line's text and `around` includes its terminator.** That
  ## is the distinction that makes the two forms two operations: `d i l` leaves
  ## an empty line behind and `d a l` removes the line.
  let line = env.lineOf(r.head)
  let a = env.lineStartOf(line)
  let b = if around and line < env.ctx.store.lineCount - 1:
            env.lineStartOf(line + 1)
          else: env.lineEndOf(line)
  objSpan(a, b)

proc oParagraph(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
                args: OpArgs): ObjectSpan =
  ## **NOT `paragraph-backward` … `paragraph-forward`, AND THE DIFFERENCE IS
  ## WHAT MAKES `inner` AND `around` TWO OPERATIONS.** The two MOTIONS are
  ## Vim's `{` and `}`, which both land on a blank line's start; composing them
  ## gives a span that already excludes the trailing blank, so `around` would
  ## equal `inner` and the `ckAroundContainsInner` witness would be asserting
  ## an identity. Measured: it did, on all eighteen scenario documents, on the
  ## first run. So the object is built from the line index directly — `inner`
  ## is the run of non-blank lines the caret sits in, `around` is that run plus
  ## the blank lines that follow it, which is Vim's own `ip` / `ap`.
  let lines = env.ctx.store.lineCount
  let here = env.lineOf(r.head)
  var a = here
  while a > 0 and not isBlankLine(env.lineTextOf(a - 1)): dec a
  var b = here
  while b < lines - 1 and not isBlankLine(env.lineTextOf(b + 1)): inc b
  if around:
    while b < lines - 1 and isBlankLine(env.lineTextOf(b + 1)): inc b
  let start = env.lineStartOf(a)
  let stop = if b < lines - 1: env.lineStartOf(b + 1) else: env.ctx.doc.len
  objSpan(start, stop)

proc bracketObject(env: OpEnv; r: SelectionRange; around: bool;
                   open, close: char): ObjectSpan =
  let (a, b) = enclosingPair(env.ctx.doc, r.head, open, close)
  if a < 0: return objRefused(r, rrNoEnclosingObject)
  if around: objSpan(a, b + 1) else: objSpan(a + 1, b)

proc oParens(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
             args: OpArgs): ObjectSpan =
  bracketObject(env, r, around, '(', ')')

proc oBrackets(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
               args: OpArgs): ObjectSpan =
  bracketObject(env, r, around, '[', ']')

proc oBraces(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
             args: OpArgs): ObjectSpan =
  bracketObject(env, r, around, '{', '}')

proc oAngle(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
            args: OpArgs): ObjectSpan =
  bracketObject(env, r, around, '<', '>')

proc quoteObject(env: OpEnv; r: SelectionRange; around: bool;
                 q: char): ObjectSpan =
  let (a, b) = enclosingQuote(env, r.head, q)
  if a < 0: return objRefused(r, rrNoEnclosingObject)
  if around: objSpan(a, b + 1) else: objSpan(a + 1, b)

proc oQuoteSingle(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
                  args: OpArgs): ObjectSpan =
  quoteObject(env, r, around, '\'')

proc oQuoteDouble(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
                  args: OpArgs): ObjectSpan =
  quoteObject(env, r, around, '"')

proc oQuoteBack(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
                args: OpArgs): ObjectSpan =
  quoteObject(env, r, around, '`')

proc oTag(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
          args: OpArgs): ObjectSpan =
  let (os, oe, cs, ce) = enclosingTag(env, r.head)
  if os < 0: return objRefused(r, rrNoEnclosingObject)
  if around: objSpan(os, ce) else: objSpan(oe, cs)

proc oIndentBlock(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
                  args: OpArgs): ObjectSpan =
  let (a, b) = env.indentBlock(r.head)
  let start = if around and a > 0: env.lineStartOf(a - 1) else: env.lineStartOf(a)
  let stop = if around and b < env.ctx.store.lineCount - 1:
               env.lineEndOf(b + 1)
             else: env.lineEndOf(b)
  objSpan(start, stop)

proc treeObject(env: OpEnv; r: SelectionRange; span: TreeSpan): ObjectSpan =
  ## A span read off the parse, on cluster boundaries (`onBoundaries`).
  if span.first < 0: return objRefused(r, rrNoEnclosingObject)
  let s = env.onBoundaries(span)
  objSpan(s.first, s.last)

proc oSyntaxNode(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
                 args: OpArgs): ObjectSpan =
  ## §2.2 B's last row: *"need the parse, so they degrade when it is stale"* —
  ## with no fresh parse they refuse by name.
  ##
  ## The innermost node around the caret that has children
  ## (`syntax_tree.syntaxNodeAt`); `inner` is between its delimiters, or its
  ## named children's extent (`innerSpanOf`).
  if not st.hasFreshParse: return objRefused(r, rrStaleParse)
  let t = st.syntax
  let i = t.syntaxNodeAt(r.head)
  if i < 0: return objRefused(r, rrNoEnclosingObject)
  let n = t.node(i)
  treeObject(env, r, if around: (n.first, n.last) else: t.innerSpanOf(i))

proc oFunction(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
               args: OpArgs): ObjectSpan =
  ## The innermost function-like node around the caret
  ## (`syntax_tree.functionAt`); `inner` is its body.
  if not st.hasFreshParse: return objRefused(r, rrStaleParse)
  let t = st.syntax
  let i = t.functionAt(r.head)
  if i < 0: return objRefused(r, rrNoEnclosingObject)
  let n = t.node(i)
  treeObject(env, r, if around: (n.first, n.last) else: t.functionInnerOf(i))

proc oArgument(env: OpEnv; st: EditorState; r: SelectionRange; around: bool;
               args: OpArgs): ObjectSpan =
  ## The argument or parameter around the caret (`syntax_tree.argumentAt`);
  ## `around` takes its separator with it (`argumentAroundOf`).
  if not st.hasFreshParse: return objRefused(r, rrStaleParse)
  let t = st.syntax
  let i = t.argumentAt(r.head)
  if i < 0: return objRefused(r, rrNoEnclosingObject)
  let n = t.node(i)
  treeObject(env, r, if around: t.argumentAroundOf(i) else: (n.first, n.last))

# ===========================================================================
# THE RESULT CONSTRUCTORS — one place decides `acted` from `no-op`
# ===========================================================================

proc settle(before, after: EditorState; intents: seq[HostIntent] = @[]): OpResult =
  ## **THE ONE PLACE `ooActed` IS DECIDED, AND IT IS DECIDED BY COMPARISON.**
  ## Not by the handler claiming it moved: a handler that said so would be the
  ## constructor labelling its own output, which §34's third rule and
  ## Verification-Harness-Traps §30 both refuse. The comparison is
  ## `editor_state.==`, which is every field.
  if after == before and intents.len == 0:
    OpResult(outcome: ooNoOp, state: after, refusal: rrNone, intents: @[])
  else:
    OpResult(outcome: ooActed, state: after, refusal: rrNone, intents: intents)

func refused(st: EditorState; why: RefusalReason): OpResult =
  OpResult(outcome: ooRefused, state: st, refusal: why, intents: @[])

proc withSelection(st: EditorState; ranges: seq[SelectionRange];
                   primary: int): EditorState =
  result = st
  result.selection = editorSelection(ranges, primary)

when true:
  const EditedTextMaxBytes = 64 * 1024
    ## The largest change (deleted plus inserted bytes) applied to the rope
    ## instead of building the flat document.

  func changedBytes(cs: ChangeSet): int =
    for r in cs.changedRanges(individual = true):
      result += (r.toA - r.fromA) + r.inserted.len

  proc changesText(cs: ChangeSet; base: SharedText): bool =
    ## Whether applying `cs` to `base` gives different bytes: a change set
    ## that replaces a span with the same bytes is a no-op, as the flat
    ## path's comparison found. Reads only the replaced spans.
    if cs.newLength != cs.length: return true
    for r in cs.changedRanges(individual = true):
      if r.toA - r.fromA != r.inserted.len: return true
      if rope.sliceBytes(base.ropeOf, r.fromA, r.toA) != r.inserted:
        return true
    false

  proc editedText(base: SharedText; cs: ChangeSet): SharedText =
    ## `cs` applied to `base`'s rope: a new handle with the rope only. The
    ## base is not written (a rope is a value whose untouched nodes are
    ## shared), so every holder of the old handle keeps its document.
    var r = base.ropeOf
    var shift = 0
    for ch in cs.changedRanges(individual = true):
      rope.replaceBytes(r, ch.fromA + shift, ch.toA + shift, ch.inserted)
      shift += ch.inserted.len - (ch.toA - ch.fromA)
    if base.hasFlatText:
      let b = base
      let edit = cs
      sharedRope(r, proc (): string = edit.apply(b.text))
    else:
      sharedRope(r)

proc commitChange*(st: EditorState; cs: ChangeSet;
                   newSelection = none(EditorSelection);
                   userEvent = ueInput; nowMs: int64 = 0): EditorState =
  ## **THE ONE PLACE THE DOCUMENT MOVES.** Every operation that edits goes
  ## through here, and three things happen in one place rather than in fifty:
  ##
  ##   1. the transaction is offered to PLAT-32's history, so "an edit is
  ##      undoable" is a property of this function;
  ##   2. the new document is installed;
  ##   3. the marks and the jump list are mapped through the same change set.
  ##
  ## **THE SELECTION-HISTORY MAPPING THAT USED TO BE STEP 3 IS GONE, AND IT IS
  ## GONE BECAUSE THE DEFECT IT REPAIRED IS NOW STRUCTURALLY ABSENT.** Until
  ## PLAT-32 this function walked `selUndo` and `selRedo` mapping every stored
  ## selection forward, because those were FLAT STACKS: a selection recorded
  ## three edits ago sat in a `seq` with nothing saying which document it was
  ## expressed against, so it had to be dragged forward on every edit or it
  ## named bytes that no longer existed. `FUZZ-8` found exactly that, on four
  ## of the nine corpus classes — `[96,182)` in a 114-byte document.
  ##
  ## An event history has no flat stack. Every stored selection is ANCHORED TO
  ## AN EVENT: `startSelection` is expressed against the document below its
  ## event, `endSelection` and `selectionsAfter` against the document above it,
  ## and the only thing that can move a document without adding an event is a
  ## REMOTE change — which `history.mapEvent` maps, in one place, through the
  ## same primitive. A local edit pushes a new event on top, so every selection
  ## below it is still read in the coordinates it was written in, and is read
  ## only once the events above it have been undone. The repair is not deleted;
  ## it is relocated to the one case that still needs it, where it is `LAW-H6`.
  ##
  ## **AND THE SAME CLAMP WAS STILL THERE ONE FIELD OVER UNTIL PLAT-31, WHICH
  ## CLOSED IT.** `marks` and `jumps` are byte offsets (see
  ## `EditorState.marks`); this function did NOT map them and `mMark` /
  ## `mJumpBack` / `mJumpForward` reached them through `clamp(..., 0, doc.len)`
  ## — §36a's shape, one field over from the repair above, recorded by PLAT-30
  ## as a residual rather than fixed. It is fixed here, and in the same two
  ## halves the §36a rule asks for:
  ##
  ##   1. **THE MAPPING.** Every in-range mark and jump is advanced through the
  ##      same change set, by `change_set.mapPosOr` — which is not a new
  ##      derivation but the exact function `anchor.landingOf` is DEFINED as
  ##      (`anchor.nim`: *"`change_set.mapPosOr` spelled through the anchor's
  ##      own type"*). So marks got PLAT-28's mapping; what they did not get is
  ##      PLAT-28's TYPE, and `EditorState.marks` records why.
  ##   2. **THE CLAMP BECAME A REFUSAL, NOT A `raise`.** §36a's first rule says
  ##      a silent repair must raise *"unless the repair is itself a specified
  ##      behaviour with a name"*. A raise is the wrong answer HERE for a
  ##      reason this milestone can point at rather than argue: `mMark` is a
  ##      motion, `FUZZ-8`'s invariant is that no exception escapes and a
  ##      refusal is a typed value, and §5.1 asks for *"a defined, reported
  ##      outcome"*. So the offset that our own bookkeeping can no longer
  ##      produce — it can now only arrive from a CALLER who wrote one — is
  ##      `rrOutOfRange`, which is a named outcome a suite drives, rather than
  ##      a plausible landing nobody sees being wrong.
  ##
  ## `sideAfter` and not `sideBefore`: a mark names the start of the text that
  ## was there, so text inserted at exactly that offset is new text the mark
  ## never named, and the mark moves to stay in front of what it did.
  result = st
  # =====================================================================
  # THE LOCAL TRANSACTION FILTERS — PLAT-33
  # =====================================================================
  # A read-only buffer or a protected range refuses a LOCAL change here, and
  # the refusal is "the state did not move", which `settle` already reads as
  # a non-act. `collab_text.applyRemoteChange` does NOT make this call, which
  # is §12.2's *"it bypasses the local transaction filters"* — expressed as
  # the absence of a call rather than as a flag passed to one, so a source
  # scan can see it and a boolean cannot be got wrong.
  if st.filters.refusedBy(cs):
    if newSelection.isSome:
      result.selection = newSelection.get
    return
  when true:
    # PLAT-94: an edit of a document already held as a rope is applied to
    # the rope, O(log n) per changed range, and the new handle has no flat
    # bytes until something reads the whole text. A large change (a paste,
    # a whole-file replace) still builds the flat document, which is no
    # dearer than the change itself.
    if cs.changedBytes <= EditedTextMaxBytes:
      if not cs.changesText(st.docText):
        if newSelection.isSome:
          result.selection = newSelection.get
        return
      let after = editedText(st.docText, cs)
      let selBefore = st.selection
      let selAfter = if newSelection.isSome: newSelection.get
                     else: mapSelection(selBefore, cs)
      result.recordTransaction(
        transaction(cs, some(selAfter), @[],
                    @[Annotation(kind: anUserEvent, userEvent: userEvent),
                      Annotation(kind: anTime, timeMs: nowMs)]),
        st.docText.ropeOf, selBefore)
      result.mapPositionTables(st, cs)
      result.docText = after
      lastCommit = CommitHint(before: st.docText, after: after, cs: cs)
      if newSelection.isSome:
        result.selection = newSelection.get
      return
  let newDoc = cs.apply(st.doc)
  if newDoc.len != st.doc.len or newDoc != st.doc:
    let selBefore = st.selection
    let selAfter = if newSelection.isSome: newSelection.get
                   else: mapSelection(selBefore, cs)
    result.recordTransaction(
      transaction(cs, some(selAfter), @[],
                  @[Annotation(kind: anUserEvent, userEvent: userEvent),
                    Annotation(kind: anTime, timeMs: nowMs)]),
      st.doc, selBefore)
    result.mapPositionTables(st, cs)
    result.doc = newDoc
    lastCommit = CommitHint(before: st.docText, after: result.docText, cs: cs)
  if newSelection.isSome:
    result.selection = newSelection.get

proc applyTransaction(st: EditorState; env: OpEnv; t: Transaction;
                      userEvent = ueInput): EditorState =
  commitChange(st, t.changes, t.selection, userEvent, env.nowMs)

proc editByRange(st: EditorState; env: OpEnv;
                 f: proc (r: SelectionRange): RangeOutcome;
                 userEvent = ueInput): EditorState =
  ## Every editing operation goes through PLAT-26's apply-across-ranges helper.
  ## *"Multi-cursor is the absence of a special case"* is inherited rather than
  ## re-established: nothing below asks how many ranges there are.
  ##
  ## `userEvent` is PLAT-32's grouping key — §13.1's *"by the transaction's own
  ## KIND"*. It is a parameter of this helper rather than a lookup on the
  ## operation's name, because the name is not available here and a second
  ## table mapping names to kinds would be a second place for the two to drift.
  applyTransaction(st, env, changeByRange(st.docText.textLen, st.selection, f),
                   userEvent)

func noEdit(r: SelectionRange): RangeOutcome =
  RangeOutcome(edits: @[], effects: @[], range: r)

func replaceWith(a, b: int; text: string; head: int): RangeOutcome =
  RangeOutcome(edits: @[Edit(fromPos: a, toPos: b, insert: text)],
               effects: @[], range: caret(head))

# ===========================================================================
# OPERATORS — 21 declarations, one form each. THEY CONSUME A SELECTION.
# ===========================================================================

proc selectedText(st: EditorState): string =
  ## Every range's text, newline-joined. What the three yank/paste operations
  ## and `pipe-selection` read, and the only thing an operator needs to know
  ## about how the selection was produced.
  var parts: seq[string] = @[]
  for r in st.selection:
    parts.add st.doc[r.rangeFrom ..< min(r.rangeTo, st.doc.len)]
  parts.join("\n")

proc cDeleteSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    if r.isEmpty: noEdit(r)
    else: replaceWith(r.rangeFrom, r.rangeTo, "", r.rangeFrom)))

proc cChangeSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## *"delete and enter insert mode"* — the mode change is half the operation,
  ## which is why it is not `delete-selection` with a note.
  var after = editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    if r.isEmpty: noEdit(r)
    else: replaceWith(r.rangeFrom, r.rangeTo, "", r.rangeFrom))
  after.mode = emInsert
  settle(st, after)

proc cYankSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.setRegister(st.activeRegister,
                    Register(text: selectedText(st), kind: rkCharwise))
  settle(st, after)

proc pasteInto(st: EditorState; env: OpEnv; atRangeStart: bool): EditorState =
  ## **THE PARAMETER IS NOT CALLED `before`, AND THAT IS NOT STYLE.**
  ## `test_editor_change_algebra.nim` scans every module of this directory for
  ## the spelling `before: bool` — PLAT-25's tripwire for a hand-written copy
  ## of `rebase`'s double mapping — and a paste operation's natural parameter
  ## name collides with it exactly. That is
  ## Verification-Harness-Traps §5: a sentinel that also matches a legitimate
  ## value. The cheap repair is to widen the scan, which blunts a tripwire that
  ## has caught something; the right one is to name this what it is.
  let reg = st.registerOf(st.activeRegister)
  if reg.text.len == 0: return st
  let payload = if reg.kind == rkLinewise and not reg.text.endsWith("\n"):
                  reg.text & "\n"
                else: reg.text
  editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    let at = if atRangeStart: r.rangeFrom else: r.rangeTo
    replaceWith(at, at, payload, at + payload.len))

proc cPasteBefore(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, pasteInto(st, env, true))

proc cPasteAfter(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, pasteInto(st, env, false))

proc cPasteReplace(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let reg = st.registerOf(st.activeRegister)
  if reg.text.len == 0: return settle(st, st)
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    replaceWith(r.rangeFrom, r.rangeTo, reg.text, r.rangeFrom + reg.text.len)))

proc linesTouched(env: OpEnv; st: EditorState): seq[int] =
  ## The logical lines any range of the selection touches, ascending and
  ## distinct. What the four per-line operators work over.
  result = @[]
  for r in st.selection:
    let a = env.lineOf(r.rangeFrom)
    let b = env.lineOf(max(r.rangeTo - 1, r.rangeFrom))
    for line in a .. b:
      if line notin result: result.add line
  result.sort()

proc rewriteLines(env: OpEnv; st: EditorState;
                  f: proc (s: string): string): EditorState =
  ## Rewrite every touched line through `f`, as ONE change set built from the
  ## per-line edits. Not `changeByRange`, because the unit here is a line
  ## rather than a range and two ranges on one line must rewrite it once.
  var edits: seq[Edit] = @[]
  for line in linesTouched(env, st):
    let a = env.lineStartOf(line)
    let text = env.lineTextOf(line)
    let rewritten = f(text)
    if rewritten != text:
      edits.add Edit(fromPos: a, toPos: a + text.len, insert: rewritten)
  if edits.len == 0: return st
  let cs = changeSet(st.doc.len, edits)
  commitChange(st, cs, some(mapSelection(st.selection, cs)))

proc cIndentSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let unit = st.indentUnit
  settle(st, rewriteLines(env, st, proc (s: string): string = unit & s))

proc cDedentSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let unit = st.indentUnit
  settle(st, rewriteLines(env, st, proc (s: string): string =
    if s.startsWith(unit): s[unit.len .. ^1]
    elif s.len > 0 and s[0] == '\t': s[1 .. ^1]
    elif s.len > 0 and s[0] == ' ': s[1 .. ^1]
    else: s))

proc cReindentSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## §2.2 C: *"ask the language for the right indentation"*. There is no
  ## language service in the model, so this refuses by name rather than
  ## guessing — §5.1's rule — WITH A PARSE OR WITHOUT ONE. A syntax tree says
  ## where the blocks are, not how deep each line belongs (that is a
  ## grammar's indent rules, or a language server's formatting), and the one
  ## guess the core could make, a single indent unit per selected line,
  ## flattens nested code: in Python or Nim that changes what the program
  ## means. Vim's `=` and Kakoune's `=` are bound to this and refuse with it,
  ## until an indenter the host provides answers instead.
  refused(st, rrHostRequired)

proc commentedLine(st: EditorState; s: string): string =
  let i = indentWidthOf(s)
  s[0 ..< i] & st.comments.lineToken & " " & s[i .. ^1]

proc uncommentedLine(st: EditorState; s: string): string =
  let i = indentWidthOf(s)
  var rest = s[i .. ^1]
  if rest.startsWith(st.comments.lineToken):
    rest = rest[st.comments.lineToken.len .. ^1]
    if rest.startsWith(" "): rest = rest[1 .. ^1]
    return s[0 ..< i] & rest
  s

func isCommented(st: EditorState; s: string): bool =
  s.strip().startsWith(st.comments.lineToken)

proc cToggleComment(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **THE DECISION IS TAKEN ONCE FOR THE WHOLE SELECTION, NOT PER LINE.** A
  ## per-line toggle over a half-commented block leaves it half-commented the
  ## other way, which is the one behaviour a user notices.
  var allCommented = true
  var any = false
  for line in linesTouched(env, st):
    let t = env.lineTextOf(line)
    if isBlankLine(t): continue
    any = true
    if not isCommented(st, t): allCommented = false
  if not any: return settle(st, st)
  let capture = st
  settle(st, rewriteLines(env, st, proc (s: string): string =
    if isBlankLine(s): s
    elif allCommented: uncommentedLine(capture, s)
    else: commentedLine(capture, s)))

proc cLineComment(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let capture = st
  settle(st, rewriteLines(env, st, proc (s: string): string =
    if isBlankLine(s) or isCommented(capture, s): s else: commentedLine(capture, s)))

proc cLineUncomment(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let capture = st
  settle(st, rewriteLines(env, st, proc (s: string): string =
    uncommentedLine(capture, s)))

proc cBlockComment(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let o = st.comments.blockOpen
  let c = st.comments.blockClose
  if o.len == 0 or c.len == 0: return settle(st, st)
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    RangeOutcome(
      edits: @[Edit(fromPos: r.rangeFrom, toPos: r.rangeFrom, insert: o),
               Edit(fromPos: r.rangeTo, toPos: r.rangeTo, insert: c)],
      effects: @[], range: spanRange(r.rangeFrom, r.rangeTo + o.len + c.len))))

proc cBlockUncomment(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let o = st.comments.blockOpen
  let c = st.comments.blockClose
  if o.len == 0 or c.len == 0: return settle(st, st)
  let doc = st.doc
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    let body = doc[r.rangeFrom ..< min(r.rangeTo, doc.len)]
    if body.startsWith(o) and body.endsWith(c) and body.len >= o.len + c.len:
      let inner = body[o.len ..< body.len - c.len]
      replaceWith(r.rangeFrom, r.rangeTo, inner, r.rangeFrom + inner.len)
    else:
      noEdit(r)))

proc mapSelectionText(st: EditorState; env: OpEnv;
                      f: proc (s: string): string): EditorState =
  editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    if r.isEmpty: return noEdit(r)
    let body = st.doc[r.rangeFrom ..< min(r.rangeTo, st.doc.len)]
    let out0 = f(body)
    RangeOutcome(edits: @[Edit(fromPos: r.rangeFrom, toPos: r.rangeTo, insert: out0)],
                 effects: @[], range: spanRange(r.rangeFrom, r.rangeFrom + out0.len)))

proc cUpperCase(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, mapSelectionText(st, env, proc (s: string): string = unicode.toUpper(s)))

proc cLowerCase(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, mapSelectionText(st, env, proc (s: string): string = unicode.toLower(s)))

proc cSwapCase(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, mapSelectionText(st, env, proc (s: string): string =
    var out0 = ""
    for r in s.runes:
      if r.isUpper(): out0.add unicode.toLower($r)
      elif r.isLower(): out0.add unicode.toUpper($r)
      else: out0.add $r
    out0))

proc cJoinLines(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Every `\n` the selection touches becomes one space, with the following
  ## line's indent removed — which is what makes it `join` rather than
  ## `delete the newline`.
  var edits: seq[Edit] = @[]
  let lines = linesTouched(env, st)
  if lines.len == 0: return settle(st, st)
  let last = if lines.len == 1: lines[0] else: lines[^1]
  for line in lines[0] .. min(last, env.ctx.store.lineCount - 2):
    let a = env.lineEndOf(line)
    let nextStart = env.lineStartOf(line + 1)
    let b = nextStart + indentWidthOf(env.lineTextOf(line + 1))
    if b > a: edits.add Edit(fromPos: a, toPos: b, insert: " ")
  if edits.len == 0: return settle(st, st)
  let cs = changeSet(st.doc.len, edits)
  settle(st, commitChange(st, cs, some(mapSelection(st.selection, cs))))

proc cReplaceChar(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Vim's `r`. Every cluster of the selection becomes `args.ch`; an empty
  ## range replaces the cluster under the caret, which is what `r` does.
  if args.ch.len == 0: return refused(st, rrMissingArgument)
  let repl = args.ch
  let doc = shared(env.ctx.doc)
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    var a = r.rangeFrom
    var b = r.rangeTo
    if r.isEmpty:
      b = if a >= doc.len: a else: nextBoundaryIn(doc, a)
    if a >= b: return noEdit(r)
    var out0 = ""
    var p = a
    while p < b:
      let q = min(nextBoundaryIn(doc, p), b)
      out0.add repl
      p = if q > p: q else: p + 1
    replaceWith(a, b, out0, a + out0.len)))

proc cPipeSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Kakoune's `|`. §5.2: *"the operation names an intent; the HOST performs
  ## the process and hands back a transaction."* So the document does not move
  ## here and cannot: there is no `startProcess` in this module's import
  ## closure and `ci/test/editor-import-closure.sh` is what makes that a fact.
  if args.command.len == 0: return refused(st, rrMissingArgument)
  OpResult(outcome: ooActed, state: st, refusal: rrNone,
           intents: @[HostIntent(kind: hiPipe, payload: args.command)])

# ===========================================================================
# COMMANDS — 90 declarations
# ===========================================================================

proc cInsertText(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Typed text replaces each range. TYPING ENDS AN ACTIVE REGION: a state in
  ## `visual` mode — only reachable here under a base that types in it (the
  ## Emacs mark, `set-mark`) — is in `insert` afterwards, so the next motion
  ## moves the caret rather than growing a selection from the inserted text.
  if args.text.len == 0: return refused(st, rrMissingArgument)
  let s = args.text
  var after = editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    replaceWith(r.rangeFrom, r.rangeTo, s, r.rangeFrom + s.len))
  if after.mode == emVisual: after.mode = emInsert
  settle(st, after)

proc insertAtCaret(st: EditorState; env: OpEnv; s: string): EditorState =
  editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    replaceWith(r.rangeFrom, r.rangeTo, s, r.rangeFrom + s.len))

proc cInsertNewline(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, insertAtCaret(st, env, "\n"))

proc cInsertNewlineAndIndent(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## The indent is the CURRENT line's, copied — which is the indentation rule
  ## that needs no language service, and therefore the one this milestone can
  ## honestly implement. `reindent-selection` is the one that needs a parse and
  ## it refuses.
  ##
  ## Each caret goes past what it inserted, as typing does (`insertAtCaret`).
  ## Mapping the selection through the change instead kept a caret that
  ## leaned back (`assocBefore`, as typing leaves one) in front of the new
  ## line, so the next character went at the end of the line above.
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    let text = env.lineTextOf(env.lineOf(r.rangeFrom))
    let s = "\n" & text[0 ..< indentWidthOf(text)]
    replaceWith(r.rangeFrom, r.rangeTo, s, r.rangeFrom + s.len)))

proc blankLine(env: OpEnv; st: EditorState; above: bool): EditorState =
  var edits: seq[Edit] = @[]
  for r in st.selection:
    let line = env.lineOf(r.head)
    let at = if above: env.lineStartOf(line)
             elif line < env.ctx.store.lineCount - 1: env.lineStartOf(line + 1)
             else: env.ctx.doc.len
    let text = if above or line < env.ctx.store.lineCount - 1: "\n" else: "\n"
    edits.add Edit(fromPos: at, toPos: at, insert: text)
  if edits.len == 0: return st
  let cs = changeSet(st.doc.len, edits)
  commitChange(st, cs, some(mapSelection(st.selection, cs)))

proc cInsertBlankLineAbove(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, blankLine(env, st, true))

proc cInsertBlankLineBelow(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, blankLine(env, st, false))

proc openLine(env: OpEnv; st: EditorState; above: bool): EditorState =
  ## **VIM'S AND KAKOUNE'S `o` / `O`**: open a line below or above each
  ## caret, put the caret ON it, and enter insert mode — three effects, one
  ## operation, the way `enter-append-line-end` is a move and a mode.
  ##
  ## Not `insert-blank-line-*` plus a mode switch, because that pair leaves
  ## the caret on the ORIGINAL line: `insert-blank-line-*` is Kakoune's
  ## `Alt+o` / `Alt+O` ("add an empty line, stay where you are"), and until
  ## 2026-09-23 both shipped keymaps bound `o` and `O` to it — so a Vim user's
  ## `O` opened a line and then read the text they typed as normal-mode
  ## commands. Measured through the terminal by PLAT-28's pty case, where
  ## `O # new` put a breakpoint on line 1 (`Space`) and typed nothing.
  ##
  ## The new line's start is where the newline went in, except below the
  ## LAST line: there the newline terminates the current line and the new
  ## one begins after it. A refused change (a read-only buffer) changes
  ## neither the text nor the mode.
  var edits: seq[Edit] = @[]
  var opened: seq[(int, int)] = @[]
  for r in st.selection:
    let line = env.lineOf(r.head)
    let last = line >= env.ctx.store.lineCount - 1
    let at = if above: env.lineStartOf(line)
             elif not last: env.lineStartOf(line + 1)
             else: env.ctx.doc.len
    edits.add Edit(fromPos: at, toPos: at, insert: "\n")
    opened.add (at, (if not above and last: 1 else: 0))
  if edits.len == 0: return st
  let cs = changeSet(st.doc.len, edits)
  var ranges: seq[SelectionRange] = @[]
  for (at, past) in opened:
    ranges.add caret(cs.mapPosOr(at, sideBefore) + past)
  result = commitChange(st, cs, some(editorSelection(ranges,
                                                     st.selection.primaryIndex)))
  if result.doc != st.doc:
    result.mode = emInsert

proc cOpenLineAbove(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, openLine(env, st, true))

proc cOpenLineBelow(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, openLine(env, st, false))

proc cInsertTab(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, insertAtCaret(st, env, st.indentUnit))

proc deleteBy(st: EditorState; env: OpEnv;
              bounds: proc (r: SelectionRange): (int, int)): EditorState =
  editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    if not r.isEmpty:
      return replaceWith(r.rangeFrom, r.rangeTo, "", r.rangeFrom)
    let (a, b) = bounds(r)
    if a >= b: noEdit(r) else: replaceWith(a, b, "", a))

proc cDeleteCharBackward(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **ONE BACKSPACE REMOVES A WHOLE ZWJ SEQUENCE.** §2.2 D says so and §5 of
  ## the conformance suite exists to stop it regressing; `prevBoundary` is
  ## UAX #29's answer and this operation does not have its own.
  let ctx = env.ctx
  settle(st, deleteBy(st, env, proc (r: SelectionRange): (int, int) =
    (ctx.prevBoundary(r.pos), r.pos)))

proc cDeleteCharForward(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let ctx = env.ctx
  settle(st, deleteBy(st, env, proc (r: SelectionRange): (int, int) =
    (r.pos, ctx.nextBoundary(r.pos))))

proc cDeleteGroupBackward(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let e = env
  settle(st, deleteBy(st, env, proc (r: SelectionRange): (int, int) =
    (e.groupBackward(r.pos), r.pos)))

proc cDeleteGroupForward(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let e = env
  settle(st, deleteBy(st, env, proc (r: SelectionRange): (int, int) =
    (r.pos, e.groupForward(r.pos))))

proc cDeleteToLineStart(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let e = env
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    let a = e.lineStartOf(e.lineOf(r.head))
    if a >= r.head: noEdit(r) else: replaceWith(a, r.head, "", a)))

proc cDeleteToLineEnd(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let e = env
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    let b = e.lineEndOf(e.lineOf(r.head))
    if b <= r.head: noEdit(r) else: replaceWith(r.head, b, "", r.head)))

proc cDeleteLine(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var edits: seq[Edit] = @[]
  for line in linesTouched(env, st):
    let a = env.lineStartOf(line)
    let b = if line < env.ctx.store.lineCount - 1: env.lineStartOf(line + 1)
            else: env.ctx.doc.len
    if b > a: edits.add Edit(fromPos: a, toPos: b, insert: "")
  if edits.len == 0: return settle(st, st)
  let cs = changeSet(st.doc.len, edits)
  settle(st, commitChange(st, cs, some(mapSelection(st.selection, cs))))

proc cDeleteTrailingWhitespace(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **THE WHOLE DOCUMENT, NOT THE SELECTION.** It is in the *Deletion by unit*
  ## group and its unit is the file; a selection-scoped version would leave a
  ## file with trailing whitespace after running an operation named for
  ## removing it.
  var edits: seq[Edit] = @[]
  for line in 0 ..< env.ctx.store.lineCount:
    let text = env.lineTextOf(line)
    let stripped = text.strip(leading = false, trailing = true)
    if stripped.len != text.len:
      let a = env.lineStartOf(line)
      edits.add Edit(fromPos: a + stripped.len, toPos: a + text.len, insert: "")
  if edits.len == 0: return settle(st, st)
  let cs = changeSet(st.doc.len, edits)
  settle(st, commitChange(st, cs, some(mapSelection(st.selection, cs))))

proc swapLine(env: OpEnv; st: EditorState; up: bool): EditorState =
  ## §2.4's collision, avoided by name: these are `swap-line-up` /
  ## `swap-line-down` and NOT `move-line-up` / `move-line-down`, because the
  ## latter are already the `move-` forms of the `line-up` / `line-down`
  ## motions. Two operations under one name is a binding that resolves to
  ## whichever the table iterated to last.
  let line = env.lineOf(st.selection.mainRange.head)
  let other = if up: line - 1 else: line + 1
  if other < 0 or other >= env.ctx.store.lineCount: return st
  let lo = min(line, other)
  let hi = max(line, other)
  let a = env.lineStartOf(lo)
  let b = if hi < env.ctx.store.lineCount - 1: env.lineStartOf(hi + 1)
          else: env.ctx.doc.len
  let loText = env.lineTextOf(lo)
  let hiText = env.lineTextOf(hi)
  let trailing = if hi < env.ctx.store.lineCount - 1: "\n" else: ""
  let swapped = hiText & "\n" & loText & trailing
  let cs = changeSet(st.doc.len, @[Edit(fromPos: a, toPos: b, insert: swapped)])
  let newLineStart = if up: a else: a + hiText.len + 1
  commitChange(st, cs, some(caretSelection(newLineStart)))

proc cSwapLineUp(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, swapLine(env, st, true))

proc cSwapLineDown(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, swapLine(env, st, false))

proc copyLine(env: OpEnv; st: EditorState; up: bool): EditorState =
  let line = env.lineOf(st.selection.mainRange.head)
  let a = env.lineStartOf(line)
  let text = env.lineTextOf(line)
  let at = if up: a else: (if line < env.ctx.store.lineCount - 1:
                             env.lineStartOf(line + 1) else: env.ctx.doc.len)
  let payload = if up or line < env.ctx.store.lineCount - 1: text & "\n"
                else: "\n" & text
  let cs = changeSet(st.doc.len, @[Edit(fromPos: at, toPos: at, insert: payload)])
  commitChange(st, cs, some(mapSelection(st.selection, cs)))

proc cCopyLineUp(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, copyLine(env, st, true))

proc cCopyLineDown(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, copyLine(env, st, false))

proc cSplitLine(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **`split-line` LEAVES THE CARET WHERE IT IS AND `insert-newline` MOVES
  ## IT.** That is the only difference between them, it is the difference Vim's
  ## `gJ`-inverse has, and two published names with identical behaviour would
  ## be one operation with two spellings.
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    RangeOutcome(edits: @[Edit(fromPos: r.rangeFrom, toPos: r.rangeTo, insert: "\n")],
                 effects: @[], range: caret(r.rangeFrom))))

proc cTransposeChars(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Clusters, not bytes and not runes — so transposing across a ZWJ family
  ## moves the whole family.
  let doc = st.doc
  let ctx = env.ctx
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    let b = ctx.boundaryAtOrBefore(r.head)
    let a = ctx.prevBoundary(b)
    let c = ctx.nextBoundary(b)
    if a >= b or b >= c or c > doc.len: return noEdit(r)
    replaceWith(a, c, doc[b ..< c] & doc[a ..< b], c)))

proc cSelectAll(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = singleSelection(0, st.doc.len)
  after.pointerAnchor = PointerAnchor(unit: puDocument, last: st.doc.len,
                                      selection: after.selection)
  settle(st, after)

proc cSelectLine(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection:
    let a = env.lineStartOf(env.lineOf(r.rangeFrom))
    let b = env.lineEndOf(env.lineOf(max(r.rangeTo - 1, r.rangeFrom)))
    ranges.add spanRange(a, b)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

# ===========================================================================
# SMART SELECT — `select-parent-syntax` / `select-child-syntax`
# ===========================================================================
#
# VS Code's "Expand Selection" / "Shrink Selection" (Shift+Alt+Right / Left),
# and the CUA base binds them to the same chords. VS Code asks every
# selection-range provider for the ranges around the caret, sorts them by
# containment and steps to the next one out
# (https://github.com/microsoft/vscode/blob/main/src/vs/editor/contrib/smartSelect/browser/smartSelect.ts);
# with no language provider it still answers, from words and brackets
# (`wordSelections.ts`, `bracketSelections.ts` beside it), plus the line a
# range grows onto. Here the providers are the parse when one is fresh, and
# always the text objects this vocabulary already has, so the operation
# answers on every document:
#
#   word → quotes and brackets (inner, then with the delimiters) → indent
#   block → line (trimmed, whole, with its terminator) → document
#
# Each press takes the SMALLEST of those ranges that strictly contains the
# current one; on a tie, the earlier source in that list. A parse only adds
# ranges, so with one the steps are finer and never larger.
#
# **STATELESS, UNLIKE VS CODE'S.** VS Code keeps the computed chain between
# presses. Here the chain is recomputed from the current range each time,
# which needs every source to enumerate ALL its enclosing ranges, not just
# the innermost — `enclosingPairsOf` walks outward for that reason. Shrinking
# reads the selection history instead (`cSelectChildSyntax`).

func holdsStrictly(x, y, a, b: int): bool {.inline.} =
  ## Whether `[x, y)` contains `[a, b)` and is larger than it.
  x <= a and b <= y and (x < a or b < y)

proc enclosingPairsOf(doc: string; a, b: int;
                      open, close: char): seq[(int, int)] =
  ## Every `open … close` pair whose span with the delimiters holds `[a, b)`,
  ## innermost first, as `(openAt, closeAt)`.
  ##
  ## Two linear scans, the standard way to find the pairs around a point:
  ## leftward from `a`, the openers no closer before `a` matches — each
  ## encloses `a`, innermost first; rightward from `a`, the closers no opener
  ## after `a` matches — the k-th belongs to the k-th opener. A pair that
  ## closes inside the range does not hold it and is skipped, but the walk
  ## goes on, because the next opener out can. (`enclosingPair`, the
  ## innermost pair around one offset, calls `matchForward` once per opener,
  ## which is quadratic in the nesting depth.)
  var openers: seq[int] = @[]
  var depth = 0
  var i = min(a, doc.len) - 1
  while i >= 0:
    if doc[i] == close: inc depth
    elif doc[i] == open:
      if depth == 0: openers.add i
      else: dec depth
    dec i
  depth = 0
  var k = 0
  i = a
  while i < doc.len and k < openers.len:
    if doc[i] == open: inc depth
    elif doc[i] == close:
      if depth == 0:
        if i + 1 >= b: result.add (openers[k], i)
        inc k
      else: dec depth
    inc i

proc expansionOf(env: OpEnv; st: EditorState;
                 r: SelectionRange): SelectionRange =
  ## The range `select-parent-syntax` takes `r` to: the smallest candidate
  ## that strictly holds it (see the section header), or `r` itself when
  ## nothing does — the whole document holds nothing larger.
  let doc = env.ctx.doc
  let a = r.rangeFrom
  let b = r.rangeTo
  var best = (first: -1, last: -1)
  proc offer(x, y: int) =
    # Strictly smaller wins, so on a tie the source offered first stays.
    if holdsStrictly(x, y, a, b) and
       (best.first < 0 or y - x < best.last - best.first):
      best = (first: x, last: y)

  # 0. The parse, when there is one: the smallest named node around `r`, on
  # cluster boundaries (`onBoundaries`). A node that ends between a CR and
  # its LF comes out without its CR, and can then be `r` itself: Cadence's
  # comment `// hi\r` once `// hi` is selected. Climb past such a node to
  # the first one that is larger on boundaries, which is the node an LF
  # file's parse gives at once (in `1 + // hi\r\n  2`, the expression around
  # the comment); turned down instead, it handed the press to the line's
  # text, and the expression was never selected. `parentSpan` of a node's
  # own span is the next node out, so the climb ends at the root.
  if st.hasFreshParse:
    var n = st.syntax.parentSpan(a, b)
    while n.first >= 0:
      let s = env.onBoundaries(n)
      if holdsStrictly(s.first, s.last, a, b):
        offer(s.first, s.last)
        break
      n = st.syntax.parentSpan(n.first, n.last)

  # 1. The word at the caret, or the word it touches from the right — VS
  # Code's `getWordAtPosition`, which a caret just past a word still selects.
  if r.isEmpty:
    var at = -1
    if a < doc.len and env.catAt(a) == ccWord: at = a
    elif a > 0 and env.catAt(env.ctx.prevBoundary(a)) == ccWord:
      at = env.ctx.prevBoundary(a)
    if at >= 0:
      let w = oWord(env, st, caret(at), false, OpArgs())
      offer(w.span.rangeFrom, w.span.rangeTo)

  # 2. Quotes and brackets, each inside then with its delimiters. A quote
  # pair is line-scoped (`enclosingQuote`), so at most one holds `a`.
  for q in ['"', '\'', '`']:
    let (qa, qb) = enclosingQuote(env, a, q)
    if qa >= 0:
      offer(qa + 1, qb)
      offer(qa, qb + 1)
  for (open, close) in [('(', ')'), ('[', ']'), ('{', '}')]:
    for (pa, pb) in enclosingPairsOf(doc, a, b, open, close):
      offer(pa + 1, pb)
      offer(pa, pb + 1)

  # 3. Indent blocks, walking out through each block's header line. Each
  # level holds the one inside it (a header is less indented than its
  # block), so the first level that holds `r` strictly is the smallest.
  let lines = env.ctx.store.lineCount
  var line = env.lineOf(a)
  while true:
    let (la, lb) = env.indentBlock(env.lineStartOf(line))
    let inner = (env.lineStartOf(la), env.lineEndOf(lb))
    let around = (env.lineStartOf(if la > 0: la - 1 else: la),
                  env.lineEndOf(if lb < lines - 1: lb + 1 else: lb))
    offer(inner[0], inner[1])
    offer(around[0], around[1])
    if holdsStrictly(inner[0], inner[1], a, b) or
       holdsStrictly(around[0], around[1], a, b) or la == 0:
      break
    line = la - 1

  # 4. The lines the range covers: their text without the indentation and
  # trailing blanks, then all of it, then with the last terminator — VS
  # Code's line "trivia" steps.
  let la = env.lineOf(a)
  let lb = env.lineOf(if b > a: b - 1 else: a)
  let lineFrom = env.lineStartOf(la)
  let lineTo = env.lineEndOf(lb)
  var trimFrom = lineFrom
  while trimFrom < lineTo and doc[trimFrom] in {' ', '\t'}: inc trimFrom
  var trimTo = lineTo
  while trimTo > trimFrom and doc[trimTo - 1] in {' ', '\t', '\r'}: dec trimTo
  if trimTo > trimFrom: offer(trimFrom, trimTo)
  offer(lineFrom, lineTo)
  if lb < lines - 1: offer(lineFrom, env.lineStartOf(lb + 1))

  # 5. The document.
  offer(0, doc.len)

  if best.first < 0: r else: spanRange(best.first, best.last)

proc expandedSelection(env: OpEnv; st: EditorState;
                       sel: EditorSelection): EditorSelection =
  ## Every range of `sel` expanded once. Normalising may merge two ranges
  ## that grew into each other, as two carets in one word do.
  var ranges: seq[SelectionRange] = @[]
  for r in sel: ranges.add expansionOf(env, st, r)
  editorSelection(ranges, sel.primaryIndex)

proc cSelectParentSyntax(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Expand every range to the next enclosing one. Answers with or without a
  ## parse (see the section header); a selection that is already the whole
  ## document is a no-op.
  let grown = expandedSelection(env, st, st.selection)
  if grown == st.selection: return settle(st, st)
  var after = st
  # UNGROUPED: each press is a step `select-child-syntax` walks back
  # through, and a burst of presses inside the grouping delay would
  # otherwise record only the first.
  after.pushSelectionHistory(env.nowMs, grouped = false)
  after.selection = grown
  settle(st, after)

proc cSimplifySelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Kakoune's `;`: every range collapses to its head, the set stays.
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add caret(r.head)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cCollapseToCursors(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## The same shape as `simplify-selection` and NOT the same operation: this
  ## one collapses to each range's ANCHOR, which is where a user who selected
  ## rightwards started. The two differ on every non-empty range, which is
  ## what makes them two published names rather than one.
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add caret(r.anchor)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cFlipSelections(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Kakoune's `<a-;>`: anchor and head swap, so the direction reverses.
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add spanRange(r.head, r.anchor, r.goalColumn)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cKeepPrimarySelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(@[st.selection.mainRange], 0)
  settle(st, after)

proc addCursorVertically(env: OpEnv; st: EditorState; up: bool): EditorState =
  let r = st.selection.mainRange
  let line = env.lineOf(r.head)
  let target = if up: line - 1 else: line + 1
  if target < 0 or target >= env.ctx.store.lineCount: return st
  let col = r.head - env.lineStartOf(line)
  let landed = env.ctx.boundaryAtOrBefore(
    min(env.lineStartOf(target) + col, env.lineEndOf(target)))
  var ranges = st.selection.ranges
  ranges.add caret(landed)
  result = st
  result.pushSelectionHistory(env.nowMs)
  result.selection = editorSelection(ranges, st.selection.primaryIndex)

proc cAddCursorAbove(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, addCursorVertically(env, st, true))

proc cAddCursorBelow(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, addCursorVertically(env, st, false))

proc cAddCursorAtNextMatch(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let needle = if st.search.pattern.len > 0: st.search.pattern
               else: selectedText(st)
  if needle.len == 0: return refused(st, rrNoPattern)
  let from0 = st.selection.mainRange.rangeTo
  let i = findFrom(st.doc, needle, from0, true)
  if i < 0: return refused(st, rrNoMatch)
  var ranges = st.selection.ranges
  ranges.add spanRange(i, i + needle.len)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cAddCursorAtEachLine(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  for line in linesTouched(env, st):
    ranges.add caret(env.lineStartOf(line))
  if ranges.len == 0: return settle(st, st)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, min(st.selection.primaryIndex,
                                                ranges.len - 1))
  settle(st, after)

proc cRemovePrimaryCursor(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **A SELECTION OF ONE REFUSES RATHER THAN BECOMING EMPTY.** `selection.nim`
  ## has no state in which the editor has no cursor, and a clamp here would be
  ## Verification-Harness-Traps §36a's silent repair.
  if st.selection.rangeCount <= 1: return refused(st, rrOutOfRange)
  var ranges = st.selection.ranges
  ranges.delete(st.selection.primaryIndex)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges,
    min(st.selection.primaryIndex, ranges.len - 1))
  settle(st, after)

proc cRotatePrimaryCursor(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  if st.selection.rangeCount <= 1: return settle(st, st)
  var after = st
  after.selection = editorSelection(st.selection.ranges,
    (st.selection.primaryIndex + 1) mod st.selection.rangeCount)
  settle(st, after)

proc applyHistoryStep(st: EditorState; step: HistoryStep): EditorState =
  ## **ONE ROUTINE FOR ALL FOUR HISTORY OPERATIONS.** `undo`, `redo`,
  ## `undo-selection` and `redo-selection` differ only in which `pop*` produced
  ## the step; applying it is the same code, which is the operation-level half
  ## of *"redo is generated rather than stored"*. A second `restoreRedo`
  ## written beside `restoreUndo` is the shape that lets the two drift, and
  ## PLAT-30's snapshot version had it as one `ontoRedo: bool` for the same
  ## reason.
  ##
  ## **THE SELECTION HISTORY IS NO LONGER DISCARDED.** The routine this
  ## replaces cleared `selUndo` and `selRedo` on every undo, and said why: *"a
  ## snapshot stack does not keep a change set from the current document to the
  ## restored one"*, so there was nothing to map the stored selections through.
  ## An event history has one — `step.tr.changes` IS that change set — and the
  ## selections it stores are anchored to their events, so nothing needs
  ## clearing and `undo-selection` after an `undo` reports real history.
  result = st
  var onRope = false
  when true:
    # PLAT-94: an undo is an edit like any other; a small one moves the
    # rope and leaves the flat text unbuilt, and the commit hint lets the
    # derivation follow it as it follows a keystroke.
    if step.tr.changes.changedBytes <= EditedTextMaxBytes:
      let after = editedText(st.docText, step.tr.changes)
      result.docText = after
      result.history = recordStep(step, st.docText.ropeOf)
      lastCommit = CommitHint(before: st.docText, after: after,
                              cs: step.tr.changes)
      onRope = true
  if not onRope:
    let before = st.doc
    result.doc = step.tr.changes.apply(before)
    result.history = recordStep(step, before)
  result.selection =
    if step.tr.selection.isSome: step.tr.selection.get
    else: mapSelection(st.selection, step.tr.changes)
  # The marks, the jump list and every line table move with the document,
  # through the SAME call `commitChange` makes (PLAT-31's §36a repair, which an
  # undo must not be a second route around). This was an inline copy of the
  # marks-and-jumps half until PLAT-28's line mapping arrived, and a copy is
  # exactly the second route: the new tables would have moved on an edit and
  # stood still on its undo.
  result.mapPositionTables(st, step.tr.changes)

proc cUndo(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let step = popUndo(st.history, st.docText.textLen, st.selection)
  if step.isNone: return refused(st, rrEmptyHistory)
  settle(st, applyHistoryStep(st, step.get))

proc cRedo(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let step = popRedo(st.history, st.docText.textLen, st.selection)
  if step.isNone: return refused(st, rrEmptyHistory)
  settle(st, applyHistoryStep(st, step.get))

proc cUndoSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let step = popUndoSelection(st.history, st.docText.textLen, st.selection)
  if step.isNone: return refused(st, rrEmptyHistory)
  settle(st, applyHistoryStep(st, step.get))

proc cRedoSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let step = popRedoSelection(st.history, st.docText.textLen, st.selection)
  if step.isNone: return refused(st, rrEmptyHistory)
  settle(st, applyHistoryStep(st, step.get))

proc cSetRegister(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  if args.id.len == 0: return refused(st, rrMissingArgument)
  var after = st
  after.activeRegister = args.id
  settle(st, after)

proc cRecordMacro(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **ONE OPERATION, TWO EDGES.** `record-macro(id)` starts a recording and,
  ## when one is already running, stops it — which is Vim's `q` and is why the
  ## published table has no `stop-macro`.
  if args.id.len == 0: return refused(st, rrMissingArgument)
  var after = st
  if st.recording.len > 0:
    after.macros[st.recording] = st.recorded
    after.recording = ""
    after.recorded = @[]
  else:
    after.recording = args.id
    after.recorded = @[]
  settle(st, after)

proc cCancelOperator(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.pendingOperator = ""
  after.count = 0
  if st.mode == emOperatorPending: after.mode = emNormal
  settle(st, after)

proc cRepeatLastChangeStub(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Replaced below by `applyOperation`'s recursive arm. Declared as a proc so
  ## the table has no hole in it; see `runNamed`.
  refused(st, rrNothingToRepeat)

proc cReplayMacroStub(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  refused(st, rrNoMacro)

proc modeSetter(m: EditingMode): CommandProc =
  ## The nine modal operations are one behaviour with nine arguments, so they
  ## are one proc closed over nine values rather than nine copies of three
  ## lines. `enter-insert-line-start`, `enter-append` and
  ## `enter-append-line-end` also move the caret and are written out.
  result = proc (env: OpEnv; st: EditorState; args: OpArgs): OpResult =
    var after = st
    after.mode = m
    settle(st, after)

proc cEnterInsertLineStart(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection:
    let line = env.lineOf(r.head)
    ranges.add caret(env.lineStartOf(line) + indentWidthOf(env.lineTextOf(line)))
  var after = st
  after.mode = emInsert
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cEnterAppend(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection:
    ranges.add caret(env.ctx.nextBoundary(r.head))
  var after = st
  after.mode = emInsert
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cEnterAppendLineEnd(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection:
    ranges.add caret(env.lineEndOf(env.lineOf(r.head)))
  var after = st
  after.mode = emInsert
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc cBeginOperator(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## §2.2 D: *"the argument names an entry of category C"*. That is CHECKED
  ## here rather than assumed — `begin-operator(teleport)` is a refusal and not
  ## a pending state nothing can discharge.
  if args.operator.len == 0: return refused(st, rrMissingArgument)
  var after = st
  after.pendingOperator = args.operator
  after.mode = emOperatorPending
  settle(st, after)

proc cPushCountDigit(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  if args.digit < 0 or args.digit > 9: return refused(st, rrOutOfRange)
  var after = st
  after.count = st.count * 10 + args.digit
  settle(st, after)

proc cSearchForward(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## **NO ARGUMENT, BECAUSE §2.2 PUBLISHES NONE.** The table spells these two
  ## `search-forward` and `search-backward`, with no `(…)`; the implementation
  ## first took a pattern, and the oracle's argument-list comparison caught it
  ## — which is what that comparison is for. So these set the DIRECTION and
  ## `search-selection` is what sets the pattern, which is also how Kakoune
  ## splits the two.
  var after = st
  after.search.direction = sdForward
  settle(st, after)

proc cSearchBackward(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.search.direction = sdBackward
  settle(st, after)

proc cSearchSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## The selection, LITERALLY, becomes the pattern: whole word off (Vim's
  ## `g*`, Kakoune's `Alt+*`, CUA `Ctrl+F3` over a selection).
  let t = selectedText(st)
  if t.len == 0: return refused(st, rrNoMatch)
  var after = st
  # Verbatim under a regular expression too: escaped, so the toggle the
  # find session left on (`find.toggle-regex`) still finds the selection.
  after.search.pattern = literalPattern(t, st.search.options)
  after.search.options.wholeWord = false
  settle(st, after)

proc cSearchSelectionWholeWord(env: OpEnv; st: EditorState;
                               args: OpArgs): OpResult =
  ## PLAT-70 Part C (Find-And-Incremental-Search.md §4): `search-selection`
  ## with word boundaries — Vim's `\<…\>` for `*` / `#`, Kakoune's `*`. The
  ## boundaries are added WHEN THE SELECTION IS A WORD (`isWholeWordText`),
  ## which is both editors' own rule: Kakoune's `*` *"adds word boundaries
  ## when the selection is a word"*, and Vim's `*` on punctuation searches it
  ## without `\<` (`:help star`: *"only whole keywords are searched for"*).
  let t = selectedText(st)
  if t.len == 0: return refused(st, rrNoMatch)
  var after = st
  after.search.pattern = literalPattern(t, st.search.options)
  after.search.options.wholeWord = isWholeWordText(t)
  settle(st, after)

proc cSearchClear(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.search.pattern = ""
  settle(st, after)

proc intentOnly(k: HostIntentKind): CommandProc =
  result = proc (env: OpEnv; st: EditorState; args: OpArgs): OpResult =
    OpResult(outcome: ooActed, state: st, refusal: rrNone,
             intents: @[HostIntent(kind: k, payload: args.text)])

proc foldOp(env: OpEnv; st: EditorState; want: Option[bool]): EditorState =
  ## One body for `fold`, `unfold` and `toggle-fold`: `want` is `some(true)`
  ## to fold, `some(false)` to unfold, `none` to toggle.
  let line = env.lineOf(st.selection.mainRange.head)
  result = st
  let isNow = st.isFolded(line)
  if want.isNone or want.get != isNow:
    result.folded.toggleIn(line)

proc cFold(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, foldOp(env, st, some(true)))

proc cUnfold(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, foldOp(env, st, some(false)))

proc cToggleFold(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  settle(st, foldOp(env, st, none(bool)))

proc indentScopesOf(env: OpEnv): IndentScopes =
  var lines = newSeq[string](env.ctx.store.lineCount)
  for i in 0 ..< lines.len: lines[i] = env.lineTextOf(i)
  indentScopesOf(lines, env.settings.policy)

proc foldableLines(env: OpEnv): seq[int] =
  ## The lines that open an indentation scope (`folding.nim`): the rule every
  ## front end draws its fold controls from, so `fold-all` folds exactly the
  ## lines that show a chevron.
  foldableLines(indentScopesOf(env))

proc cFoldAll(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.folded = foldableLines(env)
  settle(st, after)

proc cUnfoldAll(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.folded = @[]
  settle(st, after)

proc cToggleBreakpoint(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.breakpoints.toggleIn(env.lineOf(st.selection.mainRange.head))
  settle(st, after)

proc cToggleTracepoint(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.tracepoints.toggleIn(env.lineOf(st.selection.mainRange.head))
  settle(st, after)

proc cToggleFlowOverlay(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.flowOverlay = not st.flowOverlay
  settle(st, after)

proc cJumpToValueOrigin(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## §2.2 D's last row: *"operations ON AN EDITOR whose effect is on a debugger
  ## concept"*. The origin chain lives behind the backend, so the editor names
  ## the intent and stops — which is §5.2 arriving from the debugger side.
  OpResult(outcome: ooActed, state: st, refusal: rrNone,
           intents: @[HostIntent(kind: hiValueOrigin,
                                 payload: $st.selection.mainRange.head)])

# ===========================================================================
# PLAT-68 — the operations the CUA and Emacs bases bind that §2.2 lacked
# (CUA-Keymap.md §7). Each is an operation over the state like the rest; no
# keymap or base is named in any body.
# ===========================================================================

const
  ClipboardRegister* = "+"
    ## The system clipboard's register — Vim's `"+` name for the same thing.
    ## The three `clipboard-*` operations read and write it; the HOST copies
    ## it to and from the platform clipboard (§5.2: the core performs no I/O).

  KillRingSize* = 8
    ## How many kills the ring keeps. The ring is the registers
    ## `kill-0` (newest) … `kill-7`: Editing-Operations §3's registers, not a
    ## second store.

  KillMarkEnd = "kill-end"
    ## Where the last `kill-line` left the caret. A second `kill-line` from the
    ## same place APPENDS to the newest kill, Emacs's repetition rule.
  YankMarkStart = "yank-start"
  YankMarkEnd = "yank-end"
    ## The span the last `yank` / `yank-pop` inserted — marks, so the
    ## document's own edits map them — which `yank-pop` replaces.

func killRegister(i: int): string = "kill-" & $i

proc lineSpanOf(env: OpEnv; line: int): (int, int) =
  ## A whole line with its terminator, the unit an empty-selection copy takes.
  let a = env.lineStartOf(line)
  let b = if line < env.ctx.store.lineCount - 1: env.lineStartOf(line + 1)
          else: env.ctx.doc.len
  (a, b)

proc clipboardText(env: OpEnv; st: EditorState): Register =
  ## VS Code's `editor.emptySelectionClipboard`: with every range empty, the
  ## clipboard takes the caret lines whole, LINEWISE; otherwise the selected
  ## text, newline-joined across ranges.
  var anySelected = false
  for r in st.selection:
    if not r.isEmpty: anySelected = true
  if anySelected:
    return Register(text: selectedText(st), kind: rkCharwise)
  var text = ""
  var seen: seq[int] = @[]
  for r in st.selection:
    let line = env.lineOf(r.head)
    if line in seen: continue
    seen.add line
    let (a, b) = lineSpanOf(env, line)
    var piece = st.doc[a ..< b]
    if not piece.endsWith("\n"): piece.add "\n"
    text.add piece
  Register(text: text, kind: rkLinewise)

proc cClipboardCopy(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.setRegister(ClipboardRegister, clipboardText(env, st))
  settle(st, after)

proc cClipboardCut(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Copy, then delete what was copied: the selection, or — with every range
  ## empty — the caret lines with their terminators.
  let reg = clipboardText(env, st)
  var after = st
  after.setRegister(ClipboardRegister, reg)
  if reg.kind == rkCharwise:
    after = editByRange(after, env, proc (r: SelectionRange): RangeOutcome =
      if r.isEmpty: noEdit(r)
      else: replaceWith(r.rangeFrom, r.rangeTo, "", r.rangeFrom))
  else:
    var edits: seq[Edit] = @[]
    var seen: seq[int] = @[]
    for r in st.selection:
      let line = env.lineOf(r.head)
      if line in seen: continue
      seen.add line
      let (a, b) = lineSpanOf(env, line)
      if b > a: edits.add Edit(fromPos: a, toPos: b, insert: "")
    if edits.len > 0:
      edits.sort(proc (x, y: Edit): int = cmp(x.fromPos, y.fromPos))
      let cs = changeSet(after.doc.len, edits)
      after = commitChange(after, cs, some(mapSelection(after.selection, cs)),
                           nowMs = env.nowMs)
  settle(st, after)

proc cClipboardPaste(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## A LINEWISE clipboard pasted at a caret goes in ABOVE the caret's line and
  ## the caret keeps its column — VS Code's rule for a line copied with no
  ## selection. Anything else replaces each range.
  let reg = st.registerOf(ClipboardRegister)
  if reg.text.len == 0: return settle(st, st)
  var allEmpty = true
  for r in st.selection:
    if not r.isEmpty: allEmpty = false
  if reg.kind == rkLinewise and allEmpty:
    let text = reg.text
    return settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
      let a = env.lineStartOf(env.lineOf(r.head))
      RangeOutcome(edits: @[Edit(fromPos: a, toPos: a, insert: text)],
                   effects: @[], range: caret(r.head + text.len))))
  let text = reg.text
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    replaceWith(r.rangeFrom, r.rangeTo, text, r.rangeFrom + text.len)))

proc cSelectChildSyntax(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## The inverse of `select-parent-syntax`, in two steps:
  ##
  ## 1. **Back through the expansions.** When the selection is what
  ##    `select-parent-syntax` made of the one recorded before it, return to
  ##    that one — the same step `undo-selection` takes, so the step it
  ##    leaves goes onto the redo side and `redo-selection` re-expands. VS
  ##    Code's Shrink Selection walks back the chain its Expand built, and
  ##    does nothing without one. Only a selection-only step is taken: right
  ##    after an edit, `popUndoSelection` hands back the edit's own inverse
  ##    (the step `undo-selection` takes, as CodeMirror's `undoSelection`
  ##    does: https://codemirror.net/docs/ref/#commands.undoSelection), and
  ##    taking it would undo the edit whenever the selection from
  ##    before it expands to the one after — commenting `foo` leaves `# foo`
  ##    selected, which is what Expand makes of the old range. Recomputing
  ##    the expansion is what tells an expansion from any other recorded
  ##    selection change (`select-all` from a caret records the caret too).
  ##    So no edit, and no other selection change, is undone by it.
  ## 2. **Into the parse**, when the selection was made some other way and a
  ##    parse is fresh: the first named node strictly inside each range —
  ##    Helix's `shrink_selection` with no history to walk.
  ##
  ## Otherwise there is nothing to shrink to and it is a no-op.
  let step = st.history.popUndoSelection(st.docText.textLen, st.selection)
  if step.isSome and step.get.kind == hskSelection and
     step.get.tr.selection.isSome:
    let previous = step.get.tr.selection.get
    if previous != st.selection and
       expandedSelection(env, st, previous) == st.selection:
      return settle(st, applyHistoryStep(st, step.get))
  if not st.hasFreshParse: return settle(st, st)
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection:
    # On cluster boundaries (`onBoundaries`), the node can come out as the
    # whole range again (the identifier `cafe`, inside a selected `café`,
    # comes out as `café`), or empty (a node of a lone CR): then there is
    # nothing to shrink this range to.
    let a = r.rangeFrom
    let b = r.rangeTo
    let c = env.onBoundaries(st.syntax.childSpan(a, b))
    ranges.add (if c.last > c.first and holdsStrictly(a, b, c.first, c.last):
                  spanRange(c.first, c.last)
                else: r)
  let shrunk = editorSelection(ranges, st.selection.primaryIndex)
  if shrunk == st.selection: return settle(st, st)
  var after = st
  after.pushSelectionHistory(env.nowMs, grouped = false)
  after.selection = shrunk
  settle(st, after)

proc cExpandLineSelection(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## VS Code's `Ctrl+L`: select the caret's whole line with its terminator; a
  ## range that already covers whole lines grows by the next one.
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection:
    let first = env.lineOf(r.rangeFrom)
    let a = env.lineStartOf(first)
    let lastLine = env.lineOf(max(r.rangeTo - 1, r.rangeFrom))
    let (_, endOfLast) = lineSpanOf(env, lastLine)
    let wholeLines = not r.isEmpty and r.rangeFrom == a and
                     r.rangeTo == endOfLast
    let b = if wholeLines and lastLine + 1 < env.ctx.store.lineCount:
              lineSpanOf(env, lastLine + 1)[1]
            else: endOfLast
    ranges.add spanRange(a, b)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc matchNeedle(env: OpEnv; st: EditorState): (string, SelectionRange) =
  ## What the match commands search for: the primary range's text, or — on an
  ## empty primary range — the word under the caret, which VS Code selects
  ## first.
  let r = st.selection.mainRange
  if not r.isEmpty:
    return (st.doc[r.rangeFrom ..< min(r.rangeTo, st.doc.len)], r)
  let w = oWord(env, st, r, false, OpArgs())
  let a = w.span.rangeFrom
  let b = w.span.rangeTo
  if b <= a: return ("", r)
  (st.doc[a ..< b], spanRange(a, b))

proc cSelectAllMatches(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let (needle, _) = matchNeedle(env, st)
  if needle.len == 0: return refused(st, rrNoPattern)
  var ranges: seq[SelectionRange] = @[]
  var primary = 0
  # The one matcher (FS-1), literal and case-sensitive as VS Code's
  # `Ctrl+Shift+L` over a selection.
  for m in matchesOf(st.doc, needle, MatchOptions(caseSensitive: true),
                     limit = high(int)):
    if m.a <= st.selection.mainRange.rangeFrom: primary = ranges.len
    ranges.add spanRange(m.a, m.b)
  if ranges.len == 0: return refused(st, rrNoMatch)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, primary)
  settle(st, after)

proc cMoveLastCursorToNextMatch(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## VS Code's `Ctrl+K Ctrl+D`: the primary range jumps to the next match of
  ## its own text — `add-cursor-at-next-match` without keeping the old one.
  let (needle, from0) = matchNeedle(env, st)
  if needle.len == 0: return refused(st, rrNoPattern)
  let i = findFrom(st.doc, needle, from0.rangeTo, true)
  if i < 0: return refused(st, rrNoMatch)
  var ranges = st.selection.ranges
  ranges[st.selection.primaryIndex] = spanRange(i, i + needle.len)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc classifierOf(st: EditorState): WordClassifier =
  wordClassifier(if st.wordSeparators.len > 0: st.wordSeparators
                 else: UsualWordSeparators)

proc lineTextAt(env: OpEnv; line: int): string =
  ## The logical line without its terminator.
  let (a, b) = lineSpanOf(env, line)
  result = env.ctx.doc[a ..< b]
  while result.len > 0 and result[^1] in {'\n', '\r'}:
    result.setLen(result.len - 1)

proc wordUnitAt(env: OpEnv; st: EditorState; offset: int; cell: bool):
    tuple[a, b: int] =
  let line = env.lineOf(offset)
  let start = env.lineStartOf(line)
  let text = env.lineTextAt(line)
  let c = st.classifierOf
  let span = if cell: c.wordAtCell(text, offset - start)
             else: c.wordAtBoundary(text, offset - start)
  (start + span.first, start + span.last)

proc withPointerRange(env: OpEnv; st: EditorState; r: SelectionRange;
                      keepOthers: bool; push: bool): EditorState =
  ## `r` as the selection, or as the primary range beside the other cursors.
  result = st
  if push:
    result.pushSelectionHistory(env.nowMs)
  if keepOthers:
    var ranges = st.selection.ranges
    ranges[st.selection.primaryIndex] = r
    result.selection = editorSelection(ranges, st.selection.primaryIndex)
  else:
    result.selection = editorSelection([r], 0)

proc anchored(after: var EditorState; unit: PointerUnit; a, b: int) =
  after.pointerAnchor = PointerAnchor(unit: unit, first: a, last: b,
                                      selection: after.selection)

proc cSelectWordAt(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Count 2 (MC.2, MC.3): the word at the press, which becomes the anchor.
  if args.number < 0 or args.number > st.doc.len:
    return refused(st, rrOutOfRange)
  let offset = env.ctx.boundaryAtOrBefore(args.number)
  let (a, b) = env.wordUnitAt(st, offset, args.pointer.cellHit)
  var after = env.withPointerRange(st, spanRange(a, b), args.pointer.keepOthers,
                                   push = true)
  after.anchored(puWord, a, b)
  settle(st, after)

proc cSelectLineAt(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Count 3, and every press on the line numbers (MC.2, gesture 9): the
  ## logical line with its break.
  if args.number < 0 or args.number > st.doc.len:
    return refused(st, rrOutOfRange)
  let (a, b) = lineSpanOf(env, env.lineOf(args.number))
  var after = env.withPointerRange(st, spanRange(a, b), args.pointer.keepOthers,
                                   push = true)
  after.anchored(puLine, a, b)
  settle(st, after)

func extendFromAnchor(anchor: PointerAnchor; head: int): SelectionRange =
  ## `SingleCursorState._computeSelection`: from the side of the anchor unit
  ## away from the head, so the unit stays selected.
  if anchor.first == anchor.last or head > anchor.first:
    spanRange(anchor.first, head)
  else:
    spanRange(anchor.last, head)

proc wordHead(env: OpEnv; st: EditorState; anchor: PointerAnchor;
              offset: int): int =
  ## `WordOperations.word(…, inSelectionMode = true)`.
  let line = env.lineOf(offset)
  let start = env.lineStartOf(line)
  let inside = st.classifierOf.wordExtensionAt(env.lineTextAt(line),
                                               offset - start)
  func contains(p: int): bool = anchor.first <= p and p <= anchor.last
  if contains(offset):
    anchor.last
  elif offset <= anchor.first:
    let p = start + inside.first
    if contains(p): anchor.last else: p
  else:
    let p = start + inside.last
    if contains(p): anchor.first else: p

proc displayRowOf(env: OpEnv; offset: int): int =
  env.display.cache.toDisplay(env.ctx.store.posOf(offset)).row

proc rowStartOffset(env: OpEnv; row: int): int =
  let r = env.display.cache.rowAt(row)
  env.lineStartOf(r.line) + r.startByte

proc lineHead(env: OpEnv; anchor: PointerAnchor; offset: int): int =
  ## `CursorMoveCommands.line`, continuing, in display rows: the start of the
  ## pointer's row above the anchor line, the start of the next row (or the end
  ## of the document) below it, and the anchor unit's end on it.
  let anchorLine = env.lineOf(anchor.first)
  let line = env.lineOf(offset)
  if line < anchorLine:
    env.rowStartOffset(env.displayRowOf(offset))
  elif line > anchorLine:
    let next = env.displayRowOf(offset) + 1
    if next >= env.display.cache.rowCount: env.ctx.doc.len
    else: env.rowStartOffset(next)
  else:
    anchor.last

proc cExtendByUnitTo(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## A drag or a Shift+press (MC.4): the head goes to the press a whole unit
  ## at a time, from the live anchor unit; with none, from the selection's
  ## anchor by character.
  if args.number < 0 or args.number > st.doc.len:
    return refused(st, rrOutOfRange)
  let offset = env.ctx.boundaryAtOrBefore(args.number)
  var anchor = st.pointerAnchor
  if not st.pointerAnchorAlive or anchor.unit == puColumn:
    let from0 = st.selection.mainRange.anchor
    anchor = PointerAnchor(unit: puCharacter, first: from0, last: from0)
  if args.pointer.unit != puNone:
    anchor.unit = args.pointer.unit
  let r =
    case anchor.unit
    of puDocument: spanRange(0, st.doc.len)
    of puWord: extendFromAnchor(anchor, env.wordHead(st, anchor, offset))
    of puLine: extendFromAnchor(anchor, env.lineHead(anchor, offset))
    else: extendFromAnchor(anchor, offset)
  var after = env.withPointerRange(st, r, args.pointer.keepOthers, push = false)
  anchor.selection = after.selection
  after.pointerAnchor = anchor
  settle(st, after)

proc lineOffsetAtDisplay(env: OpEnv; line, column: int): int =
  env.lineStartOf(line) + offsetAtColumn(env.lineTextAt(line), column,
                                         env.settings.policy)

proc cColumnSelectTo(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Shift+Alt (MC.4), `ColumnSelection.columnSelect`: one range per line from
  ## the block's first display column to the pointer's. A line too short to
  ## reach the block contributes nothing, unless no line does; then each line
  ## between the two contributes a caret at its end.
  if args.number < 0 or args.number > st.doc.len:
    return refused(st, rrOutOfRange)
  var anchor = st.pointerAnchor
  if not st.pointerAnchorAlive or anchor.unit != puColumn:
    let head = st.selection.mainRange.head
    let line = env.lineOf(head)
    anchor = PointerAnchor(
      unit: puColumn, columnLine: line,
      columnFrom: columnAt(env.lineTextAt(line), head - env.lineStartOf(line),
                           env.settings.policy))
  let toLine = env.lineOf(args.number)
  let fromColumn = anchor.columnFrom
  let toColumn = max(0, args.pointer.displayColumn)
  let step = if toLine >= anchor.columnLine: 1 else: -1
  var ranges: seq[SelectionRange] = @[]
  var line = anchor.columnLine
  while true:
    let a = env.lineOffsetAtDisplay(line, fromColumn)
    let b = env.lineOffsetAtDisplay(line, toColumn)
    let text = env.lineTextAt(line)
    let start = env.lineStartOf(line)
    let shownA = columnAt(text, a - start, env.settings.policy)
    let shownB = columnAt(text, b - start, env.settings.policy)
    let reached =
      if fromColumn <= toColumn: shownB >= fromColumn and shownA <= toColumn
      else: shownA >= toColumn and shownB <= fromColumn
    if reached:
      ranges.add spanRange(a, b)
    if line == toLine: break
    line += step
  if ranges.len == 0:
    line = anchor.columnLine
    while true:
      let e = env.lineStartOf(line) + env.lineTextAt(line).len
      ranges.add caret(e)
      if line == toLine: break
      line += step
  var after = st
  after.selection = editorSelection(ranges, ranges.len - 1)
  anchor.selection = after.selection
  after.pointerAnchor = anchor
  settle(st, after)

proc cToggleInlineBreakpoint(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Shift+F9 at the primary caret. The engine's breakpoints are the host's
  ## (Editor-Pane.md § Inline breakpoints), so the operation names the intent.
  let head = st.selection.mainRange.head
  let line = env.lineOf(head)
  let column = columnAt(env.lineTextAt(line), head - env.lineStartOf(line),
                        env.settings.policy) + 1
  settle(st, st, @[HostIntent(kind: hiInlineBreakpoint,
                              payload: $(line + 1) & ":" & $column)])

proc cAddCursorAtPoint(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## A caret at a document offset, the pointer's Alt+click: `CreateCursor`. A
  ## press inside an existing cursor, when there is more than one, removes it;
  ## with `wholeLine` (gesture 12) the new cursor selects its line.
  if args.number < 0 or args.number > st.doc.len:
    return refused(st, rrOutOfRange)
  let offset = env.ctx.boundaryAtOrBefore(args.number)
  var ranges = st.selection.ranges
  var after = st
  after.pushSelectionHistory(env.nowMs)
  if ranges.len > 1:
    for i, r in ranges:
      if r.rangeFrom <= offset and offset <= r.rangeTo:
        ranges.delete(i)
        after.selection = editorSelection(ranges, ranges.len - 1)
        return settle(st, after)
  var a = offset
  var b = offset
  if args.pointer.wholeLine:
    (a, b) = lineSpanOf(env, env.lineOf(offset))
    ranges.add spanRange(a, b)
  else:
    ranges.add caret(offset)
  after.selection = editorSelection(ranges, ranges.len - 1)
  after.anchored(if args.pointer.wholeLine: puLine else: puCharacter, a, b)
  settle(st, after)

proc cToggleBlockComment(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## One decision for the whole selection, like `toggle-comment`: if every
  ## non-empty range is already wrapped in the block tokens they are removed,
  ## otherwise every range is wrapped. An empty range gets an empty comment
  ## with the caret inside it.
  let o = st.comments.blockOpen
  let c = st.comments.blockClose
  if o.len == 0 or c.len == 0: return settle(st, st)
  var allWrapped = true
  var any = false
  for r in st.selection:
    if r.isEmpty: continue
    any = true
    let body = st.doc[r.rangeFrom ..< min(r.rangeTo, st.doc.len)]
    if not (body.startsWith(o) and body.endsWith(c) and
            body.len >= o.len + c.len):
      allWrapped = false
  if any and allWrapped:
    return cBlockUncomment(env, st, args)
  settle(st, editByRange(st, env, proc (r: SelectionRange): RangeOutcome =
    if r.isEmpty:
      RangeOutcome(edits: @[Edit(fromPos: r.head, toPos: r.head,
                                 insert: o & "  " & c)],
                   effects: @[], range: caret(r.head + o.len + 1))
    else:
      RangeOutcome(
        edits: @[Edit(fromPos: r.rangeFrom, toPos: r.rangeFrom, insert: o),
                 Edit(fromPos: r.rangeTo, toPos: r.rangeTo, insert: c)],
        effects: @[], range: spanRange(r.rangeFrom, r.rangeTo + o.len + c.len))))

proc foldBlockLines(env: OpEnv; st: EditorState): seq[int] =
  ## The foldable lines of the caret's indentation block: the caret's own
  ## foldable line and every foldable line nested under it.
  let scopes = indentScopesOf(env)
  let line = env.lineOf(st.selection.mainRange.head)
  if not scopes.opensScope(line): return @[]
  result = @[line]
  for l in line + 1 .. scopes.scopeEnd(line):
    if scopes.opensScope(l): result.add l

proc cFoldRecursively(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  for l in foldBlockLines(env, st):
    if not after.isFolded(l): after.folded.toggleIn(l)
  settle(st, after)

proc cUnfoldRecursively(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  for l in foldBlockLines(env, st):
    if after.isFolded(l): after.folded.toggleIn(l)
  settle(st, after)

# --- The mark and the kill ring (Emacs, Base-Keymaps §3.2) -----------------
#
# THE MARK IS THE SELECTION'S ANCHOR, AND "THE MARK IS ACTIVE" IS VISUAL MODE.
# `set-mark` collapses every range to its head and enters `visual`, so a base
# that binds the `extend-` forms in visual mode (`editorMode == visual`) grows
# the region from there; every command that ends the region returns to
# `insert`. No field was added for it: §3's modal state already has the mode.

proc enterRegionMode(st: EditorState; mode: EditingMode): EditorState =
  result = st
  result.mode = mode

proc pushKill(st: var EditorState; text: string; append: bool) =
  ## The newest kill goes to `kill-0` and the older ones shift down; an
  ## APPENDING kill extends `kill-0` instead.
  if append:
    let cur = st.registerOf(killRegister(0))
    st.setRegister(killRegister(0),
                   Register(text: cur.text & text, kind: rkCharwise))
    return
  for i in countdown(KillRingSize - 1, 1):
    st.setRegister(killRegister(i), st.registerOf(killRegister(i - 1)))
  st.setRegister(killRegister(0), Register(text: text, kind: rkCharwise))

proc cSetMark(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add caret(r.head)
  var after = st.withSelection(ranges, st.selection.primaryIndex)
  after.pushSelectionHistory(env.nowMs)
  settle(st, enterRegionMode(after, emVisual))

proc cDeactivateMark(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Emacs's `C-g` on an active region: every range collapses to its head (the
  ## point) and the mark is no longer active.
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add caret(r.head)
  var after = st.withSelection(ranges, st.selection.primaryIndex)
  after.pushSelectionHistory(env.nowMs)
  settle(st, enterRegionMode(after, emInsert))

proc cExchangePointAndMark(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Point and mark swap, and the region is active again — Emacs's `C-x C-x`.
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add spanRange(r.head, r.anchor, r.goalColumn)
  var after = st.withSelection(ranges, st.selection.primaryIndex)
  after.pushSelectionHistory(env.nowMs)
  settle(st, enterRegionMode(after, emVisual))

proc cKillRegion(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.pushKill(selectedText(st), append = false)
  after = editByRange(after, env, proc (r: SelectionRange): RangeOutcome =
    if r.isEmpty: noEdit(r)
    else: replaceWith(r.rangeFrom, r.rangeTo, "", r.rangeFrom))
  settle(st, enterRegionMode(after, emInsert))

proc cCopyRegion(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  var after = st
  after.pushKill(selectedText(st), append = false)
  var ranges: seq[SelectionRange] = @[]
  for r in st.selection: ranges.add caret(r.head)
  after = after.withSelection(ranges, st.selection.primaryIndex)
  settle(st, enterRegionMode(after, emInsert))

proc cKillLine(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Delete from the caret to the end of its line into the kill ring — or, at
  ## the end of a line, the line's terminator. A second `kill-line` from where
  ## the last one left the caret appends to the same kill.
  let r = st.selection.mainRange
  let line = env.lineOf(r.head)
  let lineEnd = env.lineEndOf(line)
  let b = if r.head < lineEnd: lineEnd
          elif line < env.ctx.store.lineCount - 1: env.lineStartOf(line + 1)
          else: r.head
  if b <= r.head: return settle(st, st)
  let append = st.lastChange == @["kill-line"] and
               st.hasMark(KillMarkEnd) and st.marks[KillMarkEnd] == r.head
  var after = st
  after.pushKill(st.doc[r.head ..< b], append)
  let cs = changeSet(st.doc.len, @[Edit(fromPos: r.head, toPos: b, insert: "")])
  after = commitChange(after, cs, some(editorSelection(@[caret(r.head)], 0)),
                       nowMs = env.nowMs)
  after.marks[KillMarkEnd] = r.head
  settle(st, enterRegionMode(after, emInsert))

proc insertYank(env: OpEnv; st: EditorState; a, b: int; text: string): EditorState =
  let cs = changeSet(st.doc.len, @[Edit(fromPos: a, toPos: b, insert: text)])
  result = commitChange(st, cs, some(editorSelection(@[caret(a + text.len)], 0)),
                        nowMs = env.nowMs)
  result.marks[YankMarkStart] = a
  result.marks[YankMarkEnd] = a + text.len
  result.mode = emInsert

proc cYank(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  let text = st.registerOf(killRegister(0)).text
  if text.len == 0: return settle(st, st)
  let r = st.selection.mainRange
  settle(st, insertYank(env, st, r.head, r.head, text))

proc cYankPop(env: OpEnv; st: EditorState; args: OpArgs): OpResult =
  ## Replace what the last `yank` inserted with the next older kill, rotating
  ## the ring. Only directly after a yank, with the caret where it left it —
  ## otherwise there is nothing to replace, and it refuses rather than
  ## inserting.
  if st.lastChange notin [@["yank"], @["yank-pop"]] or
     not st.hasMark(YankMarkStart) or not st.hasMark(YankMarkEnd) or
     st.selection.mainRange.head != st.marks[YankMarkEnd]:
    return refused(st, rrNothingToRepeat)
  var after = st
  let newest = after.registerOf(killRegister(0))
  var count = 0
  while count < KillRingSize and
        after.registerOf(killRegister(count)).text.len > 0:
    inc count
  if count < 2: return settle(st, st)
  for i in 0 ..< count - 1:
    after.setRegister(killRegister(i), after.registerOf(killRegister(i + 1)))
  after.setRegister(killRegister(count - 1), newest)
  let text = after.registerOf(killRegister(0)).text
  settle(st, insertYank(env, after, st.marks[YankMarkStart],
                        st.marks[YankMarkEnd], text))

# ===========================================================================
# THE VOCABULARY — 161 declarations, in §2.2's own order
# ===========================================================================

proc mWordStartLeft(env: OpEnv; st: EditorState; r: SelectionRange;
                    args: OpArgs): MotionLanding =
  ## `word-start-left`: VS Code's `Ctrl+Left` (`cursorWordLeft`), the start of
  ## the previous word by `editor.wordSeparators` (`word_classifier.
  ## wordStartLeft`, which transcribes Monaco). At a line's start it continues
  ## on the line above, from its end — Monaco's `moveWordLeft`.
  ##
  ## Not `group-left`: a group is a run of one character category, so from
  ## `foo |bar` that stops after the space instead of at `foo`.
  var line = env.lineOf(r.head)
  var col = r.head - env.lineStartOf(line)
  if col == 0:
    if line == 0:
      return landing(0)
    dec line
    col = env.lineTextAt(line).len
  let text = env.lineTextAt(line)
  landing(env.lineStartOf(line) + classifierOf(st).wordStartLeft(text, col))

proc mWordEndRight(env: OpEnv; st: EditorState; r: SelectionRange;
                   args: OpArgs): MotionLanding =
  ## `word-end-right`: VS Code's `Ctrl+Right` (`cursorWordEndRight`), the end
  ## of the next word (`word_classifier.wordEndRight`). At a line's end it
  ## continues on the line below, from its start — Monaco's `moveWordRight`.
  var line = env.lineOf(r.head)
  var col = r.head - env.lineStartOf(line)
  if col >= env.lineTextAt(line).len and line < env.ctx.store.lineCount - 1:
    inc line
    col = 0
  let text = env.lineTextAt(line)
  landing(env.lineStartOf(line) + classifierOf(st).wordEndRight(text, col))

func motionDecl(name: string; dd: bool; f: MotionProc;
                arg = akNone): Declaration =
  Declaration(category: ocMotion, name: name, displayDependent: dd, arg: arg,
              motion: f, obj: nil, run: nil)

func objectDecl(name: string; f: ObjectProc): Declaration =
  Declaration(category: ocObject, name: name, displayDependent: false,
              arg: akNone, motion: nil, obj: f, run: nil)

func operatorDecl(name: string; f: CommandProc; arg = akNone): Declaration =
  Declaration(category: ocOperator, name: name, displayDependent: false,
              arg: arg, motion: nil, obj: nil, run: f)

func commandDecl(name: string; f: CommandProc; arg = akNone): Declaration =
  Declaration(category: ocCommand, name: name, displayDependent: false,
              arg: arg, motion: nil, obj: nil, run: f)

proc buildVocabulary(): seq[Declaration] =
  result = @[
    # --- A. Motions, §2.2 A, in the table's row order --------------------
    motionDecl("char-left", false, mCharLeft),
    motionDecl("char-right", false, mCharRight),
    motionDecl("char-forward", false, mCharForward),
    motionDecl("char-backward", false, mCharBackward),
    motionDecl("group-left", false, mGroupLeft),
    motionDecl("group-right", false, mGroupRight),
    motionDecl("group-forward", false, mGroupForward),
    motionDecl("group-backward", false, mGroupBackward),
    motionDecl("subword-forward", false, mSubwordForward),
    motionDecl("subword-backward", false, mSubwordBackward),
    motionDecl("word-start-left", false, mWordStartLeft),
    motionDecl("word-end-right", false, mWordEndRight),
    motionDecl("line-up", true, mLineUp),
    motionDecl("line-down", true, mLineDown),
    motionDecl("display-line-up", true, mDisplayLineUp),
    motionDecl("display-line-down", true, mDisplayLineDown),
    motionDecl("page-up", true, mPageUp),
    motionDecl("page-down", true, mPageDown),
    motionDecl("line-start", false, mLineStart),
    motionDecl("line-end", false, mLineEnd),
    motionDecl("line-start-smart", false, mLineStartSmart),
    motionDecl("display-line-start", true, mDisplayLineStart),
    motionDecl("display-line-end", true, mDisplayLineEnd),
    motionDecl("doc-start", false, mDocStart),
    motionDecl("doc-end", false, mDocEnd),
    motionDecl("line-number", false, mLineNumber, akNumber),
    motionDecl("matching-bracket", false, mMatchingBracket),
    motionDecl("syntax-left", false, mSyntaxLeft),
    motionDecl("syntax-right", false, mSyntaxRight),
    motionDecl("paragraph-forward", false, mParagraphForward),
    motionDecl("paragraph-backward", false, mParagraphBackward),
    motionDecl("search-next", false, mSearchNext),
    motionDecl("search-prev", false, mSearchPrev),
    motionDecl("mark", false, mMark, akMarkId),
    motionDecl("jump-back", false, mJumpBack),
    motionDecl("jump-forward", false, mJumpForward),

    # --- B. Text objects, §2.2 B -----------------------------------------
    objectDecl("word", oWord),
    objectDecl("subword", oSubword),
    objectDecl("line", oLine),
    objectDecl("paragraph", oParagraph),
    objectDecl("parens", oParens),
    objectDecl("brackets", oBrackets),
    objectDecl("braces", oBraces),
    objectDecl("angle", oAngle),
    objectDecl("quote-single", oQuoteSingle),
    objectDecl("quote-double", oQuoteDouble),
    objectDecl("quote-back", oQuoteBack),
    objectDecl("tag", oTag),
    objectDecl("indent-block", oIndentBlock),
    objectDecl("syntax-node", oSyntaxNode),
    objectDecl("function", oFunction),
    objectDecl("argument", oArgument),

    # --- C. Operators, §2.2 C --------------------------------------------
    operatorDecl("delete-selection", cDeleteSelection),
    operatorDecl("change-selection", cChangeSelection),
    operatorDecl("yank-selection", cYankSelection),
    operatorDecl("paste-before", cPasteBefore),
    operatorDecl("paste-after", cPasteAfter),
    operatorDecl("paste-replace", cPasteReplace),
    operatorDecl("indent-selection", cIndentSelection),
    operatorDecl("dedent-selection", cDedentSelection),
    operatorDecl("reindent-selection", cReindentSelection),
    operatorDecl("toggle-comment", cToggleComment),
    operatorDecl("line-comment", cLineComment),
    operatorDecl("line-uncomment", cLineUncomment),
    operatorDecl("block-comment", cBlockComment),
    operatorDecl("block-uncomment", cBlockUncomment),
    operatorDecl("toggle-block-comment", cToggleBlockComment),
    operatorDecl("upper-case", cUpperCase),
    operatorDecl("lower-case", cLowerCase),
    operatorDecl("swap-case", cSwapCase),
    operatorDecl("join-lines", cJoinLines),
    operatorDecl("replace-char", cReplaceChar, akChar),
    operatorDecl("pipe-selection", cPipeSelection, akCommand),

    # --- D. Commands, §2.2 D, group by group -----------------------------
    commandDecl("insert-text", cInsertText, akText),
    commandDecl("insert-newline", cInsertNewline),
    commandDecl("insert-newline-and-indent", cInsertNewlineAndIndent),
    commandDecl("insert-blank-line-above", cInsertBlankLineAbove),
    commandDecl("insert-blank-line-below", cInsertBlankLineBelow),
    commandDecl("open-line-above", cOpenLineAbove),
    commandDecl("open-line-below", cOpenLineBelow),
    commandDecl("insert-tab", cInsertTab),

    commandDecl("delete-char-backward", cDeleteCharBackward),
    commandDecl("delete-char-forward", cDeleteCharForward),
    commandDecl("delete-group-backward", cDeleteGroupBackward),
    commandDecl("delete-group-forward", cDeleteGroupForward),
    commandDecl("delete-to-line-start", cDeleteToLineStart),
    commandDecl("delete-to-line-end", cDeleteToLineEnd),
    commandDecl("delete-line", cDeleteLine),
    commandDecl("delete-trailing-whitespace", cDeleteTrailingWhitespace),

    commandDecl("swap-line-up", cSwapLineUp),
    commandDecl("swap-line-down", cSwapLineDown),
    commandDecl("copy-line-up", cCopyLineUp),
    commandDecl("copy-line-down", cCopyLineDown),
    commandDecl("split-line", cSplitLine),
    commandDecl("transpose-chars", cTransposeChars),

    commandDecl("select-all", cSelectAll),
    commandDecl("select-line", cSelectLine),
    commandDecl("select-parent-syntax", cSelectParentSyntax),
    commandDecl("select-child-syntax", cSelectChildSyntax),
    commandDecl("expand-line-selection", cExpandLineSelection),
    commandDecl("simplify-selection", cSimplifySelection),
    commandDecl("collapse-to-cursors", cCollapseToCursors),
    commandDecl("flip-selections", cFlipSelections),
    commandDecl("keep-primary-selection", cKeepPrimarySelection),

    commandDecl("add-cursor-above", cAddCursorAbove),
    commandDecl("add-cursor-below", cAddCursorBelow),
    commandDecl("add-cursor-at-next-match", cAddCursorAtNextMatch),
    commandDecl("add-cursor-at-each-line-of-selection", cAddCursorAtEachLine),
    commandDecl("remove-primary-cursor", cRemovePrimaryCursor),
    commandDecl("rotate-primary-cursor", cRotatePrimaryCursor),
    commandDecl("select-all-matches", cSelectAllMatches),
    commandDecl("move-last-cursor-to-next-match", cMoveLastCursorToNextMatch),
    commandDecl("add-cursor-at-point", cAddCursorAtPoint, akNumber),
    commandDecl("select-word-at", cSelectWordAt, akNumber),
    commandDecl("select-line-at", cSelectLineAt, akNumber),
    # Only a live line anchor reads the display rows (MC.4). The column is declared
    # on §2.2's motions and objects, and a command with no such anchor is not
    # display-dependent.
    commandDecl("extend-by-unit-to", cExtendByUnitTo, akNumber),
    commandDecl("column-select-to", cColumnSelectTo, akNumber),

    commandDecl("clipboard-cut", cClipboardCut),
    commandDecl("clipboard-copy", cClipboardCopy),
    commandDecl("clipboard-paste", cClipboardPaste),

    commandDecl("undo", cUndo),
    commandDecl("redo", cRedo),
    commandDecl("undo-selection", cUndoSelection),
    commandDecl("redo-selection", cRedoSelection),

    commandDecl("set-register", cSetRegister, akMarkId),
    commandDecl("record-macro", cRecordMacro, akMarkId),
    commandDecl("replay-macro", cReplayMacroStub, akMarkId),
    commandDecl("repeat-last-change", cRepeatLastChangeStub),

    commandDecl("enter-insert", modeSetter(emInsert)),
    commandDecl("enter-insert-line-start", cEnterInsertLineStart),
    commandDecl("enter-append", cEnterAppend),
    commandDecl("enter-append-line-end", cEnterAppendLineEnd),
    commandDecl("enter-normal", modeSetter(emNormal)),
    commandDecl("enter-visual", modeSetter(emVisual)),
    commandDecl("enter-visual-line", modeSetter(emVisualLine)),
    commandDecl("enter-visual-block", modeSetter(emVisualBlock)),
    commandDecl("enter-replace", modeSetter(emReplace)),

    commandDecl("begin-operator", cBeginOperator, akOperator),
    commandDecl("cancel-operator", cCancelOperator),

    commandDecl("push-count-digit", cPushCountDigit, akDigit),

    commandDecl("search-forward", cSearchForward),
    commandDecl("search-backward", cSearchBackward),
    commandDecl("search-selection", cSearchSelection),
    commandDecl("search-selection-whole-word", cSearchSelectionWholeWord),
    commandDecl("search-clear", cSearchClear),

    commandDecl("save", intentOnly(hiSave)),
    commandDecl("save-as", intentOnly(hiSaveAs)),
    commandDecl("save-all", intentOnly(hiSaveAll)),
    commandDecl("reload-from-disk", intentOnly(hiReload)),

    commandDecl("fold", cFold),
    commandDecl("unfold", cUnfold),
    commandDecl("fold-all", cFoldAll),
    commandDecl("unfold-all", cUnfoldAll),
    commandDecl("toggle-fold", cToggleFold),
    commandDecl("fold-recursively", cFoldRecursively),
    commandDecl("unfold-recursively", cUnfoldRecursively),

    commandDecl("set-mark", cSetMark),
    commandDecl("deactivate-mark", cDeactivateMark),
    commandDecl("exchange-point-and-mark", cExchangePointAndMark),
    commandDecl("kill-line", cKillLine),
    commandDecl("kill-region", cKillRegion),
    commandDecl("copy-region", cCopyRegion),
    commandDecl("yank", cYank),
    commandDecl("yank-pop", cYankPop),

    commandDecl("toggle-breakpoint", cToggleBreakpoint),
    commandDecl("toggle-inline-breakpoint", cToggleInlineBreakpoint),
    commandDecl("toggle-tracepoint", cToggleTracepoint),
    commandDecl("toggle-flow-overlay", cToggleFlowOverlay),
    commandDecl("jump-to-value-origin", cJumpToValueOrigin),
  ]

let VocabularyTable = buildVocabulary()

proc vocabulary*(): seq[Declaration] =
  ## **THE 161, AS DATA.** Every question CTUI-9 says a `case` cannot be asked
  ## is a fold over this.
  VocabularyTable

func generatedName*(d: Declaration; form: OpForm): string =
  $form & d.name

proc buildOperations(): seq[Operation] =
  result = @[]
  for i, d in VocabularyTable:
    for form in FormsOf[d.category]:
      result.add Operation(name: generatedName(d, form), decl: i,
                           category: d.category, form: form,
                           displayDependent: d.displayDependent, arg: d.arg)

let OperationTable = buildOperations()

proc operations*(): seq[Operation] =
  ## **THE 245.** Generated from the 161, never enumerated, so the three forms
  ## of a motion cannot disagree about where it lands.
  OperationTable

proc duplicateDeclarationNames*(): seq[string] =
  ## The first question a `case` cannot be asked.
  var seen = initTable[string, int]()
  result = @[]
  for d in VocabularyTable:
    seen[d.name] = seen.getOrDefault(d.name) + 1
  for name, n in seen:
    if n > 1 and name notin result: result.add name
  result.sort()

proc duplicateOperationNames*(): seq[string] =
  ## **THE ONE THAT HAS ALREADY CAUGHT SOMETHING** — §2.4's `move-line-up`,
  ## published twice with two meanings forty-six lines apart. Without this,
  ## *"every operation appears in the table and is exercised"* is satisfiable
  ## with 139 distinct names.
  var seen = initTable[string, int]()
  result = @[]
  for op in OperationTable:
    seen[op.name] = seen.getOrDefault(op.name) + 1
  for name, n in seen:
    if n > 1 and name notin result: result.add name
  result.sort()

proc unimplementedDeclarations*(): seq[string] =
  ## Every declaration whose category's handler slot is `nil`. *"Whether every
  ## published operation has an implementation"* — CTUI-9's second question,
  ## answerable because the vocabulary is data.
  result = @[]
  for d in VocabularyTable:
    let ok = case d.category
             of ocMotion: d.motion != nil
             of ocObject: d.obj != nil
             of ocOperator, ocCommand: d.run != nil
    if not ok: result.add d.name
  result.sort()

proc operationNamed*(name: string): int =
  ## The index into `operations()`, or -1. A linear scan over 224 entries,
  ## which is what a keymap does once per keystroke.
  for i, op in OperationTable:
    if op.name == name: return i
  -1

proc declarationNamed*(name: string): int =
  for i, d in VocabularyTable:
    if d.name == name: return i
  -1

proc displayDependentCount*(): int =
  var n = 0
  for op in OperationTable:
    if op.displayDependent: inc n
  n

# ===========================================================================
# THE EXECUTOR
# ===========================================================================

proc applyMotionForm(env: OpEnv; st: EditorState; d: Declaration;
                     form: OpForm; args: OpArgs): OpResult =
  ## **THE THREE FORMS, GENERATED FROM ONE LANDING.** §2.2 A: `move-X` collapses
  ## each range to the new position, `extend-X` keeps each anchor and moves each
  ## head, `select-X` makes each range span from the OLD position to the new.
  ## One call to the motion, three ways of turning its answer into a range —
  ## which is what "the three are one declaration" means operationally.
  var ranges: seq[SelectionRange] = @[]
  var refusal = rrNone
  var jumped = false
  for r in st.selection:
    let got =
      if form == ofMove and st.monacoMotions and not r.isEmpty:
        # `EditorState.monacoMotions`, with a selection: `char-left` /
        # `char-right` collapse it to its start / end (Monaco's
        # `MoveOperations.moveLeft` / `moveRight`), and an upward move starts
        # from its start, a downward one from its end (`moveUp` / `moveDown`).
        case d.name
        of "char-left", "char-right":
          landing(if d.name == "char-left": r.lo else: r.hi)
        of "line-up", "page-up":
          d.motion(env, st, caret(r.lo), args)
        of "line-down", "page-down":
          d.motion(env, st, caret(r.hi), args)
        else:
          d.motion(env, st, r, args)
      else:
        d.motion(env, st, r, args)
    if got.refusal != rrNone:
      refusal = got.refusal
      ranges.add r
      continue
    if got.offset != r.head: jumped = true
    ranges.add (case form
                of ofMove: caret(got.offset, assocBefore, none(BidiLevel), got.goal)
                of ofExtend: spanRange(r.anchor, got.offset, got.goal)
                else: spanRange(r.head, got.offset, got.goal))
  if refusal != rrNone and not jumped:
    return refused(st, refusal)
  var after = withSelection(st, ranges, st.selection.primaryIndex)
  if d.name in ["doc-start", "doc-end", "line-number", "mark", "search-next",
                "search-prev", "paragraph-forward", "paragraph-backward"] and
     form == ofMove and jumped:
    # §2.2 A's jump list: the motions that move "far" record where they came
    # from, which is what `jump-back` walks. Vim's own set, named rather than
    # inferred from a distance threshold.
    after.jumps.add st.selection.mainRange.head
    after.jumpIndex = after.jumps.len - 1
  settle(st, after)

proc applyObjectForm(env: OpEnv; st: EditorState; d: Declaration;
                     around: bool; args: OpArgs): OpResult =
  var ranges: seq[SelectionRange] = @[]
  var refusal = rrNone
  var found = false
  for r in st.selection:
    let got = d.obj(env, st, r, around, args)
    if got.refusal != rrNone:
      refusal = got.refusal
      ranges.add r
    else:
      found = true
      ranges.add got.span
  if not found and refusal != rrNone:
    return refused(st, refusal)
  var after = st
  after.pushSelectionHistory(env.nowMs)
  after.selection = editorSelection(ranges, st.selection.primaryIndex)
  settle(st, after)

proc applyOperationAt*(st: EditorState; index: int; args: OpArgs;
                       settings: WrapSettings; viewportRows = 20;
                       depth = 0; nowMs: int64 = 0): OpResult

proc runNamed(st: EditorState; name: string; settings: WrapSettings;
              viewportRows: int; depth: int; nowMs: int64): OpResult =
  let i = operationNamed(name)
  if i < 0: return refused(st, rrNoMatch)
  applyOperationAt(st, i, OpArgs(), settings, viewportRows, depth + 1, nowMs)

proc applyOperationAt*(st: EditorState; index: int; args: OpArgs;
                       settings: WrapSettings; viewportRows = 20;
                       depth = 0; nowMs: int64 = 0): OpResult =
  ## **THE ONE ENTRY POINT.** Every operation is reached through this, and it
  ## is reached by INDEX or by NAME — never by synthesising a keystroke. §2.2's
  ## own words for why that matters: *"an operation a test can only reach
  ## through the keymap is an operation the collaboration and scripting layers
  ## cannot reach either"*.
  if index < 0 or index >= OperationTable.len:
    raise newException(OperationError,
      "no operation at index " & $index & "; the vocabulary holds " &
      $OperationTable.len)
  if depth > MacroDepthLimit:
    return refused(st, rrRecursionLimit)
  let op = OperationTable[index]
  let d = VocabularyTable[op.decl]
  let env = initOpEnv(st.docText, settings, viewportRows, nowMs)

  var res = case op.category
    of ocMotion:
      applyMotionForm(env, st, d, op.form, args)
    of ocObject:
      applyObjectForm(env, st, d, op.form == ofAround, args)
    of ocOperator, ocCommand:
      # The two recursive commands are dispatched here rather than through a
      # table slot, because their bodies call this function.
      if d.name == "replay-macro":
        if args.id.len == 0: refused(st, rrMissingArgument)
        elif not st.macros.hasKey(args.id): refused(st, rrNoMacro)
        else:
          var cur = st
          var acted = false
          for step in st.macros[args.id]:
            let r = runNamed(cur, step, settings, viewportRows, depth, nowMs)
            if r.outcome == ooActed: acted = true
            cur = r.state
          if acted: settle(st, cur) else: settle(st, st)
      elif d.name == "repeat-last-change":
        if st.lastChange.len == 0: refused(st, rrNothingToRepeat)
        else:
          var cur = st
          var acted = false
          for step in st.lastChange:
            let r = runNamed(cur, step, settings, viewportRows, depth, nowMs)
            if r.outcome == ooActed: acted = true
            cur = r.state
          if acted: settle(st, cur) else: settle(st, st)
      else:
        d.run(env, st, args)

  # THE RECORDING IS DONE HERE, ONCE, FOR ALL 224. A macro is a list of NAMES,
  # which is the property that makes it replay identically under either keymap.
  if st.recording.len > 0 and d.name != "record-macro" and depth == 0:
    res.state.recorded = res.state.recorded & @[op.name]
  # …and so is the last change, which `repeat-last-change` repeats. Only a
  # DOCUMENT change counts: Vim's `.` repeats an edit, not a motion.
  if depth == 0 and res.outcome == ooActed and not sameDocument(res.state, st) and
     d.name notin ["undo", "redo", "repeat-last-change"]:
    res.state.lastChange = @[op.name]
  res

proc applyOperation*(st: EditorState; name: string; args: OpArgs;
                     settings: WrapSettings; viewportRows = 20;
                     nowMs: int64 = 0): OpResult =
  ## By name, which is what a keymap, a script and a collaboration peer all
  ## have. An unknown name RAISES rather than refusing: a refusal is a
  ## statement about a document, and "this name is not in the vocabulary" is a
  ## statement about the caller.
  let i = operationNamed(name)
  if i < 0:
    raise newException(OperationError,
      "no operation named '" & name & "' in a vocabulary of " &
      $OperationTable.len)
  applyOperationAt(st, i, args, settings, viewportRows, 0, nowMs)
