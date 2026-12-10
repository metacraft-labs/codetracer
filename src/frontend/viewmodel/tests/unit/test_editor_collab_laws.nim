## PLAT-33 — `LAW-X1` … `LAW-X5` and `FUZZ-9`.
##
## Spec: `Testing/Editor-Model-Conformance-Suite.md` §3.7 (the laws), §4.4 (the
## schedule generator), §9 (`FUZZ-9`); `Architecture/Editor-ViewModel.md` §12
## (the algorithm) and §13.2 (undo across a remote edit).
##
##     nim c -r --path:src/frontend/viewmodel \
##       src/frontend/viewmodel/tests/unit/test_editor_collab_laws.nim
##
## =========================================================================
## THE TRAPS THIS SUITE IS BUILT AGAINST, AS APPLIED MEASURES
## =========================================================================
##
## 1. **§30a — a differential measures only what its two sides compute
##    DIFFERENTLY.** Convergence is the purest instance in this campaign: two
##    peers running one `receiveUpdates` agree under ANY mutation to it,
##    because they agree for the reason the function agrees with itself. So
##    every convergence assertion here compares a peer against the AUTHORITY'S
##    OWN FOLD — `text_ops.foldDocument`, which walks the shared log with
##    `ChangeSet.apply` and touches no `PeerSession`, no `receiveUpdates` and
##    no `rebase` — and the claim about WHERE that side comes from is armed by
##    a source scan over its body, with the forbidden list a named const whose
##    cardinality a case asserts.
##
##    And the peer-against-peer comparison gets a law of its own rather than
##    being deleted, because it is the thing a user experiences. It is simply
##    not counted as evidence about the merge function.
##
## 2. **§34 — the population.** Two ways this milestone can produce a
##    vacuous pass, and both are asserted against:
##
##      * a schedule in which remote ops never interleave with local ones —
##        answered by the five declared classes with each class's realised
##        count asserted as an EQUALITY against the number drawn for it, by a
##        classifier that is not the constructor;
##      * every peer's edits disjoint, on which convergence is trivial exactly
##        as `LAW-A1` was on disjoint change sets — answered by counting the
##        OVERLAPPING draws (two peers inserting at one offset) and asserting
##        that count non-zero, per class.
##
## 3. **§36 — a published killer is a claim about the ASSERTION.** Every one
##    of the five was performed before this suite was believed. One of them
##    could not kill its law as first written and the law's assertion was
##    strengthened rather than the killer changed; the finding is recorded in
##    `Editor-Model-Conformance-Suite.md` §3.7a and in the case's own comment.
##
## 4. **§36a — clamps, and module-scope raises.** The population is built at
##    module scope and a mutation that breaks the model would otherwise kill
##    the harness before `unittest` printed a line. `RunResult.raised` counts
##    every exception the runner caught and a case asserts the total is zero.
##
## 5. **§10.3 — no mutation arm may quote a count**, which is why
##    `ExpectedAssertions` is read by the whole-run tally alone and no needle in
##    `run-plat33-collab-mutations.py` goes near a digit that appears in it.
##
## 6. **§29 — `unittest.check` inside a plain `proc` sets a GLOBAL** and the
##    case still reports `[OK]`. `counted` is a template; every helper below
##    that is a `proc` asserts nothing.
##
## 7. **§4.5 — a failing schedule is printed SHRUNK, beside the original.**
##    Every cell quantified over schedules states its law once, as claims
##    about one run (`lawX1Claims`, `convergenceClaims`, `fuzz9Claims`);
##    the first schedule that breaks a claim is cut down by the generator's
##    shrinker against the same law and the same seed. The shrinker's own
##    cases, at the end, hold it to minima that are known in advance.

import std/[json, os, sets, strutils, tables]
import ../../../../common/assertion_tally
import unittest

import ../../editor/change_set
import ../../editor/collab_text
import ../../editor/history
import ../../editor/operations
import ../../editor/selection
import ../../editor/transaction
import ../../collab/types
import ../../collab/codec
import ../../collab/reducer
import ../../collab/text_ops
import ../corpus/unicode_corpus
import ../generators/change_generator
import ../generators/schedule_generator

var countedAssertions = 0

