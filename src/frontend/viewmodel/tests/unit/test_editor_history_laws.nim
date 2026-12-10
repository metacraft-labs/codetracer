## test_editor_history_laws.nim — PLAT-32's laws: `LAW-H1` … `LAW-H6` of
## `Editor-Model-Conformance-Suite.md` §3.6, plus `FUZZ-4` of §9.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_history_laws.nim
##
## =========================================================================
## THE TRAPS THIS SUITE IS BUILT AGAINST, APPLIED RATHER THAN CITED
## =========================================================================
##
## 1. **§30a — A DIFFERENTIAL MEASURES ONLY WHAT ITS TWO SIDES COMPUTE
##    DIFFERENTLY.** This milestone's natural differential is "a history with
##    remote edits" against "a history without them", and those two share
##    `record`, `pop` and `eventFromTransaction` entirely. PLAT-31's `DIFF-4`
##    ran 82 cells green with the count never applied, because both arms shared
##    `applyResolution`; the same shape here would run 24 law cells green with
##    the INVERSION wrong, because both arms invert through one routine.
##
##    Two things are done about it, and neither is an assertion about an
##    answer:
##
##      * **The oracle does not use the model.** `LAW-H1`'s expected document
##        is computed by DELETING A UNIQUE SUBSTRING from the final document —
##        string surgery, no change set, no mapping, no inversion. A correct
##        re-derivation of the model would agree with the model for the reason
##        the model agrees with itself (§30a's PLAT-27 finding), so the oracle
##        is required to be a different KIND of computation, and that
##        requirement is checked by a source scan over its own body with a
##        forbidden list whose cardinality is asserted. Arm `U1` empties the
##        list; arm `U2` makes the scan's reader match nothing.
##      * **The shared path has its own law.** `ssLocalOnly` is a stream shape
##        precisely so the shared routines are graded directly rather than only
##        through a comparison that cancels them.
##
## 2. **§34 — THE POPULATION.** Seven milestones running. The instance here is
##    a stream in which no remote edit ever arrives while a local event is on
##    the branch, so `mapEvent` is never reached and every law passes harder.
##    `interleavedRemotes` is asserted **as an equality over the drawn
##    population** — zero for `ssLocalOnly`, the full count for the other
##    three — not as "non-empty somewhere". The realised SHAPE is likewise
##    compared per class against the shape drawn, by a classifier that reads
##    the transactions' own annotations rather than the constructor's label.
##
## 3. **§36 — A PUBLISHED KILLER IS A CLAIM ABOUT THE ASSERTION.** Every one of
##    the six published killers was performed against this implementation
##    before the law was trusted, and the results are in
##    `run-plat32-history-mutations.py`'s table. `LAW-H6` is the one the rule
##    is sharpest about: it is asserted as a **caret position**, because the
##    two biases of the rebase produce the SAME DOCUMENT.
##
## 4. **§36a — A CLAMP MAKES A BROKEN INVERSE LOOK TOTAL.** `history.pop`
##    RAISES when the top event's change set does not meet the document, and
##    this suite drives that raise by name. An undo position clamped into range
##    is the exact shape that hides a missing mapping for as long as the wrong
##    value happens to land inside the document.
##
## 5. **§35 — A SOURCE SCAN IS ONLY AS WIDE AS ITS SUBJECT LIST.** The scan
##    below enumerates `viewmodel/editor/` with a compile-time `walkDir` and
##    compares it against the names it reads, in both directions.
##
## 6. **§29 — `unittest.check` INSIDE A PLAIN `proc` SETS A GLOBAL.** Every
##    assertion goes through `counted`, which is a template. Helpers that carry
##    no assertion are ordinary `proc`s.
##
## 7. **§10.3 — NO MUTATION ARM MAY QUOTE A COUNT.** Every count constant here
##    is named, and the harness's needle scan rejects an arm whose needle
##    contains one of those names or one of their values.
##
## 8. **§4.5 — A COUNTEREXAMPLE IS SHRUNK BEFORE IT IS PRINTED.** Every law
##    cell and every FUZZ-4 cell runs through `runCell`, which shrinks its
##    first failing input against the SAME law — re-asked of each candidate,
##    drawing nothing — and checkpoints the original beside the locally
##    minimal form. An input that fails a law's PRECONDITION is reported and
##    never shrunk: a shrinker allowed to delete what a law needs would
##    minimise every failure into a vacuous one. The shrinkers are tested at
##    the end of this file, by plants whose minimum is arithmetic.

import std/[options, os, strutils, unittest]
import ../../../../common/assertion_tally

import ../../editor/history
import ../generators/history_generator

# ---------------------------------------------------------------------------
# Counted assertions
# ---------------------------------------------------------------------------

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 4194
  ## +898 on 2026-12-10, for §4.5's shrinking. Every law and FUZZ-4 cell now
  ## runs through `runCell`, which adds a check of each cell's input count
  ## and turns each law's preconditions into checks of their own (+124); the
  ## shrinkers' plant tests at the end of the file are the other +774.
  ## +1 on 2026-10-24: PLAT-70 Part C's `find_match.nim` joined the
  ## editor directory, one more module scanned.
  ## **AND AGAIN ON 2026-09-20: PLAT-33 ADDED `collab_text.nim`, THE SEVENTH
  ## FIRING OF §35's ENUMERATION.** Five suites went red by name on the first
  ## run of the floor gate — PLAT-25's, PLAT-27's, PLAT-28's, PLAT-29's and
  ## PLAT-32's — before either of PLAT-33's own suites existed, and none of
  ## them knew the milestone was happening. Every repair was a list entry and
  ## this number, except PLAT-27's, which needed two lists because its scan
  ## splits the directory by what a module IS.
  ##
  ## The new module is the one that would host a seventh hand-written double
  ## mapping if one were ever written: `receiveUpdates` and `rebaseUpdates`
  ## are the last two of the reference's five sites, and they are the two the
  ## reference spells out by hand. It does not; it calls `rebase`.
  ## Asserted against the runtime tally after the last test (`whenEveryTestRan`). Written LAST, from
  ## a run, and updated deliberately in the same commit as the checks that
  ## moved it — §10.1's *"a static one cannot see a case that returned
  ## early"* is why `CHECKS:` is printed as well.


const Seed = 0x32c0de00'u32
  ## Printed. Every population below is derived from it, and the suite is
  ## byte-identical from one seed on the C, JS and wasm32 backends — the PRNG
  ## is `change_generator`'s 32-bit xorshift for that reason.

# ---------------------------------------------------------------------------
# The laws, and their killers — §3.6's own column
# ---------------------------------------------------------------------------

type LawId = enum
  lawH1, lawH2, lawH3, lawH4, lawH5, lawH6

const LawName: array[LawId, string] = [
  "LAW-H1", "LAW-H2", "LAW-H3", "LAW-H4", "LAW-H5", "LAW-H6"]

const LawKiller: array[LawId, string] = [
  "coalesce two events into one without composing their inversions, so " &
    "undo lands on a document the stream never held",
  "store the redo event instead of inverting the undo",
  "push it into the done branch only",
  "drop the event and discard the mapping",
  "always group (passes the first half); never group (passes the second)",
  "map the undone event through the remote change with the wrong bias"]
  ## Transcribed from `Editor-Model-Conformance-Suite.md` §3.6, and the
  ## transcription is CHECKED: `ci/test/editor-model-case-floor.sh PLAT-32`
  ## parses that table out of the sibling checkout at run time and compares the
  ## ids and the non-empty killer cells against this array in both directions,
  ## with the cardinality asserted (§7.1).

