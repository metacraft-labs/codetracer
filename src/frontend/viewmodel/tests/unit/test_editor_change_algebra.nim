## PLAT-25 — `LAW-A1` … `LAW-A10`, executable, per generator shape class.
##
## Subjects: `viewmodel/editor/change_set.nim` (the algebra and the ONE rebase
## primitive), `viewmodel/editor/transaction.nim`, and
## `viewmodel/tests/generators/change_generator.nim` (the population the laws
## are quantified over — a subject like any other, and armed like one).
##
## =========================================================================
## WHAT THIS FILE IS FOR, IN ONE SENTENCE
## =========================================================================
##
## Editor-ViewModel.md §6.1a states the rebase law, attributes it to
## `codemirror-state/src/change.ts`, says five separate features are
## consequences of it — and until this file nothing ran it. **A quoted law is
## a comment.**
##
## =========================================================================
## THE THREE RULES THAT MAKE THIS EVIDENCE RATHER THAN A GREEN RUN
## =========================================================================
##
## 1. **EACH LAW RUNS PER SHAPE CLASS, NOT ONCE OVER A BLENDED POPULATION.**
##    `LAW-A1` is *trivially true* on disjoint pairs, so a blended population
##    in which 95% of pairs are disjoint is a population on which the law is
##    95% vacuous. Ten laws × ten classes is a hundred cases, and the
##    touching-at-a-point row is visible as its own row.
##
## 2. **THE PAIR GENERATOR IS NOT TWO INDEPENDENT DRAWS** (§4.1). Both sets
##    of every pair are placed against ONE shared position budget —
##    `change_generator.window` — and the realised histogram is asserted, with
##    the *overlapping* and *touching-at-a-point* classes asserted non-empty.
##    That is the one assertion that distinguishes ten thousand interesting
##    pairs from ten thousand easy ones.
##
## 3. **EVERY LAW NAMES THE MUTATION THAT MUST KILL IT.** The killers are
##    §3.1's own column, carried here beside the ids; a case asserts every one
##    of the ten is present and non-empty, because *"an arm with no stated
##    killer is not admitted"*. The killers are then APPLIED by
##    `run-plat25-change-algebra-mutations.py`, and the cross-check against
##    the published table is `ci/test/editor-model-case-floor.sh`, which reads
##    §3.1 out of the sibling `codetracer-specs` checkout at run time and
##    fails by name when it is absent.
##
## =========================================================================
## TWO LAWS ARE NOT TRUE AS §3.1 STATES THEM, AND THE SUITE SAYS SO
## =========================================================================
##
## Both were found by running them, both are properties of the reference's
## algorithm rather than of this port, and both are recorded as measured facts
## with a pinned example each rather than quietly restated:
##
## Every figure below is taken over THIS FILE'S OWN generator — corpus
## windows, shared position budget, seed `0x50A72500` — rather than over the
## synthetic population the laws were first drafted against, because a figure
## about a different population is a figure about a different law.
## Build: Nim 2.2.8, C backend, `--mm:orc`, no `-d:release`, assertions on.
##
## * **`LAW-A2` is associative as a MAPPING and not as a VALUE.** **12
##   divergences in 5,000 generated triples**, all of them at the value level:
##   0 disagreed about the coalesced changed ranges and 0 about the document.
##   Each is a disagreement about whether one changed run is one section or
##   two. CodeMirror's own associativity test (`test-change.ts:279-288`)
##   compares `left.apply(doc)` against `right.apply(doc)` and never the
##   values — the same admission, made quietly. The law here is quantified
##   over `sameMapping`, which is strictly stronger than document equality,
##   and both facts are pinned by cases below.
##
## * **`LAW-A6` is functorial only where no step is SIDE-AMBIGUOUS.** Stated
##   as *"whenever both steps report survived"* it fails **500 times in
##   398,562** position/side pairs over a 5,000-pair draw. With the
##   precondition strengthened to "no step is side-ambiguous at this position"
##   it holds exactly — **0 failures in 389,562 included, 9,000 excluded**.
##
##   **Two of those three numbers are structural and the suite asserts them
##   exactly**, at its own 200-pair scale rather than by transcription: one
##   unrefined failure per TEN pairs and 1.8 exclusions per pair, both
##   invariant across every seed and population size measured (250, 500 and
##   1,000 draws per class x five seeds). So 5,000 pairs give 500 and 9,000,
##   and 200 pairs give 20 and 360 — which is what
##   *"the refinement excludes a real population, not an empty one"* checks,
##   together with 0 failures among the included. The third number, the
##   included total, is a function of which corpus windows were drawn and
##   moves with the seed (393,548 … 401,476 over the same five); it is bounded
##   here, not pinned. A precondition that never fires is a law about
##   everything and one that always fires is a law about nothing, and the
##   count of what the UNREFINED wording gets wrong is the only thing that
##   distinguishes a restatement from a weakening.
##
##   **There are two ways the unrefined wording fails and this population
##   produces only one of them**, which is the clearest thing in this file
##   about why §2 keeps examples beside laws. All 500 failures above are
##   disagreements about the POSITION. The second way — the composite
##   reporting *collapsed* where both steps reported *survived*, at the SAME
##   number, because the composite knows the text is gone — occurs **0 times**
##   here and was found on a synthetic population while the laws were being
##   drafted. It is real, it is reachable, and it is pinned by a hand-written
##   case below rather than left to a generator that does not happen to reach
##   it.
##
## ARMING: `run-plat25-change-algebra-mutations.py`, 28 arms. TWELVE of them
## mutate THIS FILE, the generator or the examples suite rather than the
## product, because the recurring defect in this campaign is a gate that cannot
## fail.

import std/[algorithm, os, strutils, tables, unittest]
import ../../../../common/assertion_tally

import ../../editor/change_set
import ../../editor/text_store
import ../generators/change_generator
import ../generators/shrinking

# ---------------------------------------------------------------------------
# Counted assertions
# ---------------------------------------------------------------------------

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

var sweptAssertions = 0

template swept(condition: untyped) =
  ## One per-module assertion of the tree sweep. Kept out of
  ## `countedAssertions` because its number is a function of how many
  ## production modules exist, and is checked against
  ## `ExpectedSweptAssertions` instead of a hand-kept constant.
  inc sweptAssertions
  check condition

const ExpectedAssertions = 913
  ## The assertions whose number does not depend on the size of the tree:
  ## every law cell, the generator's population checks, the call-site spot
  ## reads, the shrinker and the sweep's own non-vacuity floors. Asserted by
  ## the last case. Update it deliberately, in the same commit as the checks
  ## that moved it.
  ##
  ## **THE TREE SWEEP IS NOT IN IT, SINCE 2026-11-12.** Until then this one
  ## constant also counted the per-module assertions of "no module anywhere in
  ## the ViewModel tree can spell the double mapping", three for every
  ## production `.nim` under `viewmodel/` and five for one in a directory that
  ## calls `rebase(`. So every module anybody added anywhere in the ViewModel
  ## moved it, and this suite went red on work that had nothing to do with the
  ## edit algebra: the constant was bumped by hand more than forty times, and
  ## was found stale by a lane at least four times (most recently by
  ## `views/agent_harbor_palette.nim`, 2078 counted as 2081). Each bump was a
  ## transcription of a number the scan itself already knew.
  ##
  ## The sweep's assertions are now tallied separately (`swept`) and compared
  ## against `ExpectedSweptAssertions`, which is derived from the scan's own
  ## facts about each module. Adding a module moves both sides together;
  ## dropping a check, skipping a module or breaking out of the sweep early
  ## still leaves the two sides apart, and the whole-run tally says which one.
  ## The constant's history before the split is in this file's git log.

# ---------------------------------------------------------------------------
# THE SEED. Printed, so a failure is reproducible without re-running anything.
# ---------------------------------------------------------------------------

const Seed = 0x50a72500'u32
const DrawsPerCell = 8
const GatePairs = 10_000

# ---------------------------------------------------------------------------
# The laws, and their killers — §3.1's own column
# ---------------------------------------------------------------------------

type LawId = enum
  lawA1, lawA2, lawA3, lawA4, lawA5, lawA6, lawA7, lawA8, lawA9, lawA10

const LawName: array[LawId, string] = [
  "LAW-A1", "LAW-A2", "LAW-A3", "LAW-A4", "LAW-A5",
  "LAW-A6", "LAW-A7", "LAW-A8", "LAW-A9", "LAW-A10"]

const LawKiller: array[LawId, string] = [
  "flip `before` in one of the primitive's two arms",
  "reorder the section merge in compose",
  "drop the empty-run coalescing so A . id gains a zero-length section",
  "record the inserted text's length instead of the deleted text",
  "any off-by-one in the composed section lengths",
  "apply B to the pre-A offset",
  "a side comparison that reads the wrong end of a replacement",
  "let a section's two lengths disagree",
  "drop a field from the encoder",
  "return survived for a position inside deleted text"]
  ## Transcribed from Editor-Model-Conformance-Suite.md §3.1. The transcription
  ## is deliberate and it is checked: `ci/test/editor-model-case-floor.sh`
  ## parses that table out of the sibling checkout at run time and compares the
  ## ten ids and ten non-empty killer cells against this array, in both
  ## directions, with the cardinality asserted (§7.1). A transcription nobody
  ## checks is the defect §7's first rule is about; a transcription a gate
  ## diffs against its source is a cache.

const LawCount = ord(high(LawId)) - ord(low(LawId)) + 1

# ---------------------------------------------------------------------------
# The law runner. Returns a value; the TEST BLOCK does the `check`.
#
# Verification-Harness-Traps §29: a `unittest.check` written inside a plain
# `proc` sets a GLOBAL, and the test then reports `[OK]` with the failed
# comparison printed directly above it. Nothing in this file checks outside a
# test block, and that is why.
# ---------------------------------------------------------------------------

type
  LawOutcome = object
    draws: int
    checks: int
    failed: int           ## failed comparisons, every one (`failures` keeps four)
    extra: int            ## a law-specific secondary population count
    failures: seq[string]
    counterexample: Shrunk[EditDraw]
      ## §4.5: the cell's FIRST failing draw beside its locally minimal
      ## reduction under the same property.
    shrinkReport: string
      ## `report(counterexample)` — both forms, for the failure output. Empty
      ## while every draw has held.

  LawProperty = proc (draw: EditDraw; r: var Rng; o: var LawOutcome)
    ## One law over one draw, every comparison through `note`. `r` is the
    ## stream the draw came from, there for a law that needs a further operand
    ## (`LAW-A2`'s third change set). A parameter of the cell runner rather
    ## than a `case` inside it, so a test can hand the runner a planted
    ## property and exercise the very shrink-on-failure path the cells take.

