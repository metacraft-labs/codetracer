## test_editor_vocabulary_laws.nim — PLAT-30's executable half: the 224
## operations driven against the corpus, display-dependence as a two-sided
## equality, and `FUZZ-8`.
##
## =========================================================================
## WHAT EACH OF THE THREE SWEEPS CAN CATCH THAT THE OTHERS CANNOT
## =========================================================================
##
##   1. **The operation sweep** — 224 cases, one per generated operation, each
##      run against all eighteen scenario documents. It catches an operation
##      that does nothing, an operation that does the WRONG thing (every case
##      carries a witness the scenario declared, not a "something changed"),
##      and a form that disagrees with its siblings.
##   2. **The display sweep** — 224 cases, the same operations at two wrap
##      columns, asking a DIFFERENT question: does the answer move when the
##      wrap column does? 24 must, 200 must not. One direction alone is
##      satisfied by declaring everything dependent.
##   3. **`FUZZ-8`** — 9 cases, one per corpus class, over random operation
##      sequences with adversarial arguments. It is the only check that grades
##      all 224 at once, and the only one that can see an operation that
##      raises on an input nobody wrote down. A failing case prints its
##      stream beside the smallest reduction of it that still fails (§4.5).
##
## =========================================================================
## EVERY OPERATION IS DRIVEN DIRECTLY, AND THAT IS NOT A CONVENIENCE
## =========================================================================
##
## PLAT-30's own words: *"An operation a test can only reach through the keymap
## is an operation the collaboration and scripting layers cannot reach either —
## so this is not a testing convenience, it is the reachability property
## asserted by construction."* Nothing below synthesises a keystroke. There is
## one call, `operations.applyOperationAt`, reached by index and by name.
##
## =========================================================================
## THE WRAP-COLUMN PAIR IS MEASURED, NOT CHOSEN
## =========================================================================
##
## §2.3 says *"two different wrap columns"* and stops there, and which two is
## the whole of whether the positive half of the equality is a statement. Three
## pairs, re-measured over this population on 2026-09-19 by driving all 224
## operations at each pair with the `displayCaret` landmark RE-SEARCHED against
## the pair under test — which is what a suite committed to that pair would
## actually have been, since the landmark is declared in the generator:
##
##     | pair      | display-dependent operations that NEVER differ |
##     |-----------|-----------------------------------------------|
##     | 8 / 64    | 0                                              |
##     | 12 / 200  | 0                                              |
##     | 16 / 40   | 9                                              |
##
## At `16/40` the six `line-up` / `line-down` operations and the three
## `display-line-end` ones agree at both columns on all eighteen documents. A
## suite on that pair would have reported nine green cases that had asserted
## nothing about display-dependence at all: §34, in the PARAMETERS rather than
## in the documents. The committed pair is `8 / 64`, and what the measurement
## shows is that it is not vacuous — NOT that it is the only pair that is not.
##
## **THIS TABLE READ `12` AGAINST BOTH `12/200` AND `16/40` WHEN THIS FILE
## FIRST LANDED, AND THE FIGURE WAS NEVER TAKEN.** Its own attribution refuted
## it: it named *"the six `display-line-start` ones"*, and the 24
## display-dependent operations are 8 motions in 3 generated forms each, so one
## motion contributes three and 6 + 6 is not a number this population can
## produce. Nothing here asserts these figures — the COMMITTED pair's
## consequence is asserted (24 differ, 200 do not, both equalities, both green),
## which is exactly why a wrong number about the rejected pairs survived every
## gate this milestone built. Verification-Harness-Traps §36b is that finding.
## Holding the landmark fixed at the committed `8/64` search instead of
## re-searching it gives 3 at `12/200` and 9 at `16/40`; neither reading is 12.
##
## ## No mocks
##
## The corpus is bytes on disk, `staticRead` at compile time; the operations
## are the shipped ones; the wrap cache is `wrap.nim`'s. Nothing is
## substituted.
##
## ## Templates, not procs, for anything that calls `check`
## Verification-Harness-Traps §29: `unittest.check` inside a plain `proc` sets
## a GLOBAL, and the test then reports `[OK]` with the failed comparison
## printed above it. Every `check` below is in a `test` body or in a template.

import std/[algorithm, options, sequtils, strutils, tables, unicode, unittest]
import ../../../../common/assertion_tally

import isonim_tui/text/width as widthMod

import ../generators/vocabulary_generator

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a static assertion count when a suite dies before printing.
const ExpectedAssertions = 10229
  ## **+120 ON 2026-12-10 (§4.5)**: the FUZZ-8 shrinker's suite — each class's
  ## recorded stream replaying as its drawing run (45), the candidates'
  ## contract (20), and three planted properties with known minima (34, 6,
  ## 15). The nine FUZZ-8 cells assert what they asserted before.
  ## **+222 ON 2026-11-29**: two motion declarations joined (`word-start-left`,
  ## `word-end-right`), six operations swept by every law.
  ## **+37 ON 2026-10-24 (PLAT-70 Part C)**: one declaration joined the
  ## vocabulary (`search-selection-whole-word`), the ~37 checks per operation
  ## the +703 below measured for nineteen.
  ## **+703 ON 2026-10-11 (PLAT-68)**: nineteen declarations joined the
  ## vocabulary (CUA's and Emacs's — the clipboard, the mark and the kill
  ## ring, the match commands, recursive folding, `toggle-block-comment`),
  ## each swept by the same per-document cases as the other 226 operations —
  ## 37 assertions apiece.
  ##
  ## **+144 ON 2026-09-19**, and they are one case: PLAT-31's §36a repair —
  ## the marks and the jump list mapped through the change set instead of
  ## clamped — had NO case that could see it removed. The arm re-aimed onto
  ## those two loops came back SURVIVED over 660 green cases, which is §36's
  ## *'the repair is to the ASSERTION, never to the killer'* found by a
  ## needle that moved rather than by a reviewer.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  WrapA = DisplayWrapA
  WrapB = DisplayWrapB
    ## The measured pair, read from the generator rather than re-spelled: the
    ## `displayCaret` landmark is SEARCHED against these two columns, and a
    ## suite that swept at a different pair would be asserting at a pair its
    ## own population was not built for. See the header.
  ViewportRows = 4
    ## `page-up` / `page-down`'s parameter. Small, so a page is smaller than
    ## the scenario documents and both directions have somewhere to go.

  ExpectedOperations = 257
    ## 245 until PLAT-70 Part C added `search-selection-whole-word`; +6, the
    ## three forms of `word-start-left` and `word-end-right`.
  ExpectedDeclarations = 169
  ExpectedDisplayDependent = 24
  ExpectedDisplayIndependent = 233
  ExpectedScenarioDocs = 18
  ExpectedCorpusClasses = 9

  DisplayDependentNames = [
    ## **THE SECOND SWEEP'S POSITIVE CASES, ASSERTED BY NAME.** 200 of the 224
    ## are negative controls there — which is admissible, and is the same
    ## argument corpus class 9 and `LAW-C5`'s negative half rest on — but it
    ## means the positive cases are only these, and a list this short is one
    ## that has to be written down rather than counted.
    "move-line-up", "extend-line-up", "select-line-up",
    "move-line-down", "extend-line-down", "select-line-down",
    "move-display-line-up", "extend-display-line-up", "select-display-line-up",
    "move-display-line-down", "extend-display-line-down", "select-display-line-down",
    "move-page-up", "extend-page-up", "select-page-up",
    "move-page-down", "extend-page-down", "select-page-down",
    "move-display-line-start", "extend-display-line-start", "select-display-line-start",
    "move-display-line-end", "extend-display-line-end", "select-display-line-end",
  ]

  FuzzStepsPerClass = 240
  FuzzSeed = 0x30A7C0DE'u32

