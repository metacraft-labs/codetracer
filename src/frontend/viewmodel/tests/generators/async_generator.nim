## async_generator.nim — PLAT-29's POPULATION: documents carrying SENTINEL-
## bracketed evidence regions, the four edit shapes the reconciliation laws are
## quantified over, and the oracle that says what should have happened.
##
## NOT-A-TEST-LANE-FILE: the population's constructor, its classifier and the
## reconciliation oracle. The assertions are in
## `../unit/test_editor_async_laws.nim`.
##
## =========================================================================
## THE ORACLE IS A SENTINEL RE-SCAN AND IT MUST NOT BE THE RECONCILER
## =========================================================================
##
## Verification-Harness-Traps §30a: *"a CORRECT re-derivation on one side of a
## differential test makes both sides agree and the test measure nothing"*, and
## no assertion about the ANSWER can see one — only a scan of the control's own
## body can.
##
## This milestone is the sharpest instance the campaign has had, because the
## thing under test is *"did this stale result get applied"* and the obvious
## oracle is a second copy of the staleness decision. So the oracle here is
## `string.find` and `==` over bytes:
##
##     ... prefix [[L1]]REGION[[R1]] gap [[L2]]REGION[[R2]] ...
##                       ^^^^^^ the evidence region
##
##   * both markers present -> the region still exists, and the bytes between
##     them are the region's current text;
##   * those bytes equal to the issue-time region -> the text under the
##     evidence did NOT change;
##   * a marker missing -> the region was destroyed.
##
## Nothing in `oracleSite` names a change set, a section, a side or `mapPos`.
## It could be written by somebody who had never read `change_set.nim`, and
## `test_editor_async_laws.nim` asserts that on its BODY with a forbidden-token
## list whose cardinality is asserted.
##
## =========================================================================
## THE EDIT RULE THAT MAKES THE ORACLE TOTAL
## =========================================================================
##
## Every edit this generator draws obeys exactly one of three shapes, and
## `witnessShape` re-reads the BUILT change set rather than trusting the
## constructor (§34's third rule: the classifier must not be the constructor):
##
##   1. `esOutside`  — entirely outside every `[[L..]] … [[R..]]` block;
##   2. `esInside`   — strictly inside one site's region, touching neither
##      marker;
##   3. `esDestroy`  — covering one site's whole block, so BOTH markers go
##      together.
##
## A partially cut marker would be a fourth state the oracle could not read,
## and it is excluded by construction rather than handled. `esNone` is the
## fourth member of the enum and is not an edit at all: it is the schedule
## saying *nothing happened between the request and its answer*, which is the
## arm that makes `roApplied` decidable.
##
## =========================================================================
## WHY THE SCHEDULE IS EXPLICIT RATHER THAN DRAWN
## =========================================================================
##
## Verification-Harness-Traps §34 in the form this milestone was warned about:
## *a generator that never produces a stale result, so reconciliation is never
## exercised.* A uniform draw over shapes would produce all three eventually
## and would give the suite no number to assert — "eventually" is the word that
## turns an equality into a non-emptiness test.
##
## So `schedule` is a declared cross product: every `(producer, shape)` pair,
## repeated. The suite asserts the REALISED per-cell counts against the
## SCHEDULED ones as equalities. A reconciler that silently classified
## everything as `roMapped` would fail twelve cells at once, and a generator
## that stopped producing one shape would fail the cells that shape feeds — the
## two failures are distinguishable, which is the whole reason the counts are
## equalities rather than `> 0`.
##
## =========================================================================
## THE INPUTS ARE VALUES, AND THEY SHRINK (§4.5)
## =========================================================================
##
## A red law cell prints its counterexample twice: as found, and reduced to a
## local minimum by asking the same law about smaller inputs. That needs every
## input a cell is quantified over to be a VALUE that replays without a PRNG:
## an `AsyncCase` (one result, one edit), an `AsyncStream` (FUZZ-5's
## interleaving) or a bare `AsyncDoc` (the edge inserts of `LAW-V5 SIDES`).
## The text an edit inserts is drawn once and carried in the value.
##
## A smaller input must still be one this file could have built — markers
## intact, every completion answering a request issued before it, every edit
## buildable on the text it lands on — so the reductions are few:
##
##   * a document loses one whole site block, which is the document an
##     `esDestroy` of that site leaves anyway;
##   * a stream loses a run of steps, and every dropped request's completion
##     goes with it;
##   * an edit's inserted text loses whole clusters, never part of one and
##     never the last one.
##
## The corpus text around the blocks is never cut: its sizes are the layout
## constants below, and a document that broke them is one `buildAsyncDoc`
## refuses. A case never changes its site, producer or shape — those are what
## its cell is about.

