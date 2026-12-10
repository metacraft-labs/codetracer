## PLAT-29 — `LAW-V1` … `LAW-V5` and `FUZZ-5`, executable, over a declared
## population.
##
## Subjects: `viewmodel/editor/{document_version,reconcile}.nim` and
## `viewmodel/tests/generators/async_generator.nim` — the population, which is
## a subject like any other and is armed like one.
##
## =========================================================================
## WHAT THIS FILE IS FOR, IN ONE SENTENCE
## =========================================================================
##
## Editor-ViewModel.md §11: **there is no async in the model.** Edits apply
## synchronously and publish a version; everything genuinely asynchronous
## computes against a version and is reconciled — or dropped — when it lands.
## The cautionary case is named in the spec and is worth repeating: **xi-editor's
## own retrospective identifies making the core asynchronous as its central
## mistake.**
##
## This suite grades the half of that claim which is about VALUES. The other
## half — that nothing in the core's import closure could offer an `await` —
## is a property of the closure and is graded by
## `ci/test/editor-import-closure.sh`, driven from
## `test_editor_async_closure.nim`. A text scan over these modules' own source
## cannot see an `await` reached through a transitive import, which is why the
## claim moved from a scan to a closure at this milestone.
##
## =========================================================================
## THE SIX RULES THAT MAKE THIS EVIDENCE RATHER THAN A GREEN RUN
## =========================================================================
##
## 1. **§30a — A CORRECT RE-DERIVATION MAKES BOTH SIDES AGREE AND THE TEST
##    MEASURE NOTHING.** The whole subject here is *"did a stale result get
##    applied"*, and the obvious oracle for that is a second copy of the
##    staleness decision. So the oracle is `string.find` over sentinels and
##    `==` over bytes, and it is armed with a SOURCE SCAN ON ITS OWN BODY —
##    the only instrument that can see a re-derivation, because a re-derivation
##    agrees on every input anybody tests.
##
##    A second §30a scan runs on `reconcile.nim` itself, from the other
##    direction: it must move positions through `mapPos` and change sets
##    through `rebase` and must contain no mapping of its own. PLAT-25 built
##    ONE rebase primitive precisely so a sixth hand-rolled mapping would be a
##    visible edit rather than a quiet one.
##
## 2. **§34 — THE POPULATIONS, NOT THE PROPERTIES.** The analogue this
##    milestone was warned about is a generator that never produces a STALE
##    result, so reconciliation is never exercised and every law about it is a
##    statement about the identity change set. The four edit shapes and the
##    twelve `(producer, outcome)` cells are asserted as EQUALITIES against the
##    declared schedule, each witnessed by name, before any law is quantified
##    over them.
##
## 3. **§36a — A CLAMP IS A SILENT REPAIR.** A version clamped into range makes
##    staleness undetectable: every stale result reads as fresh. Both
##    unreachable version paths RAISE, and the case that asserts it runs the
##    refusal rather than describing it.
##
## 4. **§35 — A SOURCE SCAN IS ONLY AS WIDE AS ITS SUBJECT LIST.** The
##    closure's root set is the `editor/` DIRECTORY, enumerated at compile time
##    by `walkDir`, and this suite asserts that the directory and the scanned
##    list agree in both directions.
##
## 5. **§4 — A SCAN THAT MATCHES NOTHING PASSES EVERY "MUST NOT CONTAIN".**
##    Every forbidden list here has its cardinality asserted, and every scanned
##    region has a non-vacuity floor before anything is asserted over it.
##
## 6. **§29 — `unittest.check` INSIDE A PLAIN `proc` SETS A GLOBAL.** Every
##    assertion goes through `counted`, which is a template. The helpers that
##    carry no assertion are ordinary `proc`s.
##
## =========================================================================
## A RED CELL PRINTS ITS COUNTEREXAMPLE, SHRUNK (§4.5)
## =========================================================================
##
## Every LAW and FUZZ cell states its law ONCE, as a procedure over one input
## (a `Law`), and hands its inputs and that law to `runCell`. The runner
## records every clause the law checks — each becomes one counted assertion in
## the cell — and on the first input that breaks the law it asks the
## generator's own shrinker for a locally minimal input that still breaks it,
## keeping both for the cell to print. A FUZZ-5 stream is first cut to the
## shortest prefix that breaks (§9), and that prefix is what is shrunk.
##
## A law never draws: each cell draws its inputs up front, in the order it
## always drew them, so a green run's populations are the ones they were. And
## the law is a PARAMETER, so the case that plants a failure goes down the
## same path a real red cell takes; the shrinkers' own cases are the last
## suite in this file.
##
## Compile and run (from the repository root):
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_editor_async_laws.nim

import std/[algorithm, os, sequtils, strutils, unittest]
import ../../../../common/assertion_tally

import ../../editor/change_set
import ../../editor/document_version
import ../../editor/reconcile
import ../generators/async_generator

# ---------------------------------------------------------------------------
# Counted assertions
# ---------------------------------------------------------------------------

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 1956
  ## +172 on 2026-12-10: the shrinkers' own cases (§4.5) — each input type
  ## reaching a planted property's known minimum, an always-failing property
  ## reaching the smallest input, and a planted failure through the cells'
  ## runner reported in both forms. Moving the cells onto that runner moved
  ## nothing: every clause a law records is the counted check it replaced.
  ## +2 on 2026-10-24: PLAT-70 Part C's `find_match.nim` joined the editor
  ## directory, so the §35 scan covers one more module.
  ## **+1 ON 2026-09-23: `-` on a version is asserted refused** (the case
  ## "THE VERSION IS NOT AN INT"), closing the clause PLAT-29's verification
  ## pass found measured but unasserted.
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
  ## **+2 ON 2026-09-19: PLAT-32 ADDED `history.nim` TO `viewmodel/editor/`,
  ## AND THIS SUITE SAID SO BEFORE THAT MILESTONE'S OWN SUITES EXISTED.**
  ## §35's enumeration firing for the sixth time, from a milestone that had
  ## been green for a day. The repair is a list entry and this number.
  ## Asserted against the runtime tally after the last test (`whenEveryTestRan`). Written LAST, from a
  ## run, and updated deliberately in the same commit as the checks that moved
  ## it.
  ##
  ## 1767 -> 1771 on 2026-09-18, and the four are §35's two-sided directory
  ## check gaining two names: PLAT-30 put `operations.nim` and
  ## `editor_state.nim` in `viewmodel/editor/`, and this suite went red by name
  ## before that milestone's own suites existed.

const Seed = 0x29c0de00'u32
  ## Printed. Every population below is derived from it, and the suite is
  ## byte-identical from one seed on all three backends.

const ScheduleRepeats = 3
  ## How many times the declared `(producer, shape)` cross product runs. The
  ## per-cell expected count is this number times the class count, and the
  ## histogram assertion is an EQUALITY against it.

# ---------------------------------------------------------------------------
# The laws, and their killers — §3.5's own column
# ---------------------------------------------------------------------------

type LawId = enum
  lawV1, lawV2, lawV3, lawV4, lawV5

const LawName: array[LawId, string] = [
  "LAW-V1", "LAW-V2", "LAW-V3", "LAW-V4", "LAW-V5"]

const LawKiller: array[LawId, string] = [
  "publish the version without advancing it, so every result looks fresh",
  "classify every moved result as mapped, so the drop arm is never reached",
  "swap the bounds of the region-touched test, so an edit inside the " &
    "evidence region reads as an edit outside it",
  "answer one stale rule for every producer, so drop-or-rebase stops being " &
    "a property of the producer",
  "map both ends of the evidence region with the same side, so text " &
    "inserted at an edge is swallowed into the region"]
  ## Transcribed from Editor-Model-Conformance-Suite.md §3.5, and the
  ## transcription is CHECKED: `ci/test/editor-model-case-floor.sh PLAT-29`
  ## parses that table out of the sibling checkout at run time and compares the
  ## ids and the non-empty killer cells against this array in both directions,
  ## with the cardinality asserted (§7.1).

const LawCount = ord(high(LawId)) - ord(low(LawId)) + 1