let
  docs = scenarioDocs()
  specs = scenarioSpecs()
  ops = operations()
  vocab = vocabulary()

# ===========================================================================
# MEASUREMENT HELPERS — none of them calls the code under test
# ===========================================================================

proc clusterCount(s: string): int =
  for _ in graphemeClusters(s): inc result

proc boundariesOf(s: string): seq[int] =
  clusterBoundariesOfText(s)

proc lineCountOf(s: string): int =
  s.count('\n') + 1

proc lineIndexOf(s: string; offset: int): int =
  for i in 0 ..< min(offset, s.len):
    if s[i] == '\n': inc result

proc lineStartOffset(s: string; line: int): int =
  var seen = 0
  if line == 0: return 0
  for i in 0 ..< s.len:
    if s[i] == '\n':
      inc seen
      if seen == line: return i + 1
  s.len

proc lineEndOffset(s: string; line: int): int =
  let a = lineStartOffset(s, line)
  var i = a
  while i < s.len and s[i] != '\n': inc i
  # Back to a cluster boundary — a CRLF line's `\n`-delimited end sits INSIDE
  # a cluster (PLAT-26's finding), and the model lands on the boundary.
  let bs = boundariesOf(s)
  var lo = a
  for b in bs:
    if b <= i: lo = b else: break
  lo

proc displayPosOf(doc: string; offset: int; col: int): DisplayPos =
  let settings = wrapSettings(col)
  let cache = initWrapCache(doc, settings)
  cache.toDisplay(toTextStore(doc).posOf(offset))

proc lastColumnAtRow(doc: string; row: int; col: int): int =
  let cache = initWrapCache(doc, wrapSettings(col))
  cache.lastColumnOf(row)

proc selectionBytes(sel: EditorSelection): int =
  for r in sel: result += r.byteLen

proc touchedLineCount(doc: string; sel: EditorSelection): int =
  var seen: seq[int] = @[]
  for r in sel:
    let a = lineIndexOf(doc, r.rangeFrom)
    let b = lineIndexOf(doc, max(r.rangeTo - 1, r.rangeFrom))
    for line in a .. b:
      if line notin seen: seen.add line
  seen.len

proc commentedLines(doc: string; sel: EditorSelection; token: string): int =
  var seen: seq[int] = @[]
  for r in sel:
    let a = lineIndexOf(doc, r.rangeFrom)
    let b = lineIndexOf(doc, max(r.rangeTo - 1, r.rangeFrom))
    for line in a .. b:
      if line notin seen: seen.add line
  for line in seen:
    let s = doc[lineStartOffset(doc, line) ..< lineEndOffset(doc, line)]
    if s.strip().startsWith(token): inc result

# ===========================================================================
# THE WITNESS — the scenario's declared expectations, checked
# ===========================================================================