import std/[sequtils, strutils]

import ../../editor/change_set
import ../../editor/reconcile
import ./change_generator
import ./shrinking
import ../corpus/unicode_corpus

export change_generator
export reconcile
export shrinking

type
  EditShape* = enum
    ## What happened to a site between a request being issued and its answer
    ## arriving. Closed; the suite sweeps every member.
    esNone      ## nothing was applied — the `roApplied` arm
    esOutside   ## an edit that touched no site
    esInside    ## an edit strictly inside one site's region
    esDestroy   ## an edit that removed one site's whole block

  AsyncSite* = object
    ## One evidence region, bracketed by two sentinels.
    index*: int
    leftMarker*, rightMarker*: string
    regionText*: string
      ## The bytes between the markers AT THE MOMENT THE SITE WAS BUILT. The
      ## oracle compares against this and against nothing derived.

  AsyncDoc* = object
    id*: string
    text*: string
    sites*: seq[AsyncSite]

  SiteView* = object
    ## Where a site is in SOME document, found by re-scanning for its markers.
    present*: bool
    regionFrom*, regionTo*: int   ## the half-open evidence region
    blockFrom*, blockTo*: int     ## the whole `[[L..]] … [[R..]]` span
    text*: string                 ## the bytes between the markers

const
  SitesPerDoc* = 3
    ## Three and not one: a law quantified over a single site cannot tell an
    ## edit that missed THE site from an edit that missed EVERY site, and the
    ## `esOutside` arm is exactly the one that distinction is about.

  EditShapeCount* = ord(high(EditShape)) - ord(low(EditShape)) + 1
    ## Derived from the enum (Conformance Suite §10.4 rule 3).

  SiteClusters* = 2
    ## Clusters per region. TWO, because `esInside` needs a cluster boundary
    ## STRICTLY inside the region to edit at, and a one-cluster region has
    ## none — its only interior positions are inside a grapheme cluster, which
    ## is the one edit this campaign's whole storage layer exists to refuse.

  PrefixClusters* = 2
    ## Clusters before the first site. `esOutside` edits here, and a document
    ## whose first site started at byte 0 would leave `esOutside` with nowhere
    ## to go that was not also `esDestroy`.

  GapClusters* = 2
    ## Clusters between two sites, so `esDestroy` on one leaves the next
    ## intact and `esOutside` has somewhere to land between them.

func leftMarkerFor*(k: int): string = "[[L" & $k & "]]"
func rightMarkerFor*(k: int): string = "[[R" & $k & "]]"

func shapeName*(s: EditShape): string =
  ## Spelled once. A case name composed from `$s` would read `esDestroy`,
  ## which is a Nim identifier rather than a description of what happened.
  case s
  of esNone: "no edit"
  of esOutside: "an edit outside every site"
  of esInside: "an edit inside the region"
  of esDestroy: "the region deleted"

# ---------------------------------------------------------------------------
# THE ORACLE — `string.find` and `==`, and nothing else
# ---------------------------------------------------------------------------

proc oracleSite*(text: string; site: AsyncSite): SiteView =
  ## Where `site` is in `text`, by looking for its two markers.
  ##
  ## **THIS IS THE ORACLE.** It knows nothing about change sets, sections,
  ## sides or positions-that-moved; it re-reads the document that is in front
  ## of it and reports what it finds. That is what makes it evidence about the
  ## reconciler rather than a second call to it.
  ##
  ## Deliberately naive and deliberately slow: two whole-document scans per
  ## site per step. A faster version would have to remember where the markers
  ## used to be, and remembering where something used to be is the reconciler's
  ## job.
  let l = text.find(site.leftMarker)
  let r = text.find(site.rightMarker)
  if l < 0 or r < 0 or r < l:
    return SiteView(present: false)
  let regionFrom = l + site.leftMarker.len
  SiteView(present: true, regionFrom: regionFrom, regionTo: r,
           blockFrom: l, blockTo: r + site.rightMarker.len,
           text: text[regionFrom ..< r])