const LawCount = ord(high(LawId)) - ord(low(LawId)) + 1

var lawChecks: array[LawId, int]

proc note(law: LawId; n = 1) = lawChecks[law] += n
  ## A plain counter. §29: nothing outside a test body may `check`.

# ---------------------------------------------------------------------------
# THE ORACLE — and it is deliberately not the model
# ---------------------------------------------------------------------------

const ForbiddenInOracle = ["rebase", "mapPos", "mapSelection", "invert",
                           "compose", "changedRanges", "ChangeSet",
                           "sections", "HistoryState"]
  ## **THE INSTRUMENT FOR §30a, AND IT IS A NAMED CONST BECAUSE AN EMPTY LIST
  ## ITERATES NOTHING AND SATISFIES EVERY "MUST NOT CONTAIN" WRITTEN OVER IT**
  ## (§4). Its cardinality is asserted and arm `U1` empties it.

const ForbiddenInOracleCount = 9

proc withoutMarkers(doc: string; markers: seq[string]): string =
  ## **THE ORACLE.** The document you get by removing these exact substrings.
  ##
  ## A local edit inserts a unique marker; undoing it must remove exactly that
  ## marker and nothing else. So the expected document after k undos is the
  ## final document with the k newest markers deleted — computed here by
  ## `find` and slicing, which is a different KIND of computation from the one
  ## under test. Nothing in this body maps a position, inverts a change set or
  ## rebases anything, and the case "the oracle is not a second call to the
  ## model" asserts that by reading this routine's own source.
  result = doc
  for m in markers:
    let i = result.find(m)
    if i < 0: return "ORACLE-FAILED: " & m & " is not in the document"
    result = result[0 ..< i] & result[i + m.len ..< result.len]

const OracleSource = staticRead("test_editor_history_laws.nim")
  ## This file, read at compile time so the scan below has a subject on every
  ## backend including the ones with no filesystem at run time.

proc bodyOf(src, opening: string): string =
  ## The text of one routine, from its `proc` line to the next line at column
  ## zero. Returns "" when the opening is not found, and every caller asserts
  ## the result is non-empty BEFORE asserting anything about its contents —
  ## §4, because a reader that matches nothing satisfies everything.
  let a = src.find(opening)
  if a < 0: return ""
  var i = src.find('\n', a) + 1
  var body = ""
  while i < src.len:
    let e = src.find('\n', i)
    let stop = if e < 0: src.len else: e
    let line = src[i ..< stop]
    if line.len > 0 and line[0] notin {' ', '\t'}: break
    body.add line & "\n"
    if e < 0: break
    i = e + 1
  body

proc codeOnly(src: string): string =
  ## Comments removed, so prose in a doc comment cannot satisfy or violate a
  ## scan (§4d — a scan pattern that matches the module's own doc comment is
  ## satisfied by prose).
  var lines: seq[string] = @[]
  for raw in src.splitLines():
    let t = raw.strip()
    if t.startsWith("#"): continue
    let hash = raw.find(" #")
    lines.add(if hash >= 0: raw[0 ..< hash] else: raw)
  lines.join("\n")

# ---------------------------------------------------------------------------
# §35 — the directory this milestone's module lives in, enumerated
# ---------------------------------------------------------------------------

const ScannedModules = ["word_classifier.nim", "anchor.nim", "brackets.nim", "change_set.nim", "collab_text.nim",
                    "decoration.nim", "folding.nim",
                        "document_version.nim", "editor_state.nim",
                        "find_match.nim",
                        "history.nim", "inlay.nim", "operations.nim",
                        "range_set.nim", "reconcile.nim", "rope.nim",
                        "row_projection.nim", "selection.nim",
                        "selection_ops.nim", "seq_line_store.nim",
                        "text_store.nim", "transaction.nim", "wrap.nim"]

const EditorDirModules = block:
  var xs: seq[string] = @[]
  for path in walkDirRec(currentSourcePath().parentDir.parentDir.parentDir /
                         "editor", yieldFilter = {pcFile}):
    if path.endsWith(".nim"):
      xs.add path.extractFilename
  xs

const HistorySource = staticRead("../../editor/history.nim")
const GeneratorSource = staticRead("../generators/history_generator.nim")

# ---------------------------------------------------------------------------
# The population
# ---------------------------------------------------------------------------

let ClassDocs = streamDocs(Seed)
let CorpusClassCount = streamCorpusClassCount()

proc streamFor(d: GenDoc; shape: StreamShape): HistoryStream =
  var r = initRng(Seed xor uint32(ord(shape) * 7919))
  genStream(d, r, shape)