proc witnessFailures(sc: Scenario; op: Operation; res: OpResult;
                     innerRes: Option[OpResult]): seq[string] =
  ## Every failure as a sentence. **No `check` in here** (§29); the caller
  ## asserts `result.len == 0` and prints the sentences as checkpoints.
  result = @[]
  let before = sc.state
  let after = res.state
  let bDoc = before.doc
  let aDoc = after.doc
  let oldHead = before.selection.mainRange.head
  let newHead = after.selection.mainRange.head
  let checks = sc.spec.checks
  template fail(msg: string) = result.add sc.doc.id & " / " & op.name & ": " & msg

  # --- the three FORMS, generated from one declaration ------------------
  if op.category == ocMotion:
    case op.form
    of ofMove:
      if not after.selection.mainRange.isEmpty:
        fail "the `move-` form must collapse each range to the new position"
    of ofExtend:
      if after.selection.mainRange.anchor != before.selection.mainRange.anchor:
        fail "the `extend-` form must keep the anchor: " &
          $before.selection.mainRange.anchor & " -> " &
          $after.selection.mainRange.anchor
    of ofSelect:
      if after.selection.mainRange.anchor != oldHead:
        fail "the `select-` form must span from the OLD position: anchor " &
          $after.selection.mainRange.anchor & " want " & $oldHead
    else: discard

  for c in checks:
    case c
    of ckMovedBack:
      if newHead >= oldHead: fail "head did not move back: " & $oldHead & " -> " & $newHead
    of ckMovedFwd:
      if newHead <= oldHead: fail "head did not move forward: " & $oldHead & " -> " & $newHead
    of ckOneCluster:
      let bs = boundariesOf(bDoc)
      let i = bs.find(oldHead)
      let j = bs.find(newHead)
      if i < 0 or j < 0 or abs(i - j) != 1:
        fail "not exactly one cluster step: boundary " & $i & " -> " & $j
    of ckOnClusterBoundary:
      if newHead notin boundariesOf(aDoc):
        fail "landed inside a grapheme cluster at " & $newHead
    of ckLineUp:
      if lineIndexOf(aDoc, newHead) != lineIndexOf(bDoc, oldHead) - 1:
        fail "logical line did not decrease by one"
    of ckLineDown:
      if lineIndexOf(aDoc, newHead) != lineIndexOf(bDoc, oldHead) + 1:
        fail "logical line did not increase by one"
    of ckRowUp:
      if displayPosOf(aDoc, newHead, WrapA).row >=
         displayPosOf(bDoc, oldHead, WrapA).row:
        fail "display row did not decrease"
    of ckRowDown:
      if displayPosOf(aDoc, newHead, WrapA).row <=
         displayPosOf(bDoc, oldHead, WrapA).row:
        fail "display row did not increase"
    of ckAtLineStart:
      if newHead != lineStartOffset(aDoc, lineIndexOf(aDoc, newHead)):
        fail "not at the line's first offset"
    of ckAtLineEnd:
      if newHead != lineEndOffset(aDoc, lineIndexOf(aDoc, newHead)):
        fail "not at the line's last offset"
    of ckAtLandmark:
      let want = landmarkOf(sc.doc, sc.spec.landmark, before)
      if newHead != want:
        fail "landed at " & $newHead & ", the scenario's landmark is " & $want
    of ckAtMatch:
      let n = sc.doc.marks.needle
      if newHead + n.len > aDoc.len or aDoc[newHead ..< newHead + n.len] != n:
        fail "the bytes at the landing are not the search pattern"
    of ckRowCol0:
      if displayPosOf(aDoc, newHead, WrapA).column != 0:
        fail "display column is not 0"
    of ckRowColEnd:
      let d = displayPosOf(aDoc, newHead, WrapA)
      if d.column != lastColumnAtRow(aDoc, d.row, WrapA):
        fail "display column is not the row's last"
    of ckSpanContainsCaret:
      let r = after.selection.mainRange
      if not (r.rangeFrom <= oldHead and oldHead <= r.rangeTo):
        fail "the object does not contain the caret it was taken at"
    of ckAroundContainsInner:
      if op.form == ofAround and innerRes.isSome:
        let a = after.selection.mainRange
        let i = innerRes.get.state.selection.mainRange
        if not (a.rangeFrom <= i.rangeFrom and a.rangeTo >= i.rangeTo and
                a.byteLen > i.byteLen):
          fail "`around` does not strictly contain `inner`: " & $a & " vs " & $i
    of ckDelimiters:
      if op.form == ofAround and sc.spec.delimiters.len == 2:
        let r = after.selection.mainRange
        if r.rangeFrom >= aDoc.len or r.rangeTo > aDoc.len or r.byteLen < 2 or
           aDoc[r.rangeFrom] != sc.spec.delimiters[0] or
           aDoc[r.rangeTo - 1] != sc.spec.delimiters[1]:
          fail "`around` is not delimited by '" & sc.spec.delimiters & "'"
    of ckDocChanged:
      if aDoc == bDoc: fail "the document did not change"
    of ckDocGrew:
      if aDoc.len <= bDoc.len: fail "the document did not grow"
    of ckDocShrank:
      if aDoc.len >= bDoc.len: fail "the document did not shrink"
    of ckDocMinusSelection:
      let want = bDoc.len - selectionBytes(before.selection)
      if aDoc.len != want:
        fail "document is " & $aDoc.len & " bytes, want " & $want
    of ckSelectionChanged:
      if after.selection == before.selection: fail "the selection did not change"
    of ckModeInsert:
      if after.mode != emInsert: fail "mode is " & $after.mode & ", want insert"
    of ckModeChanged:
      if after.mode == before.mode: fail "the mode did not change"
    of ckRegisterContent:
      if after.registerOf(after.activeRegister).text ==
         before.registerOf(before.activeRegister).text:
        fail "the active register's content did not change"
    of ckActiveRegister:
      if after.activeRegister == before.activeRegister:
        fail "the active register did not change"
    of ckUndoGrew:
      # PLAT-32: a DEPTH over the event branch, not a stack length. The two are
      # not the same number — `undoDepth` subtracts a leading selection-only
      # event, because one of those is not an undoable step — and reading the
      # raw `done.len` would count a selection record as an edit.
      if after.history.undoDepth <= before.history.undoDepth:
        fail "the undo branch did not grow"
    of ckRedoGrew:
      if after.history.redoDepth <= before.history.redoDepth:
        fail "the redo branch did not grow"
    of ckSearchChanged:
      if after.search == before.search: fail "the search state did not change"
    of ckFoldChanged:
      if after.folded == before.folded: fail "the fold set did not change"
    of ckMarkerChanged:
      if after.breakpoints == before.breakpoints and
         after.tracepoints == before.tracepoints and
         after.flowOverlay == before.flowOverlay:
        fail "no debugger marker changed"
    of ckIntent:
      if res.intents.len == 0: fail "no host intent was emitted"
    of ckCountChanged:
      if after.count == before.count: fail "the count did not change"
    of ckMacroChanged:
      if after.recording == before.recording and after.macros == before.macros:
        fail "neither the recording nor the macro table changed"
    of ckOperatorChanged:
      if after.pendingOperator == before.pendingOperator:
        fail "the pending operator did not change"
    of ckLineCountUp:
      if lineCountOf(aDoc) <= lineCountOf(bDoc): fail "the line count did not rise"
    of ckLineCountDown:
      if lineCountOf(aDoc) >= lineCountOf(bDoc): fail "the line count did not fall"
    of ckClusterMinusOne:
      if clusterCount(aDoc) != clusterCount(bDoc) - 1:
        fail "cluster count " & $clusterCount(bDoc) & " -> " &
          $clusterCount(aDoc) & ", want exactly one fewer"
    of ckBytesPermuted:
      # **NOT "the cluster count is unchanged", WHICH IS FALSE.** Transposing
      # two grapheme clusters can RE-SEGMENT: swapping a ZWJ family with the
      # cluster before it puts a joiner next to a different base, and the
      # count moves. Measured on `c1-zwj-short`. What IS invariant is the
      # BYTE MULTISET, and that is the witness — strictly stronger than "the
      # document changed" and true of a transposition and of nothing else the
      # vocabulary does.
      var b0 = toSeq(bDoc.items)
      var a0 = toSeq(aDoc.items)
      b0.sort()
      a0.sort()
      if b0 != a0:
        fail "the bytes are not a permutation of the originals"
    of ckRangeCountUp:
      if after.selection.rangeCount <= before.selection.rangeCount:
        fail "the cursor count did not rise"
    of ckRangeCountDown:
      if after.selection.rangeCount >= before.selection.rangeCount:
        fail "the cursor count did not fall"
    of ckPrimaryMoved:
      if after.selection.primaryIndex == before.selection.primaryIndex:
        fail "the primary index did not move"
    of ckUpperCased:
      let r = after.selection.mainRange
      let body = aDoc[r.rangeFrom ..< min(r.rangeTo, aDoc.len)]
      if body.len == 0 or body != unicode.toUpper(body):
        fail "the selected text is not upper case"
    of ckLowerCased:
      let r = after.selection.mainRange
      let body = aDoc[r.rangeFrom ..< min(r.rangeTo, aDoc.len)]
      if body.len == 0 or body != unicode.toLower(body):
        fail "the selected text is not lower case"
    of ckCommented:
      let n = touchedLineCount(bDoc, before.selection)
      if commentedLines(bDoc, before.selection, before.comments.lineToken) != 0:
        fail "the scenario's lines were already commented"
      elif commentedLines(aDoc, after.selection, after.comments.lineToken) != n:
        fail "not every touched line is commented"
    of ckUncommented:
      if commentedLines(bDoc, before.selection, before.comments.lineToken) == 0:
        fail "the scenario's lines were not commented to begin with"
      elif commentedLines(aDoc, after.selection, after.comments.lineToken) != 0:
        fail "a line is still commented"
    of ckClipboardChanged:
      if after.registerOf(ClipboardRegister) == before.registerOf(ClipboardRegister):
        fail "the clipboard register did not change"
    of ckKillChanged:
      if after.registerOf("kill-0") == before.registerOf("kill-0"):
        fail "the kill ring's newest entry did not change"
    of ckIndented:
      let n = touchedLineCount(bDoc, before.selection)
      if aDoc.len != bDoc.len + n * before.indentUnit.len:
        fail "the document grew by " & $(aDoc.len - bDoc.len) & " bytes, want " &
          $(n * before.indentUnit.len)