proc oracleShape*(before, after: string; site: AsyncSite): EditShape =
  ## What the ORACLE says happened to `site` between two documents.
  ##
  ## The classifier, and it is not the constructor: it reads two documents and
  ## reports, and `witnessShape` in the suite compares its verdict against the
  ## shape the schedule asked for. A generator that labelled its own output
  ## would make the label true by construction, which is §34's third rule and
  ## the defect `G3` performs in PLAT-28's harness.
  let b = oracleSite(before, site)
  let a = oracleSite(after, site)
  if not a.present: return esDestroy
  if not b.present: return esDestroy   # unreachable under the edit rule; see
                                       # the suite's totality case
  if a.text != b.text: return esInside
  if before == after: return esNone
  esOutside

proc expectedOutcome*(shape: EditShape; rule: StaleRule): ReconcileOutcome =
  ## What the reconciliation of a result issued before `shape` happened MUST
  ## be, given the producer's declared rule.
  ##
  ## This is the schedule's intent, derived from the DECLARED table and the
  ## oracle's shape — never from the reconciler. The two `srTextDerived` /
  ## `srAnchorLive` rows are the entire content of *"which one is a property of
  ## the producer"*, and they are the rows a reviewer disputes one at a time.
  case shape
  of esNone: roApplied
  of esOutside: roMapped
  of esInside:
    # The bytes under the evidence changed. A text-derived answer was computed
    # FROM those bytes and is now a guess; an anchored answer is about
    # something else and only needed somewhere to live.
    if rule == srTextDerived: roDropped else: roMapped
  of esDestroy: roDropped

# ---------------------------------------------------------------------------
# THE POPULATION
# ---------------------------------------------------------------------------

proc buildAsyncDoc*(d: GenDoc): AsyncDoc =
  ## One corpus window, with `SitesPerDoc` sentinel-bracketed regions spliced
  ## into it at cluster boundaries.
  ##
  ## Deterministic in `d` and nothing else: the window `d` already carries was
  ## drawn from the seed, and a second draw here would make two runs with the
  ## same seed disagree about which document they were.
  ##
  ## REFUSES rather than narrows. A window too small for the layout raises by
  ## name; silently packing the sites closer together would produce documents
  ## in which `esOutside` has nowhere to land and the arm would go on being
  ## counted while measuring nothing (§4b's partial sweep wearing the right
  ## label).
  let bs = d.boundaries
  let need = PrefixClusters + SitesPerDoc * (SiteClusters + GapClusters) + 1
  if bs.len < need:
    raise newException(ValueError,
      "async generator: document " & d.id & " offers " & $bs.len &
      " cluster boundaries, fewer than the " & $need &
      " a layout of " & $SitesPerDoc & " sites needs")

  var text = ""
  var sites: seq[AsyncSite] = @[]
  var at = 0          # boundary index into `bs`
  text.add d.text[bs[at] ..< bs[at + PrefixClusters]]
  at += PrefixClusters
  for k in 0 ..< SitesPerDoc:
    let regionText = d.text[bs[at] ..< bs[at + SiteClusters]]
    at += SiteClusters
    let site = AsyncSite(index: k,
                         leftMarker: leftMarkerFor(k),
                         rightMarker: rightMarkerFor(k),
                         regionText: regionText)
    text.add site.leftMarker
    text.add regionText
    text.add site.rightMarker
    sites.add site
    text.add d.text[bs[at] ..< bs[at + GapClusters]]
    at += GapClusters

  # UNIQUENESS IS ASSERTED, NOT ASSUMED. `find` reports the FIRST occurrence,
  # so a marker that also occurs in the corpus text would make the oracle
  # answer about the wrong bytes — and it would answer confidently.
  for s in sites:
    if text.count(s.leftMarker) != 1 or text.count(s.rightMarker) != 1:
      raise newException(ValueError,
        "async generator: marker " & s.leftMarker & "/" & s.rightMarker &
        " is not unique in document " & d.id &
        ". The oracle is `find`, and `find` answers about the first one.")
  AsyncDoc(id: d.id, text: text, sites: sites)