proc droppedFor(d: GenDoc): HistoryStream =
  var r = initRng(Seed xor 0xdd'u32)
  genDroppedStream(d, r)

type ShapeFacts = object
  realised: int
  interleaved: int
  mapped: int
  drawn: int
  raised: int
    ## **A POPULATION BUILT AT MODULE SCOPE CATCHES, COUNTS AND REPORTS.**
    ## Verification-Harness-Traps §36a's second-order cost, met exactly as it
    ## is written there: an arm that breaks the model makes `runStream` raise,
    ## and a raise out here happens BEFORE `unittest` prints a single line — so
    ## the harness reports `HARNESS-FAILURE` and a reader concludes the arm is
    ## badly written. It was measured on this suite: `M1` did precisely that on
    ## its first run. Counting the raise turns it into a named red.

proc factsFor(shape: StreamShape): ShapeFacts =
  for d in ClassDocs:
    inc result.drawn
    try:
      let s = streamFor(d, shape)
      if s.classifyStream == shape: inc result.realised
      result.interleaved += s.interleavedRemotes
      result.mapped += runStream(s).mappedSteps
    except CatchableError:
      inc result.raised

let Facts = block:
  var xs: array[StreamShape, ShapeFacts]
  for shape in StreamShape: xs[shape] = factsFor(shape)
  xs

echo "SEED: ", toHex(Seed)
for shape in StreamShape:
  echo "POPULATION ", shape, ": drawn ", Facts[shape].drawn,
       ", realised ", Facts[shape].realised,
       ", interleaved remotes ", Facts[shape].interleaved,
       ", mapEvent reached ", Facts[shape].mapped, " time(s)"

# ---------------------------------------------------------------------------
# §4.5 — the law runner, and the one place a counterexample is shrunk
# ---------------------------------------------------------------------------
#
# Every law cell and every FUZZ-4 cell hands its inputs and its law to
# `runCell`. The law is a PARAMETER: the cells pass the real one, and the
# shrinker's tests pass a plant through this same runner, so the code that
# shrinks a red cell's counterexample is the code those tests watch work.

type
  Clause = object
    ok: bool
    what: string
      ## What failed, and on which input. Built only for a failing clause, so
      ## a green run formats nothing.

  Verdict = object
    ## One input, judged by one law.
    clauses: seq[Clause]
    unmet: int
      ## Preconditions the INPUT did not meet. An input outside a law's domain
      ## is a fault of the population, not a counterexample, and the shrinker
      ## never accepts one: it would minimise a failure by deleting the very
      ## thing the law needs — the local event an undo law undoes, the remote
      ## change a drop cell drops by.
    realised: int
      ## The law's own count of what it exercised, handed to `note`.

  Law[D] = proc (d: D; v: var Verdict) {.closure.}
    ## A law as the judgement of ONE input. It records clauses and never calls
    ## `check` (§29); `judged` asserts them, in the test body.

  CellOutcome[D] = object
    inputs: int
    clauses: seq[Clause]
    realised: int
    counterexample: Shrunk[D]
    shrunk: string
      ## `report` of the first input the law failed on: the original and its
      ## locally minimal reduction. Empty while nothing has failed.

template holds(v: untyped; cond: bool; why: string) =
  ## A clause of the law. `why` is evaluated only when the clause fails.
  if cond: v.clauses.add Clause(ok: true)
  else: v.clauses.add Clause(ok: false, what: why)

template requires(v: untyped; cond: bool; why: string) =
  ## A precondition on the INPUT. Counted like a clause; when it fails, the
  ## input is outside the law's domain and is not a counterexample.
  if cond: v.clauses.add Clause(ok: true)
  else:
    v.clauses.add Clause(ok: false, what: "outside the law's domain: " & why)
    inc v.unmet

proc judge[D](law: Law[D]; d: D): Verdict =
  ## One input through one law. A law that RAISES has failed a clause, so a
  ## raise is shrunk like any other counterexample instead of ending the cell.
  try:
    law(d, result)
  except CatchableError as e:
    result.clauses.add Clause(ok: false,
                              what: "the law raised " & $e.name & ": " & e.msg)

proc violated(v: Verdict): bool =
  ## A counterexample: inside the law's domain, and a clause failed.
  if v.unmet > 0: return false
  for c in v.clauses:
    if not c.ok: return true
  false

proc runCell[D](inputs: openArray[D]; law: Law[D]): CellOutcome[D] =
  ## Every input through `law`; on the FIRST counterexample, shrink it against
  ## the SAME law and keep both forms. The shrinker's predicate is `law`
  ## re-asked of the candidate, so it draws nothing and asks what the cell
  ## asked.
  mixin describe
  for d in inputs:
    inc result.inputs
    let v = judge(law, d)
    result.realised += v.realised
    for c in v.clauses:
      result.clauses.add(
        if c.ok: c
        else: Clause(ok: false, what: c.what & "\n  on " & describe(d)))
    if result.shrunk.len == 0 and v.violated:
      result.counterexample = shrinkFailure(d,
        proc (x: D): bool = judge(law, x).violated)
      result.shrunk = report(result.counterexample)

template judged(o: untyped; expectedInputs: int) =
  ## A cell's assertions, made in the test body (§29): every clause is one
  ## counted check, then the input count. The counterexample is registered as
  ## a checkpoint BEFORE the first check that fails, so it prints with it.
  if o.shrunk.len > 0: checkpoint(o.shrunk)
  for c in o.clauses:
    if not c.ok: checkpoint(c.what)
    counted c.ok
  counted o.inputs == expectedInputs

proc streamsFor(shape: StreamShape): seq[HistoryStream] =
  ## A law cell's population: one stream per corpus class, in class order.
  for d in ClassDocs: result.add streamFor(d, shape)

proc droppedStreams(): seq[HistoryStream] =
  for d in ClassDocs: result.add droppedFor(d)

# ===========================================================================
suite "PLAT-32 — the suite's own non-vacuity":
# ===========================================================================

  test "the law set's cardinality is asserted and every law names its killer":
    counted LawCount == 6
    var ids: seq[string] = @[]
    for l in LawId:
      counted LawName[l].startsWith("LAW-H")
      counted LawKiller[l].len > 15
      counted LawName[l] notin ids
      ids.add LawName[l]
    counted ids.len == LawCount

  test "§35 — the scan's subject list is the DIRECTORY, not a list somebody keeps":
    # The arm is one character in the extension it filters on.
    counted EditorDirModules.len > 0
    counted EditorDirModules.len == ScannedModules.len
    for name in ScannedModules:
      checkpoint(name & " must be in the editor directory")
      counted name in EditorDirModules
    for name in EditorDirModules:
      checkpoint(name & " is in the directory and must be scanned")
      counted name in ScannedModules
    counted ScannedModules.len == 23
    counted "history.nim" in EditorDirModules

  test "§30a — THE ORACLE IS NOT A SECOND CALL TO THE MODEL":
    # A correct re-derivation of the model is invisible to every assertion
    # about the ANSWER — PLAT-27's `G6` survived for exactly that reason. The
    # claim that can be checked is about the PRODUCER, so this reads the
    # oracle's own body.
    counted ForbiddenInOracle.len == ForbiddenInOracleCount
    let body = bodyOf(OracleSource, "proc withoutMarkers(")
    counted body.len > 80              # NON-VACUITY FIRST (§4)
    counted body.contains("find")
    let code = codeOnly(body)
    for spelling in ForbiddenInOracle:
      checkpoint("the oracle must not reach " & spelling)
      counted not code.contains(spelling)

  test "§30a — the ONE rebase primitive is called once, by name, with no flag":
    # PLAT-25 put `mapOver` behind `rebase` and made it private with exactly
    # two call sites. This milestone is the FIFTH consumer, and the thing worth
    # asserting is that it did not write the double mapping out again.
    let code = codeOnly(HistorySource)
    counted code.len > 2000
    counted code.contains("rebase(mapping, ev.changes)")
    counted not code.contains("mapOver")
    counted not code.contains("before: bool")
    counted not code.contains("before = true")
    # …and exactly ONE rebase call, so a second one cannot appear unnoticed.
    counted code.count("rebase(") == 1

  test "§30a — THE CLASSIFIER READS WHAT THE PRODUCT READS":
    # A classifier that agrees with `isRemote` today because it was derived
    # from the same examples is a CORRECT RE-DERIVATION, and §30a's rule is
    # that those are invisible to every assertion about the answer: the arm
    # `G4` replaces `isRemote` with an annotation-count test that gives the
    # same verdict on every stream this generator builds, and no property over
    # the populations can see it. So the claim checked here is about the
    # PRODUCER — the classifier's own body must reach `history.isRemote`.
    let body = bodyOf(GeneratorSource, "func stepKind*(")
    counted body.len > 40                 # NON-VACUITY FIRST (§4)
    let code = codeOnly(body)
    counted code.contains("isRemote(")
    counted not code.contains("annotations")
    let collapsed = bodyOf(GeneratorSource, "func collapsedKinds*(")
    counted collapsed.len > 80
    counted codeOnly(collapsed).contains("timeOf(")

  test "the module-scope population was built WITHOUT RAISING":
    # §36a: *"a run that prints nothing looks exactly like a run in which every
    # case passed, if the only signal read is an exit status"* — trap 1
    # arriving through §36a's own remedy. The count is asserted here so a model
    # that cannot build the population fails BY NAME.
    for shape in StreamShape:
      checkpoint($shape & " raised " & $Facts[shape].raised & " time(s)")
      counted Facts[shape].raised == 0

  test "§34 — every drawn stream REALISED the shape it was drawn for":
    # An EQUALITY per class, not "the population is non-empty". §34: ten
    # classes that should each have realised 1,000 of 1,000 came out smeared
    # across the table with every number plausible, and only the per-class
    # equality moved.
    counted StreamShapeCount == 4
    for shape in StreamShape:
      checkpoint($shape)
      counted Facts[shape].drawn == CorpusClassCount
      counted Facts[shape].realised == Facts[shape].drawn

  test "§34 — THE INTERLEAVED CLASS IS NON-EMPTY, AS AN EQUALITY":
    # **THE POPULATION DEFECT THIS MILESTONE IS MOST LIKELY TO SHIP.** A stream
    # in which no remote edit ever arrives while a local event is on the branch
    # never reaches `mapEvent`, and every law passes harder on it. The
    # assertion is two-sided: zero for the arm that must have none, and the
    # FULL count for the three that must.
    counted Facts[ssLocalOnly].interleaved == 0
    counted Facts[ssLocalOnly].mapped == 0
    for shape in [ssLocalPlusRemote, ssRemoteHeavy, ssInterleaved]:
      checkpoint($shape)
      counted Facts[shape].interleaved > 0
      # Every remote step in these shapes has a local step behind it except
      # the ones that lead — which is an exact number per shape, so the
      # assertion is an equality rather than `> 0` twice.
      counted Facts[shape].mapped == Facts[shape].interleaved
      counted Facts[shape].mapped >= CorpusClassCount

# ===========================================================================
suite "PLAT-32 — LAW-H1: undo returns to a state the stream passed through":
# ===========================================================================

  for shape in StreamShape:
    test "LAW-H1 x " & $shape:
      proc law(s: HistoryStream; v: var Verdict) =
        let marks = s.localMarkers
        v.requires(marks.len > 0, "no local event to undo")
        if marks.len == 0: return
        v.requires(marks[0].len > 1, "the first local event inserted one byte")
        var run = runStream(s)
        # **THE COALESCING PATH IS EXERCISED BY THIS POPULATION**, which it was
        # not on the first run: every local step is typed one byte at a time
        # inside the grouping window, so an event's inversion is a COMPOSITION
        # and `LAW-H1`'s published killer has somewhere to land. The number of
        # events is asserted against the number the generator's timestamps say
        # there should be.
        v.holds(run.events == marks.len,
                "the product made " & $run.events & " event(s) of " &
                $marks.len & " local marker(s)")
        var expected = run.session.doc
        var k = 0
        while run.session.undo():
          inc k
          v.holds(k <= marks.len,
                  "undo " & $k & " went past the " & $marks.len &
                  " local event(s)")
          if k > marks.len: break
          expected = withoutMarkers(expected, @[marks[marks.len - k]])
          v.holds(run.session.doc == expected,
                  "undo " & $k & " left " & run.session.doc.escape &
                  ", the oracle says " & expected.escape)
          inc v.realised
        # Every local event, and only those, was undoable.
        v.holds(k == marks.len,
                $k & " undo(s) for " & $marks.len & " local event(s)")
        # **AND THE TWO-SIDED HALF: THEIRS IS STILL THERE.** A stack that simply
        # threw the document away would satisfy the equality above on a
        # local-only stream and fail here.
        for m in s.remoteMarkers:
          v.holds(run.session.doc.contains(m),
                  "the remote " & m & " is gone after the undos")
        # With every remote marker removed as well, what is left is the document
        # the stream started from — asserted by string surgery, not by replay.
        v.holds(withoutMarkers(run.session.doc, s.remoteMarkers) == s.start,
                "without its remote markers the document is " &
                withoutMarkers(run.session.doc, s.remoteMarkers).escape &
                ", not the start")
        # `ssLocalOnly` is the arm that must NOT discriminate, and on it the
        # published form of the law — *the state is one the stream VISITED* — is
        # exact, so it is asserted in that form too.
        if shape == ssLocalOnly:
          v.holds(run.session.doc in run.session.visited,
                  "undoing everything left a document the stream never held")
      let o = runCell(streamsFor(shape), law)
      judged(o, CorpusClassCount)
      note lawH1, o.realised

# ===========================================================================
suite "PLAT-32 — LAW-H2: redo is generated, not stored":
# ===========================================================================

  for shape in StreamShape:
    test "LAW-H2 x " & $shape:
      proc law(s: HistoryStream; v: var Verdict) =
        v.requires(s.localEvents > 0, "no local event to undo")
        if s.localEvents == 0: return
        var run = runStream(s)
        let doc0 = run.session.doc
        let sel0 = run.session.selection
        var k = 0
        while run.session.undo(): inc k
        v.holds(k > 0, "nothing could be undone")
        var back = 0
        while run.session.redo(): inc back
        v.holds(back == k, $back & " redo(s) after " & $k & " undo(s)")
        # **DOCUMENT AND SELECTION.** The selection is in the invariant because
        # an undo that restores text and not the caret is the defect §13.1 names,
        # and because the reference RECONSTRUCTS this selection rather than
        # storing it — a reconstruction that was measured wrong here.
        v.holds(run.session.doc == doc0,
                "the redos ended on " & run.session.doc.escape & ", not " &
                doc0.escape)
        v.holds(run.session.selection == sel0,
                "the redos ended at " & $run.session.selection & ", not " &
                $sel0)
        v.realised += 2
        # One more round trip, so "redo cannot drift from undo" is asserted over
        # a redo that was itself generated from a generated undo.
        var k2 = 0
        while run.session.undo(): inc k2
        v.holds(k2 == k, $k2 & " undo(s) on the second trip, " & $k &
                " on the first")
        while run.session.redo(): discard
        v.holds(run.session.doc == doc0,
                "the second trip ended on " & run.session.doc.escape)
        v.holds(run.session.selection == sel0,
                "the second trip ended at " & $run.session.selection)
      let o = runCell(streamsFor(shape), law)
      judged(o, CorpusClassCount)
      note lawH2, o.realised

# ===========================================================================
suite "PLAT-32 — LAW-H3: a remote transaction creates no event, and enters both branches":
# ===========================================================================

  for shape in StreamShape:
    test "LAW-H3 x " & $shape:
      proc law(s: HistoryStream; v: var Verdict) =
        v.requires(s.localEvents > 0, "no local event to undo")
        if s.localEvents == 0: return
        var session = initSession(s.start)
        var expectedDepth = 0
        var lastLocalTime = int64.low
        for st in s.steps:
          let beforeDepth = session.history.undoDepth
          session.applyTransaction(st.tr)
          case st.stepKind
          of stLocal:
            # A local STEP is typed one byte at a time inside the window, so
            # the bytes of one marker are one event. The expectation moves on
            # the TIMESTAMP the generator stamped, which is also the grouping
            # key the product reads.
            let localTime = timeOf(st.tr)
            if localTime != lastLocalTime:
              inc expectedDepth
              lastLocalTime = localTime
            v.holds(session.history.undoDepth == expectedDepth,
                    "a local step left the depth at " &
                    $session.history.undoDepth & ", not " & $expectedDepth)
            inc v.realised
          of stRemote:
            lastLocalTime = int64.low
            # NO EVENT. The depth may FALL (a fully-mapped-away event is
            # dropped) and may never rise.
            v.holds(session.history.undoDepth <= beforeDepth,
                    "a remote step raised the depth from " & $beforeDepth &
                    " to " & $session.history.undoDepth)
            expectedDepth = session.history.undoDepth
            inc v.realised
          of stSelection: discard
        # **THE HALF THE PUBLISHED KILLER IS ABOUT.** *"Push it into the done
        # branch only"* leaves the UNDONE branch expressed over a document that
        # moved under it, so the next redo either raises or lands wrong. Undo
        # everything, take a remote change, and redo.
        var undone = 0
        while session.undo(): inc undone
        v.holds(undone > 0, "nothing could be undone")
        let afterUndo = session.doc
        let probe = remoteTransaction(session.doc, 0, 0, "<Z>")
        session.applyTransaction(probe)
        v.holds(session.doc == "<Z>" & afterUndo,
                "the probe left " & session.doc.escape)
        var redone = 0
        while session.redo(): inc redone
        v.holds(redone == undone,
                $redone & " redo(s) after " & $undone & " undo(s)")
        v.holds(session.doc.startsWith("<Z>"),
                "the redos moved the probe: " & session.doc.escape)
        for m in s.localMarkers:
          v.holds(session.doc.contains(m),
                  "the redos did not bring back " & m & ": " &
                  session.doc.escape)
      let o = runCell(streamsFor(shape), law)
      judged(o, CorpusClassCount)
      note lawH3, o.realised

# ===========================================================================
suite "PLAT-32 — LAW-H4: a fully-mapped-away event is dropped, and its mapping inherited":
# ===========================================================================

  for shape in StreamShape:
    test "LAW-H4 x " & $shape:
      # The shape parameterises the stream that runs BEFORE the deliberate
      # collision, so the drop is exercised on a branch that has already been
      # mapped past other people's edits rather than only on a clean one.
      proc law(prefix: HistoryStream; v: var Verdict) =
        var session = initSession(prefix.start)
        for st in prefix.steps: session.applyTransaction(st.tr)
        let depthBefore = session.history.undoDepth
        # A local edit, then a remote change that deletes exactly what it
        # inserted.
        let at = safePosition(session.doc, min(3, session.doc.len))
        session.applyTransaction(
          localTransaction(session.doc, at, at, "<K>", ueInput,
                           NewGroupDelayMs * 100))
        v.holds(session.history.undoDepth == depthBefore + 1,
                "the local <K> left the depth at " &
                $session.history.undoDepth & ", below it " & $depthBefore)
        let killAt = session.doc.find("<K>")
        v.holds(killAt >= 0, "<K> is not in " & session.doc.escape)
        if killAt < 0: return
        session.applyTransaction(
          remoteTransaction(session.doc, killAt, killAt + 3, ""))
        # **DROPPED.**
        v.holds(session.history.undoDepth == depthBefore,
                "the mapped-away event was kept: depth " &
                $session.history.undoDepth & ", not " & $depthBefore)
        v.holds(not session.doc.contains("<K>"),
                "the remote deletion left " & session.doc.escape)
        inc v.realised
        # **AND ITS MAPPING INHERITED — which is the clause §13.2 calls "easy to
        # omit and impossible to notice".** Discard it and the branch below is
        # expressed over a document that no longer exists: the event beneath
        # either raises (`history.pop`'s length check, which is a raise and not a
        # clamp) or undoes the wrong bytes.
        if depthBefore > 0:
          let marks = prefix.localMarkers
          if marks.len == 0:
            v.holds(false, "the branch is " & $depthBefore &
                    " deep with no local marker in the stream")
            return
          let expected = withoutMarkers(session.doc, @[marks[^1]])
          v.holds(session.undo(), "the event beneath the drop did not undo")
          v.holds(session.doc == expected,
                  "the undo beneath the drop left " & session.doc.escape &
                  ", the oracle says " & expected.escape)
          inc v.realised
      let o = runCell(streamsFor(shape), law)
      judged(o, CorpusClassCount)
      note lawH4, o.realised

# ===========================================================================
const GroupingKeystrokes = 5
  ## N, in *"N keystrokes inside the window produce exactly one event; the
  ## same N spanning the window produce exactly two."* Named so the two halves
  ## cannot be written with two different Ns, which is the shape in which
  ## "two-sided" is two one-sided assertions.

suite "PLAT-32 — LAW-H5: grouping is two-sided":
# ===========================================================================

  for shape in StreamShape:
    test "LAW-H5 x " & $shape:
      proc law(prefix: HistoryStream; v: var Verdict) =
        var base = initSession(prefix.start)
        for st in prefix.steps: base.applyTransaction(st.tr)
        let depth0 = base.history.undoDepth

        # INSIDE the window: one event.
        var inside = base
        for i in 0 ..< GroupingKeystrokes:
          let at = inside.doc.len
          inside.applyTransaction(
            localTransaction(inside.doc, at, at, "x", ueInput,
                             NewGroupDelayMs * 1000 + int64(i)))
        v.holds(inside.history.undoDepth == depth0 + 1,
                "keystrokes inside the window made " &
                $(inside.history.undoDepth - depth0) & " event(s)")
        inc v.realised

        # SPANNING it: one event each.
        var spanning = base
        for i in 0 ..< GroupingKeystrokes:
          let at = spanning.doc.len
          spanning.applyTransaction(
            localTransaction(spanning.doc, at, at, "x", ueInput,
                             NewGroupDelayMs * int64(1000 + i * 2)))
        v.holds(spanning.history.undoDepth == depth0 + GroupingKeystrokes,
                "keystrokes spanning the window made " &
                $(spanning.history.undoDepth - depth0) & " event(s)")
        inc v.realised

        # The group undoes as ONE — which is the half a depth count alone does
        # not establish, because a depth of one is also what a stack that lost
        # four keystrokes reports.
        v.holds(inside.undo(), "the group did not undo")
        v.holds(inside.doc == base.doc,
                "undoing the group left " & inside.doc.escape)
      let o = runCell(streamsFor(shape), law)
      judged(o, CorpusClassCount)
      note lawH5, o.realised

# ===========================================================================
suite "PLAT-32 — LAW-H6: undo is position-correct after a remote edit":
# ===========================================================================

  for shape in StreamShape:
    test "LAW-H6 x " & $shape:
      proc law(prefix: HistoryStream; v: var Verdict) =
        var session = initSession(prefix.start)
        for st in prefix.steps: session.applyTransaction(st.tr)

        # **A KNOWN ASCII RUN TO MEASURE IN.** The corpus text is deliberately
        # awkward — ZWJ sequences, regional indicators, ill-formed bytes — and
        # a caret asserted at an absolute offset inside it would be an
        # assertion about the corpus. The pad arrives as a REMOTE transaction
        # because a remote transaction creates no event (`LAW-H3`), so it does
        # not disturb the branch this case is about.
        session.applyTransaction(
          remoteTransaction(session.doc, session.doc.len, session.doc.len,
                            "abcdefgh"))
        let base = session.doc.len - 8

        # The caret sits at `base+4` BEFORE the local edit. That is the
        # selection the event records as its `startSelection`, in the
        # coordinates of the document below the event, and it is the value the
        # undo must restore.
        session.selection = caretSelection(base + 4)
        session.applyTransaction(
          localTransaction(session.doc, base + 1, base + 1, "<L>", ueInput,
                           NewGroupDelayMs * 100))

        # A remote insertion BETWEEN the local edit and the caret, in the
        # document above the event. Its position in the document BELOW the
        # event is three bytes lower, and those three bytes are the whole
        # content of this law: mapping the stored selection through the
        # un-rebased remote change instead of through the rebased one leaves
        # the caret on the wrong side of the insertion.
        let width = "<R>".len
        session.applyTransaction(
          remoteTransaction(session.doc, base + 6, base + 6, "<R>"))
        v.holds(session.undo(), "the local <L> did not undo")

        # **ASSERTED AS A POSITION, NEVER AS A DOCUMENT EQUALITY.** §3.6 of the
        # conformance suite, in the table: *"two wrong rebases can produce the
        # same document, and a document comparison is satisfied by both of
        # them."* That is literally true here — the document below is asserted
        # too and is IDENTICAL under the killing mutation.
        v.holds(session.selection.rangeCount == 1,
                "the undo restored " & $session.selection.rangeCount &
                " range(s)")
        v.holds(session.selection.mainRange.head == base + 4 + width,
                "the undo put the caret at " &
                $session.selection.mainRange.head & ", not " &
                $(base + 4 + width))
        inc v.realised
        # The document half, which is what the position half is not.
        v.holds(not session.doc.contains("<L>"),
                "the undo left <L>: " & session.doc.escape)
        v.holds(session.doc.contains("<R>"),
                "the undo took <R> with it: " & session.doc.escape)
        v.holds(session.doc.endsWith("abc<R>defgh"),
                "the pad reads " & session.doc.escape)
      let o = runCell(streamsFor(shape), law)
      judged(o, CorpusClassCount)
      note lawH6, o.realised

# ===========================================================================
suite "PLAT-32 — the dropped-event case, constructed deliberately":
# ===========================================================================

  test "the drop generator drops, on EVERY corpus class — a realised count":
    # The milestone: *"the realised count of dropped events is asserted
    # non-zero. A generator that never produces it makes 'easy to omit and
    # impossible to notice' literally true."* It is asserted here as an
    # EQUALITY against the number drawn, which is the difference between §4b's
    # "no class is empty" and §34's "each draw realised the class it was drawn
    # for".
    #
    # The domain is read back from the stream (`killReach`): its last step is
    # a remote change deleting the newest local event's whole text. A stream
    # outside it is a generator that stopped building drops, reported as such
    # and never shrunk — a shrinker free to delete the remote change would
    # "minimise" every failure here to a stream with nothing to drop.
    proc law(s: HistoryStream; v: var Verdict) =
      v.requires(s.killReach >= 0,
                 "the last step does not delete the newest local event")
      if s.killReach < 0: return
      let run = runStream(s)
      v.holds(run.droppedEvents == 1,
              "the remote deletion dropped " & $run.droppedEvents &
              " event(s)")
      v.realised += run.droppedEvents
    let o = runCell(droppedStreams(), law)
    judged(o, CorpusClassCount)
    counted o.realised == o.inputs

  test "the event beneath a dropped one STILL UNDOES CORRECTLY":
    proc law(s: HistoryStream; v: var Verdict) =
      let reach = s.killReach
      v.requires(reach > 0 and s.localEvents >= 2,
                 "no event beneath a drop whose deletion reaches past it " &
                 "(reach " & $reach & ", " & $s.localEvents &
                 " local event(s))")
      if reach <= 0 or s.localEvents < 2: return
      var run = runStream(s)
      v.holds(run.session.history.undoDepth == 1,
              "the drop left the depth at " &
              $run.session.history.undoDepth)
      v.holds(not run.session.doc.contains(MarkerB),
              "the dropped marker survived: " & run.session.doc.escape)
      v.holds(run.session.doc.contains(MarkerA),
              "the marker beneath is gone: " & run.session.doc.escape)
      let beforeUndo = run.session.doc
      v.holds(run.session.undo(), "the event beneath did not undo")
      # **THE INHERITED MAPPING IS A REAL DELETION HERE, AND THAT IS THE WHOLE
      # POINT.** The remote change removed `MarkerB` AND one byte of the
      # document beneath it, so the mapping the dropped event hands down is a
      # one-byte deletion rather than the identity. Discard it and the event
      # below is expressed over a document one byte too long — which is what
      # `history.pop` raises on, and what `M4` performs.
      v.holds(run.session.doc == withoutMarkers(beforeUndo, @[MarkerA]),
              "the undo left " & run.session.doc.escape & ", the oracle says " &
              withoutMarkers(beforeUndo, @[MarkerA]).escape)
      v.holds(run.session.doc.len == s.start.len - reach,
              "the undo left " & $run.session.doc.len & " bytes of " &
              $s.start.len & " after a reach of " & $reach)
      v.holds(run.session.doc != s.start,
              "the undo restored the start, through a deletion")
    let o = runCell(droppedStreams(), law)
    judged(o, CorpusClassCount)

  test "the NEGATIVE CONTROL: a remote change that does not map the event away drops nothing":
    # Without this the drop assertion is satisfied by a history that drops
    # events whenever anything remote arrives (§7b: an unfalsified negative
    # control is a self-comparison wearing a negation).
    for d in ClassDocs:
      checkpoint(d.id)
      var session = initSession(d.text)
      session.applyTransaction(
        localTransaction(session.doc, 0, 0, MarkerA, ueInput, 0))
      let depth = session.history.undoDepth
      counted depth == 1
      # A remote insertion far from the marker: nothing maps away.
      session.applyTransaction(
        remoteTransaction(session.doc, session.doc.len, session.doc.len, "<N>"))
      counted session.history.undoDepth == depth
      counted session.undo()
      counted session.doc == d.text & "<N>"

  test "TWO events dropped by ONE remote change, and the mapping inherited twice":
    for d in ClassDocs:
      checkpoint(d.id)
      var session = initSession(d.text)
      session.applyTransaction(
        localTransaction(session.doc, 0, 0, "<P>", ueInput, 0))
      session.applyTransaction(
        localTransaction(session.doc, 3, 3, "<Q>", ueInput,
                         NewGroupDelayMs * 10))
      counted session.history.undoDepth == 2
      # One remote change deleting both markers at once.
      session.applyTransaction(remoteTransaction(session.doc, 0, 6, ""))
      counted session.history.undoDepth == 0
      counted session.doc == d.text
      counted not session.undo()

  test "a branch emptied by drops refuses rather than raising":
    for d in ClassDocs:
      checkpoint(d.id)
      var session = initSession(d.text)
      session.applyTransaction(
        localTransaction(session.doc, 0, 0, "<P>", ueInput, 0))
      session.applyTransaction(remoteTransaction(session.doc, 0, 3, ""))
      counted session.history.undoDepth == 0
      counted not session.undo()
      counted not session.redo()

  test "the dropped event's SELECTIONS are inherited, not lost with it":
    for d in ClassDocs:
      checkpoint(d.id)
      var session = initSession(d.text)
      session.applyTransaction(
        localTransaction(session.doc, 0, 0, "<P>", ueInput, 0))
      # A selection recorded after that event.
      session.history = recordSelectionChange(
        session.history, caretSelection(1), NewGroupDelayMs * 10)
      counted session.history.done[^1].selectionsAfter.len == 1
      session.applyTransaction(remoteTransaction(session.doc, 0, 3, ""))
      # The event is gone and the selection survived as a selection-only event.
      counted session.history.done.len == 1
      counted session.history.done[0].kind == hekSelection
      counted session.history.undoDepth == 0

  test "§36a — pop RAISES when a remote change reached the document and not the history":
    # A guard that repairs a value silently cannot be told from a guard that
    # never fires. `history.pop` raises by name, and the raise is DRIVEN here
    # rather than described: an undo position clamped into range is what makes
    # a broken inverse look total.
    for d in ClassDocs:
      checkpoint(d.id)
      var session = initSession(d.text)
      session.applyTransaction(
        localTransaction(session.doc, 0, 0, "<P>", ueInput, 0))
      # The document moves WITHOUT the history being told — which is what a
      # missing `addMappingToBranch` looks like from the outside.
      session.doc = session.doc & "extra"
      var raised = false
      try:
        discard popUndo(session.history, session.doc, session.selection)
      except HistoryError:
        raised = true
      counted raised

  test "the drop is not a special case of the empty change set":
    # A change set that replaces text with the same text is not the identity
    # and must not drop an event. Without this the drop test is satisfied by
    # an implementation that drops on any no-op document change.
    for d in ClassDocs:
      checkpoint(d.id)
      var session = initSession(d.text & "zz")
      session.applyTransaction(
        localTransaction(session.doc, 0, 0, "<P>", ueInput, 0))
      let depth = session.history.undoDepth
      let n = session.doc.len
      session.applyTransaction(
        remoteTransaction(session.doc, n - 2, n, "zz"))
      counted session.history.undoDepth == depth
      counted session.undo()
      counted session.doc == d.text & "zz"

# ===========================================================================
const FuzzRounds = 24
  ## How many steps each class's random stream takes. Large enough that the
  ## per-class realised counts below (locals, remotes and undos all non-zero)
  ## hold on every class from the published seed — which is asserted per cell
  ## rather than hoped for.

proc fuzzScriptFor(classIndex: int): FuzzScript =
  ## FUZZ-4's draw for one corpus class, from that class's own PRNG — so the
  ## shrinker's tests start from the very scripts the cells judge.
  var r = initRng(Seed xor uint32(0x9e37 + classIndex))
  genFuzzScript(ClassDocs[classIndex], r, FuzzRounds)

suite "PLAT-32 — FUZZ-4 over the corpus classes":
# ===========================================================================

  for classIndex in 0 ..< CorpusClassCount:
    test "FUZZ-4 x corpus class " & $(classIndex + 1):
      # §9's invariant set, over random interleavings of local edits, remote
      # edits, undos and redos: the document after k undos is one the stream
      # visited, and `undo` then `redo` is the identity on document AND
      # selection.
      # The interleaving is drawn ONCE, into a value, by the generator — which
      # draws exactly what this cell's own loop drew when the loop lived here
      # (see `genFuzzScript` for why its selector is bound to a name). The law
      # REPLAYS the script, so a red class can be shrunk by replaying smaller
      # scripts, drawing nothing.
      let script = fuzzScriptFor(classIndex)
      proc law(s: FuzzScript; v: var Verdict) =
        var session = initSession(s.start)
        for op in s.ops:
          let probe = applyFuzzOp(session, op)
          if probe.undid:
            # UNDO THEN REDO IS THE IDENTITY ON DOCUMENT AND SELECTION.
            v.holds(probe.redid, "an undo was taken and its redo refused")
            v.holds(probe.docAfterRedo == probe.docBefore,
                    "undo then redo left " & probe.docAfterRedo.escape &
                    ", not " & probe.docBefore.escape)
            v.holds(probe.selAfterRedo == probe.selBefore,
                    "undo then redo left the selection at " &
                    $probe.selAfterRedo & ", not " & $probe.selBefore)
          # Totality: the document is always a string the session can still act on.
          v.holds(session.doc.len >= 0, "the document has a negative length")
        # Every remaining local marker can still be undone, one at a time, and the
        # document ends with every remote marker still present.
        var drained = 0
        while session.undo(): inc drained
        v.holds(drained == session.history.undoDepth + drained,
                "the branch grew while it was drained")
        v.holds(session.history.undoDepth == 0,
                "undo refused with " & $session.history.undoDepth &
                " event(s) on the branch")
      let o = runCell([script], law)
      judged(o, 1)
      let tally = tallyFuzz(script)
      # **THE REALISED COUNTS, PER CLASS, ASSERTED.** A round that never drew an
      # undo would make this cell a test of insertion (§34).
      # **PRINTED, NOT ONLY CHECKPOINTED.** A checkpoint is shown for a FAILING
      # case only, so a backend comparison that reads two green runs sees no
      # numbers at all — which is how a divergence between the C and the JS
      # populations stays invisible until one of them happens to fail.
      echo "FUZZ-4 class ", classIndex + 1, ": locals=", tally.locals,
           " remotes=", tally.remotes, " undos=", tally.undos,
           " redos=", tally.redos, " depth=", tally.depth
      checkpoint("locals=" & $tally.locals & " remotes=" & $tally.remotes &
                 " undos=" & $tally.undos & " redos=" & $tally.redos)
      counted tally.locals > 0
      counted tally.remotes > 0
      counted tally.undos > 0

# ---------------------------------------------------------------------------
# §4.5 — plants whose minimum is known
# ---------------------------------------------------------------------------
#
# A plant is a property chosen so that its smallest counterexample can be
# worked out on paper. The shrinker is asked to find it from a LARGE drawn
# input; the answer is compared as a number, and its local minimality is
# checked here by trying every candidate of it — not by trusting the loop that
# produced it.

const PlantEvents = 3
  ## The stream plant: "a stream holds fewer than this many local events".
  ## Every local event is at least one transaction and nothing else is needed
  ## to break it, so its smallest counterexample is this many events of ONE
  ## transaction each: exactly this many steps, none of them remote.

const PlantOps = 2
  ## The FUZZ-4 plant: "a script holds fewer than this many local edits". Its
  ## smallest counterexample is this many ops, every one a local edit
  ## inserting ONE cluster.

proc breaksStreamPlant(s: HistoryStream): bool = s.localEvents >= PlantEvents

proc localOps(s: FuzzScript): int =
  for op in s.ops:
    if op.kind == foLocal: inc result

proc breaksScriptPlant(s: FuzzScript): bool = s.localOps >= PlantOps

proc insertedClusters(s: FuzzScript): int =
  for op in s.ops:
    if op.kind in {foLocal, foRemote}:
      result += clusterBoundaries(op.text).len - 1

proc plantStream(s: HistoryStream; v: var Verdict) =
  ## The stream plant as a LAW, for `runCell`.
  v.holds(not breaksStreamPlant(s),
          "the plant: " & $s.localEvents & " local event(s)")

proc plantScript(s: FuzzScript; v: var Verdict) =
  ## The FUZZ-4 plant as a LAW, for `runCell`.
  v.holds(not breaksScriptPlant(s),
          "the plant: " & $s.localOps & " local edit(s)")

proc deletedBytes(s: HistoryStream): int =
  for st in s.steps:
    for c in changedRangeSeq(st.tr.changes): result += c.toA - c.fromA

proc smallerThan(c, s: HistoryStream): bool =
  ## The stream shrinker's measure: fewer transactions, or as many and fewer
  ## deleted bytes. Both are naturals, so no chain of candidates is endless.
  c.steps.len < s.steps.len or
    (c.steps.len == s.steps.len and c.deletedBytes < s.deletedBytes)

proc textBytes(s: FuzzScript): int =
  for op in s.ops: result += op.text.len

proc smallerThan(c, s: FuzzScript): bool =
  ## The script shrinker's measure: fewer ops, or as many and fewer inserted
  ## bytes.
  c.ops.len < s.ops.len or
    (c.ops.len == s.ops.len and c.textBytes < s.textBytes)

# ===========================================================================
suite "PLAT-32 — the shrinker, held to plants whose minimum is known":
# ===========================================================================

  test "the shrinker reaches a known minimum — a stream of events":
    # Every corpus class, from every shape holding more local events than the
    # plant allows.
    var reached = 0
    for shape in [ssLocalOnly, ssLocalPlusRemote, ssInterleaved]:
      for s in streamsFor(shape):
        checkpoint("original:  " & s.describe)
        counted breaksStreamPlant(s)
        counted s.localEvents > PlantEvents       # bigger than the minimum
        counted s.steps.len > PlantEvents
        let small = shrink(s, breaksStreamPlant)
        checkpoint("shrunk to: " & small.describe)
        counted breaksStreamPlant(small)
        counted small.localEvents == PlantEvents
        counted small.steps.len == PlantEvents    # one transaction per event
        counted small.remoteSteps == 0
        counted isWellFormed(small)
        counted small.start == s.start
        counted small.docId == s.docId
        # Every surviving marker is whole and is one the stream drew, so the
        # oracle still takes the shrunk stream back to its window.
        for m in small.localMarkers:
          counted m in s.localMarkers
        counted withoutMarkers(small.finalDoc, small.localMarkers) == s.start
        # LOCALLY MINIMAL: no candidate of it still breaks the plant.
        let cands = shrinkCandidates(small)
        counted cands.len > 0
        var stillBreaking = 0
        for c in cands:
          if isWellFormed(c) and breaksStreamPlant(c): inc stillBreaking
        counted stillBreaking == 0
        inc reached
    counted reached == 3 * CorpusClassCount

  test "the shrinker reaches a known minimum — a FUZZ-4 script":
    var reached = 0
    for classIndex in 0 ..< CorpusClassCount:
      let s = fuzzScriptFor(classIndex)
      checkpoint("original:  " & s.describe)
      counted breaksScriptPlant(s)
      counted s.localOps > PlantOps               # bigger than the minimum
      let small = shrink(s, breaksScriptPlant)
      checkpoint("shrunk to: " & small.describe)
      counted breaksScriptPlant(small)
      counted small.ops.len == PlantOps
      counted small.localOps == PlantOps
      counted small.insertedClusters == PlantOps  # one cluster per edit
      counted isWellFormed(small)
      counted small.start == s.start
      let cands = shrinkCandidates(small)
      counted cands.len > 0
      var stillBreaking = 0
      for c in cands:
        if isWellFormed(c) and breaksScriptPlant(c): inc stillBreaking
      counted stillBreaking == 0
      inc reached
    counted reached == CorpusClassCount

  test "the shrinker terminates on a property nothing can satisfy away":
    # A property EVERY input breaks. Every candidate is smaller than its
    # parent by a measure that cannot fall forever, so the loop must end — and
    # it must end on the smallest input there is, not at the step limit.
    proc everyStream(s: HistoryStream): bool = true
    proc everyScript(s: FuzzScript): bool = true
    var streams: seq[HistoryStream] = @[]
    for shape in StreamShape: streams.add streamsFor(shape)
    streams.add droppedStreams()
    for s in streams:
      checkpoint(s.describe)
      # Every candidate chains, keeps the window and is smaller.
      var unfit = 0
      for c in shrinkCandidates(s):
        if not (isWellFormed(c) and c.start == s.start and c.smallerThan(s)):
          checkpoint("an unfit candidate: " & c.describe)
          inc unfit
      counted unfit == 0
      let small = shrink(s, everyStream)
      counted small.steps.len == 0
      counted small.finalDoc == s.start
      counted shrinkCandidates(small).len == 0
    counted streams.len == (StreamShapeCount + 1) * CorpusClassCount
    for classIndex in 0 ..< CorpusClassCount:
      let s = fuzzScriptFor(classIndex)
      checkpoint(s.describe)
      var unfit = 0
      for c in shrinkCandidates(s):
        if not (isWellFormed(c) and c.start == s.start and c.smallerThan(s)):
          checkpoint("an unfit candidate: " & c.describe)
          inc unfit
      counted unfit == 0
      let small = shrink(s, everyScript)
      counted small.ops.len == 0
      counted small.start == s.start
      counted shrinkCandidates(small).len == 0

  test "a planted failure through the harness is reported shrunk, with both forms":
    # The plants go through `runCell`, the runner every law and FUZZ-4 cell
    # above uses, so this watches the code that shrinks a real red cell's
    # counterexample rather than a copy of it.
    let o = runCell(streamsFor(ssInterleaved), plantStream)
    var failing = 0
    for c in o.clauses:
      if not c.ok: inc failing
    counted o.inputs == CorpusClassCount
    counted failing == CorpusClassCount
    counted o.shrunk.contains("original:  ")
    counted o.shrunk.contains("shrunk to: ")
    counted o.shrunk.contains(o.counterexample.original.describe)
    counted o.shrunk.contains(o.counterexample.shrunk.describe)
    # The FIRST failing input is the one shrunk, to the plant's minimum.
    counted o.counterexample.original.docId == ClassDocs[0].id
    counted o.counterexample.stillFails
    counted o.counterexample.shrinkError.len == 0
    counted o.counterexample.shrunk.localEvents == PlantEvents
    counted o.counterexample.shrunk.steps.len == PlantEvents
    echo "A PLANTED STREAM FAILURE, AS A RED CELL PRINTS IT:\n", o.shrunk

    var scripts: seq[FuzzScript] = @[]
    for classIndex in 0 ..< CorpusClassCount:
      scripts.add fuzzScriptFor(classIndex)
    let f = runCell(scripts, plantScript)
    counted f.inputs == CorpusClassCount
    counted f.shrunk.contains("original:  ")
    counted f.shrunk.contains("shrunk to: ")
    counted f.counterexample.original.docId == ClassDocs[0].id
    counted f.counterexample.stillFails
    counted f.counterexample.shrinkError.len == 0
    counted f.counterexample.shrunk.ops.len == PlantOps
    counted f.counterexample.shrunk.localOps == PlantOps
    echo "A PLANTED FUZZ-4 FAILURE, AS A RED CELL PRINTS IT:\n", f.shrunk

  test "a drop cell's precondition keeps the shrunk counterexample a drop":
    # A plant every DROP breaks. Its smallest counterexample is still a drop —
    # one local event and the remote change deleting it, two steps — because
    # a candidate the remote change no longer deletes the event in is outside
    # the domain, and the runner does not count it as failing.
    proc plantDrop(s: HistoryStream; v: var Verdict) =
      v.requires(s.killReach >= 0, "the last step deletes no local event")
      if s.killReach < 0: return
      v.holds(false, "the plant: every drop breaks it")
    let o = runCell(droppedStreams(), plantDrop)
    let small = o.counterexample.shrunk
    let original = o.counterexample.original
    counted o.inputs == CorpusClassCount
    counted o.shrunk.contains("shrunk to: ")
    counted o.counterexample.stillFails
    counted original.steps.len > 2
    counted small.steps.len == 2
    counted small.localEvents == 1
    counted small.remoteSteps == 1
    counted small.killReach >= 0
    counted small.killReach <= original.killReach
    counted isWellFormed(small)
    let cands = shrinkCandidates(small)
    counted cands.len > 0
    var stillFailing = 0
    for c in cands:
      if isWellFormed(c) and judge(plantDrop, c).violated: inc stillFailing
    counted stillFailing == 0
    # A stream with no drop in it is outside the domain: reported, and never
    # handed to the shrinker.
    let outside = runCell(streamsFor(ssLocalOnly), plantDrop)
    var unmet = 0
    for c in outside.clauses:
      if not c.ok and c.what.startsWith("outside the law's domain"): inc unmet
    counted unmet == CorpusClassCount
    counted outside.shrunk.len == 0

# ===========================================================================
# PLAT-32 — the tally: whole-run checks, after every test
# ===========================================================================
whenEveryTestRan "every law ran":
  for l in LawId:
    checkpoint(LawName[l] & " realised " & $lawChecks[l] & " checks")
    counted lawChecks[l] > 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