proc runScenario(d: ScenarioDoc; op: Operation; col: int): (Scenario, OpResult) =
  let spec = specFor(vocab[op.decl].name)
  let sc = scenarioFor(d, spec)
  (sc, applyOperationAt(sc.state, operationNamed(op.name), sc.args,
                        wrapSettings(col), ViewportRows))

# ===========================================================================

suite "PLAT-30: the population is declared, and every part of it is asserted":

  test "eighteen scenario documents, one per corpus document, each with an admissible run":
    ck docs.len == ExpectedScenarioDocs
    ck docs.len == CorpusDocs.len
    var classes: seq[int] = @[]
    for d in docs:
      checkpoint(d.id & ": run " & $d.runLen & " clusters, " & $d.text.len & " bytes")
      ck d.runLen >= RunFloor
      ck d.text.len > 0
      # The frame's seventeen lines, so a scenario that lost one is red here
      # rather than silently placing a landmark on the wrong line.
      ck lineCountOf(d.text) == 18
      ck d.cls >= 1 and d.cls <= ExpectedCorpusClasses
      # The two SEARCHED landmarks. A document with none would make its
      # `transpose-chars` or `display-line-start` cell green on an input that
      # cannot exercise it.
      ck d.marks.transposeCaret > 0
      ck d.marks.displayCaret > 0
      if d.cls notin classes: classes.add d.cls
    ck classes.len == ExpectedCorpusClasses

  test "the scenario table is one row per declaration, in the vocabulary's order":
    ck specs.len == ExpectedDeclarations
    ck vocab.len == ExpectedDeclarations
    var mismatched: seq[string] = @[]
    for i in 0 ..< min(specs.len, vocab.len):
      if specs[i].decl != vocab[i].name:
        mismatched.add $i & ": spec '" & specs[i].decl & "' vs vocabulary '" &
          vocab[i].name & "'"
    for m in mismatched: checkpoint(m)
    ck mismatched.len == 0
    # …and every row carries at least one witness. A row with an empty check
    # set would be an operation swept and graded on nothing.
    var witnessless: seq[string] = @[]
    for s in specs:
      if s.checks.card == 0: witnessless.add s.decl
    for w in witnessless: checkpoint("no witness: " & w)
    ck witnessless.len == 0

  test "the vocabulary's own cardinalities, asserted before anything is swept":
    ck ops.len == ExpectedOperations
    ck displayDependentCount() == ExpectedDisplayDependent
    ck ops.len - displayDependentCount() == ExpectedDisplayIndependent
    ck duplicateDeclarationNames().len == 0
    ck duplicateOperationNames().len == 0
    ck unimplementedDeclarations().len == 0
    ck DisplayDependentNames.len == ExpectedDisplayDependent
    # The names list and the declared property agree, both ways.
    var declared: seq[string] = @[]
    for op in ops:
      if op.displayDependent: declared.add op.name
    for n in DisplayDependentNames:
      ck n in declared
    for n in declared:
      ck n in DisplayDependentNames

# ===========================================================================
# SWEEP 1 — 224 cases, one per operation, over the corpus
# ===========================================================================

var actedTotal = 0
var noOpTotal = 0
var refusedTotal = 0
var docsUsed = initTable[string, int]()

suite "PLAT-30: every operation, driven directly against corpus documents":
  for op in ops:
    test "operation: " & op.name:
      for d in docs:
        let (sc, res) = runScenario(d, op, WrapA)
        docsUsed[d.id] = docsUsed.getOrDefault(d.id) + 1
        case res.outcome
        of ooActed: inc actedTotal
        of ooNoOp: inc noOpTotal
        of ooRefused: inc refusedTotal
        if res.outcome != ooActed:
          checkpoint(d.id & " / " & op.name & ": " & $res.outcome & " " & $res.refusal)
        # §34: the INPUT made it act. An operation that no-ops on the
        # scenario built for it is a case that executed nothing.
        ck res.outcome == ooActed
        var inner = none(OpResult)
        if op.form == ofAround:
          let innerName = "select-inner-" & vocab[op.decl].name
          let (_, ir) = runScenario(d, ops[operationNamed(innerName)], WrapA)
          inner = some(ir)
        let fails = witnessFailures(sc, op, res, inner)
        for f in fails: checkpoint(f)
        ck fails.len == 0

# ===========================================================================
# SWEEP 2 — 224 cases, the SAME operations, a DIFFERENT question
# ===========================================================================

var positiveDiffering = 0
var negativeIdentical = 0

suite "PLAT-30: display-dependence is a two-sided equality at two wrap columns":
  for op in ops:
    test "display: " & op.name:
      var differingDocs: seq[string] = @[]
      for d in docs:
        let (_, ra) = runScenario(d, op, WrapA)
        let (_, rb) = runScenario(d, op, WrapB)
        if not (ra.state == rb.state):
          differingDocs.add d.id
      if op.displayDependent:
        checkpoint(op.name & " differs on " & $differingDocs.len & "/" &
                   $docs.len & " documents")
        # THE POSITIVE HALF: at least one input on which the wrap column
        # decides the answer.
        ck differingDocs.len > 0
        if differingDocs.len > 0: inc positiveDiffering
      else:
        if differingDocs.len > 0:
          checkpoint(op.name & " is declared display-INDEPENDENT and differs on: " &
                     differingDocs.join(", "))
        # THE NEGATIVE HALF. 200 of the 224 land here, and they are
        # falsifiable: `env.settings` is in scope for every handler
        # (`operations.nim`'s header says why the alternative was rejected),
        # so a logical motion that consulted the wrap column reddens this.
        ck differingDocs.len == 0
        if differingDocs.len == 0: inc negativeIdentical

# ===========================================================================
# FUZZ-8 — every operation is total
# ===========================================================================
#
# ONE RUNNER, WITH THE PROPERTY AS ITS PARAMETER (§4.5). `fuzz8Cell` draws a
# class's stream by running it, reads a `FuzzLaw` off the run and, when the
# law fails, shrinks the recorded stream with the SAME law re-evaluated on a
# replay of each candidate, keeping the stream and its reduction side by side
# for the report. The nine cells pass `everyStepIsTotal`; the shrinker's tests
# below pass a plant through the same proc, so the path a red cell takes is
# one a green run executes.
#
# Only the law is shrunk. The cell's other assertions — 240 steps, something
# acted, something refused — are about the population, and a stream that
# fails them has no smaller counterexample worth printing: the empty stream
# fails "something acted" too.