proc note(o: var LawOutcome; ok: bool; what: string) =
  inc o.checks
  if not ok: inc o.failed
  if not ok and o.failures.len < 4: o.failures.add what

proc isStable(cs: ChangeSet; p: int): bool =
  ## No insertion happens exactly at `p`, so the side does not decide
  ## anything there. This is `LAW-A6`'s refined precondition, spelled ONCE —
  ## the law's population filter and the case that asserts the filter is doing
  ## work both call this (§30: one predicate, one function).
  let a = cs.mapPos(p, sideBefore)
  let b = cs.mapPos(p, sideAfter)
  a.kind == mapSurvived and b.kind == mapSurvived and a.pos == b.pos

proc isNormalised(cs: ChangeSet): bool =
  ## The builder's coalescing contract, read back off the value: no
  ## zero-extent section, no two adjacent keeps, no two adjacent pure
  ## deletions, no two adjacent pure insertions.
  ##
  ## **THIS IS WHAT `LAW-A3`'s "as VALUES, not merely as documents" ACTUALLY
  ## ASKS FOR, and it had to be added after the first mutation run.** The law
  ## as written — `A ∘ id == A` — is structurally hard to break in this
  ## encoding: the identity is a single keep spanning the document, so
  ## composing with it walks `A`'s sections one for one and reproduces them
  ## whatever the builder does about adjacency. Dropping the adjacent-keep
  ## merge (§3.1's own stated killer for `LAW-A3`) left that equality intact
  ## and was caught two suites away, by a ported composition example — a
  ## MISDIRECTED verdict, which says the run told you nothing about the case
  ## that was supposed to notice.
  ##
  ## The coalescing is observable where change sets are actually BUILT piece
  ## by piece: `rebase` emits a keep per overlapping run of the two sets, so
  ## two misaligned keep runs produce adjacent keeps on almost every pair.
  ## Asserting the contract on every change set the law sees is what makes the
  ## killer land on the law that names it.
  let ss = cs.sections
  for i, sec in ss:
    case sec.kind
    of skKeep:
      if sec.keep <= 0: return false
      if i > 0 and ss[i - 1].kind == skKeep: return false
    of skReplace:
      if sec.delete <= 0 and sec.insert.len == 0: return false
      if i > 0 and ss[i - 1].kind == skReplace:
        if sec.insert.len == 0 and ss[i - 1].insert.len == 0: return false
        if sec.delete == 0 and ss[i - 1].delete == 0: return false
  true

proc expectedArm(cs: ChangeSet; p: int): MappedKind =
  ## THE ORACLE FOR `LAW-A10`, derived from `changedRanges` rather than from
  ## `mapPos`. Two copies of one predicate would let the control agree with
  ## itself (§30); these are two independent walks of the same value.
  for r in cs.changedRanges(individual = true):
    if r.fromA < p and p < r.toA:
      return if r.inserted.len == 0: mapCollapsed else: mapDeleted
  mapSurvived

proc lawProperty(law: LawId): LawProperty =
  ## `law` as a property over one draw: what every `LAW-A*` cell hands
  ## `runCell`.
  result = proc (draw: EditDraw; r: var Rng; o: var LawOutcome) =
    let pair = build(draw)
    let a = pair.a
    let b = pair.b
    let doc = draw.doc
    let why = describe(draw)
    # THE PRIMITIVE, CALLED ONCE PER DRAW. Every law that needs a second
    # change set expressed against the first's output takes it from here
    # rather than deriving one, so no law is quietly testing its own copy.
    let rb = rebase(a, b)
    case law
    of lawA1:
      let aFirst = compose(a, rb.bOverA)
      let bFirst = compose(b, rb.aOverB)
      o.note(aFirst.apply(doc) == bFirst.apply(doc),
             "A1 documents differ: " & why)
      o.note(aFirst.newLength == bFirst.newLength,
             "A1 lengths differ: " & why)
    of lawA2:
      let x = a
      let y = rb.bOverA
      let mid = compose(x, y)
      let z = genSimple(mid.apply(doc), r)
      let left = compose(compose(x, y), z)
      let right = compose(x, compose(y, z))
      o.note(sameMapping(left, right), "A2 mappings differ: " & why)
      o.note(left.apply(doc) == right.apply(doc),
             "A2 documents differ: " & why)
      if left != right: inc o.extra    # the value-level divergence
    of lawA3:
      for s in [a, b]:
        o.note(compose(s, identityChangeSet(s.newLength)) == s,
               "A3 s . id differs as a value: " & why)
        o.note(compose(identityChangeSet(s.length), s) == s,
               "A3 id . s differs as a value: " & why)
      # The other half of "as values": every change set any operation produces
      # is in the builder's canonical form. Without this the law is satisfied
      # by an encoding that keeps a zero-length run or two adjacent keeps —
      # see `isNormalised`.
      for s in [a, b, rb.aOverB, rb.bOverA,
                compose(a, rb.bOverA), invert(a, doc),
                identityChangeSet(doc.len)]:
        o.note(isNormalised(s), "A3 not in canonical form: " & why)
    of lawA4:
      for s in [a, b]:
        o.note(invert(s, doc).apply(s.apply(doc)) == doc,
               "A4 round trip: " & why)
    of lawA5:
      o.note(compose(a, rb.bOverA).apply(doc) ==
               rb.bOverA.apply(a.apply(doc)), "A5 a-first: " & why)
      o.note(compose(b, rb.aOverB).apply(doc) ==
               rb.aOverB.apply(b.apply(doc)), "A5 b-first: " & why)
    of lawA6:
      let x = a
      let y = rb.bOverA
      let xy = compose(x, y)
      for p in 0 .. doc.len:
        for side in [sideBefore, sideAfter]:
          let m1 = x.mapPos(p, side)
          if m1.kind != mapSurvived: continue
          let m2 = y.mapPos(m1.pos, side)
          if m2.kind != mapSurvived: continue
          if not (isStable(x, p) and isStable(y, m1.pos) and isStable(xy, p)):
            inc o.extra
            continue
          o.note(xy.mapPos(p, side) == m2,
                 "A6 at " & $p & " " & $side & ": " & why)
    of lawA7:
      for s in [a, b]:
        for side in [sideBefore, sideAfter]:
          var prev = -1
          for p in 0 .. doc.len:
            let m = s.mapPos(p, side)
            if m.kind == mapSurvived:
              o.note(m.pos >= prev, "A7 not monotone at " & $p & ": " & why)
              prev = m.pos
    of lawA8:
      for s in [a, b]:
        o.note(s.length == doc.len, "A8 length: " & why)
        o.note(s.newLength == s.apply(doc).len, "A8 newLength: " & why)
    of lawA9:
      for s in [a, b, rb.aOverB, rb.bOverA]:
        let wire = encodeChangeSet(s)
        o.note(decodeChangeSet(wire) == s, "A9 round trip: " & why)
        o.note(encodeChangeSet(s) == wire, "A9 not deterministic: " & why)
    of lawA10:
      for s in [a, b]:
        for p in 0 .. doc.len:
          for side in [sideBefore, sideAfter]:
            let m = s.mapPos(p, side)
            o.note(m.kind == expectedArm(s, p),
                   "A10 arm at " & $p & " " & $side & ": " & why)

proc runCell(property: LawProperty; cls: ShapeClass; docs: seq[GenDoc];
             r: var Rng): LawOutcome =
  ## `DrawsPerCell` pairs of class `cls`, each held to `property`.
  ##
  ## **§4.5, ON THE FIRST FAILING DRAW.** That draw is shrunk by the
  ## generator's own shrinker against the SAME property, and both forms go
  ## into `shrinkReport`. The predicate re-runs `property` on a COPY of the
  ## stream as the property found it, so a property that draws (`LAW-A2`)
  ## sees on the original draw exactly the operand the cell saw, and the
  ## shrinker never advances the suite's stream: a red cell draws what a green
  ## one does, and a green run never shrinks at all.
  ##
  ## A law that RAISES on a draw has failed on it as surely as one whose
  ## comparison came out false — `LAW-A2`'s published killer arrives as
  ## `compose` refusing its own builder — so a raise is noted as a failure of
  ## that draw and shrunk like one, rather than ending the cell unshrunk.
  result.failures = @[]
  for k in 0 ..< DrawsPerCell:
    let d = docs[r.rand(docs.len - 1)]
    let pair = genPair(d, r, cls)
    inc result.draws
    let streamAtProperty = r
    let failedBefore = result.failed
    try:
      property(pair.draw, r, result)
    except CatchableError as e:
      result.note(false, "raised " & $e.name & " (" & e.msg & "): " &
                         describe(pair.draw))
    if result.failed > failedBefore and result.shrinkReport.len == 0:
      result.counterexample = shrinkFailure(pair.draw,
        proc (candidate: EditDraw): bool =
          var again = streamAtProperty
          var probe = LawOutcome()
          try:
            property(candidate, again, probe)
          except CatchableError:
            return true
          probe.failed > 0)
      result.shrinkReport = report(result.counterexample)

proc checkpointReport(report: string) =
  ## A shrink report into the failure output, one checkpoint per line so
  ## both forms print at the same indentation. Nothing while it is empty.
  for line in report.splitLines:
    if line.len > 0: checkpoint(line)

# ---------------------------------------------------------------------------
# The population, drawn once and shared
# ---------------------------------------------------------------------------

let docs = genDocs(Seed)

# ===========================================================================
# THE GENERATOR IS EVIDENCE — §4
# ===========================================================================