proc interiorBoundary*(doc: AsyncDoc; text: string; site: AsyncSite): int =
  ## A cluster boundary strictly inside `site`'s region in `text`, or -1.
  ##
  ## Re-segments the CURRENT region rather than remembering the issue-time
  ## offsets: after an `esOutside` edit the region has moved, and an offset
  ## remembered from before it is an offset into a document that is gone.
  let view = oracleSite(text, site)
  if not view.present: return -1
  let inner = text[view.regionFrom ..< view.regionTo]
  let bs = clusterBoundaries(inner)
  for b in bs:
    if b > 0 and b < inner.len:
      return view.regionFrom + b
  -1

const InsertingShapes* = {esOutside, esInside}
  ## The two shapes whose edit inserts text — and so the only two that draw.

proc realisable*(doc: AsyncDoc; text: string; site: AsyncSite;
                 shape: EditShape): bool =
  ## Whether an edit of `shape` against `site` can be built in `text` at all:
  ## `esInside` needs a cluster boundary strictly inside the region, and
  ## `esDestroy` needs the block to be there. `editWith` refuses, by name,
  ## exactly when this is false.
  case shape
  of esNone, esOutside: true
  of esInside: interiorBoundary(doc, text, site) >= 0
  of esDestroy: oracleSite(text, site).present

proc drawInsert*(shape: EditShape; r: var Rng): string =
  ## The text an edit of `shape` inserts: one whole corpus cluster for an
  ## inserting shape, and nothing — not even a draw — for the other two, so
  ## what an edit consumes from the stream depends on its shape alone.
  if shape in InsertingShapes: corpusClusters(r, 1) else: ""

proc editWith*(doc: AsyncDoc; text: string; site: AsyncSite;
               shape: EditShape; insert: string): ChangeSet =
  ## A change set over `text` realising `shape` against `site` and inserting
  ## `insert`: `editFor` with its one draw already made. Deterministic, which
  ## is what lets a case or a stream that carries its inserted text be
  ## replayed — by the suite, and by a shrinker asking about a smaller one.
  ##
  ## `esNone` is the identity, which is a change set like any other and NOT a
  ## special case in the caller: a schedule that branched on "is there an edit"
  ## would have one arm the reconciler never sees.
  case shape
  of esNone:
    identityChangeSet(text.len)
  of esOutside:
    # In the prefix, which is outside every block by construction. An INSERT
    # and not a delete, because a delete in the prefix would also be the only
    # thing that can produce `drCarriedDeleted`, and mixing the two would make
    # the `esOutside` cells depend on a draw.
    changeSet(text.len, 0, 0, insert)
  of esInside:
    let at = interiorBoundary(doc, text, site)
    if at < 0:
      raise newException(ValueError,
        "async generator: site " & $site.index & " of " & doc.id &
        " has no interior cluster boundary; `esInside` cannot be drawn " &
        "against it")
    changeSet(text.len, at, at, insert)
  of esDestroy:
    let view = oracleSite(text, site)
    if not view.present:
      raise newException(ValueError,
        "async generator: site " & $site.index & " of " & doc.id &
        " is already gone; `esDestroy` cannot be drawn against it")
    changeSet(text.len, view.blockFrom, view.blockTo, "")

proc editFor*(doc: AsyncDoc; text: string; site: AsyncSite;
              shape: EditShape; r: var Rng): ChangeSet =
  ## A change set over `text` realising `shape` against `site`, its inserted
  ## text drawn from `r`.
  ##
  ## An edit that cannot be built is refused BEFORE anything is drawn, as it
  ## was when this procedure built the change set itself: a caller that
  ## caught the refusal finds its stream where it left it.
  let insert = if realisable(doc, text, site, shape): drawInsert(shape, r)
               else: ""
  editWith(doc, text, site, shape, insert)