const
  FuzzResetEvery = 40
    ## A segment's length: every 40th step starts again from a freshly
    ## prepared state (`segmentState`).
  FuzzFreshParseEvery = 80
    ## Every 80th step's segment starts with a fresh parse.

type
  FuzzStepRun = object
    ## What one step of a stream did.
    op: int
    raised: string
      ## The line the cell prints when the operation raised; empty when it
      ## returned, and only then do the fields below say anything.
    outcome: OpOutcome
    refusal: RefusalReason
    badSelection: int
      ## How many ways the resulting selection broke its invariants: one for
      ## being unnormalised, one per range reaching outside the document.

  FuzzLaw = proc (run: seq[FuzzStepRun]): seq[string]
    ## A property of one run, as the sentences saying where it failed; empty
    ## when it holds.

  Fuzz8Cell = object
    stream: FuzzStream
    run: seq[FuzzStepRun]
    violations: seq[string]
    shrunk: Shrunk[FuzzStream]   ## set only when `violations` is non-empty
    report: string               ## `report(shrunk)`; empty when the law held

proc opNameOf(i: int): string =
  if i >= 0 and i < ops.len: ops[i].name else: "op#" & $i

proc untypedRefusal(r: FuzzStepRun): bool =
  ## A refusal is a TYPED VALUE and the two arms are disjoint: an `ooRefused`
  ## with no reason and an `ooActed` with one are both results whose outcome
  ## no longer says whether the operation refused.
  (r.outcome == ooRefused and r.refusal == rrNone) or
    (r.outcome != ooRefused and r.refusal != rrNone)

proc runFuzzStep(st: var EditorState; step: FuzzStep): FuzzStepRun =
  ## One step: its selection read against the document as it now stands, its
  ## operation applied, what happened recorded. `st` moves on only when the
  ## operation returned; a raise leaves it where it was.
  result.op = step.op
  st.selection = fuzzSelectionOf(step.ranges, boundariesOf(st.doc))
  try:
    let res = applyOperationAt(st, step.op, step.args, wrapSettings(WrapA),
                               ViewportRows)
    result.outcome = res.outcome
    result.refusal = res.refusal
    if not res.state.selection.isNormalised: inc result.badSelection
    for rr in res.state.selection:
      if rr.rangeFrom < 0 or rr.rangeTo > res.state.doc.len:
        inc result.badSelection
    st = res.state
  except CatchableError as e:
    result.raised = opNameOf(step.op) & ": " & $e.name & " " & e.msg
  except Defect as e:
    result.raised = opNameOf(step.op) & ": DEFECT " & $e.name & " " & e.msg

proc docsOfClass(cls: int): seq[ScenarioDoc] =
  result = @[]
  for d in docs:
    if d.cls == cls: result.add d

proc drawFuzz8(cls: int): (FuzzStream, seq[FuzzStepRun]) =
  ## The class's stream, drawn the only way it can be, by running it, and
  ## recorded as it is drawn. The schedule is the one this cell has always
  ## run: `FuzzStepsPerClass` steps, a new segment every `FuzzResetEvery`, a
  ## fresh parse every `FuzzFreshParseEvery`, and the class's documents taken
  ## in turn — for a segment's document (always the first, since segments
  ## begin on even steps) and for each step's needle-valued arguments.
  var r = initFuzzRng(FuzzSeed xor uint32(cls * 7919))
  var s = FuzzStream(cls: cls, docs: docsOfClass(cls))
  var run: seq[FuzzStepRun] = @[]
  if s.docs.len > 0:
    var st: EditorState
    for step in 0 ..< FuzzStepsPerClass:
      let di = step mod s.docs.len
      if step mod FuzzResetEvery == 0:
        s.segments.add FuzzSegment(doc: di,
                                   freshParse: step mod FuzzFreshParseEvery == 0)
        st = segmentState(s, s.segments[^1])
      let drawn = drawFuzzStep(r, ops, st.doc, s.docs[di])
      s.segments[^1].steps.add drawn
      run.add runFuzzStep(st, drawn)
  (s, run)

proc replayFuzz8(s: FuzzStream): seq[FuzzStepRun] =
  ## A recorded stream run again from its draws, segment by segment. It uses
  ## no PRNG, so a shrinker may call it as often as it likes, and with nothing
  ## dropped it is the drawing run, step for step (asserted below).
  result = @[]
  for seg in s.segments:
    var st = segmentState(s, seg)
    for drawn in seg.steps:
      result.add runFuzzStep(st, drawn)

proc everyStepIsTotal(run: seq[FuzzStepRun]): seq[string] =
  ## FUZZ-8's law over one run: no step raised, every refusal carried a reason
  ## and nothing else did, and every resulting selection is normalised and
  ## inside its document.
  result = @[]
  for i, r in run:
    let at = "step " & $i & " (" & opNameOf(r.op) & "): "
    if r.raised.len > 0:
      result.add at & "raised " & r.raised
    else:
      if untypedRefusal(r):
        result.add at & $r.outcome & " with the refusal '" & $r.refusal & "'"
      if r.badSelection > 0:
        result.add at & "left a selection unnormalised or outside the document"

proc fuzz8Cell(cls: int; law: FuzzLaw): Fuzz8Cell =
  ## Everything a FUZZ-8 cell does before it asserts: the class's stream drawn
  ## and run, `law` read off the run, and on a failure the stream shrunk — by
  ## the same law, on replays — with both forms kept for the report.
  let (stream, run) = drawFuzz8(cls)
  result.stream = stream
  result.run = run
  result.violations = law(run)
  if result.violations.len > 0:
    result.shrunk = shrinkFailure(stream,
      proc (x: FuzzStream): bool = law(replayFuzz8(x)).len > 0)
    result.report = report(result.shrunk)

suite "PLAT-30: FUZZ-8 — every operation is total, over the corpus classes":
  for cls in 1 .. ExpectedCorpusClasses:
    test "FUZZ-8 x corpus class " & $cls:
      let cell = fuzz8Cell(cls, everyStepIsTotal)
      ck cell.stream.docs.len == 2      # §5: two documents per class, short and long
      var escapes: seq[string] = @[]
      var acted, noop, refusedN, steps = 0
      var badRefusal = 0
      var badSelection = 0
      for r in cell.run:
        inc steps
        if r.raised.len > 0:
          escapes.add r.raised
          continue
        case r.outcome
        of ooActed: inc acted
        of ooNoOp: inc noop
        of ooRefused: inc refusedN
        if untypedRefusal(r): inc badRefusal
        badSelection += r.badSelection
      for e in escapes[0 ..< min(escapes.len, 8)]: checkpoint(e)
      checkpoint("class " & $cls & ": steps " & $steps & " acted " & $acted &
                 " no-op " & $noop & " refused " & $refusedN)
      # §4.5: where the law failed, the stream it failed on and the smallest
      # reduction of it that still fails.
      for v in cell.violations[0 ..< min(cell.violations.len, 3)]: checkpoint(v)
      if cell.report.len > 0: checkpoint(cell.report)
      ck escapes.len == 0
      ck steps == FuzzStepsPerClass
      ck badRefusal == 0
      ck badSelection == 0
      # **EACH ARM'S REALISED COUNT, SEPARATELY** (§34): a stream in which
      # nothing was ever refused satisfies "a refusal is a typed value" and
      # measures nothing, and so does one in which nothing ever acted.
      ck acted > 0
      ck refusedN > 0