suite "PLAT-25 — the generator, before anything is quantified over it":

  test "the seed, the case count and the realised histogram are printed and asserted":
    echo "SEED: 0x" & toHex(Seed.BiggestInt, 8) &
         "  documents: " & $docs.len &
         "  pairs: " & $(ShapeClassCount * 1000)
    var r = initRng(Seed)
    var hist = initCountTable[ShapeClass]()
    var drawn = 0
    for cls in ShapeClass:
      for i in 0 ..< 1000:
        let d = docs[r.rand(docs.len - 1)]
        inc drawn
        # ONE draw, both halves of it. Writing this as
        # `classifyPair(genPair(...).a, genPair(...).b)` draws TWO pairs and
        # takes one half of each — which is the two-independent-draws defect
        # §4.1 exists to forbid, committed inside the case that asserts it is
        # not committed. It smeared the histogram across every class and the
        # class floors are what caught it.
        let p = genPair(d, r, cls)
        hist.inc classifyPair(p.a, p.b)
    for cls in ShapeClass:
      echo "  HISTOGRAM " & alignLeft($cls, 18) & $hist.getOrDefault(cls)
    # 1. the number of cases actually produced, against a declared minimum.
    counted drawn == ShapeClassCount * 1000
    counted ShapeClassCount == 10
    # 2. EVERY class non-empty. §4b: a partial set is worse than an empty one,
    #    because "at least one case ran" is satisfied by the easy shape.
    for cls in ShapeClass:
      checkpoint("class " & $cls & " realised " & $hist.getOrDefault(cls))
      counted hist.getOrDefault(cls) > 0
    # 3. THE TWO THAT CARRY THE WEIGHT, asserted by name and by a floor that
    #    a disjoint-heavy generator could not meet. §4.1: without this,
    #    10,000 pairs can be 10,000 easy pairs.
    counted hist.getOrDefault(clsOverlapping) == 1000
    counted hist.getOrDefault(clsTouchingPoint) == 1000
    counted hist.getOrDefault(clsCollapsePoint) == 1000
    # 4. and the total is accounted for, so a class cannot be double counted.
    var total = 0
    for cls in ShapeClass: total += hist.getOrDefault(cls)
    counted total == drawn

  test "every drawn pair realises the class it was drawn for":
    # The constructor says what it MEANT to build; `classifyPair` says what it
    # built. A generator that labelled its own output would be agreeing with
    # itself (§30), so the two are compared rather than one of them trusted.
    var r = initRng(Seed xor 0x1111'u32)
    var agreed = 0
    var disagreed = 0
    for cls in ShapeClass:
      for i in 0 ..< 200:
        let d = docs[r.rand(docs.len - 1)]
        let p = genPair(d, r, cls)
        if classifyPair(p.a, p.b) == cls: inc agreed
        else:
          inc disagreed
          if disagreed < 4:
            checkpoint("drawn " & $cls & " realised " &
                       $classifyPair(p.a, p.b) & ": " & describe(p.draw))
    counted agreed == ShapeClassCount * 200
    counted disagreed == 0

  test "every corpus window offers the boundaries a shared budget needs":
    # A document too small to hold the shapes makes its class's draws
    # degenerate silently. Asserted per document rather than in aggregate.
    counted docs.len == 18
    var r = initRng(Seed)
    for d in docs:
      checkpoint(d.id & ": " & $d.boundaries.len & " boundaries, " &
                 $d.text.len & " bytes")
      counted d.boundaries.len >= GenDocMinBoundaries
      counted d.text.len > 0
      counted d.boundaries[0] == 0
      counted d.boundaries[^1] == d.text.len
      # AND IT IS STILL A WINDOW OF ITS CLASS. A random cut out of a
      # 17,000-byte document can contain none of what put that document in its
      # class, and a `c7-illformed` window with no ill-formed byte in it makes
      # every law quantified over class 7 a law about ordinary ASCII. Measured
      # on the first seed tried: `c7-illformed-long`'s window came out
      # entirely ASCII and FUZZ-1's refusal arm fired zero times.
      counted classWitness(d.id, d.text, d.boundaries)
      # The budget itself: seven strictly ascending positions, every one of
      # them a cluster boundary of THIS document.
      let w = window(d, r, WindowPositions)
      counted w.len == WindowPositions
      for i in 1 ..< w.len: counted w[i] > w[i - 1]
      for p in w: counted p in d.boundaries

  test "the population is real Unicode, not ASCII wearing a corpus's name":
    # §4.2 and §9. The generator's whole claim is that it draws from the
    # corpus; a corpus window that had come out all-ASCII would satisfy every
    # law in this file and demonstrate nothing about clusters.
    var multiByteDocs = 0
    var multiRuneClusters = 0
    for d in docs:
      var nonAscii = 0
      for ch in d.text:
        if uint8(ch) >= 0x80'u8: inc nonAscii
      if nonAscii > 0: inc multiByteDocs
      for i in 1 ..< d.boundaries.len:
        if d.boundaries[i] - d.boundaries[i - 1] > 1: inc multiRuneClusters
    checkpoint($multiByteDocs & " of " & $docs.len &
               " windows carry non-ASCII bytes; " & $multiRuneClusters &
               " clusters are wider than one byte")
    # Measured on this seed: 11 of the 18 windows carry non-ASCII bytes and
    # 110 of their clusters are wider than one byte. The seven that do not are
    # the windows cut from classes 6, 8 and 9 (line terminators, tabs, ASCII
    # control) plus `c7-illformed-long`, and those classes ARE ASCII — a floor
    # of 18 here would be a floor the corpus cannot meet by construction.
    counted multiByteDocs >= 10
    counted multiRuneClusters >= 100
    # THE WITNESS PREDICATE IS FALSIFIABLE, which is the half that is usually
    # missing (§7b): plain ASCII must fail it for every class that is not an
    # ASCII class, and a c7 window must fail it when its ill-formed byte is
    # replaced by an ordinary one.
    counted not classWitness("c1-zwj-short", "plain ascii", @[0, 11])
    counted not classWitness("c3-regional-short", "plain ascii", @[0, 11])
    counted not classWitness("c5-cjk-short", "plain ascii", @[0, 11])
    counted not classWitness("c7-illformed-short", "plain ascii", @[0, 11])
    counted not classWitness("c8-tabs-short", "plain ascii", @[0, 11])
    counted not classWitness("c9-ascii-control-short", "plain ascii", @[0, 11])
    counted classWitness("c9-ascii-control-short", "plain\x07ascii", @[0, 11])

  test "one seed, one population — the same on the C backend and on node":
    # The seed is printed so a failure is reproducible. That is worth nothing
    # if the two backends draw different pairs from it, which is exactly what
    # `std/random` would give: its state is two `uint64` and `nim js`
    # emulates those. The 32-bit xorshift is exact on both, and this case is
    # the pin — it runs in the `vm-unit` lane AND in `vm-unit-js`, so a
    # divergence reddens one of the two.
    var r = initRng(0x12345678'u32)
    counted r.nextU32() == 0x87985AA5'u32
    counted r.nextU32() == 0x155B24A3'u32
    counted r.nextU32() == 0x4820F4C4'u32
    var r2 = initRng(1'u32)
    var acc = 0
    for i in 0 ..< 64: acc += r2.rand(9)
    counted acc == 295

# ===========================================================================
# THE LAWS — ten ids × ten shape classes
# ===========================================================================

suite "PLAT-25 — LAW-A1 ... LAW-A10, per generator shape class":

  for law in LawId:
    for cls in ShapeClass:
      test LawName[law] & " x " & $cls:
        var r = initRng(Seed + uint32(ord(law)) * 1013'u32 +
                        uint32(ord(cls)) * 7919'u32)
        let o = runCell(lawProperty(law), cls, docs, r)
        for f in o.failures: checkpoint(f)
        # §4.5: the first failing draw, shrunk, printed beside the original.
        checkpointReport(o.shrinkReport)
        counted o.failures.len == 0
        # THE POPULATION FLOOR. A cell that drew nothing satisfies every law
        # written over it (§4); a cell that made no comparison satisfies it
        # twice over.
        counted o.draws == DrawsPerCell
        counted o.checks > 0

# ===========================================================================
# THE TWO REFINEMENTS, PINNED
# ===========================================================================

suite "PLAT-25 — where §3.1's wording is stronger than the algebra":

  test "LAW-A2: associativity holds as a mapping and NOT as a value":
    # The minimal counterexample, found by search and pinned here so the fact
    # is asserted rather than described. Over "b": `x` inserts two bytes at the
    # end, `y` inserts one more at the end of that, `z` deletes the first
    # three. `(x.y).z` comes back as ONE section — a three-byte replacement —
    # and `x.(y.z)` as TWO, a deletion followed by an insertion. Both produce
    # "Y".
    let d = "b"
    let x = changeSet(1, 1, 1, "XY")
    let y = changeSet(3, 3, 3, "Y")
    let z = changeSet(4, 0, 3, "")
    let left = compose(compose(x, y), z)
    let right = compose(x, compose(y, z))
    counted left.apply(d) == right.apply(d)      # documents agree
    counted sameMapping(left, right)             # mappings agree
    counted left != right                        # VALUES do not
    counted left.sections.len == 1
    counted right.sections.len == 2
    # And `sameMapping` is strictly stronger than document equality, or the
    # law above would have been weakened rather than restated: these two
    # produce the same document from "ab" and are not the same mapping.
    let p = changeSet(2, 0, 1, "a")
    let q = changeSet(2, 1, 2, "b")
    counted p.apply("ab") == q.apply("ab")
    counted not sameMapping(p, q)

  test "LAW-A6: the two ways the unrefined wording fails, one example each":
    # (i) THE ANSWER DIFFERS. `x` deletes the only byte; `y` inserts two after
    # it. Stepwise with `sideAfter` lands after the insertion; the composite
    # merges the two into one changed run and lands at its start. The position
    # is side-ambiguous for `y`, which is what the refinement excludes.
    let x = changeSet(1, 0, 1, "")
    let y = changeSet(0, 0, 0, "XY")
    let xy = compose(x, y)
    let step = y.mapPos(x.mapPos(0, sideAfter).pos, sideAfter)
    counted step == Mapped(kind: mapSurvived, pos: 2)
    counted xy.mapPos(0, sideAfter) == Mapped(kind: mapSurvived, pos: 0)
    counted not isStable(y, 0)
    # (ii) THE ARM DIFFERS AND THE POSITION DOES NOT. **This is the one the
    # committed generator does not reach** — 0 occurrences in 398,562
    # position/side pairs — so it is here as a hand-written example rather
    # than as a row in a histogram. Two deletions that meet:
    # each step reports the position survived at its own edge, and the
    # composite — which knows the byte is gone — reports it collapsed. Same
    # number, more information.
    let doc = "cbccaba"
    let u = changeSet(7, 0, 5, "")
    let v = changeSet(2, 0, 1, "")
    let uv = compose(u, v)
    let s1 = u.mapPos(5, sideBefore)
    counted s1.kind == mapSurvived
    let s2 = v.mapPos(s1.pos, sideBefore)
    counted s2 == Mapped(kind: mapSurvived, pos: 0)
    counted uv.mapPos(5, sideBefore).kind == mapCollapsed
    counted uv.mapPosOr(5, sideBefore) == s2.pos
    counted uv.apply(doc) == "a"

  test "the refinement excludes a real population, not an empty one":
    # A precondition that never fires is a law stated over everything, and a
    # precondition that fires always is a law stated over nothing. Both ends
    # are asserted, over the same draws the cells use.
    #
    # AND SO IS THE THING THE REFINEMENT EXISTS FOR: the number of failures
    # the UNREFINED wording produces on this very population, which is what
    # makes "LAW-A6 is false as §3.1 stated it" a measurement here rather than
    # a sentence somewhere else. Two of the three counts are structural rather
    # than statistical — one failure per ten pairs and 1.8 exclusions per pair,
    # invariant across every seed and population size tried — so they are
    # asserted EXACTLY. The third, `included`, is a function of the documents
    # drawn and is bounded rather than pinned.
    const PopulationPairs = 200
    var r = initRng(Seed xor 0x2222'u32)
    var included = 0
    var excluded = 0
    var unrefinedFailures = 0
    var refinedFailures = 0
    var pairs = 0
    for cls in ShapeClass:
      for k in 0 ..< PopulationPairs div ShapeClassCount:
        let d = docs[r.rand(docs.len - 1)]
        let pair = genPair(d, r, cls)
        let x = pair.a
        let y = rebase(x, pair.b).bOverA
        let xy = compose(x, y)
        inc pairs
        for p in 0 .. d.text.len:
          for side in [sideBefore, sideAfter]:
            let m1 = x.mapPos(p, side)
            if m1.kind != mapSurvived: continue
            # `stepped`, not `m2`: the law's own check spells this line with
            # `m2` and a mutation arm's needle quotes it, so a second copy of
            # that exact text here would make the arm AMBIGUOUS and unkillable
            # (§32). The needle scan caught this when it was written.
            let stepped = y.mapPos(m1.pos, side)
            if stepped.kind != mapSurvived: continue
            let stepwiseDiffers = xy.mapPos(p, side) != stepped
            if stepwiseDiffers: inc unrefinedFailures
            if isStable(x, p) and isStable(y, m1.pos) and isStable(xy, p):
              inc included
              if stepwiseDiffers: inc refinedFailures
            else:
              inc excluded
    echo "  LAW-A6 population: " & $pairs & " pairs, " & $included &
         " included, " & $excluded & " excluded by the stability " &
         "precondition; " & $unrefinedFailures &
         " failures as §3.1 states the law, " & $refinedFailures & " with it"
    counted pairs == PopulationPairs
    counted included > 1000
    counted excluded > 0
    counted excluded < included    # the filter is a refinement, not a gate
    # THE LAW IS FALSE AS §3.1 WROTE IT, on this population, by this many.
    counted unrefinedFailures == PopulationPairs div 10
    counted excluded == (PopulationPairs * 9) div 5
    # AND TRUE WITH THE PRECONDITION. A restatement that did not also show the
    # unrefined wording failing would be a law weakened to fit an
    # implementation, which is the thing §3.1a is not allowed to be.
    counted refinedFailures == 0

# ===========================================================================
# THE VERIFICATION GATE
# ===========================================================================

suite "PLAT-25 — the verification gate":

  test "THE IDENTITY, over 10,000 generated pairs from a stated distribution":
    # PLAT-25's first gate line, and the one the milestone exists for.
    #
    # ONE FUNCTION, ONE TEST, RULE AND CONTROL BOTH CALLING IT (§30). The two
    # sides below are `compose(a, r.bOverA)` and `compose(b, r.aOverB)` with
    # `r` from ONE `rebase` call. Nothing here re-derives either arm; a second
    # copy of the primitive inside the test is the defect this campaign has
    # met at least twice.
    var r = initRng(Seed xor 0xa1a1a1a1'u32)
    var hist = initCountTable[ShapeClass]()
    var pairs = 0
    var agreed = 0
    var firstFailure = ""
    let perClass = GatePairs div ShapeClassCount
    for cls in ShapeClass:
      for k in 0 ..< perClass:
        let d = docs[r.rand(docs.len - 1)]
        let pair = genPair(d, r, cls)
        inc pairs
        hist.inc classifyPair(pair.a, pair.b)
        let rb = rebase(pair.a, pair.b)
        if compose(pair.a, rb.bOverA).apply(d.text) ==
           compose(pair.b, rb.aOverB).apply(d.text):
          inc agreed
        elif firstFailure.len == 0:
          firstFailure = describe(pair.draw)
          # §4.5: the shrunk counterexample, and the original beside it.
          let small = shrink(pair.draw, proc (dr: EditDraw): bool =
            let p = build(dr)
            let rr = rebase(p.a, p.b)
            compose(p.a, rr.bOverA).apply(dr.doc) !=
              compose(p.b, rr.aOverB).apply(dr.doc))
          checkpoint("original:  " & firstFailure)
          checkpoint("shrunk to: " & describe(small))
    echo "  GATE: " & $pairs & " pairs, " & $agreed & " agreed"
    counted pairs == GatePairs
    counted agreed == GatePairs
    # THE COUNT IS ASSERTED, so a generator that silently produced nothing
    # cannot pass — and the distribution is asserted too, because a generator
    # that produced only the easy class satisfies "at least one case ran".
    counted hist.getOrDefault(clsOverlapping) == perClass
    counted hist.getOrDefault(clsTouchingPoint) == perClass
    counted hist.len == ShapeClassCount

  test "invert round-trips over the same population":
    var r = initRng(Seed xor 0xa1a1a1a1'u32)     # the SAME population
    var checked = 0
    var ok = 0
    let perClass = GatePairs div ShapeClassCount
    for cls in ShapeClass:
      for k in 0 ..< perClass:
        let d = docs[r.rand(docs.len - 1)]
        let pair = genPair(d, r, cls)
        for s in [pair.a, pair.b]:
          inc checked
          if invert(s, d.text).apply(s.apply(d.text)) == d.text: inc ok
    counted checked == GatePairs * 2
    counted ok == checked

  test "the law set's cardinality is asserted and every law names its killer":
    # §3's opening rule, applied to this file rather than only stated in it.
    counted LawCount == 10
    counted LawName.len == LawCount
    counted LawKiller.len == LawCount
    var names: seq[string] = @[]
    for l in LawId:
      checkpoint(LawName[l])
      counted LawName[l].startsWith("LAW-A")
      counted LawName[l] notin names
      names.add LawName[l]
      # AN ARM WITH NO STATED KILLER IS NOT ADMITTED. An em dash in §3.1's
      # column means the law is not admitted, and seven laws in that document
      # held one until 2026-09-18 — so the check is for a real sentence, not
      # for a non-empty cell.
      counted LawKiller[l].len > 20
      counted LawKiller[l] != "-"
      counted not LawKiller[l].startsWith("—")
    counted names.len == LawCount

  test "every law ran against every shape class, and the product is the floor's first term":
    # The two multipliers that carry PLAT-25's floor — 10 laws and 10 shape
    # classes — are both enumerated lists a check can count (§10.4 rule 3).
    counted LawCount * ShapeClassCount == 100
    counted LawCount == ord(high(LawId)) - ord(low(LawId)) + 1
    counted ShapeClassCount == ord(high(ShapeClass)) - ord(low(ShapeClass)) + 1

# ===========================================================================
# ONE FUNCTION, ONE NAME — the source scan
# ===========================================================================
#
# The deliverable is "ONE rebase function, with one name", and the risk the
# milestone names is that it gets inlined at its call sites "for clarity" and
# the campaign acquires five copies of a four-line function, one with the flag
# wrong. A mutation arm on the primitive catches an inlined copy by SURVIVING,
# which is a signal a reader has to interpret. This scan catches it by going
# red.
#
# `staticRead`, never a runtime `readFile`: `std/os` has no `readFile` on the
# JS backend, this directory is compiled by three lanes, and a scan that read
# nothing would satisfy every "must be exactly these" written over it.
#
# WHAT THIS SCAN CAN AND CANNOT SEE, STATED BEFORE IT IS TRUSTED
# ==============================================================
# **THE SUBJECT SET IS THE TREE, NOT A LIST — SINCE PLAT-33.** Until then this
# scan read a hardcoded list of `staticRead` literals under `viewmodel/editor/`
# and used `EditorModules` to enumerate THAT ONE DIRECTORY, so a sixth module
# dropped beside them failed by name. That closed the file-level hole and left
# the directory-level one open, and the gap was demonstrated rather than
# supposed: planting a ninth `rebase(`-calling routine in a new `editor/`
# module reddens correctly, and THE IDENTICAL ROUTINE IN `collab/` PASSED
# GREEN. `walkDir` was hard-coded to `"editor"`, so PLAT-33's own
# `collab/text_ops.nim` sat outside the subject set entirely.
#
# The scan's title did say "in the editor tree", which made this a
# declared-scope residual rather than a false claim — but it was the THIRD
# time the subject list had been the weak point, and the module the milestone
# had just added was outside it. A declared scope that excludes the new code
# is a scope that has stopped tracking the thing it guards.
#
# `ProductionModules` below derives the set: every `.nim` under `viewmodel/`,
# at ANY depth, excluding `tests/`. There is no directory list left to be
# wrong about, and **which directories call `rebase` is now an OUTPUT of the
# scan** (`RebaseDirectories`) rather than an assumption baked into it.
#
# **AND `staticRead` DOES NOT REQUIRE A STRING LITERAL.** The text here used
# to say it does — "`staticRead` takes a STRING LITERAL, so the sources below
# are a hardcoded list" — and that sentence is the whole reason the list was
# hardcoded. It is false, and was never tried: `staticRead` is evaluated in
# the VM like any other compile-time call and accepts a path computed in the
# same `const` block, which is how the sweep below reads 252 files whose names
# it discovered a line earlier. One more equivalence asserted from the code
# that worked instead of from the comparison.
#
# TWO PASSES, AND WHY THE CHEAP ONE IS SOUND
# ------------------------------------------
# Stripping comments can only DELETE text, so a file with no RAW `rebase(` hit
# cannot have a real one: a raw zero is a proof of zero. Pass 1 therefore
# counts the two structural needles on the raw bytes of all 252 files, and
# only files that could possibly matter — plus every file in a directory that
# raw-hits `rebase(` — get pass 2's comment-stripped analysis.
#
# That is not an optimisation for its own sake. `codeOnly` over the whole tree
# (4.5 MB) blows `maxLoopIterationsVM` — measured, it aborts the compile — and
# this suite must build on the C, JS and wasm32 lanes without a special flag.
#
# `staticRead`, never a runtime `readFile`: `std/os` has no `readFile` on the
# JS backend, this directory is compiled by three lanes, and a scan that read
# nothing would satisfy every "must be exactly these" written over it.
#
# **A NEW FILE IS SEEN ONLY IF SOMETHING FORCES THE FRONTEND TO RE-RUN, AND
# THIS IS NOT A DETAIL.** Nim tracks the files a module `staticRead`s and
# recompiles when one of them CHANGES — measured, and it is why the mutation
# arms that edit `transaction.nim` work at all. It does NOT track the
# DIRECTORY, so a file that did not exist at the last compile is not a
# dependency of anything: the `walkDir` above never re-runs, and the existing
# binary is re-executed unchanged. Planting a module in `collab/` or in
# `editor/` and re-running leaves this suite GREEN at `CHECKS: 1666`.
#
# **THE LEVER IS NOT THE `nimcache` DIRECTORY, AND SAYING SO WAS THIS
# COMMENT'S OWN DEFECT.** An earlier revision said the plant "needs a cold
# `nimcache`". Clearing the cache does force a rebuild, so that was true — but
# it names a sufficient condition as if it were the necessary one, and the
# necessary one is different. Measured 2026-09-20, one variable at a time,
# cache warm throughout:
#
#   * `-o:` naming a path that does NOT yet exist  -> rebuilds -> RED (1706)
#   * `-o:` naming the existing, up-to-date binary -> skipped  -> green (1666)
#   * ... plus `touch` on a tracked module (mtime) -> skipped  -> green (1666)
#   * ... plus a CONTENT edit to a tracked module  -> rebuilds -> RED (1706)
#
# So the condition is whether Nim re-runs the frontend at all, which it skips
# when the named output binary already exists and no tracked source's CONTENT
# has changed. Nim keys on content, not mtime.
#
# §35's "a new module fails by name" is therefore conditional, and the
# condition is written down here: any defeat attempt that ADDS a file must
# force a rebuild before its verdict means anything, in EITHER direction —
# and note that the trap runs both ways. A review pass that plants a module
# with a fresh `-o:` will see it redden five times over and conclude the
# condition does not exist; that withdrawal was proposed, measured and
# refused on 2026-09-20 (`Verification-Harness-Traps.md` §35a).
#
# The standing arm for this case (`run-plat25-change-algebra-mutations.py`,
# `G15`) therefore EDITS an existing module rather than adding one — every
# production module under `viewmodel/` is a tracked `staticRead` dependency of
# this file now, so an edit to any of them does invalidate the cache. That
# harness compiles to FIXED `-o:` paths, so the content edit is what carries
# it, and every arm it runs makes one.
#
# What the scan still cannot see is a RE-IMPLEMENTATION under another name:
# `sections*` is an exported accessor, so another module can walk two change
# sets itself and call its flag something else. The checks below are a
# tripwire for the cheap copy — the four lines lifted out of `rebase` — and
# nothing stronger. The guarantee that does not depend on spelling is the
# compiler's: `mapOver` is unexported, so a copy has to be written from
# scratch rather than pasted.

proc codeOnly(src: string): string =
  ## Comment lines dropped. The headers of these files DISCUSS `mapOver` and
  ## `before` at length, and a scan that counted prose would be a scan whose
  ## answer changes when somebody improves a doc comment.
  var lines: seq[string] = @[]
  for raw in src.splitLines():
    let t = raw.strip()
    if t.startsWith("#"): continue
    let hash = raw.find(" #")
    lines.add(if hash >= 0: raw[0 ..< hash] else: raw)
  lines.join("\n")

type
  ModuleFact = object
    ## One production module, as the scan sees it.
    path: string           ## `viewmodel`-relative, `/`-separated
    dir: string            ## its directory, `""` for `viewmodel/*.nim`
    rawRebase: int         ## pass 1: `rebase(` including comments
    rebaseCalls: int       ## pass 2: `rebase(` with comments stripped
    mapOverHits: int       ## pass 2: `mapOver` with comments stripped
    flagSig: int           ## pass 2: `before: bool`
    flagTrue: int          ## pass 2: `before = true`
    deepScanned: bool      ## did this module get pass 2 at all?

const
  ViewModelRoot = currentSourcePath().parentDir.parentDir.parentDir
    ## `tests/unit` -> `tests` -> `viewmodel`.

  ChangeSetPath = "editor/change_set.nim"
    ## The primitive's own module: the ONE file allowed to spell `mapOver` and
    ## the flag, and therefore the one exempted from those two needles. It is
    ## NOT exempt from the `rebase(` count.

  SkippedDirs = ["tests", "nimcache", "__pycache__"]
    ## `tests/` is out because the suites legitimately call and discuss
    ## `rebase` (~25 further hits under it); the subject of this scan is
    ## PRODUCTION code. Everything else under `viewmodel/` is in.

  ChangeSetSource = staticRead("../../editor/change_set.nim")
  TransactionSource = staticRead("../../editor/transaction.nim")
  SelectionOpsSource = staticRead("../../editor/selection_ops.nim")
  AnchorSource = staticRead("../../editor/anchor.nim")
  ReconcileSource = staticRead("../../editor/reconcile.nim")
  HistorySource = staticRead("../../editor/history.nim")
  CollabTextSource = staticRead("../../editor/collab_text.nim")
    ## **THESE SEVEN ARE NOT THE SUBJECT SET.** They are spot reads for the
    ## call-site case below, which quotes exact call spellings and needs the
    ## text rather than a count. The subject set is `ProductionModules`.
    ##
    ## The twelve further consts that used to sit here, appearing nowhere but
    ## the old hand-written `others` table, are gone: a second hand-maintained
    ## list of the same files is the §35 trap with extra steps.

  ProductionModules = block:
    ## PASS 1 AND PASS 2. Every production `.nim` under `viewmodel/`, at any
    ## depth, sorted by path.
    var stack = @[ViewModelRoot]
    var raws: seq[(string, string)] = @[]
    while stack.len > 0:
      let dir = stack.pop()
      for kind, path in walkDir(dir):
        if kind == pcDir and path.extractFilename notin SkippedDirs:
          stack.add path
        if kind == pcFile and path.endsWith(".nim"):
          raws.add (path.relativePath(ViewModelRoot).replace('\\', '/'),
                    staticRead(path))
    # Pass 1: raw needle counts, and the set of directories that could hold a
    # real call site.
    var rawRebase: seq[int] = @[]
    var hotDirs: seq[string] = @[]
    for entry in raws:
      let n = entry[1].count("rebase(")
      rawRebase.add n
      if n > 0:
        let d = entry[0].parentDir
        if d notin hotDirs: hotDirs.add d
    # Pass 2: the comment-stripped analysis, for modules that can matter —
    # anything with a raw hit, and everything sharing a directory with one,
    # because the FLAG needles are independent of the `rebase(` count.
    var xs: seq[ModuleFact] = @[]
    for i, entry in raws:
      let path = entry[0]
      let dir = path.parentDir
      var f = ModuleFact(path: path, dir: dir, rawRebase: rawRebase[i])
      if rawRebase[i] > 0 or entry[1].count("mapOver") > 0 or dir in hotDirs:
        let code = codeOnly(entry[1])
        f.deepScanned = true
        f.rebaseCalls = code.count("rebase(")
        f.mapOverHits = code.count("mapOver")
        f.flagSig = code.count("before: bool")
        f.flagTrue = code.count("before = true")
      xs.add f
    sort(xs, proc(a, b: ModuleFact): int = cmp(a.path, b.path))
    xs

  RebaseDirectories = block:
    ## **WHICH DIRECTORIES CALL THE PRIMITIVE — AN OUTPUT, NEVER A LIST.**
    ## This is the value the old scan hard-coded to `editor/` and could
    ## therefore never be wrong about out loud. Derived, it goes red by name
    ## the moment a second directory acquires a call site.
    var xs: seq[string] = @[]
    for m in ProductionModules:
      if m.rebaseCalls > 0 and m.dir notin xs:
        xs.add m.dir
    sort(xs)
    xs

  ExpectedSweptAssertions = block:
    ## **HOW MANY ASSERTIONS THE SWEEP MAKES OVER THIS TREE**, derived from
    ## the same facts the sweep reads and written out once more, branch for
    ## branch, so the two can disagree. A new module raises both sides; a
    ## sweep that skips a module, stops early or loses a check raises only
    ## this one.
    var n = 0
    for m in ProductionModules:
      inc n                        # the two-sided `rebase(` count
      if m.rawRebase == 0:
        inc n                      # a raw zero forces a stripped zero
      if m.path != ChangeSetPath:
        inc n                      # no `mapOver`
        if m.dir in RebaseDirectories:
          n += 2                   # neither flag needle
    n

  RebaseSites = {
    "editor/change_set.nim": 1,
    "editor/transaction.nim": 1,
    "editor/selection_ops.nim": 1,
    "editor/anchor.nim": 1,
    "editor/history.nim": 1,
    "editor/reconcile.nim": 1,
    "editor/collab_text.nim": 4,
  }.toTable
    ## **HOW MANY `rebase(` CALLS EACH MODULE IN THE TREE IS ALLOWED, AND THE
    ## ABSENT ONES ARE ZERO BY CONSTRUCTION.** Keyed by `viewmodel`-relative
    ## path since PLAT-33, because a bare filename cannot distinguish two
    ## directories — which was precisely the defect.
    ##
    ## `change_set.nim` is a row here now rather than an exception handled
    ## elsewhere: the sweep visits every module, so the primitive's own home
    ## is counted like everything else.
    ##
    ## **THIS TABLE EXISTS BECAUSE THE SCAN IT BELONGS TO COULD NOT SEE THE
    ## MODULE IT OMITTED.** The enumerated table listed six of the seven
    ## modules that call `rebase`; `reconcile.nim` was missing, and had been
    ## since PLAT-29. The old loop asserted only the ABSENCE of `mapOver` and
    ## `before: bool` and never counted `rebase(`, so no amount of running it
    ## could have reported the omission. A scan that enumerates a positive
    ## fact one place and checks only negative facts everywhere else is a scan
    ## with exactly one blind spot, and it is the interesting one.
    ##
    ## The count is **two-sided**: every module in the tree is compared
    ## against `RebaseSites.getOrDefault(path, 0)`, so a module that GAINS a
    ## call without a row fails by name, a row whose count drifts fails by
    ## name, and a row naming a file that no longer exists fails by name.

suite "PLAT-25 — one function, one name":

  test "the flag-taking routine is private, declared once, and called twice":
    let code = codeOnly(ChangeSetSource)
    # Non-vacuity first: a scan that found nothing satisfies everything
    # written over it (§4). If these markers are absent the scan is asleep.
    counted code.len > 1000
    counted code.contains("proc rebase*(a, b: ChangeSet): Rebased")
    counted code.contains("proc mapOver(")
    # PRIVATE: no export marker.
    counted not code.contains("proc mapOver*(")
    counted not code.contains("func mapOver*(")
    # DECLARED ONCE.
    counted code.count("proc mapOver(") == 1
    # CALLED EXACTLY TWICE, AND BOTH CALLS ARE INSIDE `rebase`.
    counted code.count("mapOver(") == 3        # one declaration, two calls
    let atRebase = code.find("proc rebase*(a, b: ChangeSet): Rebased")
    counted atRebase > 0
    counted code[atRebase .. ^1].count("mapOver(") == 2
    counted code[0 ..< atRebase].count("mapOver(") == 1
    # THE FLAG IS SPELLED IN ONE SIGNATURE AND SET IN EXACTLY TWO PLACES,
    # both of them that function's two arms.
    counted code.count("before: bool") == 1
    counted code.count("before = true") == 1
    counted code.count("before = false") == 1
    counted code[atRebase .. ^1].count("before = true") == 1
    counted code[atRebase .. ^1].count("before = false") == 1

  test "no module anywhere in the ViewModel tree can spell the double mapping":
    # The remaining reference call sites belong to PLAT-26, PLAT-32 and
    # PLAT-33. What stops them hand-writing their own copy is not a comment:
    # it is that the routine is unreachable from outside `change_set.nim`, and
    # this is the check that says so.
    #
    # THE SUBJECT SET IS ITSELF ASSERTED, and this is the half a source scan
    # usually omits: the checks below are exactly as good as the set of files
    # they run over. That set is now DERIVED FROM THE TREE rather than
    # transcribed, so a sixth module in `editor/` is caught here — and so is
    # the FIRST module in any other directory to call the primitive, which is
    # the half this scan could not see at all until PLAT-33.
    #
    # The title of this case used to read "in the editor tree". That was an
    # accurate description of a scope that had stopped covering the code, and
    # renaming it is part of the repair: the scope no longer needs declaring
    # because it is no longer chosen.
    counted ProductionModules.len > 200      # the enumeration is not asleep
    counted RebaseSites.len > 0

    var visited: seq[string] = @[]
    var dirs: seq[string] = @[]
    var rawBytesSeen = 0
    for m in ProductionModules:
      visited.add m.path
      rawBytesSeen += m.rawRebase            # cheap, but see the floor below
      if m.dir notin dirs: dirs.add m.dir

    # NON-VACUITY FOR THE SWEEP ITSELF. A walker that found one directory
    # satisfies "no other directory calls it" for the same reason an empty
    # scan satisfies everything (§4). These are the directories the old scan
    # could not reach, named, so the widening cannot silently un-widen.
    counted dirs.len > 10
    for required in ["editor", "collab", "collab/transport", "views",
                     "viewmodels", "platform", "keymap", "store"]:
      checkpoint(required)
      counted required in dirs
    # PLAT-33's own module, the one that sat outside the old subject set.
    counted "collab/text_ops.nim" in visited
    counted ChangeSetPath in visited

    # NON-VACUITY FOR THE COUNT TABLE: every row must name a module the sweep
    # actually visits, or a row could name a file that does not exist and
    # never be compared against anything.
    for name, _ in RebaseSites:
      checkpoint(name)
      counted name in visited

    # THE SWEEP. Every production module in the tree, every pass.
    var deepScanned = 0
    var strippedBytes = 0
    for m in ProductionModules:
      checkpoint(m.path)
      if m.deepScanned: inc deepScanned
      # THE TWO-SIDED `rebase(` COUNT, over the WHOLE TREE. Absent from
      # `RebaseSites` means zero, so a module that starts calling the
      # primitive cannot be silently missing from the table — which is how
      # `reconcile.nim` came to be unlisted from PLAT-29 until PLAT-33, and
      # how a `collab/` call site would have gone unseen indefinitely.
      swept m.rebaseCalls == RebaseSites.getOrDefault(m.path, 0)
      # A module that pass 1 cleared must have been cleared soundly: stripping
      # comments only deletes text, so a raw zero forces a stripped zero.
      if m.rawRebase == 0:
        swept m.rebaseCalls == 0
      if m.path != ChangeSetPath:
        swept m.mapOverHits == 0
        # The FLAG needles apply wherever the primitive is actually called —
        # a set derived above, not a directory chosen here.
        if m.dir in RebaseDirectories:
          swept m.flagSig == 0
          swept m.flagTrue == 0
    counted deepScanned > 0
    counted deepScanned >= 19            # all of `editor/` gets pass 2

    # AND THE DERIVED ANSWER ITSELF IS PINNED. Today exactly one directory in
    # the ViewModel tree calls the primitive. When that stops being true this
    # line fails by name, which is the point: a second directory of call sites
    # is a fact somebody must look at, not one the scan should absorb.
    checkpoint("directories that call rebase: " & $RebaseDirectories)
    counted RebaseDirectories == @["editor"]

  test "the call sites that DO exist all call the primitive by name":
    counted codeOnly(TransactionSource).contains("rebase(a.changes, b.changes)")
    counted codeOnly(ChangeSetSource).contains("rebase(total, part).bOverA")
    # **ALL SEVEN SITES ARE IN THE TREE NOW, SINCE PLAT-33, AND EVERY
    # ONE OF THEM CALLS `rebase`.** The comment here used to read "the
    # remaining three reference sites are `mapEvent` (PLAT-32),
    # `receiveUpdates` and `rebaseUpdates` (PLAT-33), features that do not
    # exist yet" — which was already stale on the day PLAT-32 landed
    # `mapEvent`, because a prose list of what does not exist is a list that
    # goes out of date by somebody else's work. It is a table now, and the
    # table is executed:
    #
    #   | reference                              | here                |
    #   |----------------------------------------|---------------------|
    #   | `mergeTransaction` (transaction.ts:318)| transaction.nim     |
    #   | `ChangeSet.of` (change.ts:319)         | change_set.nim      |
    #   | `changeByRange` (state.ts:161)         | selection_ops.nim   |
    #   | an anchor past a remote change         | anchor.nim          |
    #   | `mapEvent` (history.ts:301)            | history.nim         |
    #   | an async producer's change, re-flown    | reconcile.nim       |
    #   | `receiveUpdates` (collab.ts:97,111)    | collab_text.nim     |
    #   | `rebaseUpdates` (collab.ts:171,181)    | collab_text.nim     |
    #
    # Eight rows for SEVEN modules: `collab_text.nim` hosts two of them, which
    # is why its `rebase(` count is the only one above one.
    #
    # **THE `reconcile.nim` ROW WAS MISSING UNTIL 2026-09-20, AND THE SCAN
    # COULD NOT HAVE TOLD ANYBODY.** The module has called `rebase` since
    # PLAT-29 and its own comment calls it "THE rebase primitive"; the table
    # listed six of the seven modules, and `reconcile.nim` appeared only in
    # the `others` loop above, which at the time asserted nothing but the
    # ABSENCE of `mapOver` and the flag. An enumeration checked on one side
    # only is an enumeration that cannot report what it left out. The
    # `RebaseSites` table and the two-sided count above are the repair, and
    # they are what makes this row's absence a red rather than a silence.
    counted codeOnly(SelectionOpsSource).contains("rebase(changes, newChanges)")
    counted codeOnly(TransactionSource).count("rebase(") == 1
    counted codeOnly(ChangeSetSource).count("rebase(") == 1
    counted codeOnly(SelectionOpsSource).count("rebase(") == 1
    # AND THE NEW MODULES CANNOT SPELL THE FLAG EITHER. `changeByRange` is the
    # site PLAT-25 named as the risk — *"what keeps them from hand-writing
    # their own copy when they arrive"* — so the check that it did not is here
    # rather than in PLAT-26's own suite, beside the four it was written for.
    counted not codeOnly(SelectionOpsSource).contains("before = true")
    counted not codeOnly(SelectionOpsSource).contains("before: bool")
    # A FOURTH IN-TREE CALL SITE, ADDED BY PLAT-28: an anchor mapped through a
    # REMOTE change set. §8.2 names that case explicitly, and it is the one
    # place in this campaign where the reference's `receiveUpdates` shape
    # arrives early — so the assertion is here, beside the other three, rather
    # than in PLAT-28's own suite.
    counted codeOnly(AnchorSource).contains("rebase(remote, local)")
    counted codeOnly(AnchorSource).count("rebase(") == 1
    counted not codeOnly(AnchorSource).contains("before = true")
    counted not codeOnly(AnchorSource).contains("before: bool")
    # A FIFTH, ADDED BY PLAT-32: an undo event mapped past a remote change.
    # It was in the tree and unasserted here for a day, which is what the
    # table above replaces a prose list to stop.
    counted codeOnly(HistorySource).contains("rebase(mapping, ev.changes)")
    counted codeOnly(HistorySource).count("rebase(") == 1
    counted not codeOnly(HistorySource).contains("before = true")
    counted not codeOnly(HistorySource).contains("before: bool")
    # A SIXTH, ADDED BY PLAT-29 AND ASSERTED HERE ONLY FROM PLAT-33: an async
    # producer's change set moved over the edits that landed while it was in
    # flight. It was in the tree, listed in `others`, and absent from the
    # table above the whole time — see the note there. It takes `bOverA`, for
    # the reason its own comment gives: `delta` is the one that came first.
    counted codeOnly(ReconcileSource).contains("rebase(delta, r.change)")
    counted codeOnly(ReconcileSource).count("rebase(") == 1
    counted not codeOnly(ReconcileSource).contains("before = true")
    counted not codeOnly(ReconcileSource).contains("before: bool")
    # THE LAST TWO, ADDED BY PLAT-33, and they are the two the reference
    # hand-writes inside `@codemirror/collab`. Four calls and not two: each of
    # `rebaseUpdates` and `receiveUpdates` has a skip/confirm arm that
    # advances the accumulated change past one of ITS OWN updates, and a
    # rebase arm that produces both the moved update and the advanced
    # accumulator from ONE call. The reference spells six `map`/`mapDesc`
    # calls across those two functions; four `rebase`s is what that becomes
    # when the flag is not a parameter of anything.
    counted codeOnly(CollabTextSource).count("rebase(") == 4
    counted codeOnly(CollabTextSource).contains("rebase(running, update.changes)")
    counted not codeOnly(CollabTextSource).contains("before = true")
    counted not codeOnly(CollabTextSource).contains("before = false")
    counted not codeOnly(CollabTextSource).contains("before: bool")

# ===========================================================================
# FUZZ-1 — the document is never corrupt, checked after EVERY step
# ===========================================================================

type
  FuzzOutcome = object
    steps: int
    problems: seq[string]
    clusterChecks: int
    refusals: int
    refusalDocs: seq[string]
    counterexample: Shrunk[EditDraw]
      ## §4.5: the breaking step's edits beside their locally minimal
      ## reduction, each replayed on the document and the store exactly as
      ## that step found them.
    shrinkReport: string
      ## `report(counterexample)`. Empty while the stream has held.

  StepVerdict = object
    ## What one step of a FUZZ-1 stream broke, and the state it hands on.
    problems: seq[string]
    clusterChecks: int
    refused: bool          ## the store refused the step's edits
    after: string          ## the document after the step
    store: TextStore       ## the store after the step, resynced on a refusal

  StepProperty = proc (text: string; store: TextStore; cs: ChangeSet;
                       step: int; docId: string): StepVerdict
    ## FUZZ-1's invariants over ONE step: `cs` applied to `text` and to
    ## `store`, which hold the same document. A parameter of `runFuzz` for
    ## the reason `LawProperty` is one of `runCell`.

proc isContinuationByte(s: string; at: int): bool =
  ## A byte that can only occur INSIDE a UTF-8 code point. PLAT-24's store
  ## refuses an edit boundary that lands on one, and this is the independent
  ## predicate that says when it must — computed from the document's bytes
  ## here, never from the store's answer (§30).
  at >= 0 and at < s.len and (uint8(s[at]) and 0xC0'u8) == 0x80'u8

proc fuzzStep(text: string; store: TextStore; cs: ChangeSet;
              step: int; docId: string): StepVerdict =
  ## The invariants every FUZZ-1 step is held to.
  ##
  ## **The differential half is the point, and it is two-sided.** The same
  ## edits are applied to a plain `string` through `apply` and to PLAT-24's
  ## `TextStore` through `replaceRange`. The store RAISES on an offset inside a
  ## UTF-8 code point — which is exactly what a cluster boundary IS inside
  ## class 7's ill-formed bytes — so the invariant is not "the store agrees".
  ## It is:
  ##
  ##   * the store refuses **iff** a boundary of this edit is a continuation
  ##     byte of the document as it stands, and
  ##   * where it does not refuse, it agrees with the string byte for byte.
  ##
  ## A one-sided version of that is satisfied by a store that never refuses
  ## anything, and by one that refuses everything.
  let ranges = cs.changedRangeSeq(individual = true)
  # THE BOUNDARY INVARIANT, re-derived from a FRESH segmentation of the
  # document as it stands — not from the boundaries the generator used. A
  # position mapping that drifted by one byte would put a later edit off a
  # cluster boundary, and this is what notices.
  let bs = clusterBoundaries(text)
  var expectRefusal = false
  for rng2 in ranges:
    inc result.clusterChecks
    if rng2.fromA notin bs or rng2.toA notin bs:
      result.problems.add "step " & $step & ": edit [" & $rng2.fromA &
        ", " & $rng2.toA & ") is not cluster-aligned in " & docId
    if text.isContinuationByte(rng2.fromA) or
       (rng2.toA != rng2.fromA and text.isContinuationByte(rng2.toA)):
      expectRefusal = true
  let after = cs.apply(text)
  result.after = after
  # The same edits, through PLAT-24's store, applied back to front so the
  # old-document offsets stay valid, onto a COPY so a refusal leaves the
  # committed store untouched.
  var trial = store
  var refused = ""
  try:
    for i in countdown(ranges.len - 1, 0):
      trial.replaceRange(trial.posOf(ranges[i].fromA),
                         trial.posOf(ranges[i].toA), ranges[i].inserted)
  except ValueError as e:
    refused = e.msg
  if (refused.len > 0) != expectRefusal:
    result.problems.add "step " & $step & ": store refusal=" &
      $(refused.len > 0) & " expected=" & $expectRefusal & " in " & docId &
      (if refused.len > 0: " (" & refused & ")" else: "")
  result.refused = refused.len > 0
  if result.refused:
    result.store = toTextStore(after)       # resync and keep fuzzing
  else:
    result.store = trial
    if result.store.text != after:
      result.problems.add "step " & $step &
        ": store and string disagree in " & docId
  # THE FOLD. Byte length equals the fold of every applied change set's
  # `newLength`, which is the invariant that catches a section whose two
  # lengths have drifted apart.
  if after.len != cs.newLength:
    result.problems.add "step " & $step & ": byte length " & $after.len &
      " is not the fold " & $cs.newLength
  var terminators = 0
  for ch in after:
    if ch == '\n': inc terminators
  if terminators != result.store.lineCount - 1:
    result.problems.add "step " & $step & ": " & $terminators &
      " terminators against " & $result.store.lineCount & " lines"

proc stepDraw(docId, text: string; cs: ChangeSet; cls: ShapeClass): EditDraw =
  ## A `genSimple` step as the generator's input type, so the generator's
  ## shrinker reduces it like a class step: the step's changed runs become
  ## the `a` edits over the document as the step found it. `genSimple` draws
  ## separated edits, so rebuilding a change set from these runs gives back
  ## `cs` itself. `intended` names the class of the STREAM; the step was
  ## drawn with none.
  result = EditDraw(docId: docId, doc: text, boundaries: clusterBoundaries(text),
                    aEdits: @[], bEdits: @[], intended: cls)
  for rg in cs.changedRangeSeq(individual = true):
    result.aEdits.add Edit(fromPos: rg.fromA, toPos: rg.toA, insert: rg.inserted)

proc runFuzz(property: StepProperty; cls: ShapeClass; docs: seq[GenDoc];
             r: var Rng; rounds, stepsPerRound: int): FuzzOutcome =
  ## A random transaction stream, each step held to `property` (`fuzzStep`
  ## in the real cells) so the reported counterexample is the shortest
  ## breaking PREFIX rather than the whole sequence.
  ##
  ## **§4.5, ON THE BREAKING STEP.** The stream stops at its first problem
  ## and that step's edits are shrunk by the generator's shrinker against the
  ## same property, replayed on the document and the store exactly as the
  ## step found them — a `TextStore` is a value, so the copy taken here IS
  ## that store. The steps before it stay as drawn: they made the document
  ## the step broke, and the generator has no shrinker for a stream. A step
  ## whose invariants RAISE is a breaking step too, as in `runCell`.
  result.problems = @[]
  result.refusalDocs = @[]
  for round in 0 ..< rounds:
    let d0 = docs[r.rand(docs.len - 1)]
    var text = d0.text
    var store = toTextStore(text)
    for step in 1 .. stepsPerRound:
      # Every second step carries the shape class under test; the others keep
      # the stream moving over whatever document the class left behind. A
      # class step is `genPair` spelled out — `genDraw`, then `build` — so it
      # keeps its DRAW for the shrinker. It draws exactly what `genPair` does.
      let classStep = step mod 2 == 1 and
                      clusterBoundaries(text).len >= GenDocMinBoundaries
      var classDraw = EditDraw()
      let cs =
        if classStep:
          let gd = GenDoc(id: d0.id, text: text,
                          boundaries: clusterBoundaries(text))
          classDraw = genDraw(gd, r, cls)
          build(classDraw).a
        else:
          genSimple(text, r)
      var v: StepVerdict
      try:
        v = property(text, store, cs, step, d0.id)
      except CatchableError as e:
        v = StepVerdict(problems: @["step " & $step & ": raised " & $e.name &
                                    " (" & e.msg & ") in " & d0.id],
                        after: text, store: store)
      result.clusterChecks += v.clusterChecks
      if v.refused:
        inc result.refusals
        if d0.id notin result.refusalDocs: result.refusalDocs.add d0.id
      if v.problems.len > 0:
        result.problems.add v.problems
        let original =
          if classStep: classDraw else: stepDraw(d0.id, text, cs, cls)
        let storeBefore = store
        let docId = d0.id
        let atStep = step
        result.counterexample = shrinkFailure(original,
          proc (candidate: EditDraw): bool =
            let candidateCs = changeSet(candidate.doc.len, candidate.aEdits)
            try:
              property(candidate.doc, storeBefore, candidateCs, atStep,
                       docId).problems.len > 0
            except CatchableError:
              true)
        result.shrinkReport = report(result.counterexample)
      store = v.store
      text = v.after
      inc result.steps
      if result.problems.len > 0: return   # the shortest breaking prefix

var fuzzRefusals = 0
var fuzzRefusalDocs: seq[string] = @[]

suite "PLAT-25 — FUZZ-1: the document is never corrupt":

  for cls in ShapeClass:
    test "FUZZ-1 x " & $cls:
      var r = initRng(Seed xor 0xf0f0'u32 + uint32(ord(cls)) * 104729'u32)
      let o = runFuzz(fuzzStep, cls, docs, r, rounds = 3, stepsPerRound = 12)
      for p in o.problems: checkpoint(p)
      # §4.5: the breaking step, shrunk, printed beside the original.
      checkpointReport(o.shrinkReport)
      counted o.problems.len == 0
      counted o.steps == 36
      counted o.clusterChecks > 0
      fuzzRefusals += o.refusals
      for id in o.refusalDocs:
        if id notin fuzzRefusalDocs: fuzzRefusalDocs.add id

suite "PLAT-25 — FUZZ-1's refusal arm, two-sided":

  whenEveryTestRan "the store's refusals happened, and only where the bytes are ill-formed":
    # An arm nothing ever takes is an arm nobody has seen work. `FUZZ-1`'s
    # refusal half is asserted per step above; this is the other half of §7b —
    # the refusal population is non-empty, and it is confined to the class the
    # corpus put ill-formed bytes in.
    echo "  FUZZ-1: " & $fuzzRefusals & " typed refusals, in " &
         $fuzzRefusalDocs.len & " document(s): " & fuzzRefusalDocs.join(", ")
    counted fuzzRefusals > 0
    counted fuzzRefusalDocs.len > 0
    for id in fuzzRefusalDocs:
      checkpoint("refusals in " & id)
      counted id.startsWith("c7-")

  test "ill-formed text is refused by the store and not by the algebra":
    # The complement of the exclusion `change_generator.corpusClusters`
    # documents: ill-formed bytes are kept out of INSERTED text so that a
    # refusal in a CJK window is impossible. Here they are inserted on
    # purpose, so the behaviour is pinned rather than merely avoided.
    let illFormed = "\xC3\x28\x80"
    let doc = "abcdef"
    let cs = changeSet(doc.len, 3, 3, illFormed)
    # The algebra is byte-transparent: it neither validates nor normalises.
    counted cs.apply(doc) == "abc" & illFormed & "def"
    counted decodeChangeSet(encodeChangeSet(cs)) == cs
    # The store refuses an edit whose boundary lands inside a code point, by
    # name, rather than silently moving it.
    var store = toTextStore("ab\x80cd")
    expect ValueError:
      store.replaceRange(store.posOf(2), store.posOf(2), "X")
    counted store.text == "ab\x80cd"
    # And it accepts the same edit one byte later, where the boundary is a
    # code-point boundary — so the refusal is about the bytes and not about
    # the store having given up on the document.
    store.replaceRange(store.posOf(3), store.posOf(3), "X")
    counted store.text == "ab\x80Xcd"

proc clustersIn(s: string): int =
  ## Whole grapheme clusters in `s`: the unit the planted properties below
  ## count, because it is the unit the generator's shrinker removes.
  clusterBoundaries(s).len - 1

proc insertedClusterCount(edits: seq[Edit]): int =
  for e in edits: result += clustersIn(e.insert)

suite "PLAT-25 — the shrinker reaches a known minimum":

  test "a planted always-failing property shrinks to its known counterexample":
    # §4.5: *"The shrinker is itself tested, by a planted always-failing
    # property whose minimal counterexample is known."*
    #
    # The property: "the draw inserts fewer than two clusters in total." It
    # fails for any draw that inserts two or more, and the minimal failing
    # draw is therefore ONE edit inserting exactly TWO clusters and deleting
    # nothing. That minimum is arithmetic, not an observation of the
    # shrinker's output.
    proc insertedClusters(dr: EditDraw): int =
      for e in dr.aEdits & dr.bEdits:
        result += clusterBoundaries(e.insert).len - 1
    proc fails(dr: EditDraw): bool = insertedClusters(dr) >= 2

    var r = initRng(Seed xor 0x5151'u32)
    var shrunkOnce = 0
    for cls in [clsMultiSection, clsOverlapping, clsReplace]:
      let d = docs[r.rand(docs.len - 1)]
      var draw = genDraw(d, r, cls)
      # Make the planted property genuinely fail on a LARGE input first, or
      # the shrinker has nothing to do and the case is vacuous.
      draw.aEdits.add Edit(fromPos: d.boundaries[^1], toPos: d.boundaries[^1],
                           insert: corpusClusters(r, 6))
      checkpoint("original: " & describe(draw) & " inserts " &
                 $insertedClusters(draw) & " clusters")
      counted fails(draw)
      counted insertedClusters(draw) >= 6
      let small = shrink(draw, fails)
      checkpoint("shrunk:   " & describe(small) & " inserts " &
                 $insertedClusters(small) & " clusters")
      counted fails(small)
      # THE KNOWN MINIMUM, and it is a number rather than a shape. The
      # property's threshold is two clusters, so no failing draw can insert
      # fewer and a shrinker that reached the minimum inserts exactly two.
      # The SHAPE is not unique — two edits of one cluster each is as minimal
      # as one edit of two — so asserting a shape would be asserting one of
      # several correct answers, which is a test that fails on a better
      # shrinker.
      counted insertedClusters(small) == 2
      counted small.aEdits.len + small.bEdits.len <= 2
      # LOCALLY MINIMAL, asserted by exhausting the reductions rather than by
      # trusting the loop that produced it: every smaller candidate either is
      # invalid or stops failing.
      var smallerAndStillFailing = 0
      for cand in shrinkCandidates(small):
        if cand.isValidDraw and fails(cand): inc smallerAndStillFailing
      counted smallerAndStillFailing == 0
      inc shrunkOnce
    counted shrunkOnce == 3

  test "the shrinker terminates on a property nothing can satisfy away":
    # A property that fails for EVERY draw, including the empty one. The
    # shrinker must reach the empty draw and stop rather than loop.
    proc alwaysFails(dr: EditDraw): bool = true
    var r = initRng(Seed xor 0x6161'u32)
    let d = docs[0]
    let draw = genDraw(d, r, clsMultiSection)
    let small = shrink(draw, alwaysFails)
    counted small.aEdits.len == 0
    counted small.bEdits.len == 0
    counted small.doc == draw.doc

  test "a planted failure through the harness is reported shrunk, with both forms":
    # The law cells' own runner, handed a planted law instead of a real one,
    # so the path a red LAW-A cell takes — its first failing draw shrunk
    # against the same property, both forms in the report — runs on every
    # green build rather than only on the day a law breaks.
    #
    # The plant: "the pair inserts fewer than two clusters". Every
    # `clsMultiSection` draw inserts three, one per edit, so every draw
    # fails, and the known minimum is TWO inserted clusters by the arithmetic
    # of the first case above. Like `LAW-A2`, the plant draws from the cell's
    # stream, so the predicate's replay of that stream is on the path too.
    proc plantedLaw(draw: EditDraw; r: var Rng; o: var LawOutcome) =
      discard r.rand(9)
      let n = insertedClusterCount(draw.aEdits & draw.bEdits)
      o.note(n < 2, "planted: " & $n & " clusters in " & describe(draw))
    proc heldLaw(draw: EditDraw; r: var Rng; o: var LawOutcome) =
      discard r.rand(9)
      o.note(true, "")
    const PlantSeed = Seed xor 0x7a7a'u32
    var r = initRng(PlantSeed)
    let o = runCell(plantedLaw, clsMultiSection, docs, r)
    let cx = o.counterexample
    echo "  the law runner, on a planted failure:\n" & o.shrinkReport.indent(4)
    counted o.draws == DrawsPerCell
    counted o.failed == DrawsPerCell
    counted "original:" in o.shrinkReport
    counted "shrunk to:" in o.shrinkReport
    let bothForms = "original:  " & describe(cx.original) & "\n" &
                    "shrunk to: " & describe(cx.shrunk)
    counted o.shrinkReport == bothForms
    counted cx.shrinkError.len == 0
    counted cx.stillFails
    # The report is about the FIRST failing draw, which here is the cell's
    # first draw: drawn again from the same seed, it is the original.
    var again = initRng(PlantSeed)
    let first = genDraw(docs[again.rand(docs.len - 1)], again, clsMultiSection)
    counted cx.original == first
    counted insertedClusterCount(first.aEdits & first.bEdits) > 2
    # THE KNOWN MINIMUM, as a number.
    counted insertedClusterCount(cx.shrunk.aEdits & cx.shrunk.bEdits) == 2
    counted cx.shrunk.doc == first.doc
    # LOCALLY MINIMAL, by exhausting the reductions, as above.
    var smallerAndStillFailing = 0
    for cand in shrinkCandidates(cx.shrunk):
      if cand.isValidDraw:
        var probeStream = initRng(PlantSeed)
        var probe = LawOutcome()
        plantedLaw(cand, probeStream, probe)
        if probe.failed > 0: inc smallerAndStillFailing
    counted smallerAndStillFailing == 0
    # Shrinking never moved the cell's stream: a cell whose law holds, and
    # draws the same operand, leaves the stream exactly where this red one
    # did — so a red cell cannot change what the cells after it draw.
    var control = initRng(PlantSeed)
    let green = runCell(heldLaw, clsMultiSection, docs, control)
    counted green.failed == 0
    counted green.shrinkReport.len == 0
    counted r.nextU32() == control.nextU32()

  test "a planted failure in a FUZZ-1 stream is reported shrunk, with both forms":
    # The same for `runFuzz`: the real step invariants with one planted on
    # top, "a step inserts fewer than two clusters". This seed's FIRST step
    # is a `clsWholeDocument` class step, which replaces the whole document
    # with two to four clusters (three here), so the stream breaks at once on
    # a draw bigger than the minimum. The known minimum is again TWO inserted
    # clusters, and since a FUZZ-1 step applies only the draw's `a` edits,
    # the shrinker can drop every `b` edit too: the minimum has none.
    proc plantedStep(text: string; store: TextStore; cs: ChangeSet;
                     step: int; docId: string): StepVerdict =
      result = fuzzStep(text, store, cs, step, docId)
      var n = 0
      for rg in cs.changedRangeSeq(individual = true):
        n += clustersIn(rg.inserted)
      if n >= 2:
        result.problems.add "planted: step " & $step & " inserts " & $n &
                            " clusters in " & docId
    var r = initRng(Seed xor 0x7b7b'u32)
    let o = runFuzz(plantedStep, clsWholeDocument, docs, r,
                    rounds = 1, stepsPerRound = 12)
    let cx = o.counterexample
    echo "  the FUZZ-1 runner, on a planted failure:\n" &
         o.shrinkReport.indent(4)
    # The stream stopped at the step that broke, and only the plant broke it.
    counted o.steps == 1
    counted o.problems.len == 1
    counted "original:" in o.shrinkReport
    counted "shrunk to:" in o.shrinkReport
    let bothForms = "original:  " & describe(cx.original) & "\n" &
                    "shrunk to: " & describe(cx.shrunk)
    counted o.shrinkReport == bothForms
    counted cx.shrinkError.len == 0
    counted cx.stillFails
    # The original is the class step's own draw: one edit over the whole
    # document, inserting more than the minimum.
    counted cx.original.intended == clsWholeDocument
    counted cx.original.aEdits.len == 1 and
            cx.original.aEdits[0].fromPos == 0 and
            cx.original.aEdits[0].toPos == cx.original.doc.len
    counted insertedClusterCount(cx.original.aEdits) > 2
    # THE KNOWN MINIMUM, as a number, and nothing of `b`.
    counted insertedClusterCount(cx.shrunk.aEdits) == 2
    counted cx.shrunk.bEdits.len == 0
    counted cx.shrunk.doc == cx.original.doc
    # LOCALLY MINIMAL, each reduction replayed on the document and the store
    # as step 1 found them.
    var smallerAndStillFailing = 0
    for cand in shrinkCandidates(cx.shrunk):
      if cand.isValidDraw and
         plantedStep(cand.doc, toTextStore(cand.doc),
                     changeSet(cand.doc.len, cand.aEdits), 1,
                     cand.docId).problems.len > 0:
        inc smallerAndStillFailing
    counted smallerAndStillFailing == 0

  test "a FUZZ-1 step drawn with no class rebuilds as the draw the shrinker reduces":
    # A `genSimple` step has no draw of its own, so `runFuzz` hands the
    # shrinker `stepDraw` of it. Shrinking that draw is shrinking the STEP
    # only if it rebuilds the step's change set exactly, which is checked
    # here over a short stream on every generated document, c7's ill-formed
    # bytes included.
    var r = initRng(Seed xor 0x7c7c'u32)
    var steps = 0
    var rebuilt = 0
    for d in docs:
      var text = d.text
      for step in 1 .. 6:
        let cs = genSimple(text, r)
        let dr = stepDraw(d.id, text, cs, clsEmpty)
        inc steps
        if dr.isValidDraw and dr.doc == text and dr.bEdits.len == 0 and
           changeSet(dr.doc.len, dr.aEdits) == cs:
          inc rebuilt
        else:
          checkpoint("not rebuilt at step " & $step & ": " & describe(dr))
        text = cs.apply(text)
    counted steps == docs.len * 6
    counted rebuilt == steps

# ---------------------------------------------------------------------------
# The tally
# ---------------------------------------------------------------------------

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $(countedAssertions + sweptAssertions)
  check countedAssertions == ExpectedAssertions
  # The sweep's share, against the number derived from the tree. The floor
  # keeps the derivation honest: every module contributes at least two.
  check sweptAssertions == ExpectedSweptAssertions
  check ExpectedSweptAssertions >= 2 * ProductionModules.len