proc witnessShape*(before: string; cs: ChangeSet; site: AsyncSite): EditShape =
  ## The shape READ BACK off the built change set and the document it applies
  ## to — the second, independent classifier.
  ##
  ## `oracleShape` compares two DOCUMENTS; this one looks at the CHANGE SET's
  ## own changed ranges against the site's block. Two classifiers over two
  ## different inputs agreeing is evidence; one classifier consulted twice is
  ## not.
  let view = oracleSite(before, site)
  var touchedBlock = false
  var coversBlock = false
  var any = false
  for rng in cs.changedRanges(individual = true):
    any = true
    if not view.present: continue
    if rng.fromA <= view.blockFrom and rng.toA >= view.blockTo:
      coversBlock = true
    elif rng.fromA < view.blockTo and rng.toA > view.blockFrom:
      touchedBlock = true
  if not any: return esNone
  if coversBlock: return esDestroy
  if touchedBlock: return esInside
  esOutside

# ---------------------------------------------------------------------------
# THE SCHEDULE
# ---------------------------------------------------------------------------

type ScheduleStep* = object
  producer*: ProducerKind
  shape*: EditShape
  site*: int

proc schedule*(repeats = 1): seq[ScheduleStep] =
  ## Every `(producer, shape)` pair, `repeats` times, cycling the site.
  ##
  ## The cross product is WRITTEN OUT rather than drawn, so the per-cell
  ## expected count is `repeats` and the suite's histogram assertion is an
  ## EQUALITY. `esDestroy` cycles through the sites so no single run destroys
  ## the same site twice, which would raise from `editFor` rather than
  ## silently skipping.
  result = @[]
  var k = 0
  for rep in 0 ..< repeats:
    for p in ProducerKind:
      for s in EditShape:
        result.add ScheduleStep(producer: p, shape: s, site: k mod SitesPerDoc)
        inc k

func corpusClassIds*(): seq[string] =
  ## The distinct corpus classes, derived from `CorpusDocs`' own ids rather
  ## than written as `9`. §10.4 rule 3: a sweep's multiplier is an asserted
  ## cardinality.
  result = @[]
  for d in CorpusDocs:
    let cls = d.id.split('-')[0]
    if cls notin result: result.add cls

proc docsOneNumberPerClass*(seed: uint32): seq[GenDoc] =
  ## One generated document per corpus class, in class order.
  ##
  ## `genDocs` yields one window per corpus DOCUMENT (eighteen: a short and a
  ## long member of each class). The laws below are quantified over CLASSES,
  ## so taking the first window of each class is the population — and taking
  ## it by class id rather than by index means a corpus that grows a tenth
  ## class arrives here rather than being silently cut off at nine.
  let all = genDocs(seed)
  result = @[]
  for cls in corpusClassIds():
    for d in all:
      if d.id.split('-')[0] == cls:
        result.add d
        break

# ---------------------------------------------------------------------------
# ONE CASE AND ONE STREAM, AS VALUES
# ---------------------------------------------------------------------------

type
  AsyncCase* = object
    ## One issued-and-completed result: a producer asks about `site`, an edit
    ## of `shape` lands, the answer comes back and is reconciled. What the
    ## edit inserts is IN the value, so the case replays without a PRNG.
    doc*: AsyncDoc
    site*: int
      ## The site's `index` — its marker number — and not its position in
      ## `doc.sites`: a shrunk document holds fewer sites, and the ones left
      ## keep their numbers.
    producer*: ProducerKind
    shape*: EditShape
    insert*: string
      ## What an `esOutside` / `esInside` edit inserts; empty for the others.

  AsyncStepKind* = enum
    askIssue      ## a producer is handed the document as it is now
    askEdit       ## an edit lands
    askComplete   ## an earlier request's answer arrives and is reconciled

  AsyncStep* = object
    ## One event of an interleaving. Flat rather than a variant, so a
    ## shrinker copies and compares steps without a `case`.
    kind*: AsyncStepKind
    site*: int                ## issue, edit: the site's index
    producer*: ProducerKind   ## issue
    shape*: EditShape         ## edit: never `esNone`, which changes nothing
    insert*: string           ## edit: as `AsyncCase.insert`
    request*: int
      ## Issue: the id it mints. Complete: the id it answers. Named rather
      ## than "the oldest in flight", so a completion still answers its own
      ## request once the steps around it have been shrunk away.

  AsyncStream* = object
    ## FUZZ-5's input: a document and an interleaving of issues, edits and
    ## completions over it.
    doc*: AsyncDoc
    steps*: seq[AsyncStep]