# ===========================================================================
# §4.5 — THE FUZZ-8 SHRINKER, TESTED
# ===========================================================================
#
# Each plant below fails for a reason whose smallest counterexample can be
# worked out by arithmetic, so the assertion is a number the shrinker must
# reach rather than a description of whatever it returned. Local minimality is
# asserted by exhausting `shrinkCandidates` on the result, never by trusting
# the loop that produced it.
#
# The other sweeps in this file are not shrunk, by judgement rather than
# omission: "operation:" and "display:" run each operation against declared
# scenarios — eighteen documents built from the corpus, the scenario's own
# caret and state, two declared wrap columns — so a failing case is already
# one operation on one named scenario, and nothing smaller is still that
# scenario. FUZZ-8 is the only property here over drawn input.

proc atLeastThreeSpans(x: FuzzStream): bool =
  ## Plant 1: a stream "fails" once its selections draw three spans.
  x.spanDrawCount >= 3

proc motionSteps(run: seq[FuzzStepRun]): int =
  for r in run:
    if r.op >= 0 and r.op < ops.len and ops[r.op].category == ocMotion:
      inc result

proc threeMotions(run: seq[FuzzStepRun]): seq[string] =
  ## Plant 2, a `FuzzLaw`: a run "fails" once three of its steps ran a motion.
  ## It reads only WHICH operations ran, so its minimum does not depend on
  ## what they did to the document.
  let n = motionSteps(run)
  if n >= 3: @["planted: " & $n & " steps ran a motion"] else: @[]

suite "PLAT-30: FUZZ-8 — the shrinker reaches a known minimum":

  test "a recorded stream replays as the run it was drawn from, in every class":
    for cls in 1 .. ExpectedCorpusClasses:
      let (s, run) = drawFuzz8(cls)
      ck s.isWellFormed
      ck s.stepCount == FuzzStepsPerClass
      ck s.segments.len == FuzzStepsPerClass div FuzzResetEvery
      ck run.len == FuzzStepsPerClass
      # THE REPLAY IS THE ORIGINAL RUN when nothing is dropped. Were it not,
      # a shrinker could start from a stream that passes on replay and report
      # the minimum of something that never failed.
      ck replayFuzz8(s) == run

  test "every candidate is well-formed and strictly smaller, and every reduction is offered":
    let (s, _) = drawFuzz8(4)
    let cands = shrinkCandidates(s)
    var malformed, notSmaller = 0
    var segmentDrops, stepDrops, rangeDrops, spanCollapses, argumentZeroings,
        freshParseDrops = 0
    for c in cands:
      if not c.isWellFormed: inc malformed
      if c.shrinkMeasure >= s.shrinkMeasure: inc notSmaller
      # Classified by the first count that fell, in the order the
      # reductions are listed in `shrinkCandidates`.
      if c.segments.len < s.segments.len: inc segmentDrops
      elif c.stepCount < s.stepCount: inc stepDrops
      elif c.rangeDrawCount < s.rangeDrawCount: inc rangeDrops
      elif c.spanDrawCount < s.spanDrawCount: inc spanCollapses
      elif c.argumentDrawCount < s.argumentDrawCount: inc argumentZeroings
      elif c.freshParseCount < s.freshParseCount: inc freshParseDrops
    checkpoint($cands.len & " candidates: " & $segmentDrops & " segment, " &
               $stepDrops & " step-run, " & $rangeDrops & " range, " &
               $spanCollapses & " span, " & $argumentZeroings & " argument, " &
               $freshParseDrops & " fresh-parse reductions")
    ck malformed == 0
    ck notSmaller == 0
    ck segmentDrops == s.segments.len
    ck stepDrops > 0
    ck rangeDrops > 0
    ck spanCollapses > 0
    ck argumentZeroings > 0
    ck freshParseDrops == s.freshParseCount
    ck segmentDrops + stepDrops + rangeDrops + spanCollapses +
       argumentZeroings + freshParseDrops == cands.len
    # AN INDEX PAST THE END READS THE DOCUMENT'S END. A candidate's replay can
    # meet a shorter document than the one an index was drawn on, and its
    # selection must still sit on that document's cluster boundaries.
    let bs = boundariesOf(docs[0].text)
    let clamped = fuzzSelectionOf([(a: 1, b: bs.len + 40),
                                   (a: 3 * bs.len, b: 3 * bs.len)], bs)
    var offBoundary = 0
    for rr in clamped:
      if rr.rangeFrom notin bs or rr.rangeTo notin bs: inc offBoundary
    ck offBoundary == 0
    ck clamped.mainRange.rangeTo == docs[0].text.len
    ck fuzzSelectionOf(newSeq[FuzzRangeDraw](), bs) == caretSelection(0)
    # ZEROING AN ARGUMENT STAYS INSIDE THE POPULATION: every argument kind's
    # adversarial set holds the zero value, so `fuzzArgs` draws `OpArgs()`
    # for each. Were one removed, the shrinker would be reporting inputs the
    # stream can never produce.
    for kind in ArgKind:
      var r = initFuzzRng(FuzzSeed xor uint32(ord(kind) + 1))
      var zeroDrawn = false
      for _ in 0 ..< 64:
        if fuzzArgs(r, kind, docs[0]) == OpArgs(): zeroDrawn = true
      checkpoint($kind & ": zero argument drawn " & $zeroDrawn)
      ck zeroDrawn

  test "a planted always-failing property shrinks to its known minimum":
    # Plant 1's minimum, by arithmetic: EXACTLY three spans (one fewer passes,
    # and above three some span can always be dropped or collapsed while
    # three remain); NO caret (a caret goes with its range, or with its step
    # when it is the step's only range); no non-zero argument and no fresh
    # parse (neither touches a span). So three ranges, all spans, in one to
    # three steps — the step count is a shape, and several are minimal, so it
    # is bounded rather than pinned.
    var shrunkOnce = 0
    for cls in [1, 5, 9]:
      let (s, _) = drawFuzz8(cls)
      checkpoint("original:  " & describe(s))
      # The plant fails on a LARGE input first, or the case is vacuous.
      ck atLeastThreeSpans(s)
      ck s.spanDrawCount > 3
      ck s.stepCount > 3
      let small = shrink(s, atLeastThreeSpans)
      checkpoint("shrunk to: " & describe(small))
      ck atLeastThreeSpans(small)
      ck small.isWellFormed
      ck small.spanDrawCount == 3
      ck small.rangeDrawCount == 3
      ck small.argumentDrawCount == 0
      ck small.freshParseCount == 0
      ck small.stepCount >= 1 and small.stepCount <= 3
      # LOCALLY MINIMAL: no smaller candidate still fails.
      var smallerAndStillFailing = 0
      for c in shrinkCandidates(small):
        if c.isWellFormed and atLeastThreeSpans(c): inc smallerAndStillFailing
      ck smallerAndStillFailing == 0
      inc shrunkOnce
    ck shrunkOnce == 3

  test "the shrinker terminates on a property nothing can satisfy away":
    # Every stream fails, the empty one included: the shrinker must reach the
    # empty stream — no segment, no step — and stop there rather than loop.
    proc alwaysFails(x: FuzzStream): bool = true
    let (s, _) = drawFuzz8(2)
    let small = shrink(s, alwaysFails)
    ck small.segments.len == 0
    ck small.stepCount == 0
    ck small.shrinkMeasure == 0
    ck shrinkCandidates(small).len == 0
    ck small.cls == s.cls
    ck small.docs == s.docs

  test "a planted failure through the harness is reported shrunk, with both forms":
    # `fuzz8Cell` — the runner every FUZZ-8 cell calls — with plant 2 in
    # place of `everyStepIsTotal`. Plant 2's minimum, by arithmetic: EXACTLY
    # three steps, all motions (fewer motions pass; any other step can be
    # dropped), each with at most one range, a caret, and no non-zero
    # argument, and no fresh parse — none of which changes which operations
    # ran. All three motions of this draw were drawn on a non-empty document,
    # so each keeps one range and the stream three.
    let cell = fuzz8Cell(3, threeMotions)
    ck cell.violations.len > 0
    ck motionSteps(cell.run) > 3
    ck "original:  " in cell.report
    ck "shrunk to: " in cell.report
    ck cell.shrunk.shrinkError.len == 0
    ck cell.shrunk.stillFails
    ck cell.shrunk.original == cell.stream
    let small = cell.shrunk.shrunk
    ck ("shrunk to: " & describe(small)) in cell.report
    ck small.stepCount == 3
    ck motionSteps(replayFuzz8(small)) == 3
    ck small.rangeDrawCount == 3
    ck small.spanDrawCount == 0
    ck small.argumentDrawCount == 0
    ck small.freshParseCount == 0
    # LOCALLY MINIMAL under the harness's own predicate, replays included.
    var smallerAndStillFailing = 0
    for c in shrinkCandidates(small):
      if c.isWellFormed and threeMotions(replayFuzz8(c)).len > 0:
        inc smallerAndStillFailing
    ck smallerAndStillFailing == 0
    # What a red FUZZ-8 cell prints, shown once in a green run's log.
    echo "  FUZZ-8's failure report, for a planted failure:\n" & cell.report