var lawChecks: array[LawId, int]

proc note(law: LawId; n = 1) = lawChecks[law] += n
  ## A plain counter. Verification-Harness-Traps §29: nothing outside a test
  ## body may `check`, because `unittest.check` in a plain `proc` sets a GLOBAL
  ## and the case still reports `[OK]` with the failed comparison printed above
  ## it.

# ---------------------------------------------------------------------------
# The population
# ---------------------------------------------------------------------------

let ClassDocs = docsOneNumberPerClass(Seed)
let CorpusClassCount = corpusClassIds().len

type Scenario = object
  ## One issued-and-completed producer result, with everything the oracle
  ## needs to say what should have happened.
  doc: AsyncDoc
  vd: VersionedDocument
  issued: ProducerResult
  before: string
  site: AsyncSite

proc issueAt(doc: AsyncDoc; vd: VersionedDocument; site: AsyncSite;
             producer: ProducerKind): ProducerResult =
  ## A result computed against the document as it is NOW. The evidence region
  ## is found by the oracle — the producer ran outside and was handed bytes, so
  ## it knows where it looked and nothing else.
  let view = oracleSite(vd.text, site)
  producerResult(producer, vd.version, vd.text.len,
                 view.regionFrom, view.regionTo,
                 carried = @[view.regionFrom, view.regionTo],
                 payload = site.leftMarker & "|" & view.text)

proc runCase(c: AsyncCase): (Scenario, Reconciled, StalenessReport) =
  ## Issue a result, apply the case's edit, reconcile. The whole interleaving
  ## in one procedure, so every case below drives the same code path and a case
  ## that disagreed would disagree about its INPUTS rather than about its
  ## plumbing. It draws nothing: the case carries what its edit inserts, which
  ## is what lets a shrinker replay a smaller one.
  let s = c.doc.siteOf(c.site)
  var vd = initVersionedDocument(c.doc.text)
  let issued = issueAt(c.doc, vd, s, c.producer)
  let before = vd.text
  let cs = editWith(c.doc, vd.text, s, c.shape, c.insert)
  if not cs.isIdentity:
    discard vd.applyChanges(cs)
  var rep = initStalenessReport()
  let verdict = reconcile(vd, issued, rep)
  (Scenario(doc: c.doc, vd: vd, issued: issued, before: before, site: s),
   verdict, rep)

proc runShape(d: GenDoc; site: int; producer: ProducerKind;
              shape: EditShape; r: var Rng): (Scenario, Reconciled,
                                              StalenessReport) =
  ## `runCase` of a case drawn on the spot — the population pass's step.
  runCase(drawCase(d, site, producer, shape, r))

# ---------------------------------------------------------------------------
# The realised histograms, filled by a full pass over the schedule and then
# asserted as EQUALITIES.
# ---------------------------------------------------------------------------

var shapeDraws: array[EditShape, int]
var shapeWitnessed: array[EditShape, int]
var oracleAgreed: array[EditShape, int]
var cells: array[ProducerKind, array[ReconcileOutcome, int]]
var scheduleReport = initStalenessReport()
var totalSteps = 0