func hasSite*(doc: AsyncDoc; index: int): bool =
  doc.sites.anyIt(it.index == index)

proc siteOf*(doc: AsyncDoc; index: int): AsyncSite =
  ## The site numbered `index`. Raises rather than answering about another
  ## one: a law asked about a site the document no longer holds has nothing
  ## to say about it.
  for s in doc.sites:
    if s.index == index: return s
  raise newException(ValueError,
    "async generator: document " & doc.id & " holds no site " & $index)

proc drawCase*(d: GenDoc; site: int; producer: ProducerKind;
               shape: EditShape; r: var Rng): AsyncCase =
  ## A case over the window `d`, against the `site`-th of its sites. Draws
  ## exactly what `editFor` draws against the freshly built document, so a
  ## cell that draws its cases up front consumes its stream as it did when
  ## each case drew in the middle of being run.
  let doc = buildAsyncDoc(d)
  let s = doc.sites[site]
  let insert = if realisable(doc, doc.text, s, shape): drawInsert(shape, r)
               else: ""
  AsyncCase(doc: doc, site: s.index, producer: producer, shape: shape,
            insert: insert)

proc drawInterleaving*(doc: AsyncDoc; r: var Rng; rounds: int): AsyncStream =
  ## FUZZ-5's stream over `doc`: `rounds` rounds, each an ISSUE, an EDIT and a
  ## COMPLETION in that order, each present or not by the round's number.
  ## WHICH events happen is arithmetic; what they are ABOUT — the site, the
  ## producer, the inserted text — is drawn, in this order, and that is the
  ## whole of what the stream consumes from `r`.
  result = AsyncStream(doc: doc, steps: @[])
  var live = doc.sites.mapIt(it.index)
  var inflight: seq[int] = @[]
  var nextRequest = 0
  for round in 0 ..< rounds:
    if live.len > 0 and round mod 3 != 2:
      let site = live[r.rand(live.len - 1)]
      let p = ProducerKind(r.rand(ProducerKindCount - 1))
      result.steps.add AsyncStep(kind: askIssue, site: site, producer: p,
                                 request: nextRequest)
      inflight.add nextRequest
      inc nextRequest
    if round mod 2 == 0 and live.len > 0:
      let site = live[r.rand(live.len - 1)]
      # THE STREAM DELIBERATELY DESTROYS. `G2` in PLAT-28's harness is the
      # arm for the mirror of this: a fuzz stream that stops deleting
      # around its anchors leaves the typed-fate half of the invariant
      # firing zero times, and the invariant becomes a statement about
      # arithmetic.
      let shape = if round mod 6 == 4: esDestroy
                  elif round mod 6 == 0: esInside
                  else: esOutside
      result.steps.add AsyncStep(kind: askEdit, site: site, shape: shape,
                                 insert: drawInsert(shape, r))
      if shape == esDestroy:
        live.keepItIf(it != site)
    if inflight.len > 0 and round mod 3 == 1:
      # The oldest request in flight is the one answered.
      result.steps.add AsyncStep(kind: askComplete, request: inflight[0])
      inflight.delete(0)

func prefix*(s: AsyncStream; steps: int): AsyncStream =
  ## The first `steps` steps. A stream in its own right: a completion only
  ## ever answers a request issued before it.
  AsyncStream(doc: s.doc, steps: s.steps[0 ..< min(steps, s.steps.len)])

# ---------------------------------------------------------------------------
# Shrinking — §4.5
# ---------------------------------------------------------------------------

func insertFits(shape: EditShape; insert: string): bool =
  ## An inserting shape carries text, and the other two carry none.
  (shape in InsertingShapes) == (insert.len > 0)