# ===========================================================================
# THE GATES
# ===========================================================================

suite "PLAT-30: the sweeps' own counts, asserted as equalities":

  whenEveryTestRan "the operation sweep ACTED on every operation of every document":
    let cells = ExpectedOperations * ExpectedScenarioDocs
    checkpoint("acted " & $actedTotal & " / no-op " & $noOpTotal &
               " / refused " & $refusedTotal & " of " & $cells)
    # §34's second rule: EQUALITIES, not floors. A population in which most
    # operations no-op passes every "at least one acted" check ever written.
    ck actedTotal == cells
    ck noOpTotal == 0
    ck refusedTotal == 0
    ck actedTotal + noOpTotal + refusedTotal == cells

  whenEveryTestRan "every scenario document was used, the same number of times":
    ck docsUsed.len == ExpectedScenarioDocs
    for d in docs:
      ck docsUsed.getOrDefault(d.id) == ExpectedOperations

  whenEveryTestRan "the display sweep's two halves are 24 and 200, and the 24 are by name":
    checkpoint("display-dependent and differing: " & $positiveDiffering)
    checkpoint("display-independent and identical: " & $negativeIdentical)
    ck positiveDiffering == ExpectedDisplayDependent
    ck negativeIdentical == ExpectedDisplayIndependent
    ck positiveDiffering + negativeIdentical == ExpectedOperations

  test "the refusal arm exists and is reached, two-sidedly":
    # The main sweep asserts nothing refuses. That is only meaningful if a
    # refusal is REACHABLE — otherwise `acted == 4032` is a statement about a
    # model with no refusals in it at all. Fourteen operations need a parse;
    # with `pfStale` they refuse by name, and with `pfFresh` they do not.
    let parseHungry = ["move-syntax-left", "extend-syntax-left", "select-syntax-left",
                       "move-syntax-right", "extend-syntax-right", "select-syntax-right",
                       "select-inner-syntax-node", "select-around-syntax-node",
                       "select-inner-function", "select-around-function",
                       "select-inner-argument", "select-around-argument",
                       "select-parent-syntax", "reindent-selection"]
    ck parseHungry.len == 14
    let d = docs[0]
    for name in parseHungry:
      let op = ops[operationNamed(name)]
      let spec = specFor(vocab[op.decl].name)
      var sc = scenarioFor(d, spec)
      var stale = sc.state
      stale.parse = pfStale
      let refusedRes = applyOperationAt(stale, operationNamed(name), sc.args,
                                        wrapSettings(WrapA), ViewportRows)
      checkpoint(name & " on a stale parse: " & $refusedRes.outcome & " " &
                 $refusedRes.refusal)
      ck refusedRes.outcome == ooRefused
      ck refusedRes.refusal == rrStaleParse
      ck refusedRes.state == stale          # a refusal moves nothing
      let freshRes = applyOperationAt(sc.state, operationNamed(name), sc.args,
                                      wrapSettings(WrapA), ViewportRows)
      ck freshRes.outcome == ooActed

  test "an unknown name RAISES and an unknown index RAISES, by name":
    var raised = 0
    let st = initEditorState("abc")
    try:
      discard applyOperation(st, "delete-word-forward", OpArgs(), wrapSettings(WrapA))
    except OperationError as e:
      inc raised
      checkpoint(e.msg)
      ck "delete-word-forward" in e.msg
      ck $ExpectedOperations in e.msg
    try:
      discard applyOperationAt(st, ExpectedOperations, OpArgs(), wrapSettings(WrapA))
    except OperationError:
      inc raised
    ck raised == 2
    # …and `delete-word-forward` is the FUSED name §2.1 says the vocabulary
    # must not contain. Its absence is the shape of the vocabulary, asserted.
    ck operationNamed("delete-word-forward") < 0
    ck operationNamed("change-inner-paren") < 0
    ck operationNamed("move-char-left") >= 0
    ck operationNamed("delete-selection") >= 0

  test "a motion PRODUCES a selection an operator CONSUMES, and that is the order-free pair":
    # §2.1, executable: `dw` and `wd` are the same two operations in a
    # different order. The Kakoune order is select-then-delete; the Vim order
    # is begin-operator, then the same motion, then the operator. The
    # DOCUMENTS must agree, and neither path names an operation the other
    # cannot reach.
    let d = docs[0]
    var st = initEditorState(d.text)
    st.selection = caretSelection(d.marks.camelStart)
    let settings = wrapSettings(WrapA)
    let kakSel = applyOperation(st, "select-group-right", OpArgs(), settings)
    ck kakSel.outcome == ooActed
    let kakDel = applyOperation(kakSel.state, "delete-selection", OpArgs(), settings)
    ck kakDel.outcome == ooActed
    let vimBegin = applyOperation(st, "begin-operator",
                                  OpArgs(operator: "delete-selection"), settings)
    ck vimBegin.outcome == ooActed
    ck vimBegin.state.pendingOperator == "delete-selection"
    let vimSel = applyOperation(vimBegin.state, "select-group-right", OpArgs(), settings)
    let vimDel = applyOperation(vimSel.state, "delete-selection", OpArgs(), settings)
    checkpoint("kakoune -> " & $kakDel.state.doc.len & " bytes; vim -> " &
               $vimDel.state.doc.len)
    ck vimDel.state.doc == kakDel.state.doc
    ck vimDel.state.doc.len < st.doc.len
    # The pending operator names an entry of CATEGORY C, checked rather than
    # assumed: a keymap that spelled it wrong would otherwise leave a pending
    # state nothing can discharge.
    var inCategoryC = false
    for decl in vocab:
      if decl.category == ocOperator and decl.name == vimBegin.state.pendingOperator:
        inCategoryC = true
    ck inCategoryC

  test "group motions cross MORE than one cluster, which is what makes them not char motions":
    # The sweep's witness for a group motion is "moved, and landed on a
    # cluster boundary", which a char motion also satisfies. §36: a witness
    # too weak to see a swapped implementation is a witness that reads as
    # coverage. This case is the sharp form, on a document whose group
    # structure is known because the scenario built it.
    let settings = wrapSettings(WrapA)
    for d in docs:
      var st = initEditorState(d.text)
      st.selection = caretSelection(d.marks.camelStart)
      let charRes = applyOperation(st, "move-char-right", OpArgs(), settings)
      let groupRes = applyOperation(st, "move-group-right", OpArgs(), settings)
      let subRes = applyOperation(st, "move-subword-forward", OpArgs(), settings)
      let c = charRes.state.selection.mainRange.head
      let g = groupRes.state.selection.mainRange.head
      let s = subRes.state.selection.mainRange.head
      checkpoint(d.id & ": char " & $c & " subword " & $s & " group " & $g)
      # `fooBarBaz_qux` is one group and three subwords, so the three answers
      # are strictly ordered — which no pair of them being swapped survives.
      ck c < s
      ck s < g
      ck g == d.marks.camelEnd

  test "the vertical pair carries its goal column and a short line does not eat it":
    # `line-up` / `line-down` are display-dependent BECAUSE the column they
    # preserve is a display column (`operations.verticalLogical`). The goal
    # surviving a short line is what makes that a goal rather than a landing.
    let settings = wrapSettings(WrapB)
    for d in docs:
      var st = initEditorState(d.text)
      st.selection = caretSelection(d.marks.line3Mid)
      let up1 = applyOperation(st, "move-line-up", OpArgs(), settings)
      ck up1.state.selection.mainRange.goalColumn.isSome
      let goal = up1.state.selection.mainRange.goalColumn.get
      let up2 = applyOperation(up1.state, "move-line-up", OpArgs(), settings)
      ck up2.state.selection.mainRange.goalColumn == some(goal)
      let down1 = applyOperation(up2.state, "move-line-down", OpArgs(), settings)
      let down2 = applyOperation(down1.state, "move-line-down", OpArgs(), settings)
      ck down2.state.selection.mainRange.goalColumn == some(goal)
      ck down2.state.selection.mainRange.head == d.marks.line3Mid

  test "A MARK AND THE JUMP LIST MOVE WITH THE DOCUMENT, through the same change set":
    # **PLAT-31's §36a REPAIR, ASSERTED — AND IT WAS NOT, UNTIL 2026-09-19.**
    # That milestone replaced a `clamp(..., 0, doc.len)` on `marks` and `jumps`
    # with a real mapping through `change_set.mapPosOr`, and recorded the
    # repair in `commitChange`'s header. Nothing executed it: the arm that was
    # re-aimed onto those two loops came back SURVIVED, over 660 green cases.
    #
    # Neither 224-case sweep can see it — both run ONE operation against a
    # fresh state — so what this needs is an edit BETWEEN a mark being set and
    # it being jumped to. That is the same shape `FUZZ-8` found the selection
    # history's version of, one field over.
    let settings = wrapSettings(WrapA)
    for d in docs:
      checkpoint(d.id)
      var st = initEditorState(d.text)
      # A mark on the third line, and a jump list pointing at it.
      st.selection = caretSelection(d.marks.line3Mid)
      # The mark is SET ON THE STATE and not through an operation, because the
      # published vocabulary has `mark(id)` as a MOTION and no operation that
      # records one — whoever opened the document supplies it, exactly as
      # `vocabulary_generator`'s `prMark` prep does.
      var after = st
      after.marks["a"] = d.marks.line3Mid
      after.jumps = @[d.marks.line3Mid]
      after.jumpIndex = 0
      ck after.hasMark("a")
      let markedAt = after.marks["a"]
      # The text the mark names, so the assertion is about TEXT and not about
      # an offset that happens to be plausible.
      let named = after.doc[markedAt ..< min(markedAt + 4, after.doc.len)]
      ck named.len > 0
      # Somebody edits BEFORE it.
      after.selection = caretSelection(0)
      let edited = applyOperation(after, "insert-text", OpArgs(text: "XYZ"),
                                  settings, ViewportRows).state
      ck edited.doc.len == after.doc.len + 3
      # The mark still names the same text — which a clamp cannot do and an
      # unmapped offset cannot do either.
      let moved = edited.marks["a"]
      ck moved == markedAt + 3
      ck edited.doc[moved ..< min(moved + named.len, edited.doc.len)] == named
      ck edited.jumps[0] == markedAt + 3
      # …and the MOTION lands there, through the published operation rather
      # than by reading the field.
      let jumped = applyOperation(edited, "move-mark", OpArgs(id: "a"), settings,
                                  ViewportRows)
      ck jumped.outcome == ooActed
      ck jumped.state.selection.mainRange.head == moved

  whenEveryTestRan "assertion count":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