proc drivePopulation() =
  ## ONE pass over `(class) x (schedule)`, filling every histogram above.
  ##
  ## It runs at module scope rather than inside a case because four separate
  ## cases assert over it and re-running it four times would make them four
  ## different populations that happen to share a seed.
  var r = initRng(Seed xor 0x5f3a91c7'u32)
  for d in ClassDocs:
    for step in schedule(ScheduleRepeats):
      let (sc, verdict, _) = runShape(d, step.site, step.producer, step.shape, r)
      inc totalSteps
      inc shapeDraws[step.shape]
      # The two INDEPENDENT classifiers: one reads the two documents, the other
      # reads the built change set. Neither is the constructor.
      if oracleShape(sc.before, sc.vd.text, sc.site) == step.shape:
        inc oracleAgreed[step.shape]
      let cs = if sc.vd.version == InitialVersion:
                 identityChangeSet(sc.before.len)
               else: sc.vd.delta(InitialVersion)
      if witnessShape(sc.before, cs, sc.site) == step.shape:
        inc shapeWitnessed[step.shape]
      inc cells[step.producer][verdict.outcome]
      scheduleReport.record(step.producer, verdict.outcome,
                            if verdict.outcome == roDropped: verdict.reason
                            else: drNotDropped)

drivePopulation()

# ---------------------------------------------------------------------------
# The source scans — §30a, §35, §4
# ---------------------------------------------------------------------------

const
  ReconcileSource = staticRead("../../editor/reconcile.nim")
  VersionSource = staticRead("../../editor/document_version.nim")
  GeneratorSource = staticRead("../generators/async_generator.nim")

const ScannedModules = ["brackets.nim", "folding.nim", "word_classifier.nim", "anchor.nim", "change_set.nim", "collab_text.nim",
                    "decoration.nim",
                        "document_version.nim", "editor_state.nim",
                        "find_match.nim", "history.nim",
                        "inlay.nim", "operations.nim", "range_set.nim",
                        "reconcile.nim", "rope.nim", "row_projection.nim",
                        "selection.nim", "selection_ops.nim",
                        "seq_line_store.nim", "text_store.nim",
                        "transaction.nim", "wrap.nim"]

const EditorDirModules = block:
  ## **§35: THE SUBJECT LIST IS THE DIRECTORY, NOT A LIST SOMEBODY MAINTAINS.**
  ## `staticRead` takes a string literal, so the constants above are frozen at
  ## the moment they were written and a sixteenth module in the same directory
  ## would be unscanned, uncounted and unmissed. A compile-time `walkDir` runs
  ## in the VM and therefore works on every backend this suite compiles to.
  var xs: seq[string] = @[]
  for kind, path in walkDir(currentSourcePath().parentDir.parentDir.parentDir /
                            "editor"):
    if kind == pcFile and path.endsWith(".nim"):
      xs.add path.extractFilename
  sort(xs)
  xs

proc codeOnly(src: string): string =
  ## Comment lines dropped. Every header here DISCUSSES `mapPos`, `rebase` and
  ## clamps at length, and a scan that counted prose would be a scan whose
  ## answer changes when somebody improves a doc comment.
  var lines: seq[string] = @[]
  for raw in src.splitLines():
    let t = raw.strip()
    if t.startsWith("#"): continue
    let hash = raw.find(" #")
    lines.add(if hash >= 0: raw[0 ..< hash] else: raw)
  lines.join("\n")

const OracleForbidden = ["mapPos", "ChangeSet", "changeSet", "sections",
                         "compose(", "rebase(", "mapPosOr", "delta("]
  ## The spellings the ORACLE may not contain. A NAMED CONST rather than a
  ## literal in the loop, so the population the scan runs over has a
  ## cardinality a case can assert — a list that became empty would iterate
  ## nothing and satisfy every "must not contain" written over it (§4), and
  ## that is the arm.

const OracleRegionStart = "proc oracleSite*(text: string; site: AsyncSite)"
const OracleRegionEnd = "proc expectedOutcome*"

proc oracleRegion(): string =
  let a = GeneratorSource.find(OracleRegionStart)
  let b = GeneratorSource.find(OracleRegionEnd)
  if a < 0 or b <= a: return ""
  codeOnly(GeneratorSource[a ..< b])

const ReconcileForbidden = ["skKeep", "skReplace", "posB", "s.insert.len",
                            "for s in cs.sections", "oldLen", "newLen"]
  ## The spellings a SIXTH HAND-ROLLED MAPPING would have. `reconcile.nim`
  ## moves positions through `mapPos` and change sets through `rebase`, and it
  ## has no arithmetic of its own; a re-implementation would have to walk
  ## sections, and walking sections is spelled with these.

const ReconcileRequired = ["mapPos(", "rebase(", "changedRanges("]
  ## The other direction, because a "must not contain" list is satisfied by a
  ## file that does nothing at all (§4). These are the primitives the module is
  ## required to reach for.

# ---------------------------------------------------------------------------
# A refusal that is EXECUTED rather than described
# ---------------------------------------------------------------------------

proc raises(body: proc ()): bool =
  ## Whether `body` raised. A closure and not a template, and the spelling is
  ## PLAT-28's own: one definition covers an expression whose value has to be
  ## discarded and a statement that has none, where a template would need two
  ## and two would be two places for the `except` clause to drift.
  try:
    body()
    false
  except CatchableError:
    true

# ---------------------------------------------------------------------------
# A law as a value, and the one place a failure is shrunk — §4.5
# ---------------------------------------------------------------------------

type
  Clause = object
    ## One claim a law made about one input. `what` says what was seen, and
    ## is built only for a claim that failed.
    ok: bool
    what: string

  Exercised = enum
    ## What a cell's inputs exercised, summed by the runner for the floors a
    ## cell asserts beside its law: a law that held over nothing is exactly
    ## what those floors are there to catch.
    exEdits         ## FUZZ-5: edits applied
    exCompletions   ## FUZZ-5: results reconciled
    exDropped       ## FUZZ-5: results the reconciler dropped
    exMismatched    ## FUZZ-5: verdicts other than the oracle's expectation
    exEdges         ## LAW-V5 SIDES: edge inserts measured
    exPairs         ## LAW-V4: producer pairs compared

  Judgement = object
    ## A law's account of ONE input.
    clauses: seq[Clause]
    step: int
      ## The step a stream law is replaying; -1 for a law over anything else.
    brokenAt: int
      ## The first step after which a clause had failed, or -1. It is what
      ## cuts a failing stream to its shortest breaking prefix.
    exercised: array[Exercised, int]

  Law[D] = proc (d: D; j: var Judgement) {.closure.}
    ## A law, as the check of one input. It must not draw — the shrinker asks
    ## it again about every smaller input — and must not `check` (§29): the
    ## cell asserts what it recorded.

  LawRun[D] = object
    ## A law over a cell's inputs.
    inputs: int
    clauses: seq[Clause]               ## every clause of every input, in order
    exercised: array[Exercised, int]   ## summed over the inputs
    counterexample: Shrunk[D]          ## the first failing input, and shrunk
    shrunk: string
      ## `report(counterexample)`: both forms, each through the generator's
      ## `describe`. Empty while every input held.

template need(j: var Judgement; cond: bool; account: string) =
  ## Record one clause. A template so `account` is built only for a clause
  ## that failed; a stream law's first failure also marks the step it broke
  ## at.
  if cond:
    j.clauses.add Clause(ok: true)
  else:
    j.clauses.add Clause(ok: false, what: account)
    if j.brokenAt < 0 and j.step >= 0: j.brokenAt = j.step

func failed(j: Judgement): bool = j.clauses.anyIt(not it.ok)

proc judged[D](law: Law[D]; d: D): Judgement =
  ## `law` on `d`. A replay that RAISED is a failed clause rather than an
  ## escape: every input the runner sees is one the generator could build, so
  ## a raise is the model failing on a valid input — a counterexample like
  ## any other, which the shrinker must be able to keep.
  result = Judgement(step: -1, brokenAt: -1)
  try:
    law(d, result)
  except CatchableError as e:
    result.clauses.add Clause(ok: false,
      what: "the replay raised " & $e.name & ": " & e.msg)
    if result.brokenAt < 0 and result.step >= 0:
      result.brokenAt = result.step

proc runCell[D](inputs: seq[D]; law: Law[D]): LawRun[D] =
  ## THE RUNNER EVERY LAW AND FUZZ CELL GOES THROUGH. Judges every input and,
  ## on the FIRST that breaks the law, shrinks it with the generator's own
  ## shrinker against the same law. A stream is cut to the shortest prefix
  ## that breaks before it is shrunk (§9).
  for d in inputs:
    let j = judged(law, d)
    inc result.inputs
    result.clauses.add j.clauses
    for x in Exercised:
      result.exercised[x] += j.exercised[x]
    if j.failed and result.shrunk.len == 0:
      var original = d
      when D is AsyncStream:
        if j.brokenAt >= 0: original = d.prefix(j.brokenAt + 1)
      result.counterexample = shrinkFailure(original,
        proc (x: D): bool = judged(law, x).failed)
      result.shrunk = report(result.counterexample)

template assertRun(run: untyped) =
  ## Every clause the runner recorded, each its own counted assertion — the
  ## count the cell made when its checks were written inline — with the
  ## shrunk counterexample and each failed clause's own account checkpointed
  ## ahead of the red.
  if run.shrunk.len > 0: checkpoint(run.shrunk)
  for clause in run.clauses:
    if not clause.ok: checkpoint(clause.what)
    counted clause.ok

proc verdictText(v: Reconciled): string =
  ## A verdict, printed without reading the branch it does not have.
  case v.outcome
  of roDropped: $v.producer & " dropped (" & $v.reason & ")"
  of roApplied, roMapped:
    $v.producer & " " & $v.outcome & " against " & $v.value.computedAgainst &
      ", evidence [" & $v.value.evidenceFrom & ", " & $v.value.evidenceTo & ")"

# ---------------------------------------------------------------------------
# The laws over a STREAM — LAW-V1 and FUZZ-5, checked after every step
# ---------------------------------------------------------------------------

const FuzzRounds = 48
  ## Rounds per FUZZ-5 stream (`drawInterleaving`).

type
  Inflight = object
    ## A request issued and not yet answered, with what its answer is judged
    ## against.
    request: int
    issued: ProducerResult
    atText: string
    site: AsyncSite
    atVersion: int

  StepEvent = object
    ## One replayed step, as the check after it sees it — and, with
    ## `finished` set, the whole stream after its last step.
    finished: bool
    step: AsyncStep
    before, after: DocumentVersion   ## the version either side of the step
    prevEdit: DocumentVersion        ## what the previous edit published
    applied, completions: int        ## so far, this step included
    reportTotal: int                 ## the staleness report's total so far
    issued: ProducerResult           ## a completion's request,
    verdict: Reconciled              ## its verdict,
    atText, textNow: string          ## the text it was issued at, and now,
    site: AsyncSite                  ## the site it asked about
    atVersion: int                   ## and the version it was issued at

  StepCheck = proc (e: StepEvent; j: var Judgement) {.closure.}

proc replayLaw(check: StepCheck): Law[AsyncStream] =
  ## A law over a STREAM: replay it against the model one step at a time and
  ## run `check` after EVERY step, so a failure is known by the step it broke
  ## at. FUZZ-5 passes its invariants; the harness's own case passes a plant.
  result = proc (s: AsyncStream; j: var Judgement) =
    var vd = initVersionedDocument(s.doc.text)
    var rep = initStalenessReport()
    var inflight: seq[Inflight] = @[]
    var e = StepEvent(prevEdit: vd.version)
    for i, st in s.steps:
      j.step = i
      e.step = st
      e.before = vd.version
      case st.kind
      of askIssue:
        let site = s.doc.siteOf(st.site)
        inflight.add Inflight(request: st.request,
                              issued: issueAt(s.doc, vd, site, st.producer),
                              atText: vd.text, site: site,
                              atVersion: vd.version.ordinal)
      of askEdit:
        let site = s.doc.siteOf(st.site)
        discard vd.applyChanges(editWith(s.doc, vd.text, site, st.shape,
                                         st.insert))
        inc e.applied
      of askComplete:
        var k = -1
        for x in 0 ..< inflight.len:
          if inflight[x].request == st.request:
            k = x
            break
        if k < 0:
          raise newException(ValueError, "complete#" & $st.request &
                             " answers no request in flight")
        let f = inflight[k]
        inflight.delete(k)
        inc e.completions
        e.issued = f.issued
        e.verdict = reconcile(vd, f.issued, rep)
        e.atText = f.atText
        e.textNow = vd.text
        e.site = f.site
        e.atVersion = f.atVersion
      e.after = vd.version
      e.reportTotal = rep.total()
      check(e, j)
      if st.kind == askEdit: e.prevEdit = vd.version
    e.finished = true
    check(e, j)

proc fuzz5Check(e: StepEvent; j: var Judgement) =
  ## LAW-V1 and FUZZ-5, after one step of a stream.
  if e.finished:
    # The version counts the edits applied and the report counted every
    # result reconciled: whole-stream bookkeeping, checked once at the end.
    j.need(e.after.ordinal == e.applied,
           "the version is " & $e.after & " after " & $e.applied & " edits")
    j.need(e.reportTotal == e.completions,
           "the report counted " & $e.reportTotal & " of " &
           $e.completions & " reconciliations")
    j.exercised[exEdits] = e.applied
    j.exercised[exCompletions] = e.completions
    return
  case e.step.kind
  of askIssue: discard
  of askEdit:
    # LAW-V1: strictly increasing, checked at the step that moved it.
    j.need(e.after > e.before,
           "LAW-V1: an edit took the version from " & $e.before & " to " &
           $e.after)
    j.need(e.after > e.prevEdit,
           "LAW-V1: " & $e.after & " is not past the previous edit's " &
           $e.prevEdit)
  of askComplete:
    # FUZZ-5's second half: NO STALE RESULT IS EVER APPLIED. The oracle
    # says whether the evidence survived; the model's verdict must not
    # claim more than the oracle allows.
    let shape = oracleShape(e.atText, e.textNow, e.site)
    let want = expectedOutcome(
      if e.after.ordinal == e.atVersion: esNone else: shape,
      staleRule(e.issued.producer))
    if e.verdict.outcome != want: inc j.exercised[exMismatched]
    j.need(e.verdict.outcome == want,
           "FUZZ-5: complete#" & $e.step.request & " came back " &
           verdictText(e.verdict) & "; the oracle saw " & shapeName(shape) &
           " since v" & $e.atVersion & " and expects " & $want)
    if e.verdict.outcome == roDropped: inc j.exercised[exDropped]
    if e.verdict.outcome == roApplied:
      # "Applied as computed" means the document did not move. Asserted
      # against the VERSION rather than against the verdict's own claim.
      j.need(e.after.ordinal == e.atVersion,
             "FUZZ-5: complete#" & $e.step.request & " was applied at " &
             $e.after & " though it was issued at v" & $e.atVersion)

# ---------------------------------------------------------------------------
# The laws over ONE CASE — LAW-V2 … LAW-V5
# ---------------------------------------------------------------------------

proc v2Law(o: ReconcileOutcome): Law[AsyncCase] =
  ## LAW-V2 for the cell whose arm is `o`: the case lands in `o`, is counted
  ## there once, and the oracle agrees about what its edit did.
  result = proc (c: AsyncCase; j: var Judgement) =
    let (sc, verdict, rep) = runCase(c)
    j.need(verdict.outcome == o,
           "LAW-V2: " & verdictText(verdict) & ", the cell's arm is " & $o &
           " :: " & describe(c))
    j.need(verdict.producer == c.producer,
           "LAW-V2: the verdict names " & $verdict.producer & " :: " &
           describe(c))
    j.need(rep.count(c.producer, o) == 1,
           "LAW-V2: " & $c.producer & " x " & $o & " was counted " &
           $rep.count(c.producer, o) & " times :: " & describe(c))
    j.need(rep.total() == 1,
           "LAW-V2: the report counted " & $rep.total() &
           " reconciliations :: " & describe(c))
    # The ORACLE agrees about what happened to the region.
    let realised = oracleShape(sc.before, sc.vd.text, sc.site)
    j.need(realised == c.shape,
           "LAW-V2: the oracle saw " & shapeName(realised) &
           " where the case drew " & shapeName(c.shape) & " :: " &
           describe(c))
    if o == roDropped:
      j.need(verdict.outcome == roDropped and verdict.reason != drNotDropped,
             "LAW-V2: no drop reason: " & verdictText(verdict) & " :: " &
             describe(c))
    else:
      let held = verdict.outcome != roDropped
      # LAW-V5, on the arms that produce a value: the payload survived
      # untouched, which is the half a test about positions alone misses.
      j.need(held and verdict.value.payload == sc.issued.payload,
             "LAW-V5: the payload did not survive: " & verdictText(verdict) &
             " :: " & describe(c))
      j.need(held and verdict.value.computedAgainst == sc.vd.version,
             "LAW-V2: the value is not about " & $sc.vd.version & ": " &
             verdictText(verdict) & " :: " & describe(c))
      # THE RESULT'S OWN CHANGE SET CAME BACK RE-EXPRESSED AGAINST THE
      # CURRENT DOCUMENT, which is the half `rebase` does and `mapPos`
      # cannot. `rebase(delta, change)` has two arms and only one of them
      # applies after the edits that already landed; the other has the
      # OLD length, so this equality is what tells them apart.
      j.need(held and verdict.value.change.length == sc.vd.text.len,
             "LAW-V2: the result's change set is over " &
             (if held: $verdict.value.change.length else: "nothing") &
             " bytes and the document is " & $sc.vd.text.len & " :: " &
             describe(c))

proc v3Law(c: AsyncCase; j: var Judgement) =
  ## LAW-V3: a result whose evidence the delta edited is never applied —
  ## dropped when its answer was derived from that text, moved when not.
  let (sc, verdict, _) = runCase(c)
  # The oracle: the markers are intact and the bytes between them moved.
  let view = oracleSite(sc.vd.text, sc.site)
  j.need(view.present, "LAW-V3: the edit destroyed the region :: " &
         describe(c))
  j.need(view.text != sc.site.regionText,
         "LAW-V3: the region's bytes did not change :: " & describe(c))
  case staleRule(c.producer)
  of srTextDerived:
    j.need(verdict.outcome == roDropped,
           "LAW-V3: a text-derived result over edited evidence came back " &
           verdictText(verdict) & " :: " & describe(c))
    j.need(verdict.outcome == roDropped and
           verdict.reason == drEvidenceEdited,
           "LAW-V3: not dropped as edited evidence: " & verdictText(verdict) &
           " :: " & describe(c))
  of srAnchorLive:
    j.need(verdict.outcome == roMapped,
           "LAW-V3: an anchored result came back " & verdictText(verdict) &
           " :: " & describe(c))

proc v4Law(c: AsyncCase; j: var Judgement) =
  ## LAW-V4's second half: the case answered by each producer of the OTHER
  ## rule — the same document and the same edit — comes out differently.
  let (_, va, _) = runCase(c)
  for b in ProducerKind:
    if staleRule(b) == staleRule(c.producer): continue
    var cb = c
    cb.producer = b
    let (_, vb, _) = runCase(cb)
    j.need(va.outcome != vb.outcome,
           "LAW-V4: " & verdictText(va) & " and " & verdictText(vb) &
           " agree :: " & describe(c))
    inc j.exercised[exPairs]

const EdgeSite = 1
  ## The site `LAW-V5 SIDES` inserts at the edges of.

proc v5SidesLaw(doc: AsyncDoc; j: var Judgement) =
  ## LAW-V5 SIDES: text inserted at either edge of `EdgeSite`'s region is not
  ## swallowed into it. A document without that site has no edge to insert
  ## at, and the cell's own count of edges measured is what says the law did
  ## not hold vacuously.
  if not doc.hasSite(EdgeSite): return
  let site = doc.siteOf(EdgeSite)
  var rep = initStalenessReport()
  for atEnd in [false, true]:
    var vd = initVersionedDocument(doc.text)
    let view = oracleSite(vd.text, site)
    let res = producerResult(pkInlineValues, vd.version, vd.text.len,
                             view.regionFrom, view.regionTo,
                             payload = "edge")
    let ins = "ZZ"
    let at = if atEnd: view.regionTo else: view.regionFrom
    discard vd.applyChanges(changeSet(vd.text.len, at, at, ins))
    let verdict = reconcile(vd, res, rep)
    let held = verdict.outcome != roDropped
    let edge = (if atEnd: "end" else: "start") & " of [" & $view.regionFrom &
               ", " & $view.regionTo & ")"
    j.need(verdict.outcome == roMapped,
           "LAW-V5 SIDES: an insert at the " & edge & " came back " &
           verdictText(verdict) & " :: " & describe(doc))
    if atEnd:
      # The insert is AT the end: the region must not grow to cover it.
      j.need(held and verdict.value.evidenceTo == view.regionTo,
             "LAW-V5 SIDES: the region grew over an insert at the " & edge &
             ": " & verdictText(verdict) & " :: " & describe(doc))
      j.need(held and verdict.value.evidenceFrom == view.regionFrom,
             "LAW-V5 SIDES: the region's start moved for an insert at the " &
             edge & ": " & verdictText(verdict) & " :: " & describe(doc))
    else:
      # The insert is AT the start: the region must start after it.
      j.need(held and verdict.value.evidenceFrom == view.regionFrom + ins.len,
             "LAW-V5 SIDES: the region swallowed an insert at the " & edge &
             ": " & verdictText(verdict) & " :: " & describe(doc))
      j.need(held and verdict.value.evidenceTo == view.regionTo + ins.len,
             "LAW-V5 SIDES: the region's end did not move past an insert " &
             "at the " & edge & ": " & verdictText(verdict) & " :: " &
             describe(doc))
    inc j.exercised[exEdges]

proc v5OracleLaw(c: AsyncCase; j: var Judgement) =
  ## LAW-V5: a mapped result's positions are where the ORACLE finds them.
  let (sc, verdict, _) = runCase(c)
  let held = verdict.outcome != roDropped
  j.need(verdict.outcome == roMapped,
         "LAW-V5: " & verdictText(verdict) & " :: " & describe(c))
  let view = oracleSite(sc.vd.text, sc.site)
  let found = "the oracle finds [" & $view.regionFrom & ", " &
              $view.regionTo & ")"
  j.need(view.present, "LAW-V5: the oracle finds no region :: " & describe(c))
  j.need(held and verdict.value.evidenceFrom == view.regionFrom,
         "LAW-V5: " & verdictText(verdict) & "; " & found & " :: " &
         describe(c))
  j.need(held and verdict.value.evidenceTo == view.regionTo,
         "LAW-V5: " & verdictText(verdict) & "; " & found & " :: " &
         describe(c))
  j.need(held and verdict.value.carried == @[view.regionFrom, view.regionTo],
         "LAW-V5: the carried positions are not the region's ends; " & found &
         " :: " & describe(c))

# ===========================================================================
suite "PLAT-29 — the population, before anything is quantified over it":
# ===========================================================================

  test "the seed, the realised shapes and the schedule size are printed and asserted":
    echo "SEED: 0x" & toHex(Seed, 8)
    echo "CLASSES: " & $CorpusClassCount & "  SITES/DOC: " & $SitesPerDoc &
         "  SHAPES: " & $EditShapeCount & "  PRODUCERS: " & $ProducerKindCount
    echo "STEPS: " & $totalSteps
    counted CorpusClassCount == 9
    counted ClassDocs.len == CorpusClassCount
    counted EditShapeCount == 4
    counted ProducerKindCount == 4
    counted ReconcileOutcomeCount == 3
    counted StaleRuleCount == 2
    # The schedule's size is DERIVED from the cardinalities, never written, so
    # a fifth producer or a fifth shape moves it here and nowhere else.
    counted totalSteps ==
      CorpusClassCount * ScheduleRepeats * ProducerKindCount * EditShapeCount
    counted totalSteps > 0

  test "the four edit shapes are EQUALITIES against the schedule, each witnessed":
    # §34: the population, not the property. A generator that stopped producing
    # `esDestroy` would leave every drop law quantified over an empty set and
    # every one of them would stay green.
    let perShape = CorpusClassCount * ScheduleRepeats * ProducerKindCount
    for s in EditShape:
      checkpoint($s & " (" & shapeName(s) & "): drawn " & $shapeDraws[s] &
                 ", expected " & $perShape)
      counted shapeDraws[s] == perShape
      counted shapeDraws[s] > 0

  test "the two classifiers agree about every drawn edit, and neither is the constructor":
    # §34's third rule. `oracleShape` compares two DOCUMENTS; `witnessShape`
    # reads the BUILT CHANGE SET's changed ranges. Two classifiers over two
    # different inputs agreeing is evidence; one classifier consulted twice is
    # not — and a constructor that labelled its own output would make the label
    # true by construction.
    for s in EditShape:
      checkpoint($s & ": oracle agreed " & $oracleAgreed[s] & "/" &
                 $shapeDraws[s] & ", change-set witness agreed " &
                 $shapeWitnessed[s] & "/" & $shapeDraws[s])
      counted oracleAgreed[s] == shapeDraws[s]
      counted shapeWitnessed[s] == shapeDraws[s]

  test "the reconciliation histogram realises all twelve cells, as EQUALITIES":
    # THE CENTRAL POPULATION ASSERTION. Twelve cells, and each one's expected
    # value is computed from the DECLARED rule table and the schedule — never
    # from the reconciler's own answer.
    for line in scheduleReport.reportLines(): echo line
    var realisedCells = 0
    for p in ProducerKind:
      for o in ReconcileOutcome:
        var expect = 0
        for s in EditShape:
          if expectedOutcome(s, staleRule(p)) == o:
            expect += CorpusClassCount * ScheduleRepeats
        checkpoint($p & " x " & $o & ": realised " & $cells[p][o] &
                   ", expected " & $expect)
        counted cells[p][o] == expect
        counted cells[p][o] > 0
        inc realisedCells
        counted scheduleReport.count(p, o) == cells[p][o]
    counted realisedCells == ProducerKindCount * ReconcileOutcomeCount
    # AND THE STALE CLASS IS NOT EMPTY, stated as its own number rather than
    # inferred from twelve non-zero cells: a suite whose drop count is zero is
    # a suite that never reached the code it grades.
    counted scheduleReport.total(roDropped) > 0
    counted scheduleReport.total(roMapped) > 0
    counted scheduleReport.total(roApplied) > 0
    counted scheduleReport.total() == totalSteps

# ===========================================================================
suite "PLAT-29 — LAW-V1, the version is strictly monotone, and FUZZ-5":
# ===========================================================================

  for ci in 0 ..< ClassDocs.len:
    let cls = corpusClassIds()[ci]
    test "LAW-V1 and FUZZ-5 x class " & $(ci + 1):
      # A RANDOM INTERLEAVING of edits and producer completions, with the
      # invariants checked after EVERY step rather than only at the end, so the
      # reported counterexample is the shortest prefix that breaks (§9) — and
      # then that prefix, shrunk.
      var r = initRng(Seed xor uint32(ci + 1) * 0x9E3779B9'u32)
      let stream = drawInterleaving(buildAsyncDoc(ClassDocs[ci]), r,
                                    FuzzRounds)
      let run = runCell(@[stream], replayLaw(fuzz5Check))

      # THE STREAM REACHED THE CODE IT GRADES, stated as numbers rather than
      # inferred from a green run.
      checkpoint("class " & cls & ": " & $run.exercised[exEdits] &
                 " edits, " & $run.exercised[exCompletions] &
                 " completions, " & $run.exercised[exDropped] & " dropped")
      assertRun(run)
      counted run.exercised[exEdits] > 0
      counted run.exercised[exCompletions] > 0
      counted run.exercised[exDropped] > 0
      counted run.exercised[exMismatched] == 0
      note(lawV1, 1)
      note(lawV3, 1)

# ===========================================================================
suite "PLAT-29 — LAW-V2, the outcome set is closed and every arm is reached":
# ===========================================================================

  for p in ProducerKind:
    for o in ReconcileOutcome:
      test "LAW-V2 " & $p & " x " & $o:
        # The shape that reaches this arm for EVERY producer, so the twelve
        # cells differ in the producer and in nothing else.
        let shape = case o
                    of roApplied: esNone
                    of roMapped: esOutside
                    of roDropped: esDestroy
        var r = initRng(Seed xor uint32(ord(p) * 16 + ord(o) + 1))
        var cases: seq[AsyncCase] = @[]
        for ci in 0 ..< ClassDocs.len:
          cases.add drawCase(ClassDocs[ci], ci mod SitesPerDoc, p, shape, r)
        let run = runCell(cases, v2Law(o))
        assertRun(run)
        counted run.inputs == ClassDocs.len
        note(lawV2, 1)

# ===========================================================================
suite "PLAT-29 — LAW-V3, LAW-V4 and LAW-V5":
# ===========================================================================

  test "LAW-V3: a result whose evidence the delta edited is never applied":
    # The sharp arm. `esInside` leaves both markers standing, every position in
    # range and every coordinate mapping exactly — so a law quantified over
    # POSITIONS alone stays green under a reconciler that applies it anyway.
    # What moves is the OUTCOME, and only the declared rule can see it.
    var r = initRng(Seed xor 0x11111111'u32)
    var cases: seq[AsyncCase] = @[]
    for p in ProducerKind:
      for ci in 0 ..< ClassDocs.len:
        cases.add drawCase(ClassDocs[ci], ci mod SitesPerDoc, p, esInside, r)
    let run = runCell(cases, v3Law)
    assertRun(run)
    var textDerivedDropped = 0
    var anchorLiveMapped = 0
    for c in cases:
      case staleRule(c.producer)
      of srTextDerived: inc textDerivedDropped
      of srAnchorLive: inc anchorLiveMapped
    # BOTH classes realised, as numbers. A run in which every producer happened
    # to carry one rule would satisfy every assertion above.
    checkpoint("text-derived dropped " & $textDerivedDropped &
               ", anchor-live mapped " & $anchorLiveMapped)
    counted textDerivedDropped > 0
    counted anchorLiveMapped > 0
    counted textDerivedDropped + anchorLiveMapped ==
      ProducerKindCount * ClassDocs.len
    note(lawV3, 1)
    note(lawV5, 1)

  test "LAW-V4: drop-or-rebase is the producer's declared rule, two-sidedly":
    # The rule table is the subject. Both directions plus the cardinality,
    # because two set differences are both satisfied by two empty sets.
    var perRule: array[StaleRule, int]
    for p in ProducerKind:
      counted ruleReason(p).len >= 40
      inc perRule[staleRule(p)]
    for rule in StaleRule:
      checkpoint($rule & " is carried by " & $perRule[rule] & " producer(s)")
      counted perRule[rule] > 0
    counted perRule[srTextDerived] + perRule[srAnchorLive] == ProducerKindCount
    # AND THE RULE DECIDES SOMETHING. Two results identical but for their
    # producer kind, over the same document and the same edit, differ exactly
    # as the table says — which is what makes the table load-bearing rather
    # than decorative.
    var cases: seq[AsyncCase] = @[]
    for a in ProducerKind:
      # Every case from the same seed, so each one inserts the same text and
      # the pairs `v4Law` builds differ in their producer and nothing else.
      var ra = initRng(Seed xor 0x33333333'u32)
      cases.add drawCase(ClassDocs[0], 0, a, esInside, ra)
    let run = runCell(cases, v4Law)
    assertRun(run)
    counted run.exercised[exPairs] > 0
    note(lawV4, 1)

  test "LAW-V5 SIDES: text inserted at either edge is not swallowed into the region":
    # THE ONE THING THE SENTINEL ORACLE CANNOT ADJUDICATE, and it needs saying
    # rather than leaving as a gap. The oracle's region is *the bytes between
    # the markers*, so an insert at either edge lands INSIDE it by definition —
    # the oracle and the model legitimately disagree there, which is exactly
    # why the generator's edit rule excludes edge inserts.
    #
    # So the side is measured directly instead, against the LENGTH OF THE TEXT
    # THIS CASE ITSELF INSERTED — a number that comes from the input rather
    # than from anything the model computed (§22: a cross-check whose two sides
    # are computed from the same expression cannot fail).
    #
    # `LAW-S4`'s rule, applied to a region: the start is forward-biased and the
    # end backward-biased, so a span never grows to cover text the producer
    # never saw. A highlight that swallowed the character you just typed is
    # what the other choice looks like on screen.
    var docs: seq[AsyncDoc] = @[]
    for ci in 0 ..< ClassDocs.len:
      docs.add buildAsyncDoc(ClassDocs[ci])
    let run = runCell(docs, v5SidesLaw)
    assertRun(run)
    counted run.exercised[exEdges] == ClassDocs.len * 2
    note(lawV5, 1)

  test "LAW-V5: a mapped result's positions are where the ORACLE finds them":
    # The differential, and it is the one §30a is about: the model says where
    # the region went by mapping; the oracle says where it is by looking. The
    # oracle's body is scanned in this suite's non-vacuity section for exactly
    # this reason.
    var r = initRng(Seed xor 0x44444444'u32)
    var cases: seq[AsyncCase] = @[]
    for shape in [esOutside, esInside]:
      for p in ProducerKind:
        if shape == esInside and staleRule(p) == srTextDerived: continue
        for ci in 0 ..< ClassDocs.len:
          cases.add drawCase(ClassDocs[ci], ci mod SitesPerDoc, p, shape, r)
    let run = runCell(cases, v5OracleLaw)
    checkpoint($run.inputs & " mapped results compared against the oracle")
    assertRun(run)
    counted run.inputs > 0
    note(lawV5, 1)

# ===========================================================================
suite "PLAT-29 — the refusals, EXECUTED":
# ===========================================================================

  test "NO CLAMP REPAIRS A VERSION — every unreachable path RAISES":
    # §36a's headline for this milestone: *a version clamped into range makes
    # staleness undetectable*, because every stale result then reads as fresh.
    var vd = initVersionedDocument("hello world")
    let v0 = vd.version
    discard vd.applyChanges(changeSet(vd.text.len, 0, 0, "x"))
    var rep = initStalenessReport()
    # A version from the FUTURE.
    let future = vd.version
    discard vd.applyChanges(changeSet(vd.text.len, 0, 0, "y"))
    var vd2 = initVersionedDocument("hello world")
    counted raises(proc () = discard vd2.delta(future))
    counted raises(proc () =
      discard reconcile(vd2, producerResult(pkTreeSitter, future,
                                            vd2.text.len, 0, 1), rep))
    # A result about a document of the WRONG LENGTH.
    counted raises(proc () =
      discard reconcile(vd, producerResult(pkTreeSitter, v0, 3, 0, 1), rep))
    # An evidence region OUT OF BOUNDS.
    counted raises(proc () =
      discard reconcile(vd, producerResult(pkTreeSitter, v0, 11, 0, 99), rep))
    # A carried position out of bounds.
    counted raises(proc () =
      discard reconcile(vd, producerResult(pkTreeSitter, v0, 11, 0, 1,
                                           carried = @[99]), rep))
    # AND THE TWIN: the same shapes, in range, do NOT raise. Without it every
    # assertion above is satisfied by a `reconcile` that raises on everything
    # (§7b — an unfalsified negative control is a self-comparison wearing a
    # negation).
    counted not raises(proc () =
      discard reconcile(vd, producerResult(pkTreeSitter, v0, 11, 0, 1), rep))
    counted not raises(proc () = discard vd.delta(v0))
    # A DROP REASON THAT DOES NOT AGREE WITH ITS OUTCOME is refused rather than
    # reconciled into agreement.
    counted raises(proc () =
      rep.record(pkTreeSitter, roApplied, drEvidenceEdited))
    counted raises(proc () =
      rep.record(pkTreeSitter, roDropped, drNotDropped))

  test "A FORGOTTEN VERSION IS A COUNTED OUTCOME, NOT AN EXCEPTION":
    # The other side of the same decision: `delta` raises for a forgotten
    # version and `reconcile` does not, because the caller has an answer for it
    # and the answer is a number.
    var vd = initVersionedDocument("hello world, and some more text")
    let v0 = vd.version
    var rep = initStalenessReport()
    let issued = producerResult(pkInlineValues, v0, vd.text.len, 0, 5)
    discard vd.applyChanges(changeSet(vd.text.len, 0, 0, "z"))
    discard vd.applyChanges(changeSet(vd.text.len, 0, 0, "z"))
    vd.forget(vd.version)
    counted vd.oldestKnownVersion == vd.version
    counted not vd.knows(v0)
    counted raises(proc () = discard vd.delta(v0))
    let verdict = reconcile(vd, issued, rep)
    counted verdict.outcome == roDropped
    counted verdict.reason == drVersionForgotten
    counted rep.reasonCount(drVersionForgotten) == 1
    # Forgetting FORWARD is refused.
    counted raises(proc () =
      vd.forget(DocumentVersion(vd.version.ordinal + 5)))

# ===========================================================================
suite "PLAT-29 — the suite's own non-vacuity":
# ===========================================================================

  test "the law set's cardinality is asserted and every law names its killer":
    counted LawCount == 5
    var ids: seq[string] = @[]
    for l in LawId:
      counted LawName[l].len > 0
      counted LawName[l].startsWith("LAW-V")
      # §3: *"an arm with no stated killer is not admitted"*, at the suite's own
      # end. The floor gate checks the other end.
      counted LawKiller[l].len >= 15
      ids.add LawName[l]
    counted deduplicate(ids).len == LawCount

  # Every law ran: the laws' own tests fill `lawChecks`, so this holds
  # only of a run of every test.
  whenEveryTestRan "every law ran":
    # EVERY LAW RAN. A law declared and never exercised is the shape that makes
    # a five-row table mean three.
    for l in LawId:
      checkpoint(LawName[l] & " ran " & $lawChecks[l] & " check(s)")
      counted lawChecks[l] > 0

  test "THE ORACLE IS NOT THE RECONCILER — §30a, on the BODY":
    let region = oracleRegion()
    # NON-VACUITY FIRST: a region that came back empty satisfies every "must
    # not contain" written over it (§4).
    counted region.len > 200
    counted region.contains("text.find(site.leftMarker)")
    counted region.contains("text.find(site.rightMarker)")
    counted OracleForbidden.len == 8
    for forbidden in OracleForbidden:
      checkpoint("the oracle must not spell " & forbidden)
      counted not region.contains(forbidden)

  test "THE RECONCILER OWNS NO MAPPING OF ITS OWN — §30a, from the other side":
    let body = codeOnly(ReconcileSource)
    counted body.len > 2000
    counted ReconcileForbidden.len == 7
    for forbidden in ReconcileForbidden:
      checkpoint("reconcile.nim must not spell " & forbidden)
      counted not body.contains(forbidden)
    counted ReconcileRequired.len == 3
    for required in ReconcileRequired:
      checkpoint("reconcile.nim must reach for " & required)
      counted body.contains(required)
    # AND THE VERSION MODULE FOLDS THE LOG WITH `compose` RATHER THAN WITH
    # ARITHMETIC OF ITS OWN.
    let vbody = codeOnly(VersionSource)
    counted vbody.contains("compose(acc, vd.log[i])")
    counted not vbody.contains("skKeep")

  test "the scan's subject list is the directory, not a list somebody maintains":
    # §35, and the arm is one character in the extension it filters on.
    counted EditorDirModules.len > 0
    counted EditorDirModules.len == ScannedModules.len
    for name in ScannedModules:
      checkpoint(name & " must be in the editor directory")
      counted name in EditorDirModules
    for name in EditorDirModules:
      checkpoint(name & " is in the directory and must be scanned")
      counted name in ScannedModules

  test "THE VERSION IS NOT AN INT — arithmetic on it does not compile":
    # The type decision, asserted rather than described. `version + 1` computed
    # by a caller is a version nothing published, and the only thing that can
    # say so is the compiler.
    let vd = initVersionedDocument("x")
    counted not compiles(vd.version + 1)
    counted not compiles(InitialVersion + 1)
    counted not compiles(InitialVersion + InitialVersion)
    # `-` IS REFUSED TOO, and asserted — the fourth clause of
    # `document_version.nim`'s header. A caller that could subtract could
    # compute "the version before this one" and name a result against a
    # version nothing published; `keepRecent` exists so the one legitimate
    # cut is computed inside the module rather than by a caller.
    counted not compiles(vd.version - InitialVersion)
    # THE TWIN: what IS allowed still compiles, so the FOUR refusals above are
    # not satisfied by a type nobody can use at all.
    #
    # (Three refusals until 2026-09-23: PLAT-29's verification pass counted
    # them on 2026-09-18 and found `-` measured but unasserted — the type was
    # right and the evidence one clause short. It is asserted now; 1775 ->
    # 1776.)
    counted compiles(InitialVersion == InitialVersion)
    counted compiles(InitialVersion < InitialVersion)
    counted compiles(InitialVersion.ordinal)

# ---------------------------------------------------------------------------
# What the shrinkers' own cases count. Read off the inputs here rather than
# asked of the generator, so each known minimum below is arithmetic on the
# input and not the shrinker's own opinion of it.
# ---------------------------------------------------------------------------

proc stepsOf(s: AsyncStream; kind: AsyncStepKind): int =
  s.steps.countIt(it.kind == kind)

proc clustersOf(text: string): int = clusterBoundaries(text).len - 1

proc clustersInserted(s: AsyncStream): int =
  for st in s.steps:
    if st.kind == askEdit: result += clustersOf(st.insert)

proc destroysIn(s: AsyncStream): int =
  s.steps.countIt(it.kind == askEdit and it.shape == esDestroy)

proc unnamedSites(s: AsyncStream): int =
  ## Sites the document still holds that no issue and no edit names.
  for site in s.doc.sites:
    if not s.steps.anyIt(it.kind != askComplete and it.site == site.index):
      inc result

proc shrinkMeasure(s: AsyncStream): int =
  s.steps.len + s.doc.sites.len + clustersInserted(s)

proc shrinkMeasure(c: AsyncCase): int =
  c.doc.sites.len + clustersOf(c.insert)

proc shrinkMeasure(d: AsyncDoc): int = d.sites.len

proc blocksCut(doc: AsyncDoc): string =
  ## `doc`'s text with every site block cut out, each found by `find` on its
  ## own markers: the corpus text the layout puts around the blocks.
  result = doc.text
  for s in doc.sites:
    let l = result.find(s.leftMarker)
    let r = result.find(s.rightMarker)
    result = result[0 ..< l] & result[r + s.rightMarker.len .. ^1]

# ===========================================================================
suite "PLAT-29 — the shrinkers, and the counterexample a red cell prints":
# ===========================================================================

  test "the stream shrinker reaches a known minimum":
    # A PLANTED property: "the stream completes at least two requests and
    # inserts at least two clusters". Its least failing stream is arithmetic
    # rather than an observation of the shrinker: two completions, the two
    # issues they answer, edits inserting two clusters in all — one edit of
    # two or two edits of one, both minimal, so the NUMBERS are asserted and
    # not a shape — nothing destroyed, and no site that no step names.
    proc fails(s: AsyncStream): bool =
      stepsOf(s, askComplete) >= 2 and clustersInserted(s) >= 2
    var r = initRng(Seed xor 0x5151'u32)
    var shrunk = 0
    for ci in [0, ClassDocs.len div 2, ClassDocs.len - 1]:
      var stream = drawInterleaving(buildAsyncDoc(ClassDocs[ci]), r,
                                    FuzzRounds)
      # One more edit, FIRST, while every site still stands, inserting six
      # clusters: cutting an insert down is then a reduction the minimum
      # needs, as well as dropping steps.
      stream.steps.insert(AsyncStep(kind: askEdit, shape: esOutside,
                                    site: stream.doc.sites[0].index,
                                    insert: corpusClusters(r, 6)), 0)
      checkpoint("original: " & describe(stream))
      counted isValidDraw(stream)
      counted fails(stream)
      # Bigger than the minimum in every count the property reads, or the
      # case would have nothing to shrink.
      counted stepsOf(stream, askComplete) > 2
      counted clustersInserted(stream) > 2
      counted stream.steps.len > 6
      let small = shrink(stream, fails)
      checkpoint("shrunk:   " & describe(small))
      counted isValidDraw(small)
      counted fails(small)
      counted stepsOf(small, askComplete) == 2
      counted stepsOf(small, askIssue) == 2
      counted clustersInserted(small) == 2
      counted destroysIn(small) == 0
      counted small.steps.len <= 6
      counted unnamedSites(small) == 0
      # LOCALLY MINIMAL, asserted by exhausting the reductions rather than by
      # trusting the loop that produced it: every smaller candidate is either
      # invalid or stops failing.
      var smallerAndStillFailing = 0
      for cand in shrinkCandidates(small):
        if isValidDraw(cand) and fails(cand): inc smallerAndStillFailing
      counted smallerAndStillFailing == 0
      inc shrunk
    counted shrunk == 3

  test "the case and document shrinkers reach a known minimum":
    # A PLANTED property: "the document still holds two sites". A case keeps
    # its own site by construction, so its least failing form holds exactly
    # one other — and inserts ONE cluster, the fewest an inserting edit can,
    # because the insert is not what the property reads. A bare document
    # under the same property keeps exactly two sites.
    proc caseFails(c: AsyncCase): bool = c.doc.sites.len >= 2
    proc docFails(d: AsyncDoc): bool = d.sites.len >= 2
    var r = initRng(Seed xor 0x6161'u32)
    var shrunk = 0
    for p in [pkTreeSitter, pkFileWrite]:
      for ci in [0, ClassDocs.len - 1]:
        var c = drawCase(ClassDocs[ci], ci mod SitesPerDoc, p, esInside, r)
        c.insert = corpusClusters(r, 5)
        checkpoint("original: " & describe(c))
        counted isValidDraw(c)
        counted caseFails(c)
        counted c.doc.sites.len > 2
        counted clustersOf(c.insert) > 1
        let small = shrink(c, caseFails)
        checkpoint("shrunk:   " & describe(small))
        counted isValidDraw(small)
        counted caseFails(small)
        counted small.doc.sites.len == 2
        counted clustersOf(small.insert) == 1
        # Still a case of the same cell.
        counted small.site == c.site
        counted small.producer == c.producer
        counted small.shape == c.shape
        var smallerAndStillFailing = 0
        for cand in shrinkCandidates(small):
          if isValidDraw(cand) and caseFails(cand): inc smallerAndStillFailing
        counted smallerAndStillFailing == 0
        inc shrunk
    for ci in 0 ..< ClassDocs.len:
      let doc = buildAsyncDoc(ClassDocs[ci])
      counted docFails(doc)
      counted doc.sites.len > 2
      let small = shrink(doc, docFails)
      counted isValidDraw(small)
      counted small.sites.len == 2
      var smallerAndStillFailing = 0
      for cand in shrinkCandidates(small):
        if isValidDraw(cand) and docFails(cand): inc smallerAndStillFailing
      counted smallerAndStillFailing == 0
      inc shrunk
    counted shrunk == 4 + ClassDocs.len

  test "the shrinker terminates on a property nothing can satisfy away":
    # A property that fails for EVERY input, the smallest included. Each
    # shrinker must reach its generator's smallest input and stop there: a
    # stream with no step and no site, which leaves only the corpus text
    # around the blocks; a case holding its own site alone and inserting one
    # cluster; a document with no site. Every candidate is STRICTLY smaller,
    # which is why the loop ends by itself, and the smallest input has no
    # candidate at all — so it stopped because nothing was left, not at its
    # step limit.
    proc alwaysStream(s: AsyncStream): bool = true
    proc alwaysCase(c: AsyncCase): bool = true
    proc alwaysDoc(d: AsyncDoc): bool = true
    var r = initRng(Seed xor 0x7171'u32)
    let doc = buildAsyncDoc(ClassDocs[0])
    let stream = drawInterleaving(doc, r, FuzzRounds)
    var c = drawCase(ClassDocs[0], 1, pkInlineValues, esOutside, r)
    c.insert = corpusClusters(r, 4)
    var candidates = 0
    var notSmaller = 0
    for cand in shrinkCandidates(stream):
      inc candidates
      if shrinkMeasure(cand) >= shrinkMeasure(stream): inc notSmaller
    for cand in shrinkCandidates(c):
      inc candidates
      if shrinkMeasure(cand) >= shrinkMeasure(c): inc notSmaller
    for cand in shrinkCandidates(doc):
      inc candidates
      if shrinkMeasure(cand) >= shrinkMeasure(doc): inc notSmaller
    counted candidates > 0
    counted notSmaller == 0
    let s0 = shrink(stream, alwaysStream)
    counted s0.steps.len == 0
    counted s0.doc.sites.len == 0
    counted s0.doc.text == blocksCut(doc)
    counted shrinkCandidates(s0).len == 0
    let c0 = shrink(c, alwaysCase)
    counted c0.doc.sites.len == 1
    counted c0.doc.hasSite(c.site)
    counted clustersOf(c0.insert) == 1
    counted shrinkCandidates(c0).len == 0
    let d0 = shrink(doc, alwaysDoc)
    counted d0.sites.len == 0
    counted d0.text == blocksCut(doc)
    counted shrinkCandidates(d0).len == 0

  test "a planted failure through the harness is reported shrunk, with both forms":
    # The runner every cell uses and the replay FUZZ-5 uses, with a PLANTED
    # invariant in place of FUZZ-5's: "no stream completes two requests". It
    # breaks at a stream's second completion, so the runner cuts the stream
    # there (§9) and shrinks that prefix to the plant's known minimum — the
    # two issues and the two completions, nothing else.
    proc planted(e: StepEvent; j: var Judgement) =
      if not e.finished and e.step.kind == askComplete:
        j.need(e.completions < 2, "planted: a second request completed")
    var r = initRng(Seed xor 0x8181'u32)
    let stream = drawInterleaving(buildAsyncDoc(ClassDocs[0]), r, FuzzRounds)
    counted stepsOf(stream, askComplete) > 2
    let run = runCell(@[stream], replayLaw(planted))
    # Once, so a green lane's log shows what a red cell prints.
    echo "  PLANTED — the counterexample a red FUZZ-5 cell prints:"
    echo run.shrunk.indent(4)
    let ce = run.counterexample
    counted run.inputs == 1
    counted run.clauses.anyIt(not it.ok)
    counted run.shrunk.contains("original:  " & describe(ce.original))
    counted run.shrunk.contains("shrunk to: " & describe(ce.shrunk))
    counted ce.shrinkError.len == 0
    counted ce.stillFails
    # THE ORIGINAL IS THE SHORTEST PREFIX THAT BREAKS: the stream up to and
    # including its second completion.
    counted ce.original.steps.len < stream.steps.len
    counted ce.original.steps == stream.steps[0 ..< ce.original.steps.len]
    counted ce.original.steps[^1].kind == askComplete
    counted stepsOf(ce.original, askComplete) == 2
    # AND THE SHRUNK ONE IS THE PLANT'S KNOWN MINIMUM.
    counted ce.shrunk.steps.len == 4
    counted stepsOf(ce.shrunk, askIssue) == 2
    counted stepsOf(ce.shrunk, askComplete) == 2
    counted unnamedSites(ce.shrunk) == 0

    # THE SAME RUNNER OVER CASES, the path every LAW-V2 … LAW-V5 cell takes,
    # with a law that replays each case and then plants "the document holds
    # fewer than two sites". Every input breaks it and only the FIRST is
    # shrunk — to its own site and one other.
    proc plantedCase(c: AsyncCase; j: var Judgement) =
      discard runCase(c)
      j.need(c.doc.sites.len < 2,
             "planted: the document holds " & $c.doc.sites.len & " sites")
    var cases: seq[AsyncCase] = @[]
    for ci in 0 ..< ClassDocs.len:
      cases.add drawCase(ClassDocs[ci], ci mod SitesPerDoc, pkTreeSitter,
                         esInside, r)
    let caseRun = runCell(cases, plantedCase)
    counted caseRun.inputs == ClassDocs.len
    counted caseRun.clauses.countIt(not it.ok) == ClassDocs.len
    counted caseRun.shrunk.contains("original:  ")
    counted caseRun.shrunk.contains("shrunk to: ")
    counted caseRun.counterexample.original == cases[0]
    counted caseRun.counterexample.shrunk.doc.sites.len == 2
    counted caseRun.counterexample.shrunk.site == cases[0].site

# ===========================================================================
# PLAT-29 — the tally: whole-run checks, after every test
# ===========================================================================
whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