proc isValidDraw*(doc: AsyncDoc): bool =
  ## What `buildAsyncDoc` establishes and a shrunk document must keep: each
  ## site numbered once, its two markers present EXACTLY once — `find`
  ## answers about the first — and its own region between them. Exported, as
  ## the other two are, because the shrinkers' tests assert local minimality
  ## by exhausting the candidates rather than by trusting the loop.
  var seen: seq[int] = @[]
  for s in doc.sites:
    if s.index in seen or s.leftMarker != leftMarkerFor(s.index) or
       s.rightMarker != rightMarkerFor(s.index):
      return false
    seen.add s.index
    if doc.text.count(s.leftMarker) != 1 or doc.text.count(s.rightMarker) != 1:
      return false
    let view = oracleSite(doc.text, s)
    if not view.present or view.text != s.regionText:
      return false
  true

proc isValidDraw*(c: AsyncCase): bool =
  ## A case this file could have drawn: a valid document that holds the
  ## case's site, inserted text that fits the shape, and an edit that can be
  ## built.
  isValidDraw(c.doc) and c.doc.hasSite(c.site) and
    insertFits(c.shape, c.insert) and
    realisable(c.doc, c.doc.text, c.doc.siteOf(c.site), c.shape)

proc isValidDraw*(s: AsyncStream): bool =
  ## A stream this file could have drawn, decided by replaying its TEXT
  ## through `editWith` — no version and no reconciler, so validity stays the
  ## generator's business and never the model's. Every issue and edit is
  ## about a site still standing, every edit fits and can be built where it
  ## lands, and every completion answers a request issued earlier and not yet
  ## answered.
  if not isValidDraw(s.doc): return false
  var text = s.doc.text
  var minted, pending: seq[int]
  for st in s.steps:
    case st.kind
    of askIssue:
      if not s.doc.hasSite(st.site) or st.request in minted or
         not oracleSite(text, s.doc.siteOf(st.site)).present:
        return false
      minted.add st.request
      pending.add st.request
    of askEdit:
      if st.shape == esNone or not s.doc.hasSite(st.site) or
         not insertFits(st.shape, st.insert):
        return false
      let site = s.doc.siteOf(st.site)
      if not oracleSite(text, site).present or
         not realisable(s.doc, text, site, st.shape):
        return false
      text = editWith(s.doc, text, site, st.shape, st.insert).apply(text)
    of askComplete:
      let k = pending.find(st.request)
      if k < 0: return false
      pending.delete(k)
  true

proc clusterCount(s: string): int = clusterBoundaries(s).len - 1

proc firstClusters(s: string; n: int): string =
  ## The first `n` whole clusters of `s`. Never part of one: a shrunk input
  ## would otherwise be about a cluster the shrinker cut.
  let bs = clusterBoundaries(s)
  s[0 ..< bs[min(n, bs.len - 1)]]

proc shorterInserts(insert: string): seq[string] =
  ## Shorter texts to insert instead, fewest clusters first and never none:
  ## an inserting edit that inserted nothing would be the identity, which is
  ## another shape.
  result = @[]
  let n = clusterCount(insert)
  for target in [1, n div 2, n - 1]:
    if target >= 1 and target < n:
      let t = firstClusters(insert, target)
      if t notin result: result.add t

proc withoutSite*(doc: AsyncDoc; index: int): AsyncDoc =
  ## `doc` with site `index`'s whole block cut out: the document an
  ## `esDestroy` of it leaves, so a shrunk document is one the population
  ## reaches anyway. The other sites keep their markers and their numbers.
  let view = oracleSite(doc.text, doc.siteOf(index))
  AsyncDoc(id: doc.id,
           text: doc.text[0 ..< view.blockFrom] & doc.text[view.blockTo .. ^1],
           sites: doc.sites.filterIt(it.index != index))

proc shrinkCandidates*(doc: AsyncDoc): seq[AsyncDoc] =
  ## Smaller documents: one site block fewer, each site in turn.
  result = @[]
  for s in doc.sites:
    result.add doc.withoutSite(s.index)