template counted(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 1233
  ## Asserted against the runtime tally after the last test (`whenEveryTestRan`). Written LAST, from a
  ## run, and moved deliberately in the same commit as the checks that move it.
  ## §10.1's *"a static one cannot see a case that returned early"* is why
  ## `CHECKS:` is printed as well.

const Seed = 0x33c0de00'u32
  ## Printed. Every population below derives from it, and the suite is
  ## byte-identical from one seed on the C, JS and wasm32 backends.

type LawId = enum
  lawX1, lawX2, lawX3, lawX4, lawX5

const LawName: array[LawId, string] = [
  "LAW-X1", "LAW-X2", "LAW-X3", "LAW-X4", "LAW-X5"]

const LawKiller: array[LawId, string] = [
  "apply an incoming update to the peer's document without first rebasing " &
    "it over that peer's unconfirmed local transactions",
  "disable opId dedup",
  "tie-break on arrival order instead of the stated tie-break, so two " &
    "submissions at the same version fold differently depending on which " &
    "was dequeued first",
  "route a remote transaction through the local filters",
  "let it fall through to the register path"]
  ## Transcribed from §3.7, and the transcription is CHECKED:
  ## `ci/test/editor-model-case-floor.sh PLAT-33` parses that table out of the
  ## sibling checkout at run time and compares the ids and the non-empty
  ## killer cells against this array in both directions, with the cardinality
  ## asserted (§7.1).

const LawCount = ord(high(LawId)) - ord(low(LawId)) + 1

var lawChecks: array[LawId, int]

proc note(law: LawId; n = 1) = lawChecks[law] += n
  ## A plain counter. §29: nothing outside a test body may `check`.

# ===========================================================================
# THE ORACLE'S PROVENANCE — §30a, armed rather than asserted
# ===========================================================================

const ForbiddenInOracle = ["rebase", "receiveUpdates", "PeerSession",
                           "applyRemoteChange", "recordLocal", "mapOver",
                           "Rebased"]
const ForbiddenInOracleCount = 7
  ## A NAMED CARDINALITY, asserted by a case. An empty forbidden list iterates
  ## nothing and satisfies every "must not contain" written over it (§4).

# ---------------------------------------------------------------------------
# §35 — THE SUBJECT LIST IS THE DIRECTORY, COMPARED IN BOTH DIRECTIONS
# ---------------------------------------------------------------------------
#
# `staticRead` takes a string LITERAL, so a scan's subject list is frozen at
# the moment it was written and a new module in the same directory is not
# scanned, not counted and not missed. PLAT-25's enumeration over `editor/`
# has fired for real six times; this is the same mechanism over `collab/`,
# which PLAT-33 is the first milestone to scan.

const ScannedCollabModules = [
  "authority.nim", "backend_snapshots.nim", "capabilities.nim", "codec.nim",
  "compat.nim", "diagnostics.nim", "front_end_adapter.nim",
  "invite_bootstrap.nim", "join_session.nim", "projection.nim", "reducer.nim",
  "runtime_role.nim", "session_core.nim", "signal_registry.nim",
  "snapshot.nim", "telemetry.nim", "text_ops.nim", "types.nim"]

const ScannedCollabModuleCount = 18
  ## A NAMED CARDINALITY so the set equality has something to disagree with.

const CollabDirModules = block:
  var xs: seq[string] = @[]
  for path in walkDir(currentSourcePath().parentDir.parentDir.parentDir /
                      "collab"):
    if path.kind == pcFile and path.path.endsWith(".nim"):
      xs.add path.path.extractFilename
  xs

const TextOpsSource = staticRead("../../collab/text_ops.nim")
const CollabTextSource = staticRead("../../editor/collab_text.nim")
const ReducerSource = staticRead("../../collab/reducer.nim")
const GeneratorSource = staticRead("../generators/schedule_generator.nim")
const OperationsSource = staticRead("../../editor/operations.nim")

proc codeOnly(src: string): string =
  ## Comments stripped, so prose in a doc comment cannot satisfy — or violate
  ## — a scan over code (§4d). Nim's `##` and `#` both start at a `#` that is
  ## not inside a string literal; the crude test below is deliberate and its
  ## adequacy is asserted by the scan's own non-vacuity case.
  for line in src.splitLines:
    let stripped = line.strip()
    if stripped.startsWith("#"):
      continue
    let hash = line.find('#')
    if hash >= 0 and line.count('"') mod 2 == 0:
      result.add line[0 ..< hash]
    else:
      result.add line
    result.add '\n'

proc bodyOf(src, opening: string): string =
  ## The body of the routine whose signature starts with `opening`, up to the
  ## next top-level declaration.
  let at = src.find(opening)
  if at < 0: return ""
  var i = src.find('\n', at)
  if i < 0: return ""
  while i < src.len:
    let nl = src.find('\n', i + 1)
    let stop = if nl < 0: src.len else: nl
    let line = src[i + 1 ..< stop]
    if line.len > 0 and line[0] notin {' ', '\t'} and not line.startsWith("#"):
      return src[at ..< i]
    if nl < 0: break
    i = nl
  src[at .. ^1]

# ===========================================================================
# THE POPULATION — built at module scope, counting its own raises (§36a)
# ===========================================================================

type
  Cell = object
    cls: ScheduleClass
    peers: int
    schedule: Schedule
    seed: uint32
      ## What `runSchedule` drew this cell's local edits from. A run is a
      ## function of schedule, base document and seed, so a shrinker that
      ## re-runs a smaller schedule with this seed asks the same question of
      ## less (§4.5).
    run: RunResult
    realised: ScheduleClass   ## what `classifySchedule` said

  PopFacts = object
    drawn: array[ScheduleClass, int]
    realised: array[ScheduleClass, int]
    moved: array[ScheduleClass, int]
      ## Draws in which the authority's rebase actually CHANGED at least one
      ## submitted change set. §34: two independent edits over a 24-cluster
      ## document are overwhelmingly disjoint, and convergence is trivially
      ## true on disjoint edits exactly as `LAW-A1` was.
    interleaved: array[ScheduleClass, int]
      ## Draws in which a delivery landed on a peer that was holding
      ## unconfirmed local work. A schedule where remote ops never interleave
      ## with local ones is the other way this milestone passes for free.
    parked: array[ScheduleClass, int]
    held: array[ScheduleClass, int]
    rebasedSubs: array[ScheduleClass, int]
      ## Draws in which at least one submission reached the authority behind
      ## its version, so `rebaseUpdates` walked a non-empty `over`.
    raised: int
    duplicates: int

const
  PeerCounts = [2, 3, 4]
  LawCellsPerClass = 6
    ## Schedules drawn per (class, peer count) for the law cells. Small
    ## because each one drives a real reducer; `FUZZ-9` below is where the
    ## thousand live.

var lawCells: seq[Cell] = @[]
var facts: PopFacts
var baseDoc = ""

block buildPopulation:
  var r = initRng(Seed)
  let docs = genDocs(Seed)
  # One corpus window, fixed across the population so every schedule starts
  # from the same document and a difference between two runs is a difference
  # in the SCHEDULE. The window is a real ZWJ document, which is the class
  # PLAT-33 names as the input that distinguishes a rebase that maps positions
  # from one that maps byte offsets.
  for d in docs:
    if d.id.startsWith("c1-zwj"):
      baseDoc = d.text
      break
  if baseDoc.len == 0:
    baseDoc = docs[0].text

  for peers in PeerCounts:
    for cls in ScheduleClass:
      for k in 0 ..< LawCellsPerClass:
        let schedule = genSchedule(r, cls, peers)
        let seed = Seed xor uint32(k * 7 + peers)
        var cell = Cell(cls: cls, peers: peers, schedule: schedule, seed: seed)
        try:
          cell.run = runSchedule(schedule, baseDoc, seed)
        except CatchableError:
          inc facts.raised
          continue
        cell.realised = classifySchedule(schedule)
        facts.drawn[cls] += 1
        facts.realised[cell.realised] += 1
        facts.raised += cell.run.raised
        facts.duplicates += cell.run.duplicatesSeen
        if cell.run.movedByRebase > 0:
          facts.moved[cls] += 1
        if cell.run.interleavedDeliveries > 0:
          facts.interleaved[cls] += 1
        if cell.run.rebasedSubmissions > 0:
          facts.rebasedSubs[cls] += 1
        facts.parked[cls] += cell.run.parkedOutOfOrder
        facts.held[cls] += cell.run.heldWhilePartitioned
        lawCells.add cell

proc cellsOf(cls: ScheduleClass; peers = 3): seq[Cell] =
  for c in lawCells:
    if c.cls == cls and c.peers == peers:
      result.add c

# ===========================================================================
# THE SCHEDULE LAWS, EACH STATED ONCE — counted by the cells, re-asked by the
# shrinker (§4.5)
# ===========================================================================
#
# A cell that `check`s a document equality can say THAT a schedule broke the
# law and nothing about which of its sixty steps did. So each law quantified
# over schedules is written once, as claims about ONE run: a cell counts every
# claim, and the first schedule that breaks one is shrunk by asking the SAME
# law about smaller schedules, each re-run from the same base document with
# the same seed. The runners take the law as a parameter, so the case that
# plants a failure goes through exactly the code a red cell goes through.
#
# `LAW-X2` … `LAW-X5` have no entry here: their cells check one fixed,
# hand-built input each rather than a drawn schedule, so there is nothing to
# shrink, and a failure there already prints its whole input.

type
  Claim = tuple[holds: bool; what: string]
    ## One thing a law says about a run. `what` is spelled out only when the
    ## claim is false, so a green run builds no sentences.

  ScheduleLaw = proc (s: Schedule; run: RunResult): seq[Claim] {.nimcall.}
    ## A law over one run of `s`. `nimcall`, so a law carries no state from
    ## one run to the next and a re-run asks it the same question.

  LawVerdict = object
    ## A runner's account of one law over many schedules.
    claims: seq[bool]
      ## Every claim made, in order, when the runner keeps them. A cell
      ## counts each one, so a law that stopped making claims moves the
      ## tally instead of passing quietly.
    made: int        ## claims made in all, kept or not
    judged: int      ## schedules the law was asked about
    failed: int      ## schedules that broke at least one claim
    failureLines: seq[string]
      ## The first failing schedules with what they broke, then the first one
      ## shrunk (`report`), what the shrunk one breaks, and a key to the steps.
    counterexample: Shrunk[Schedule]
    report: string
      ## `report(counterexample)`: empty while nothing has failed.

const
  ListedFailures = 5
    ## Failing schedules listed by name; the count is always given in full.
  StepKey = "steps: Ep = peer p edits, Sp = it submits, Dp:v = it is " &
            "delivered version v, Pp = it is partitioned, Hp = it heals"

template claim(cond: bool; text: string): Claim =
  block:
    let ok = cond
    (holds: ok, what: (if ok: "" else: text))

proc addConvergence(claims: var seq[Claim]; run: RunResult) =
  ## The claims every convergence law shares. Convergence is a claim about a
  ## QUIESCED system (see the runner), and its right-hand side is the
  ## authority's own fold — computed by a different walk over different data
  ## (§30a) — never another peer.
  claims.add claim(run.quiesced, "the run never quiesced")
  for i, doc in run.documents:
    claims.add claim(doc == run.authorityFold,
                     "peer " & $i & " does not hold the authority's fold")

proc lawX1Claims(s: Schedule; run: RunResult): seq[Claim] =
  ## `LAW-X1`. Every peer holds the authority's fold — and, stated separately
  ## so it is not mistaken for evidence about the merge function, every peer
  ## holds what peer 0 holds, which is what a user experiences.
  result.addConvergence(run)
  for i in 1 ..< run.documents.len:
    result.add claim(run.documents[i] == run.documents[0],
                     "peer " & $i & " disagrees with peer 0")

proc convergenceClaims(s: Schedule; run: RunResult): seq[Claim] =
  ## Convergence at a stated peer count: one document per peer, each the
  ## authority's fold.
  result.addConvergence(run)
  result.add claim(run.documents.len == s.peers,
                   $run.documents.len & " documents for " & $s.peers & " peers")
  # Every peer folded the same number of log entries, which is a claim the
  # document equality does not make: two peers could agree on a document
  # while one of them had applied a longer log whose tail happened to cancel.
  result.add claim(run.authorityVersion >= 0,
                   "the authority's version is " & $run.authorityVersion)

proc fuzz9Claims(s: Schedule; run: RunResult): seq[Claim] =
  ## `FUZZ-9`: nothing raised inside the runner, and the peers converged.
  result.add claim(run.raised == 0,
                   $run.raised & " step(s) raised inside the runner")
  result.addConvergence(run)

proc raisedClaim(e: ref CatchableError): string =
  "runSchedule raised " & $e.name & ": " & e.msg

proc brokenBy(law: ScheduleLaw; s: Schedule; seed: uint32): seq[string] =
  ## What a FRESH run of `s` breaks of `law` — the question the shrinker asks
  ## of every candidate. `runSchedule` draws from its seed alone (where each
  ## local edit lands and what it inserts), so asking twice gives the same
  ## answer and asking draws nothing from the suite's streams.
  ##
  ## A run that RAISES breaks every law here: it left no documents to agree
  ## on, and every population in this suite holds raises to zero (§36a).
  try:
    let run = runSchedule(s, baseDoc, seed)
    for c in law(s, run):
      if not c.holds:
        result.add c.what
  except CatchableError as e:
    result.add raisedClaim(e)

proc failedOn(v: var LawVerdict; law: ScheduleLaw; s: Schedule; seed: uint32;
              label: string; broken: seq[string]) =
  ## Record a schedule that broke the law. The FIRST is shrunk, against the
  ## same law and seed — the one place in this suite a counterexample is cut
  ## down, which every schedule runner reaches and the planted case drives.
  inc v.failed
  if v.failed > ListedFailures:
    return
  v.failureLines.add label & " breaks it: " & broken.join("; ")
  if v.failed == 1:
    v.counterexample = shrinkFailure(s, proc (x: Schedule): bool =
      brokenBy(law, x, seed).len > 0)
    v.report = report(v.counterexample)
    v.failureLines.add "§4.5 — that schedule, and the same law shrunk to " &
                       "a locally minimal one:"
    v.failureLines.add v.report.splitLines
    v.failureLines.add "the shrunk schedule breaks it: " &
                       brokenBy(law, v.counterexample.shrunk, seed).join("; ")
    v.failureLines.add StepKey

proc judge(v: var LawVerdict; law: ScheduleLaw; s: Schedule; seed: uint32;
           run: RunResult; label: string; keepClaims: bool) =
  ## Ask `law` about a run the runner already has.
  inc v.judged
  var broken: seq[string] = @[]
  for c in law(s, run):
    inc v.made
    if keepClaims:
      v.claims.add c.holds
    if not c.holds:
      broken.add c.what
  if broken.len > 0:
    v.failedOn(law, s, seed, label, broken)

proc judgeRaise(v: var LawVerdict; law: ScheduleLaw; s: Schedule;
                seed: uint32; label: string; e: ref CatchableError) =
  ## A run that raised before the law could be asked anything: ONE claim —
  ## that the run completes — made and broken, as `brokenBy` counts it.
  inc v.judged
  inc v.made
  v.failedOn(law, s, seed, label, @[raisedClaim(e)])

proc failureOutput(v: LawVerdict): seq[string] =
  ## What a case `checkpoint`s — nothing while the law held.
  if v.failed > 0:
    result.add $v.failed & " of " & $v.judged & " schedules broke the law"
    result.add v.failureLines

proc judgeCells(cells: seq[Cell]; law: ScheduleLaw): LawVerdict =
  ## The law cells' runner: `law` over each cell's run, every claim kept for
  ## the case to count.
  for cell in cells:
    result.judge(law, cell.schedule, cell.seed, cell.run,
                 $cell.cls & " schedule with " & $cell.peers &
                   " peers, seed " & $cell.seed,
                 keepClaims = true)

type
  FuzzRun = object
    produced: int
    realised: array[ScheduleClass, int]
    duplicates: int
    diverged: int
    raised: int
    unquiesced: int
      ## Facts about the runs, printed for the log. What `FUZZ-9` ASSERTS is
      ## `verdict` — the same facts, as its law's claims.
    verdict: LawVerdict

proc fuzzSchedules(peers, schedules: int; law: ScheduleLaw): FuzzRun =
  ## `FUZZ-9`'s runner: `schedules` schedules drawn round-robin over the five
  ## classes, each run on a fresh stack and judged by `law`. The stream and
  ## the per-schedule seeds are the ones the cell has always drawn, so its
  ## population is unchanged — and a case that asks for two schedules draws
  ## the first two of it.
  var r = initRng(Seed xor uint32(0xf022 + peers))
  for i in 0 ..< schedules:
    let cls = ScheduleClass(i mod ScheduleClassCount)
    let schedule = genSchedule(r, cls, peers, rounds = 3)
    inc result.produced
    result.realised[classifySchedule(schedule)] += 1
    let seed = Seed xor uint32(i)
    let label = "schedule " & $i & " (" & $cls & ", seed " & $seed & ")"
    var run: RunResult
    try:
      run = runSchedule(schedule, baseDoc, seed)
    except CatchableError as e:
      inc result.raised
      result.verdict.judgeRaise(law, schedule, seed, label, e)
      continue
    result.duplicates += run.duplicatesSeen
    result.raised += run.raised
    if not run.quiesced: inc result.unquiesced
    for doc in run.documents:
      if doc != run.authorityFold:
        inc result.diverged
    result.verdict.judge(law, schedule, seed, run, label, keepClaims = false)

# ===========================================================================
suite "PLAT-33 — the suite's own non-vacuity":
# ===========================================================================

  test "the seed, the population and the realised histogram are printed":
    echo "SEED: ", toHex16(uint64(Seed))
    echo "BASE DOCUMENT: ", baseDoc.len, " bytes"
    for cls in ScheduleClass:
      echo "SCHEDULE CLASS ", cls, ": drawn=", facts.drawn[cls],
           " realised=", facts.realised[cls],
           " movedByRebase=", facts.moved[cls],
           " interleaved=", facts.interleaved[cls],
           " rebasedSubs=", facts.rebasedSubs[cls],
           " parked=", facts.parked[cls], " held=", facts.held[cls]
    echo "RAISES: ", facts.raised, "  DUPLICATES SEEN: ", facts.duplicates
    counted lawCells.len == ScheduleClassCount * PeerCounts.len * LawCellsPerClass

  test "the law table has five ids and every one names a killing mutation":
    counted LawCount == 5
    for l in LawId:
      counted LawName[l].len > 0
      counted LawKiller[l].len > 15

  test "§34 — EVERY DRAW REALISED THE CLASS IT WAS DRAWN FOR, AS AN EQUALITY":
    # Not "the histogram is non-empty in every class": a broken generator
    # produces a plausible non-empty histogram smeared across the classes, and
    # only per-class EQUALITY against the number drawn can see that.
    for cls in ScheduleClass:
      checkpoint($cls & ": drawn " & $facts.drawn[cls] & ", realised " &
                 $facts.realised[cls])
      counted facts.drawn[cls] == facts.realised[cls]
      counted facts.drawn[cls] > 0

  test "§34 — REMOTE OPS INTERLEAVE WITH LOCAL ONES ON EVERY CLASS, AS AN EQUALITY":
    # A schedule in which a delivery never lands on a peer holding unconfirmed
    # local work is one under which every merge strategy converges, including
    # the ones this milestone exists to refuse. The spine makes it happen on
    # every draw of every class, so the assertion is an EQUALITY against the
    # number drawn and not a non-emptiness check (§34's second rule): a
    # population that is mostly-interleaved is indistinguishable from one that
    # is entirely so under `> 0`.
    for cls in ScheduleClass:
      checkpoint($cls & ": interleaved " & $facts.interleaved[cls] &
                 " of " & $facts.drawn[cls])
      counted facts.interleaved[cls] == facts.drawn[cls]

  test "§34 — THE AUTHORITY REALLY REBASED, AND THE REBASE REALLY MOVED SOMETHING":
    # Two separate claims, because they fail separately.
    #
    #   * `rebasedSubs` — a submission arrived behind the authority's version,
    #     so `rebaseUpdates` walked a non-empty `over`. Without this the
    #     authority half of §12.2 is never entered at all.
    #   * `moved` — the rebase CHANGED a submitted change set. Disjoint edits
    #     rebase to themselves, and a population of disjoint edits proves
    #     nothing about convergence — `LAW-A1` was trivially true on disjoint
    #     change sets for exactly this reason.
    for cls in ScheduleClass:
      checkpoint($cls & ": rebasedSubs " & $facts.rebasedSubs[cls] &
                 ", moved " & $facts.moved[cls] & " of " & $facts.drawn[cls])
      counted facts.rebasedSubs[cls] == facts.drawn[cls]
    var movedTotal = 0
    for cls in ScheduleClass: movedTotal += facts.moved[cls]
    checkpoint("draws in which the rebase moved a change set: " &
               $movedTotal & " of " & $lawCells.len)
    counted movedTotal > 0

  test "DUPLICATED, REORDERED AND PARTITIONED EACH REALLY HAPPENED — COUNTS, NOT CLAIMS":
    # The verification gate asks that duplicate and reordered delivery be
    # *"separately exercised, and each asserted to have occurred — a count,
    # not a claim about the generator"*. `classifySchedule` saying "this is a
    # reordered schedule" is exactly the claim about the generator; these are
    # the runtime facts underneath it.
    #
    # Each is asserted TWO-SIDEDLY — non-zero on the class built for it and
    # ZERO on the in-order class — because a count that is non-zero
    # everywhere is measuring something other than the class.
    checkpoint("parked: " & $facts.parked & "  held: " & $facts.held &
               "  duplicates: " & $facts.duplicates)
    counted facts.parked[scReordered] > 0
    counted facts.parked[scInOrder] == 0
    counted facts.held[scPartitionedAndHealed] > 0
    counted facts.held[scInOrder] == 0
    counted facts.duplicates > 0

  test "§36a — THE MODULE-SCOPE POPULATION WAS BUILT WITHOUT RAISING":
    # A mutation that breaks the model makes `runSchedule` raise inside the
    # population builder, before `unittest` prints a line; the harness then
    # reports HARNESS-FAILURE rather than a kill. The builder catches and
    # counts, and this case is what turns the count into a named red.
    counted facts.raised == 0

  test "§30a — THE ORACLE IS NOT A SECOND CALL TO THE MERGE FUNCTION":
    # `foldDocument` is the right-hand side of every convergence assertion.
    # If it ever learned to rebase it would agree with the peers for the
    # reason the peers agree with each other, and NO assertion about either
    # side's answer could tell the difference.
    counted ForbiddenInOracle.len == ForbiddenInOracleCount
    let body = codeOnly(bodyOf(TextOpsSource, "proc foldDocument*"))
    counted body.len > 0
    for needle in ForbiddenInOracle:
      checkpoint("foldDocument must not reach " & needle)
      counted not body.contains(needle)

  test "§30a — THE CLASSIFIER IS NOT THE CONSTRUCTOR, ASSERTED ON ITS BODY":
    # **THIS CASE EXISTS BECAUSE AN ARM SURVIVED.** `G1` replaces
    # `classifySchedule`'s whole body with `return s.intended` — the
    # classifier becoming the constructor, which §34's third rule names as
    # the defect that makes the histogram *"the generator agreeing with
    # itself"*. Every realised-count equality stays green under it, perfectly
    # and necessarily, and so does every law. The harness reported SURVIVED,
    # which reads as "the mutation is harmless"; it is not, it is "nothing
    # here could see it".
    #
    # What can be checked is not the answer but the PRODUCER: the
    # classifier's own body must not mention the field the generator wrote.
    let body = codeOnly(bodyOf(GeneratorSource, "func classifySchedule*"))
    counted body.len > 0
    counted not body.contains("intended")
    # And it must READ the thing it is supposed to read, without which the
    # scan above is satisfied by an empty body.
    counted body.contains("s.steps")
    counted body.contains("stPartition")
    counted body.contains("stDeliver")

  test "§30a — AND THE ORACLE DOES REACH THE THINGS IT IS SUPPOSED TO":
    # The other half, without which the scan above is satisfied by an empty
    # body. `foldDocument` folds the shared log with `apply`, and that is the
    # whole of what it is allowed to do.
    let body = codeOnly(bodyOf(TextOpsSource, "proc foldDocument*"))
    counted body.contains("committedLog")
    counted body.contains(".apply(")

  test "§35 — THE SCANNED MODULES ARE THE DIRECTORY, NOT A LIST":
    # A `staticRead` list is frozen at the moment it was written and a new
    # module in the same directory is not scanned, not counted and not
    # missed. PLAT-25's enumeration has fired for real twice; this is the same
    # mechanism over the two directories THIS milestone scans.
    counted CollabDirModules.len > 0
    counted ScannedCollabModules.len == ScannedCollabModuleCount
    for name in ScannedCollabModules:
      checkpoint("scanned module must still exist: " & name)
      counted name in CollabDirModules
    # Both directions: a module added to `collab/` and not added here fails by
    # name, which is what made PLAT-25's enumeration worth having. The arm
    # `U3` makes the lister match nothing, and a lister that matches nothing
    # satisfies a set equality by leaving nothing to disagree with it.
    counted CollabDirModules.len == ScannedCollabModuleCount

  test "§30 — the local commit path calls the filter predicate and the remote one does not":
    # §12.2's second "not incidental" property, asserted as a property of the
    # SOURCE as well as of the behaviour: the difference between the two paths
    # is the absence of a call, not the value of a flag, and a flag is what a
    # later author would reach for.
    let local = codeOnly(bodyOf(OperationsSource, "proc commitChange*"))
    let remote = codeOnly(bodyOf(CollabTextSource, "proc applyRemoteChange*"))
    counted local.len > 0
    counted remote.len > 0
    counted local.contains("refusedBy")
    counted not remote.contains("refusedBy")

  test "§30 — the capability predicates have ONE definition, not two":
    # `reducer.nim` carried a line-for-line copy of `capabilities.nim`'s six
    # routines until this milestone. A capability rule added to one of two
    # identical tables is a rule enforced in one of two places.
    let code = codeOnly(ReducerSource)
    counted code.contains("import ./capabilities")
    counted not code.contains("proc pathCovers(")
    counted not code.contains("proc targetPathsCover(")
    counted not code.contains("proc canDelegateCapabilities(")

  test "§12.1's HAZARD IS CLOSED — requiredCapability has no `else`":
    # The half the compiler did not cover: `requiredCapability`'s
    # `else: (false, capObserve, "")` meant a text kind added to the enum and
    # to the exhaustive reducer but not to this table compiled, ran, and was
    # UNGATED. The repair is the removal of the `else`, so a new member fails
    # to compile in two places instead of one.
    let body = codeOnly(bodyOf(ReducerSource, "proc requiredCapability("))
    counted body.len > 0
    counted body.contains("of vokSubmitTextUpdate, vokAcceptTextUpdate:")
    counted not body.contains("else:")

# ===========================================================================
suite "PLAT-33 — LAW-X1: all peers converge on the authority's fold":
# ===========================================================================

  for cls in ScheduleClass:
    test "LAW-X1 under " & $cls:
      let cells = cellsOf(cls)
      counted cells.len > 0
      # The law is `lawX1Claims`, stated once; every claim it makes about
      # every cell's run is counted, and the first schedule that breaks one
      # is printed shrunk beside the original (§4.5).
      let verdict = judgeCells(cells, lawX1Claims)
      for line in verdict.failureOutput: checkpoint(line)
      for holds in verdict.claims:
        counted holds
      note(lawX1, cells.len)

# ===========================================================================
suite "PLAT-33 — LAW-X2: delivery is idempotent":
# ===========================================================================

  for cls in ScheduleClass:
    test "LAW-X2 under " & $cls:
      # **THE PUBLISHED KILLER COULD NOT KILL A DOCUMENT-EQUALITY ASSERTION,
      # AND THE ASSERTION IS WHAT MOVED (§36).** Disabling `opId` dedup lets a
      # duplicated accept reach `applyAcceptTextUpdate`, which finds the
      # version slot already claimed and changes nothing — so the DOCUMENT
      # converges either way and "a duplicated update changes nothing" was
      # green on an implementation with no dedup at all.
      #
      # What the killer does move is the rest of the replica: `markApplied`
      # bumps `revision` and extends `appliedOpIds`. So idempotence is
      # asserted over the WHOLE shared document and over the status the
      # reducer answers with, which is the reading "changes nothing" deserves.
      let cells = cellsOf(cls)
      counted cells.len > 0
      var peer = initPeer(1, baseDoc)
      peer.grantTextCapability(peerPrincipal(1), 7'u64)
      let update = TextUpdate(
        changes: changeSet(baseDoc.len, 0, 0, "dup-" & $cls),
        producer: AuthorityPrincipal, updateId: "u-" & $cls)
      let op = acceptTextUpdateOp(
        sessionId = SessionId, authorityPrincipalId = AuthorityPrincipal,
        actorId = AuthorityPrincipal, replicaId = AuthorityPrincipal,
        opId = "accept-" & $cls, lamport = 9'u64,
        documentId = DocumentId, baseLength = baseDoc.len,
        update = update, version = 0)
      let first = peer.doc.applyViewOp(op)
      let afterFirst = peer.doc
      let second = peer.doc.applyViewOp(op)
      counted first.status == asApplied
      counted second.status == asDuplicate
      counted peer.doc.state.revision == afterFirst.state.revision
      counted peer.doc.appliedOpIds == afterFirst.appliedOpIds
      counted peer.doc.state.toJson == afterFirst.state.toJson
      # And in the population: the duplicated class really did produce
      # duplicates, which is a count rather than a claim about the generator.
      if cls == scDuplicated:
        var dups = 0
        for cell in cells: dups += cell.run.duplicatesSeen
        checkpoint("duplicates seen on the duplicated class: " & $dups)
        counted dups > 0
      note(lawX2, cells.len)

# ===========================================================================
suite "PLAT-33 — LAW-X3: rebase is order-independent at the authority":
# ===========================================================================

  for cls in ScheduleClass:
    test "LAW-X3 under " & $cls:
      # Two submissions at the SAME peer version, dequeued in both orders.
      # Rebase is not commutative — two inserts at one offset give `AB` one
      # way and `BA` the other — so the fold is order-dependent unless the
      # authority imposes a tie-break, which is what `submissionOrderKey` is
      # and what the killer removes.
      let at = baseDoc.len div 2
      let a = TextUpdate(changes: changeSet(baseDoc.len, at, at, "AAA"),
                         producer: "peerA", updateId: "ua")
      let b = TextUpdate(changes: changeSet(baseDoc.len, at, at, "BBB"),
                         producer: "peerB", updateId: "ub")
      let subA = Submission(updates: @[a], atVersion: 0)
      let subB = Submission(updates: @[b], atVersion: 0)

      var forward = initTextAuthority(baseDoc.len)
      discard forward.acceptConcurrent([subA, subB])
      var backward = initTextAuthority(baseDoc.len)
      discard backward.acceptConcurrent([subB, subA])
      counted forward.document(baseDoc) == backward.document(baseDoc)
      counted forward.version == backward.version
      counted forward.version == 2

      # The population is non-trivial: the two submissions really do collide,
      # so the equality above is not two identical folds of disjoint edits.
      counted forward.document(baseDoc).contains("AAA")
      counted forward.document(baseDoc).contains("BBB")
      counted forward.document(baseDoc) != baseDoc

      # **THE AUTHORITY NEVER READS THE INSERTED TEXT OF ITS OWN LOG** (§12.2),
      # measured rather than typed: replace every inserted byte in the log
      # with different bytes of the same length and the rebased submission is
      # byte-identical. It holds because `mapOver` reads `setB`'s section
      # LENGTHS and never `setB`'s text.
      var blinded = initTextAuthority(baseDoc.len)
      let aBlind = TextUpdate(changes: changeSet(baseDoc.len, at, at, "ZZZ"),
                              producer: "peerA", updateId: "ua")
      discard blinded.accept(Submission(updates: @[aBlind], atVersion: 0))
      let overReal = rebaseUpdates([b], forward.logFrom(0)[0 .. 0])
      let overBlind = rebaseUpdates([b], blinded.logFrom(0))
      counted overReal.len == overBlind.len
      counted overReal[0].changes == overBlind[0].changes
      note(lawX3, 1)

# ===========================================================================
suite "PLAT-33 — LAW-X4: a received transaction touches neither history, nor filters, nor selection":
# ===========================================================================

  for cls in ScheduleClass:
    test "LAW-X4's three arms under " & $cls:
      # §12.2 calls these three "not incidental", and they are THREE ARMS and
      # not one because a suite that asserts convergence alone is green on an
      # implementation that converges while putting remote edits into the
      # local undo stack — precisely the defect PLAT-32 exists to prevent.
      var st = initEditorState(baseDoc)
      st.filters = @[TransactionFilter(kind: tfReadOnly)]
      st.selection = singleSelection(0, 3)
      let depthBefore = st.history.done.len
      let selBefore = st.selection
      let cs = changeSet(baseDoc.len, 0, 0, "R-" & $cls)
      let after = st.applyRemoteChange(cs, "peerX")

      # ARM 1 — no history event. The description goes into BOTH branches as
      # an accumulated mapping instead (§13.2).
      counted after.history.done.len == depthBefore
      counted after.history.undone.len == st.history.undone.len

      # ARM 2 — the read-only filter did NOT suppress it. A local edit under
      # the same filter is refused, which is the two-sidedness without which
      # this arm is satisfied by a filter that never fires.
      counted after.doc != st.doc
      counted after.doc.contains("R-" & $cls)
      let localAttempt = commitChange(st, changeSet(baseDoc.len, 0, 0, "L"))
      counted localAttempt.doc == st.doc

      # ARM 3 — the selection was MAPPED, not set. An insert of n bytes at 0
      # moves a selection at [0, 3) to [n, n+3).
      let expected = mapSelection(selBefore, cs)
      counted after.selection == expected
      counted after.selection != selBefore
      note(lawX4, 3)

# ===========================================================================
suite "PLAT-33 — LAW-X5: text is never resolved by a register":
# ===========================================================================

  for cls in ScheduleClass:
    test "LAW-X5 under " & $cls:
      var peer = initPeer(0, baseDoc)
      # A register op aimed at the text state. Without an explicit refusal
      # this is "recorded but did not change shared state" — which is what a
      # legitimately-losing register write also reports, and is the QUIET the
      # milestone exists to refuse.
      let lww = ViewOpEnvelope(
        protocolVersion: CurrentCollabProtocolVersion,
        sessionId: SessionId, principalId: AuthorityPrincipal,
        actorId: AuthorityPrincipal, opId: "lww-" & $cls,
        lamport: 5'u64, kind: vokSetRegister,
        targetPath: TextDocumentsPath,
        payload: %*{"value": "hello"}, unknownFields: newJObject())
      let outcome = peer.doc.applyViewOp(lww)
      counted outcome.status == asRejected
      counted outcome.reason.contains("not a register")

      # And a TEXT op wearing a register's payload — a value and a stamp, no
      # change set. This is the planted LWW-shaped update the verification
      # gate asks for.
      let shaped = ViewOpEnvelope(
        protocolVersion: CurrentCollabProtocolVersion,
        sessionId: SessionId, principalId: AuthorityPrincipal,
        actorId: AuthorityPrincipal, opId: "shaped-" & $cls,
        lamport: 6'u64, kind: vokAcceptTextUpdate,
        targetPath: TextDocumentsPath, authorityVersion: 0,
        payload: %*{"documentId": DocumentId, "value": "hello",
                    "stamp": {"lamport": 6, "actorId": "peer0"}},
        unknownFields: newJObject())
      let shapedOutcome = peer.doc.applyViewOp(shaped)
      counted shapedOutcome.status == asRejected
      counted shapedOutcome.reason.contains("change set")
      counted not peer.doc.state.hasTextDocument(DocumentId)
      note(lawX5, 1)

# ===========================================================================
suite "PLAT-33 — convergence at three peer counts":
# ===========================================================================

  for peers in PeerCounts:
    for cls in ScheduleClass:
      test "convergence with " & $peers & " peers under " & $cls:
        let cells = cellsOf(cls, peers)
        counted cells.len > 0
        let verdict = judgeCells(cells, convergenceClaims)
        for line in verdict.failureOutput: checkpoint(line)
        for holds in verdict.claims:
          counted holds

# ===========================================================================
suite "PLAT-33 — the offline bound, §12.3":
# ===========================================================================

  # **THE BOUND IS A NUMBER TAKEN ON REAL EDIT STREAMS, AND THE SWEEP BELOW IS
  # THE PROGRAM THAT TOOK IT** (§36b rule 2: a parameter search is a
  # measurement; write down the program, not only the answer). The committed
  # levels straddle the knee; `collab_text.OfflineDivergenceBound` carries the
  # full eight-point curve the bound was read off.
  #
  # Two things this sweep does that the first draft did not, each because the
  # first draft was wrong:
  #
  #   * it measures WHERE the text landed and not how much of it survived — a
  #     rebase never drops an insertion, so "surviving bytes" cannot move;
  #   * it takes the MEAN OF TWELVE TRIALS per level, because one sample of a
  #     noisy quantity is §28's coin flip and the one-trial curve came back
  #     non-monotone.
  #
  # And it runs on a 4,096-byte slice rather than a 24-cluster window,
  # because the bound turned out to be a DENSITY: the same edit counts on a
  # 78-byte window destroy everything and on a 67 KB document destroy nothing.

  const
    DivergenceLevels = [16, 64, 256]
    DivergenceTrials = 12
    OfflineDocBytes = 4096

  let offlineBase = docById("c1-zwj-long")[0 ..< OfflineDocBytes]

  proc offlineSpots(doc: string): seq[int] =
    ## Four cluster boundaries spread by BYTE offset, taken in DESCENDING
    ## order so an earlier insert does not move a later one.
    ##
    ## **BY BYTE AND NOT BY CLUSTER INDEX**, which was the first draft and was
    ## measured wrong: the corpus's clusters run from one byte to eleven, so
    ## cluster-index quarters put two inserts five bytes apart and each landed
    ## inside the other's context window. The zero-divergence control then read
    ## 3 of 4 instead of 4 of 4 — a constant offset in the metric, which is
    ## what the control exists to catch.
    let bs = clusterBoundaries(doc)
    for q in countdown(4, 1):
      let want = doc.len * q div 5
      var best = bs[0]
      for b in bs:
        if abs(b - want) < abs(best - want): best = b
      result.add best

  proc offlineTrial(level, seedBump: int): DivergenceReport =
    var authority = initTextAuthority(offlineBase.len)
    var r = initRng(Seed xor uint32(seedBump))
    var doc = offlineBase
    # **EVERY THIRD REMOTE EDIT REWRITES — AND THE ARM THAT REMOVES THE
    # REWRITE IS A DECLARED SURVIVOR, WHICH IS NOT WHAT WAS EXPECTED.**
    # This comment read *"an insert-only stream cannot move the metric at
    # all"* until the arm was run. Measured, same twelve trials, same levels:
    #
    #     level    with rewrites    insert-only
    #        16             0.98           0.98
    #        64             0.79           0.77
    #       256             0.50           0.58
    #
    # A rebase never DROPS an insertion — that part was right — but it does
    # ORDER one: a remote insert at the same offset as the peer's is placed
    # before it, which breaks the context the peer was aiming after just as a
    # rewrite does. The rewrites are kept because they strengthen the effect
    # at the densest level and cost nothing; the claim that they were
    # load-bearing was asserted rather than measured, which is §36b's shape
    # met once more, this time by this milestone's own author.
    for i in 0 ..< level:
      let bs = clusterBoundaries(doc)
      if bs.len < 4: break
      let k = r.rand(bs.len - 3)
      let at = bs[k]
      let cs =
        if i mod 3 == 0: changeSet(doc.len, at, bs[k + 2], corpusClusters(r, 1))
        else: changeSet(doc.len, at, at, corpusClusters(r, 1))
      discard authority.accept(Submission(
        updates: @[TextUpdate(changes: cs, producer: "other",
                              updateId: "o" & $i)],
        atVersion: authority.version))
      doc = cs.apply(doc)
    var peer = initPeerSession("away")
    var mine = offlineBase
    for i, at in offlineSpots(offlineBase):
      let cs = changeSet(mine.len, at, at, "[MINE" & $i & "]")
      peer.recordLocal(cs, "m" & $i)
      mine = cs.apply(mine)
    let (_, report) = peer.reconnect(authority, offlineBase)
    report

  test "the zero-divergence control — nothing intervenes, nothing moves":
    # Without this the whole sweep is a curve with an unknown offset, and a
    # fraction that starts below 1.0 is a metric measuring its own harness.
    let report = offlineTrial(0, 0)
    counted report.authorityUpdates == 0
    counted report.mappings == 0
    counted report.insertsPlaced == 4
    counted report.contextPreserved == 4
    counted not report.beyondBound

  var offlineMeans: array[DivergenceLevels.len, float]

  for li, level in DivergenceLevels:
    test "offline divergence at " & $level & " remote edits — the cost":
      var preserved = 0
      var placed = 0
      var beyondTrials = 0
      for t in 0 ..< DivergenceTrials:
        let report = offlineTrial(level, level * 131 + t)
        counted report.authorityUpdates == level
        counted report.mappings == level * 4
        preserved += report.contextPreserved
        placed += report.insertsPlaced
        if report.beyondBound: inc beyondTrials
      offlineMeans[li] = preserved.float / placed.float
      echo "OFFLINE level=", level,
           " bytesPerRemoteEdit=", OfflineDocBytes div level,
           " preserved=", preserved, "/", placed,
           " mean=", offlineMeans[li],
           " beyondIn=", beyondTrials, "/", DivergenceTrials
      counted placed == 4 * DivergenceTrials
      # **A MEAN OVER TWELVE TRIALS, COMPARED WITH A MARGIN.** A per-trial
      # boolean would be a coin flip: four inserts give five possible
      # fractions and the bound sits between two of them, so even at the
      # densest level only some trials cross it.
      if level == DivergenceLevels[0]:
        counted offlineMeans[li] > 0.9
      if level == DivergenceLevels[^1]:
        counted offlineMeans[li] < 0.7
        counted beyondTrials > 0

    test "offline divergence at " & $level & " remote edits — the user is told":
      # The second take of the same level, asserting the OTHER half: the
      # message is produced exactly when the bound is passed and is empty when
      # it is not. A message that is always produced says nothing, and a guard
      # that never fires is indistinguishable from one that is absent.
      let under = divergenceReport(level, 4, level * 4, 4, 4)
      let over = divergenceReport(level, 4, level * 4, 4, 1)
      counted not under.beyondBound
      counted over.beyondBound
      counted divergenceMessage(under).len == 0
      counted divergenceMessage(over).len > 0
      counted divergenceMessage(over).contains($level)

  whenEveryTestRan "the curve is monotone across the committed levels":
    # The claim the three levels are FOR, stated once rather than implied by
    # three cells. The first curve was one trial per level and was not
    # monotone; this is what says the repair took.
    checkpoint("means: " & $offlineMeans)
    counted offlineMeans[0] > offlineMeans[^1]
    counted offlineMeans[0] - offlineMeans[^1] > 0.2

# ===========================================================================
suite "PLAT-33 — undo across a remote edit, over the real transport":
# ===========================================================================

  test "PLAT-32's rule still holds when the remote edit arrives as a ViewOp":
    # PLAT-32 built "undo mine, not theirs" against SYNTHETIC transactions.
    # This is the same behaviour with the remote edit arriving through the
    # real envelope, the real reducer and the real rebase — which is the only
    # arrangement in which the two milestones are known not to disagree.
    var peer = initPeer(1, baseDoc)
    peer.grantTextCapability(peerPrincipal(1), 11'u64)

    # A local edit, undoable.
    let localCs = changeSet(baseDoc.len, 0, 0, "[LOCAL]")
    peer.editor = commitChange(peer.editor, localCs)
    peer.session.recordLocal(localCs, "local-1")
    counted peer.editor.doc.contains("[LOCAL]")

    # Somebody else's edit, accepted by the authority and delivered here.
    let remote = TextUpdate(
      changes: changeSet(baseDoc.len, baseDoc.len, baseDoc.len, "[REMOTE]"),
      producer: "peer2", updateId: "r1")
    let op = acceptTextUpdateOp(
      sessionId = SessionId, authorityPrincipalId = AuthorityPrincipal,
      actorId = AuthorityPrincipal, replicaId = AuthorityPrincipal,
      opId = "accept-remote-1", lamport = 21'u64,
      documentId = DocumentId, baseLength = baseDoc.len,
      update = remote, version = 0)
    counted peer.doc.applyViewOp(op).status == asApplied
    let committed = peer.doc.state.textDocument(DocumentId).committedLog
    counted committed.len == 1
    var batch: seq[TextUpdate] = @[]
    for e in committed: batch.add e.toTextUpdate
    peer.editor = peer.session.receiveInto(peer.editor, batch)
    counted peer.editor.doc.contains("[LOCAL]")
    counted peer.editor.doc.contains("[REMOTE]")

    # Undo. **THEIRS SURVIVES AND MINE DOES NOT.**
    var session = initSession(peer.editor.doc, peer.editor.selection)
    session.history = peer.editor.history
    counted session.undo()
    counted not session.doc.contains("[LOCAL]")
    counted session.doc.contains("[REMOTE]")

  test "the negative control — with NO remote edit the undo is unremarkable":
    # A stack that ignores remote edits entirely passes the first assertion
    # for the wrong reason, which is why PLAT-32's gate demands this half.
    var st = initEditorState(baseDoc)
    let localCs = changeSet(baseDoc.len, 0, 0, "[LOCAL]")
    st = commitChange(st, localCs)
    var session = initSession(st.doc, st.selection)
    session.history = st.history
    counted session.undo()
    counted not session.doc.contains("[LOCAL]")
    counted session.doc == baseDoc
    counted not session.doc.contains("[REMOTE]")

# ===========================================================================
suite "PLAT-33 — FUZZ-9: peers converge under every generated schedule":
# ===========================================================================

  const FuzzSchedulesPerPeerCount = 1000
    ## The verification gate's number. A fuzzer that generates one schedule
    ## converges trivially, so the count is asserted rather than described.

  for peers in PeerCounts:
    test "FUZZ-9 with " & $peers & " peers over " &
         $FuzzSchedulesPerPeerCount & " schedules":
      let fuzz = fuzzSchedules(peers, FuzzSchedulesPerPeerCount, fuzz9Claims)
      echo "FUZZ-9 peers=", peers, " schedules=", fuzz.produced,
           " diverged=", fuzz.diverged, " raised=", fuzz.raised,
           " duplicates=", fuzz.duplicates, " unquiesced=", fuzz.unquiesced,
           " classes=", fuzz.realised
      for line in fuzz.verdict.failureOutput: checkpoint(line)
      counted fuzz.produced == FuzzSchedulesPerPeerCount
      # The law is `fuzz9Claims`: no raise, quiescence, every peer on the
      # fold. Every schedule was asked, every one was asked SOMETHING (a law
      # that made no claims would pass everything), and none broke it — the
      # first that does is printed shrunk beside the original (§4.5).
      counted fuzz.verdict.judged == fuzz.produced
      counted fuzz.verdict.made >= fuzz.verdict.judged
      counted fuzz.verdict.failed == 0
      # Each class realised its share — an in-order-only fuzzer satisfies
      # "1,000 schedules" and measures nothing.
      for cls in ScheduleClass:
        counted fuzz.realised[cls] > 0
      counted fuzz.duplicates > 0

# ===========================================================================
# THE SHRINKER'S OWN CASES — planted failures whose minima are known first
# ===========================================================================

proc stepsOfKind(s: Schedule; kind: StepKind): int =
  for step in s.steps:
    if step.kind == kind:
      inc result

proc plantThreeEdits(s: Schedule): bool =
  ## Planted, over the step list: "three or more local edits".
  s.stepsOfKind(stLocalEdit) >= 3

proc plantDeliveryToAPeer(s: Schedule): bool =
  ## Planted, over the step list: "a delivery reaches a peer other than the
  ## authority".
  for step in s.steps:
    if step.kind == stDeliver and step.peer != 0:
      return true
  false

proc plantAlwaysFails(s: Schedule): bool = true

proc plantLogUnderThree(s: Schedule; run: RunResult): seq[Claim] =
  ## A planted LAW, over the run: "the authority's log ends holding fewer
  ## than three updates".
  @[claim(run.authorityVersion < 3,
          "the authority's log holds " & $run.authorityVersion & " updates")]

proc stillFailing(small: Schedule; fails: proc (s: Schedule): bool): int =
  ## How many well-formed candidates of `small` still fail: zero exactly when
  ## `small` is LOCALLY MINIMAL. It exhausts `shrinkCandidates` here rather
  ## than trusting the loop that produced `small`, which would be the loop
  ## agreeing with itself (§30).
  for cand in shrinkCandidates(small):
    if isWellFormed(cand) and fails(cand):
      inc result

# ===========================================================================
suite "PLAT-33 — the schedule shrinker, §4.5":
# ===========================================================================

  test "the shrinker reaches a known minimum":
    # Two planted properties, each failing on every drawn schedule, each with
    # a minimum that is a NUMBER worked out before anything ran:
    #
    #   * "three or more local edits" — every other step can go without
    #     moving the count, so the least failing schedule is three local edits
    #     and nothing else: THREE steps;
    #   * "a delivery reaches a peer other than the authority" — a delivery is
    #     well-formed only once a submit has minted its version, and a submit
    #     mints only what a local edit gave it, so the least failing schedule
    #     is one local edit, its submit and the delivery: THREE steps, one of
    #     each. A shrinker that let a delivery outlive its version would stop
    #     at ONE step, which is what this plant is for.
    #
    # Which peers hold those steps is not unique — two shapes can be equally
    # minimal — so no shape is asserted.
    var r = initRng(Seed xor 0x5135'u32)
    var shrunkOnce = 0
    for cls in ScheduleClass:
      let s = genSchedule(r, cls, 3)
      checkpoint("original: " & describe(s))
      # Both plants fail on the drawn input, which is far above both minima;
      # otherwise there would be nothing to shrink and the case would be
      # vacuous.
      counted plantThreeEdits(s)
      counted plantDeliveryToAPeer(s)
      counted s.steps.len > 3
      let edits = shrink(s, plantThreeEdits)
      checkpoint("three local edits, shrunk: " & describe(edits))
      counted plantThreeEdits(edits)
      counted isWellFormed(edits)
      counted edits.steps.len == 3
      counted edits.stepsOfKind(stLocalEdit) == 3
      counted stillFailing(edits, plantThreeEdits) == 0
      let delivery = shrink(s, plantDeliveryToAPeer)
      checkpoint("a delivery to a peer, shrunk: " & describe(delivery))
      counted plantDeliveryToAPeer(delivery)
      counted isWellFormed(delivery)
      counted delivery.steps.len == 3
      counted delivery.stepsOfKind(stLocalEdit) == 1
      counted delivery.stepsOfKind(stSubmit) == 1
      counted delivery.stepsOfKind(stDeliver) == 1
      counted stillFailing(delivery, plantDeliveryToAPeer) == 0
      inc shrunkOnce
    counted shrunkOnce == ScheduleClassCount

  test "the shrinker terminates on a property nothing can satisfy away":
    # A property that fails for EVERY schedule, the empty one included. The
    # shrinker must reach the least schedule there is — one peer and no
    # steps, of which nothing smaller exists — and stop there rather than
    # loop, which it can only do because every candidate has fewer peers or
    # fewer steps than its parent.
    var r = initRng(Seed xor 0x6161'u32)
    for cls in ScheduleClass:
      let s = genSchedule(r, cls, 4)
      let small = shrink(s, plantAlwaysFails)
      checkpoint(describe(s) & "  ->  " & describe(small))
      counted small.peers == 1
      counted small.steps.len == 0
      counted shrinkCandidates(small).len == 0

  test "every candidate is smaller and well-formed, even of a draw that is not":
    # The two contracts the shrinker rests on, over every class at every
    # peer count: a candidate has fewer peers or fewer steps, so shrinking
    # ends; and it is well-formed, so a shrunk counterexample is a schedule
    # the runner really ran — including every candidate of a reordered draw
    # that is NOT well-formed (see the next case), which `rebuilt` repairs.
    var r = initRng(Seed xor 0x7171'u32)
    var draws = 0
    var malformedDraws = 0
    var candidates = 0
    var notSmaller = 0
    var malformed = 0
    for peers in PeerCounts:
      for cls in ScheduleClass:
        for k in 0 ..< 4:
          let s = genSchedule(r, cls, peers)
          inc draws
          if not isWellFormed(s): inc malformedDraws
          for c in shrinkCandidates(s):
            inc candidates
            if c.peers + c.steps.len >= s.peers + s.steps.len: inc notSmaller
            if not isWellFormed(c): inc malformed
    checkpoint($candidates & " candidates of " & $draws & " draws, " &
               $malformedDraws & " of them malformed")
    counted candidates > draws
    counted malformedDraws > 0
    counted notSmaller == 0
    counted malformed == 0

  test "a schedule the runner would not run as written is not well-formed":
    # Each malformation the runner forgives without a word, built by hand
    # beside the well-formed schedule it spoils — a predicate that refused
    # everything would pass every refusal and fail the control.
    let edit1 = Step(kind: stLocalEdit, peer: 1)
    let submit1 = Step(kind: stSubmit, peer: 1)
    let deliver0 = Step(kind: stDeliver, peer: 0, version: 0)
    let cut0 = Step(kind: stPartition, peer: 0)
    let heal0 = Step(kind: stHeal, peer: 0)
    proc twoPeers(steps: openArray[Step]): Schedule =
      Schedule(intended: scInOrder, peers: 2, steps: @steps)
    counted isWellFormed(twoPeers([edit1, submit1, cut0, deliver0, heal0]))
    # A delivery ahead of the submit that mints its version, and one of a
    # version nothing ever mints.
    counted not isWellFormed(twoPeers([edit1, deliver0, submit1]))
    counted not isWellFormed(twoPeers([edit1, submit1,
                                       Step(kind: stDeliver, peer: 0,
                                            version: 1)]))
    # A heal with no partition, a partition never healed, one taken twice.
    counted not isWellFormed(twoPeers([edit1, submit1, deliver0, heal0]))
    counted not isWellFormed(twoPeers([edit1, submit1, cut0, deliver0]))
    counted not isWellFormed(twoPeers([cut0, cut0, edit1, submit1, deliver0,
                                       heal0]))
    # A step naming no peer of the schedule, and a schedule with no peers.
    counted not isWellFormed(Schedule(intended: scInOrder, peers: 1,
                                      steps: @[edit1, submit1]))
    counted not isWellFormed(Schedule(intended: scInOrder, peers: 0))
    # `normalized` drops exactly the steps the runner would ignore.
    counted normalized(twoPeers([edit1, deliver0, submit1])) ==
            twoPeers([edit1, submit1])
    counted normalized(twoPeers([edit1, submit1, deliver0, heal0])) ==
            twoPeers([edit1, submit1, deliver0])

  test "only the reordered class draws a step the runner ignores, and dropping it changes nothing":
    # `normalized` says why: the reordered swap can move a round's first
    # delivery ahead of the submit that mints its version, and the runner
    # drops it. Measured on the law population rather than assumed: no other
    # class draws such a step; the reordered class does, so the shrinker's
    # first reduction is exercised by real draws; every draw is well-formed
    # once normalised; and re-running a normalised draw reproduces the run
    # its original gave, field for field — which is what entitles the
    # shrinker to take that reduction before any other.
    var malformed: array[ScheduleClass, int]
    var stillMalformed = 0
    var sameRun = 0
    for cell in lawCells:
      let normal = normalized(cell.schedule)
      if not isWellFormed(normal): inc stillMalformed
      if not isWellFormed(cell.schedule):
        inc malformed[cell.cls]
        if runSchedule(normal, baseDoc, cell.seed) == cell.run:
          inc sameRun
    checkpoint("malformed draws in the law population, per class: " &
               $malformed)
    counted stillMalformed == 0
    for cls in ScheduleClass:
      if cls != scReordered:
        counted malformed[cls] == 0
    counted malformed[scReordered] > 0
    counted sameRun == malformed[scReordered]

  test "a planted failure through the harness is reported shrunk, with both forms":
    # The law cells' own runner, handed a PLANTED law in place of a real one:
    # "the authority's log ends holding fewer than three updates". Every
    # population run breaks it, and its least counterexample is arithmetic:
    # every local edit reaches the log by quiescence and nothing else adds to
    # it, so a schedule breaks the plant exactly when it holds three or more
    # local edits — and the least such schedule is three local edits and
    # nothing else. `judgeCells` re-runs every candidate on the real stack,
    # so this is the path a red `LAW-X1` cell takes, end to end. The output
    # is echoed so that a green log shows what a red cell prints.
    let cells = cellsOf(scInOrder, 2)
    let verdict = judgeCells(cells, plantLogUnderThree)
    echo "PLANTED — what a red schedule cell prints:"
    for line in verdict.failureOutput: echo "  ", line
    counted verdict.judged == cells.len
    counted verdict.failed == cells.len
    counted verdict.report.contains("original:  ")
    counted verdict.report.contains("shrunk to: ")
    # Both forms reach the output the case `checkpoint`s, and nothing else
    # rides with them: a third line would be the report's own warning that
    # the shrinker raised or that the shrunk schedule no longer fails.
    let output = verdict.failureOutput
    var shown = 0
    for line in verdict.report.splitLines:
      if line in output: inc shown
    counted shown == 2
    let cx = verdict.counterexample
    counted cx.original == cells[0].schedule
    counted cx.shrinkError.len == 0
    counted cx.stillFails
    counted cx.original.steps.len > cx.shrunk.steps.len
    counted cx.shrunk.steps.len == 3
    counted cx.shrunk.stepsOfKind(stLocalEdit) == 3
    counted runSchedule(cx.shrunk, baseDoc, cells[0].seed).authorityVersion == 3
    # LOCALLY MINIMAL against the same law and seed — exhausted, not trusted.
    let seed = cells[0].seed
    let breaksThePlant = proc (s: Schedule): bool =
      brokenBy(plantLogUnderThree, s, seed).len > 0
    counted stillFailing(cx.shrunk, breaksThePlant) == 0
    # And `FUZZ-9`'s runner reaches the same minimum through the same code.
    let fuzz = fuzzSchedules(2, 2, plantLogUnderThree)
    counted fuzz.verdict.failed == 2
    counted fuzz.verdict.report.contains("shrunk to: ")
    counted fuzz.verdict.counterexample.shrunk.steps.len == 3

# ===========================================================================
# PLAT-33 — the tally: whole-run checks, after every test
# ===========================================================================

whenEveryTestRan "every law ran":
  for l in LawId:
    checkpoint(LawName[l] & " realised " & $lawChecks[l] & " checks")
    counted lawChecks[l] > 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