proc shrinkCandidates*(c: AsyncCase): seq[AsyncCase] =
  ## Smaller cases of the SAME cell: another site dropped, then fewer
  ## clusters inserted. Each has fewer sites or fewer inserted clusters, and
  ## neither count falls forever.
  result = @[]
  for s in c.doc.sites:
    if s.index != c.site:
      var d = c
      d.doc = c.doc.withoutSite(s.index)
      result.add d
  for t in shorterInserts(c.insert):
    var d = c
    d.insert = t
    result.add d

proc dropSteps(s: AsyncStream; lo, hi: int): AsyncStream =
  ## `s` without steps `lo ..< hi`, and without the completion of any request
  ## issued among them: a completion with no request behind it is not a
  ## stream the model could be handed.
  var dropped: seq[int] = @[]
  for i in lo ..< hi:
    if s.steps[i].kind == askIssue: dropped.add s.steps[i].request
  result = AsyncStream(doc: s.doc, steps: @[])
  for i, st in s.steps:
    if i >= lo and i < hi: continue
    if st.kind == askComplete and st.request in dropped: continue
    result.steps.add st

func namesSite(s: AsyncStream; index: int): bool =
  s.steps.anyIt(it.kind != askComplete and it.site == index)

proc shrinkCandidates*(s: AsyncStream): seq[AsyncStream] =
  ## Smaller streams, largest reduction first: runs of steps dropped — all of
  ## them, then halves, quarters, down to single steps — then a site no step
  ## names, then one edit's inserted text cut to fewer clusters. Each is
  ## strictly smaller in steps + sites + inserted clusters, which cannot fall
  ## forever.
  result = @[]
  var size = s.steps.len
  while size >= 1:
    var lo = 0
    while lo < s.steps.len:
      result.add s.dropSteps(lo, min(lo + size, s.steps.len))
      lo += size
    size = size div 2
  for site in s.doc.sites:
    if not s.namesSite(site.index):
      result.add AsyncStream(doc: s.doc.withoutSite(site.index),
                             steps: s.steps)
  for i, st in s.steps:
    if st.kind == askEdit:
      for t in shorterInserts(st.insert):
        var d = s
        d.steps[i].insert = t
        result.add d

proc shrink*(doc: AsyncDoc; fails: proc (x: AsyncDoc): bool): AsyncDoc =
  ## A locally minimal failing document (`shrinking.greedyShrink`).
  greedyShrink[AsyncDoc](doc, shrinkCandidates, isValidDraw, fails)

proc shrink*(c: AsyncCase; fails: proc (x: AsyncCase): bool): AsyncCase =
  ## A locally minimal failing case of the same cell.
  greedyShrink[AsyncCase](c, shrinkCandidates, isValidDraw, fails)

proc shrink*(s: AsyncStream; fails: proc (x: AsyncStream): bool): AsyncStream =
  ## A locally minimal failing stream.
  greedyShrink[AsyncStream](s, shrinkCandidates, isValidDraw, fails)

proc insertText(insert: string): string =
  if insert.len == 0: ""
  else: " +" & $clusterCount(insert) & "cl/" & $insert.len & "B"

proc describe*(doc: AsyncDoc): string =
  ## A document, printed: its window, its length and the sites it holds.
  result = doc.id & "[" & $doc.text.len & "B] sites="
  result.add(if doc.sites.len == 0: "none"
             else: doc.sites.mapIt($it.index).join(","))

proc describe*(c: AsyncCase): string =
  ## A case, printed: the document, then the site, the producer and the edit.
  describe(c.doc) & " site=" & $c.site & " " & $c.producer & " " &
    $c.shape & insertText(c.insert)

proc describe(st: AsyncStep): string =
  case st.kind
  of askIssue:
    "issue#" & $st.request & "(site " & $st.site & ", " & $st.producer & ")"
  of askEdit: $st.shape & "(site " & $st.site & insertText(st.insert) & ")"
  of askComplete: "complete#" & $st.request

proc describe*(s: AsyncStream): string =
  ## A stream, printed: the document, then every step in order.
  result = describe(s.doc) & " " & $s.steps.len & " steps:"
  for st in s.steps:
    result.add " " & describe(st)
