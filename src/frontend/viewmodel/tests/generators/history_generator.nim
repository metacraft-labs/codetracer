## history_generator.nim — PLAT-32's stream generator,
## `Editor-Model-Conformance-Suite.md` §4 applied to §3.6's `LAW-H*`.
##
## NOT-A-TEST-LANE-FILE: a generator, not a suite. It imports no `unittest` and
## asserts nothing; every assertion about what it produced lives in
## `../unit/test_editor_history_laws.nim` and
## `../unit/test_editor_history_examples.nim`.
##
## =========================================================================
## THE FOUR STREAM SHAPES, AND WHY `ssLocalOnly` IS ONE OF THEM
## =========================================================================
##
## PLAT-32's counted target names four: **local only**, **local plus remote**,
## **remote-heavy** and **fully interleaved**, and says what the first one is
## for — *"`local only` is the arm that must NOT discriminate, and its presence
## is what makes the other three evidence."* A suite that only ran the
## interleaved shape would be a suite in which every law is about remote edits;
## a suite that only ran the local one would be a single-writer history suite
## with a remote test bolted on, which is the shape this milestone exists to
## avoid.
##
## =========================================================================
## §34 — THE POPULATION THIS MILESTONE IS MOST LIKELY TO SHIP BROKEN
## =========================================================================
##
## Seven milestones running, and the instance here is named in advance because
## it is the one that costs the most: **a stream in which no remote edit ever
## arrives while a local event is still on the branch.** Every law passes on
## such a stream — they pass *harder*, because `addMappingToBranch` is never
## called and `mapEvent` is never reached — and nothing about the verdict says
## the mapping code was not executed.
##
## Two measures are published for the suite to assert, and both are read back
## out of the built stream rather than taken from the label the constructor
## applied:
##
##   * `realisedShape` — `classifyStream` decides the shape from the
##     TRANSACTIONS' own annotations (`history.isRemote`, which is the function
##     the PRODUCT reads), never from `HistoryStream.intended`. §34's third
##     rule: *"the classifier must not be the constructor."*
##   * `interleavedRemotes` — how many remote steps arrive with at least one
##     local step already behind them. That is the count of remote changes that
##     have a local event to be mapped past, and it is **zero for `ssLocalOnly`
##     by construction and must be non-zero for all three others**. The suite
##     asserts it as an EQUALITY over the drawn population, not as "at least
##     one somewhere": §4b's *"a partial set is worse than an empty one, and
##     'at least one' will not catch it"*.
##
## =========================================================================
## `LAW-H4` GETS ITS OWN GENERATOR, BECAUSE THE CASE DOES NOT ARISE BY ACCIDENT
## =========================================================================
##
## The milestone is explicit: *"the stream generator deliberately emits a
## remote change that entirely deletes the range a local event touched, and the
## realised count of dropped events is asserted non-zero. The spec calls this
## clause 'easy to omit and impossible to notice'; a generator that never
## produces it makes that literally true."*
##
## `genDroppedStream` is that generator. It does not hope for a collision: the
## remote change's range is computed FROM the local event's inserted text, so
## the event maps entirely away every time, on every corpus class. The suite
## then asserts the realised drop count per class — which is the difference
## between §4b's "the population is non-empty" and §34's stronger claim that
## each draw realised the class it was drawn for.
##
## =========================================================================
## THE DOCUMENTS ARE THE UNICODE CORPUS, AND THE SELECTOR IS NOT RE-DERIVED
## =========================================================================
##
## `corpusClassIds` and `docsOneNumberPerClass` live in `async_generator.nim`
## because PLAT-29 needed them first. They are imported rather than written
## again: Verification-Harness-Traps §30a's *"the worst instance was a whole
## re-derived module"*, and a second spelling of "one window per corpus class,
## by class id rather than by index" is exactly the shape that lets a corpus
## which grows a tenth class arrive in one suite and be silently cut off at
## nine in the other.
##
## =========================================================================
## A SECOND POPULATION, BECAUSE EVERY LOCAL EDIT ABOVE IS AN INSERTION
## =========================================================================
##
## `genStream`'s local edits insert markers, and an insertion's inversion has
## no text to restore. `genTokenStream`, at the end of this file, edits a
## document seeded with unique tokens — local deletions, replacements and
## mixed groups, with remote edits before, between and after them — so that
## an undo which loses deleted text has a cell that sees it. Why, and how it
## is read back, is written out there.

import std/[options, strutils]

import ../../editor/change_set
import ../../editor/history
import ./async_generator
import ./change_generator

export change_generator
export history

type
  StreamShape* = enum
    ## §4.1's declared classes for this milestone. The order is the
    ## declaration order and every law runs against every one of them.
    ssLocalOnly
    ssLocalPlusRemote
    ssRemoteHeavy
    ssInterleaved

  StepKind* = enum
    stLocal
    stRemote
    stSelection

  StreamStep* = object
    ## One transaction, already expressed against the document that was there
    ## when it was built. **There is no `kind` field**: the step's kind is
    ## derived from its transaction's annotations by `stepKind`, so a
    ## classifier over a stream reads what the PRODUCT reads rather than a
    ## label the constructor attached (§34).
    tr*: Transaction
    docBefore*, docAfter*: string

  HistoryStream* = object
    docId*: string
    start*: string
    intended*: StreamShape
      ## What the constructor MEANT to build. Compared against
      ## `classifyStream`'s answer by the suite; never read by it.
    steps*: seq[StreamStep]

  RemoteSite* = enum
    ## Where a remote change sits relative to the local edit it must not
    ## disturb. The three "event shapes" of the counted target's
    ## *"6 delivery orders x 3 event shapes"* term.
    rsBefore    ## strictly before the local edit's range
    rsAtEdge    ## at exactly the local edit's start — the side-ambiguous case
    rsAfter     ## strictly after it

const
  StreamShapeCount* = ord(high(StreamShape)) - ord(low(StreamShape)) + 1
  RemoteSiteCount* = ord(high(RemoteSite)) - ord(low(RemoteSite)) + 1
    ## Derived from the enums. §10.4 rule 3: a sweep's multiplier must be an
    ## asserted cardinality, not a round number.

  StreamSteps* = 8
    ## How many transactions a generated stream holds. Chosen so that every
    ## shape below is REALISED at this length, which is a measurement and not
    ## an argument: `ssRemoteHeavy`'s pattern has a period of four and
    ## `ssInterleaved`'s a period of two, and at eight steps all four shapes
    ## come back from `classifyStream` as the shape they were drawn for, on all
    ## nine corpus classes. At a period of three for `ssRemoteHeavy` — the
    ## first spelling — that number was 0 of 9.

  MarkerA* = "<A>"
  MarkerB* = "<B>"
    ## What a local edit inserts. ASCII and bracketed, so a drop generator can
    ## compute the remote change's range from the marker's own length and a
    ## suite can say "the local edit is gone" by a `contains` that cannot be
    ## satisfied by the corpus text itself.

# ---------------------------------------------------------------------------
# Reading a step back
# ---------------------------------------------------------------------------

func stepKind*(s: StreamStep): StepKind =
  ## **DERIVED, NEVER STORED.** `isRemote` is `history.nim`'s own function —
  ## the one `record` branches on — so a stream classified through here is
  ## classified the way the product classifies it.
  if isRemote(s.tr): stRemote
  elif s.tr.changes.isIdentity: stSelection
  else: stLocal

func collapsedKinds*(s: HistoryStream): seq[StepKind] =
  ## The stream's kinds, with a local BURST collapsed to one entry.
  ##
  ## A local step is typed one byte at a time so that the coalescing path is
  ## exercised, and the bytes of one marker carry one timestamp. Every measure
  ## below is about EVENTS rather than about transactions, so every one of them
  ## reads this. It is derived from the transactions — `isRemote` and the
  ## `anTime` annotation, both of which the PRODUCT reads — and never from a
  ## label the constructor attached (§34).
  var lastTime = int64.low
  var lastKind = stSelection
  var first = true
  for st in s.steps:
    let k = st.stepKind
    if k == stLocal:
      let t = timeOf(st.tr)
      if not first and lastKind == stLocal and t == lastTime: continue
      lastTime = t
    lastKind = k
    first = false
    result.add k

func localSteps*(s: HistoryStream): int =
  for k in s.collapsedKinds:
    if k == stLocal: inc result

func remoteSteps*(s: HistoryStream): int =
  for k in s.collapsedKinds:
    if k == stRemote: inc result

func maxSameKindRun*(s: HistoryStream): int =
  var run = 0
  var prev = stSelection
  var first = true
  for k in s.collapsedKinds:
    if first or k != prev:
      run = 1
      first = false
    else:
      inc run
    prev = k
    if run > result: result = run

func interleavedRemotes*(s: HistoryStream): int =
  ## **THE MEASURE §34 IS ABOUT.** How many remote steps arrive with at least
  ## one local event already behind them — which is how many remote changes
  ## have a local event on the branch to be mapped past. Zero means `mapEvent`
  ## was never reached and every law about "undo mine, not theirs" was asserted
  ## over a stream with no theirs in it.
  var seenLocal = false
  for k in s.collapsedKinds:
    case k
    of stLocal: seenLocal = true
    of stRemote:
      if seenLocal: inc result
    of stSelection: discard

func classifyStream*(s: HistoryStream): StreamShape =
  ## What the stream IS, read back from its transactions.
  let local = s.localSteps
  let remote = s.remoteSteps
  if remote == 0: return ssLocalOnly
  if local > 0 and s.maxSameKindRun == 1: return ssInterleaved
  if remote >= 2 * local: return ssRemoteHeavy
  ssLocalPlusRemote

# ---------------------------------------------------------------------------
# Building transactions
# ---------------------------------------------------------------------------

proc localTransaction*(doc: string; fromPos, toPos: int; insert: string;
                       userEvent = ueInput; timeMs: int64 = 0;
                       selection = none(EditorSelection)): Transaction =
  transaction(changeSet(doc.len, fromPos, toPos, insert), selection, @[],
              @[Annotation(kind: anUserEvent, userEvent: userEvent),
                Annotation(kind: anTime, timeMs: timeMs)])

proc remoteTransaction*(doc: string; fromPos, toPos: int; insert: string;
                        peer = "peer-1"): Transaction =
  ## **THE REMOTE STREAM IS SYNTHETIC TRANSACTIONS, NOT PLAT-33's TRANSPORT**,
  ## and the milestone says why: *"deliberately, so this milestone's gate does
  ## not wait on the collaboration milestone that depends on it."* What makes a
  ## transaction remote is the annotation the collaboration layer already sets,
  ## so when the transport arrives it produces exactly this.
  transaction(changeSet(doc.len, fromPos, toPos, insert), none(EditorSelection),
              @[], @[Annotation(kind: anRemote, peer: peer)])

func markerSpans*(doc: string): seq[(int, int)] =
  ## Every `<A>n` / `<B>n` occurrence in `doc`, as half-open byte ranges.
  ##
  ## This exists so a generated position can be kept OUT of a marker. Without
  ## it a remote insertion drawn at a cluster boundary of the ORIGINAL window
  ## can land in the middle of a marker a previous step inserted, and the
  ## suite's oracle — *"the final document minus the markers of the undone
  ## events"* — stops being exact for a reason that has nothing to do with the
  ## history.
  var i = 0
  while i + 2 < doc.len:
    if doc[i] == '<' and (doc[i + 1] == 'A' or doc[i + 1] == 'B') and
       doc[i + 2] == '>':
      var j = i + 3
      while j < doc.len and doc[j] in {'0' .. '9'}: inc j
      result.add (i, j)
      i = j
    else:
      inc i

func safePosition*(doc: string; at: int): int =
  ## `at`, moved out of any marker it landed inside. A position at a marker's
  ## start or end is left alone: those are legitimate, and the at-edge case is
  ## the one `LAW-H6` is about.
  result = min(max(at, 0), doc.len)
  for (a, b) in markerSpans(doc):
    if result > a and result < b: return b

func insertedText*(cs: ChangeSet): string =
  ## Everything a change set inserts, concatenated. Used to read a local
  ## step's marker back out of its transaction rather than storing it beside
  ## the transaction, where the two could disagree.
  for r in changedRanges(cs, individual = true):
    result.add r.inserted

func localMarkers*(s: HistoryStream): seq[string] =
  ## The text each local EVENT inserted, oldest first — one entry per event,
  ## not one per transaction.
  ##
  ## A local step is typed one byte at a time inside the grouping window, so
  ## consecutive local transactions carrying the same timestamp are the bytes
  ## of one marker and belong to one event. **The grouping key read here is the
  ## TIMESTAMP the generator stamped, not a re-derivation of `history.mayGroup`**
  ## (§30): the suite asserts that the product produced exactly this many
  ## events, which is a claim about the product rather than a copy of it.
  var current = ""
  var currentTime = int64.low
  for st in s.steps:
    if st.stepKind != stLocal:
      continue
    let t = timeOf(st.tr)
    if t != currentTime:
      if current.len > 0: result.add current
      current = ""
      currentTime = t
    current.add insertedText(st.tr.changes)
  if current.len > 0: result.add current

func localEvents*(s: HistoryStream): int =
  ## How many EVENTS the local transactions are expected to produce.
  s.localMarkers.len

func remoteMarkers*(s: HistoryStream): seq[string] =
  for st in s.steps:
    if st.stepKind == stRemote: result.add insertedText(st.tr.changes)

proc clusterAt*(d: GenDoc; i: int): int =
  ## A cluster boundary of the generated document, by index, wrapped. Every
  ## position this generator uses is one of these — §4.2: *"a fuzzer over ASCII
  ## cannot produce the cluster boundary that is the interesting input."*
  d.boundaries[i mod d.boundaries.len]

# ---------------------------------------------------------------------------
# The four shapes
# ---------------------------------------------------------------------------

proc after0(tr: Transaction; doc: string): string = tr.changes.apply(doc)

proc kindPattern(shape: StreamShape; n: int): seq[StepKind] =
  ## The kind of each step, as a pattern rather than as a draw.
  ##
  ## **WRITTEN OUT AND NOT DRAWN**, which is what makes the suite's histogram
  ## an EQUALITY: the number of streams that realise a shape is the number
  ## drawn for it, and a constructor that produced the wrong shape some of the
  ## time would show up as an inequality rather than as a plausible spread
  ## (§34).
  result = @[]
  case shape
  of ssLocalOnly:
    for i in 0 ..< n: result.add stLocal
  of ssLocalPlusRemote:
    # A block of locals, then a block of remotes: the run length is > 1, so it
    # is not interleaved, and remote < 2 * local, so it is not remote-heavy.
    let locals = (n * 2) div 3
    for i in 0 ..< n:
      result.add(if i < locals: stLocal else: stRemote)
  of ssRemoteHeavy:
    # L R R R L R R R … — THREE remote changes per local edit.
    #
    # **THE PERIOD IS FOUR AND IT WAS MEASURED, NOT CHOSEN.** A period of
    # three (`L R R`) gives five remote steps to three local ones at
    # `StreamSteps = 8`, and `classifyStream` reads that back as
    # `ssLocalPlusRemote` because `5 >= 2 * 3` is false — so the shape
    # realised 0 of 9 on the first run, with every law green. That is §34's
    # defect in this generator's own constructor, caught by the per-class
    # equality rather than by any property. A period of four gives 2 local to
    # 6 remote, which the classifier agrees with.
    for i in 0 ..< n:
      result.add(if i mod 4 == 0: stLocal else: stRemote)
  of ssInterleaved:
    for i in 0 ..< n:
      result.add(if i mod 2 == 0: stLocal else: stRemote)

proc genStream*(d: GenDoc; r: var Rng; shape: StreamShape;
                n = StreamSteps): HistoryStream =
  ## A stream of `n` transactions over a window of a corpus document.
  ##
  ## Positions are cluster boundaries of that window and inserted text is
  ## whole clusters taken from the corpus, so nothing here can produce a
  ## boundary the store would refuse for a reason that is about the generator
  ## rather than about the law.
  result = HistoryStream(docId: d.id, start: d.text, intended: shape, steps: @[])
  var doc = d.text
  var t: int64 = 0
  var k = 0
  for kind in kindPattern(shape, n):
    # The window shrinks and grows as the stream runs, so every position is
    # taken modulo the CURRENT length rather than from the original boundary
    # list — a boundary of the first document is not a boundary of the fifth.
    let anchorIdx = r.rand(d.boundaries.len - 1)
    let at = safePosition(doc, clusterAt(d, anchorIdx))
    case kind
    of stLocal:
      t += NewGroupDelayMs * 2      # each local STEP is its own event
      let marker = MarkerA & $k
      # **A LOCAL STEP IS TYPED, ONE BYTE AT A TIME, INSIDE THE GROUPING
      # WINDOW.** Every byte is its own transaction and they all coalesce into
      # ONE event, so a generated stream exercises the coalescing path — which
      # it did not on the first run, and `LAW-H1`'s published killer (*"coalesce
      # two events without composing their inversions"*) came back MISDIRECTED
      # because the only cells that grouped were `LAW-H5`'s.
      #
      # The marker's bytes are inserted CONTIGUOUSLY, so the group's total
      # inserted text is exactly the marker and the suite's oracle — remove the
      # marker — is unchanged by the burst.
      for bi in 0 ..< marker.len:
        let pos = at + bi
        let caretAfter = caretSelection(pos + 1)
        let tr = localTransaction(doc, pos, pos, $marker[bi], ueInput, t,
                                  some(caretAfter))
        let after = tr.changes.apply(doc)
        result.steps.add StreamStep(tr: tr, docBefore: doc, docAfter: after)
        doc = after
    of stRemote:
      let tr = remoteTransaction(doc, at, at, MarkerB & $k)
      let after = tr.changes.apply(doc)
      result.steps.add StreamStep(tr: tr, docBefore: doc, docAfter: after)
      doc = after
    of stSelection:
      t += NewGroupDelayMs * 2
      let tr = transaction(identityChangeSet(doc.len), some(caretSelection(at)),
                           @[], @[Annotation(kind: anUserEvent,
                                             userEvent: ueSelect),
                                  Annotation(kind: anTime, timeMs: t)])
      result.steps.add StreamStep(tr: tr, docBefore: doc, docAfter: after0(tr, doc))
      doc = tr.changes.apply(doc)
    inc k

# ---------------------------------------------------------------------------
# `LAW-H4`'s own generator — the dropped event
# ---------------------------------------------------------------------------

proc genDroppedStream*(d: GenDoc; r: var Rng): HistoryStream =
  ## Two local events, then a remote change that **entirely deletes the range
  ## the top local event inserted**.
  ##
  ## The remote range is computed from the marker's own length rather than
  ## drawn, so the event maps entirely away on every corpus class rather than
  ## on the classes where a draw happened to line up. That is the whole
  ## difference between a generator for `LAW-H4` and a generator that occasionally
  ## produces `LAW-H4`.
  result = HistoryStream(docId: d.id, start: d.text, intended: ssLocalPlusRemote,
                         steps: @[])
  var doc = d.text
  let lower = clusterAt(d, r.rand(d.boundaries.len div 2))
  let first = localTransaction(doc, lower, lower, MarkerA, ueInput, 0)
  var after = first.changes.apply(doc)
  result.steps.add StreamStep(tr: first, docBefore: doc, docAfter: after)
  doc = after

  # The second local edit, above the first, at a position past it.
  # At least one byte PAST the first marker, so the byte the remote change
  # reaches beneath `MarkerB` is a byte of the document rather than a byte of
  # `MarkerA`.
  let upper = min(lower + MarkerA.len + 1 + (clusterAt(d, 3) mod 4), doc.len)
  let second = localTransaction(doc, upper, upper, MarkerB, ueInput,
                                NewGroupDelayMs * 4)
  after = second.changes.apply(doc)
  result.steps.add StreamStep(tr: second, docBefore: doc, docAfter: after)
  doc = after

  # **THE REMOTE CHANGE DELETES THE MARKER AND ONE BYTE BENEATH IT**, and the
  # extra byte is the whole reason `LAW-H4`'s published killer can land.
  #
  # A remote change confined to the text the top event INSERTED projects to the
  # IDENTITY in the coordinates below that event, so the mapping it leaves
  # behind is the identity and "inherit it" and "discard it" are the same
  # thing. The first spelling of this generator did exactly that, and the arm
  # that discards the mapping came back MISDIRECTED with every drop assertion
  # green. Reaching one byte past the marker makes the inherited mapping a real
  # deletion, which the event beneath must be rebased through.
  let kill = remoteTransaction(doc, upper - 1, upper + MarkerB.len, "")
  after = kill.changes.apply(doc)
  result.steps.add StreamStep(tr: kill, docBefore: doc, docAfter: after)

# ---------------------------------------------------------------------------
# The delivery-order family — 6 orders x 3 event shapes
# ---------------------------------------------------------------------------

type DeliveryOrder* = object
  ## One interleaving of two remote changes into a two-step local sequence.
  ## The six are every way of placing `R1` and `R2`, in order, among `L1` and
  ## `L2`, in order — `C(4,2) = 6`, which is a cardinality rather than a
  ## round number.
  id*: string
  slots*: seq[StepKind]

proc deliveryOrders*(): seq[DeliveryOrder] =
  ## Written out, and its length is compared against `C(4,2)` by the suite so
  ## a missing row is a red rather than a smaller sweep.
  result = @[]
  const names = ["RRLL", "RLRL", "RLLR", "LRRL", "LRLR", "LLRR"]
  for n in names:
    var slots: seq[StepKind] = @[]
    for c in n:
      slots.add(if c == 'R': stRemote else: stLocal)
    result.add DeliveryOrder(id: n, slots: slots)

proc remotePosition*(doc: string; localAt: int; site: RemoteSite;
                     width: int): int =
  ## Where a remote change lands relative to a local edit at `localAt`.
  case site
  of rsBefore: max(0, localAt - width)
  of rsAtEdge: localAt
  of rsAfter: min(doc.len, localAt + width)

# ---------------------------------------------------------------------------
# Running a stream
# ---------------------------------------------------------------------------

type StreamRun* = object
  ## The result of pushing a stream through a real `HistorySession`.
  session*: HistorySession
  droppedEvents*: int
    ## How many events `addMappingToBranch` removed. Measured as a fall in the
    ## branch's depth across a REMOTE step, which is the only step that can
    ## remove an event without popping one.
  mappedSteps*: int
    ## How many remote steps arrived with a non-empty done branch — the count
    ## of times `mapEvent` was actually reached.
  events*: int
    ## The branch depth at the end. Compared by the suite against
    ## `localMarkers.len`, which is how many events the generator's own
    ## timestamps say there should be — an assertion about the PRODUCT's
    ## grouping rather than a copy of it.

proc runStream*(s: HistoryStream): StreamRun =
  ## No mocks: a real document, real change sets, real inversions.
  result.session = initSession(s.start)
  for st in s.steps:
    let before = result.session.history.done.len
    let hadEvents = before > 0
    result.session.applyTransaction(st.tr)
    if st.stepKind == stRemote:
      if hadEvents: inc result.mappedSteps
      let fall = before - result.session.history.done.len
      if fall > 0: result.droppedEvents += fall
  result.events = result.session.history.undoDepth

func visitedDocuments*(run: StreamRun): seq[string] =
  run.session.visited

func describe*(s: HistoryStream): string =
  var kinds = ""
  for k in s.collapsedKinds:
    kinds.add(case k
              of stLocal: "L"
              of stRemote: "R"
              of stSelection: "S")
  s.docId & " " & $s.intended & " [" & kinds & "] interleaved=" &
    $s.interleavedRemotes

proc streamDocs*(seed: uint32): seq[GenDoc] =
  ## One generated document per corpus class, in class order — imported, not
  ## re-derived. See the header.
  docsOneNumberPerClass(seed)

proc streamCorpusClassCount*(): int =
  corpusClassIds().len

# ===========================================================================
# THE SECOND POPULATION — local deletions, replacements and mixed groups
# ===========================================================================
#
# Every local edit `genStream` builds INSERTS a marker, and the suite's oracle
# removes the marker again. That grades half of what an undo history does. The
# inversion of an insertion is a deletion, and it needs no text; the inversion
# of a DELETION has to put back the bytes the edit removed, and the history
# only has those bytes because it read them out of the document when it
# recorded the event. A history that keeps the extent of a local edit and drops
# the text it deleted passes every cell of the marker population, and that was
# measured rather than argued: with `history.record` filing each event with
# its inverted sections' spans and none of their text, all 49 cases of the law
# suite and all 59 of the example suite stayed green (codetracer 67e14451a).
# The redo path does not rescue it — undoing an insertion IS a deletion —
# because a redo event is made by `recordStep`, and the mutation is in
# `record`.
#
# So this population edits a document SEEDED WITH UNIQUE TOKENS:
#
#   * a DELETION removes one whole token;
#   * a REPLACEMENT swaps one token for a fresh unique token;
#   * a MIXED GROUP does both inside one grouping window — it deletes a token
#     and then replaces the token that now starts where the deleted one was, two
#     transactions the history must coalesce into ONE event whose inversion is
#     the composition of both.
#
# Remote edits insert unique tokens of their own BEFORE, BETWEEN and AFTER the
# tokens the local events own, never inside a token and never touching a token
# a local event owns. Where an undo puts text back is then never a question of
# which side of somebody else's insertion it lands on — that question is
# `LAW-H6`'s, and it is asserted as a position over a case built for it.
#
# The suite's oracle over this population is token surgery: a deleted token
# goes back between the two neighbours it had when it was deleted, and a
# replacement's fresh token is swapped back for the old one. `find` and
# slicing, over the strings recorded here, and nothing from the model.
#
# The constructor's own labels (`TokenStream.drawn`, `TokenStream.sites`) are
# what it MEANT. The suite compares them with what the transactions say they
# did (`tokenEventKinds`, `tokenRemoteSites`) and checks the recorded surgery
# against the bytes each transaction removed (`tokenEditMismatches`).

type
  TokenEditKind* = enum
    ## The declared classes of the second population. Every one is drawn on
    ## every corpus class.
    tekDeletion      ## one whole token removed
    tekReplacement   ## one token swapped for a fresh unique token
    tekMixed         ## a deletion and a replacement inside one grouping window

  TokenSite* = enum
    ## Where a remote edit lands relative to the regions the local events
    ## already on the branch own.
    tsBefore    ## before every one of them
    tsBetween   ## after one and before another
    tsAfter     ## after every one of them

  TokenEdit* = object
    ## One local transaction's token surgery, recorded for the oracle.
    token*: string
      ## The token the transaction removed, or swapped out.
    fresh*: string
      ## The token it swapped in; "" for a deletion.
    left*, right*: string
      ## A deletion's neighbours when it was made — both tokens, so the
      ## oracle can find where the deleted token goes back by `find`.

  TokenEvent* = object
    ## One local EVENT: one transaction, or two for a mixed group.
    edits*: seq[TokenEdit]

  TokenStream* = object
    stream*: HistoryStream
      ## The transactions: a selection-only one that selects the event's
      ## first token, then the event's edits, and the remote edits between
      ## events.
    drawn*: TokenEditKind
      ## What the constructor MEANT every event to be. Compared with
      ## `tokenEventKinds`; never read by the oracle.
    seeded*: seq[string]
      ## The tokens the document was seeded with, in document order.
    events*: seq[TokenEvent]
      ## Oldest first.
    remotes*: seq[string]
      ## The tokens remote edits inserted, oldest first.
    sites*: seq[TokenSite]
      ## Where the constructor MEANT each remote edit to land. Compared with
      ## `tokenRemoteSites`.

const
  TokenEditKindCount* = ord(high(TokenEditKind)) - ord(low(TokenEditKind)) + 1
  TokenSiteCount* = ord(high(TokenSite)) - ord(low(TokenSite)) + 1
    ## Derived from the enums, like `StreamShapeCount`, and asserted by the
    ## suite as cardinalities.
  TokenEvents* = TokenSiteCount + 1
    ## Local events per token stream: one more than there are sites, because
    ## the interleaved arm puts a remote edit after every local event but the
    ## first and `TokenSiteOrder` lands one on each site. A DERIVATION and not
    ## a literal, as `GroupingKinds` is: the mutation harness refuses a needle
    ## that contains a declared count's value, and an existing arm's needle
    ## already holds the digit a literal here would be.
  TokenSlotStride = 4
    ## Seeded tokens per SLOT. The event that takes a slot owns its first two
    ## tokens (a mixed group needs a pair) and nothing owns the other two, so
    ## between any two owned regions there is a token boundary that touches
    ## neither — the boundary a remote edit lands on BETWEEN them. At a stride
    ## of three the two regions of adjacent slots are separated by one token
    ## whose two edges both touch an owned token, and "between" has nowhere to
    ## land.
  SeedTokens = TokenSlotStride * TokenEvents + 1
    ## The tokens a stream's document is seeded with. The `+ 1` is token 0,
    ## the left neighbour of slot 0's first token.
  TokenGuardOpen = "{<}"
  TokenGuardClose = "{>}"
    ## The run of seeded tokens is bracketed by two tokens nothing edits, so
    ## the first and the last seeded token have a TOKEN on either side.
  TokenShapes* = [ssLocalOnly, ssInterleaved]
    ## The two stream shapes this population is drawn in. `ssLocalOnly` is the
    ## arm on which the published form of `LAW-H1` — *the document is one the
    ## stream visited* — is exact; `ssInterleaved` has a remote edit after
    ## every local event but the first.
  TokenSiteOrder = [tsBetween, tsBefore, tsAfter]
    ## The site of the k-th remote edit of a stream, WRITTEN OUT rather than
    ## drawn, so every interleaved stream lands one remote edit on each site
    ## and the suite asserts the per-site count as an equality. `tsBetween`
    ## goes first because the first remote edit follows the SECOND local
    ## event, which is the first point at which two owned regions exist.

func seedToken(i: int; cluster: string): string =
  "{s" & $i & ":" & cluster & "}"

func freshToken(k: int; cluster: string): string =
  "{n" & $k & ":" & cluster & "}"

func remoteToken(k: int): string =
  "{r" & $k & "}"

proc tokenCluster(d: GenDoc; i: int): string =
  ## The `i`-th grapheme cluster of the class window, wrapped. A local token
  ## carries one, so the bytes a deletion removes are that class's own text —
  ## a ZWJ sequence, a regional-indicator pair, an ill-formed byte — rather
  ## than ASCII.
  let n = d.boundaries.len - 1
  if n <= 0: return ""
  let k = i mod n
  d.text[d.boundaries[k] ..< d.boundaries[k + 1]]

proc freshTokenFor(d: GenDoc; k: int): string =
  ## The `k`-th fresh token a stream over `d` swaps in: unique by `k`, and
  ## carrying the class cluster that follows the seeded tokens' own.
  freshToken(k, tokenCluster(d, SeedTokens + k))

func slotFirst(slot: int): int =
  ## The index of the first seeded token slot `slot` owns.
  1 + TokenSlotStride * slot

proc spanOf(doc, token: string): (int, int) =
  let at = doc.find(token)
  if at < 0:
    raise newException(ValueError,
      "token population: " & token & " is not in the document")
  (at, at + token.len)

func siteOf(pos: int; anchors: seq[int]): TokenSite =
  ## Where `pos` sits relative to the owned regions, each given by the start
  ## of a token inside it. **THE ONE PREDICATE**: the constructor aims with it
  ## and `tokenRemoteSites` reads back with it, so the two cannot disagree
  ## about what "between" means. A remote position never touches an owned
  ## token, so it is never EQUAL to an anchor and the comparisons are strict.
  if anchors.len == 0: return tsBefore
  var lo = anchors[0]
  var hi = anchors[0]
  for a in anchors:
    lo = min(lo, a)
    hi = max(hi, a)
  if pos < lo: tsBefore
  elif pos > hi: tsAfter
  else: tsBetween

proc eventAnchors(doc: string; events: openArray[TokenEvent]): seq[int] =
  ## The start, in `doc`, of every token that marks a region a local event
  ## owns: each replacement's fresh token and each deletion's right
  ## neighbour, wherever it is still in the document. (A mixed group's
  ## deletion names the token its own replacement then swapped out; that one
  ## is gone, and the fresh token stands in the same place.)
  for ev in events:
    for e in ev.edits:
      for tok in [e.fresh, e.right]:
        if tok.len > 0:
          let at = doc.find(tok)
          if at >= 0: result.add at

proc safeRemotePositions(doc: string; present, owned: seq[string]): seq[int] =
  ## Every grapheme-cluster boundary of `doc` that is inside no token and is
  ## not an edge of a token a local event owns. A deletion's collapse point is
  ## the left edge of its right neighbour, which the event owns, so it is
  ## excluded by the same rule.
  var spans: seq[(int, int)] = @[]
  for tok in present:
    let at = doc.find(tok)
    if at >= 0: spans.add (at, at + tok.len)
  var edges: seq[int] = @[]
  for tok in owned:
    let at = doc.find(tok)
    if at >= 0:
      edges.add at
      edges.add at + tok.len
  for p in clusterBoundaries(doc):
    var ok = p notin edges
    for (a, b) in spans:
      if p > a and p < b: ok = false
    if ok: result.add p

proc addTokenEdit(s: var HistoryStream; doc: var string; tr: Transaction) =
  let after = tr.changes.apply(doc)
  s.steps.add StreamStep(tr: tr, docBefore: doc, docAfter: after)
  doc = after

proc deleteToken(s: var HistoryStream; doc: var string; x: string;
                 present: seq[string]; userEvent: UserEvent;
                 timeMs: int64): TokenEdit =
  ## Remove `x` whole, recording the tokens on either side of it.
  let (a, b) = spanOf(doc, x)
  var left = ""
  var right = ""
  for tok in present:
    if tok == x: continue
    let at = doc.find(tok)
    if at < 0: continue
    if at + tok.len == a: left = tok
    if at == b: right = tok
  if left.len == 0 or right.len == 0:
    raise newException(ValueError,
      "token population: " & x & " does not have a token on both sides")
  addTokenEdit(s, doc, localTransaction(doc, a, b, "", userEvent, timeMs,
                                        some(caretSelection(a))))
  TokenEdit(token: x, fresh: "", left: left, right: right)

proc replaceToken(s: var HistoryStream; doc: var string; y, fresh: string;
                  userEvent: UserEvent; timeMs: int64): TokenEdit =
  ## Swap `y` for `fresh`, with the caret left after the fresh token.
  let (a, b) = spanOf(doc, y)
  addTokenEdit(s, doc, localTransaction(doc, a, b, fresh, userEvent, timeMs,
                                        some(caretSelection(a + fresh.len))))
  TokenEdit(token: y, fresh: fresh)

proc tokenPattern(shape: StreamShape): seq[StepKind] =
  ## `L L R L R L R` for `ssInterleaved`, `L L L L` for `ssLocalOnly` —
  ## written out, not drawn, like `kindPattern`.
  for e in 0 ..< TokenEvents:
    result.add stLocal
    if shape == ssInterleaved and e > 0: result.add stRemote

proc genTokenStream*(d: GenDoc; r: var Rng; kind: TokenEditKind;
                     shape: StreamShape): TokenStream =
  ## A stream of `TokenEvents` local events of `kind` over a window of a
  ## corpus document seeded with unique tokens, with remote edits between
  ## them when `shape` is `ssInterleaved`.
  ##
  ## Which slot each event takes is drawn, and so is where the run of seeded
  ## tokens is cut into the window and where in its site a remote edit lands;
  ## the event kinds and the remote sites are written out.
  if shape notin TokenShapes:
    raise newException(ValueError,
      "token population: no token stream of shape " & $shape)
  var seeded: seq[string] = @[]
  for i in 0 ..< SeedTokens:
    seeded.add seedToken(i, tokenCluster(d, i))
  var run = TokenGuardOpen
  for tok in seeded: run.add tok
  run.add TokenGuardClose
  let cut = d.boundaries[r.rand(d.boundaries.len - 1)]
  let start = d.text[0 ..< cut] & run & d.text[cut ..< d.text.len]
  result = TokenStream(
    stream: HistoryStream(docId: d.id, start: start, intended: shape,
                          steps: @[]),
    drawn: kind, seeded: seeded, events: @[], remotes: @[], sites: @[])

  var doc = start
  var present = @[TokenGuardOpen, TokenGuardClose] & seeded
  var owned: seq[string] = @[]
  for slot in 0 ..< TokenEvents:
    owned.add seeded[slotFirst(slot)]
    owned.add seeded[slotFirst(slot) + 1]
  var order: seq[int] = @[]
  for slot in 0 ..< TokenEvents: order.add slot
  for i in countdown(order.high, 1):
    # The draw is taken BEFORE the swap, never inside it: the JS backend
    # evaluates a `swap` argument's location once to read and once to write,
    # so `swap(order[i], order[r.rand(i)])` draws twice there and hands back a
    # sequence with a slot repeated and a slot missing, while C still shuffles.
    let j = r.rand(i)
    swap(order[i], order[j])

  var t: int64 = 0
  var events = 0
  var freshCount = 0
  for step in tokenPattern(shape):
    case step
    of stLocal:
      let x = seeded[slotFirst(order[events])]
      let y = seeded[slotFirst(order[events]) + 1]
      # The event's first token is SELECTED, so the selection the event
      # records BEFORE it is a range the oracle can find again by `find`, and
      # one that no edit of the event leaves behind. A caret at the token's
      # start would not do: a deletion leaves exactly that caret and a mixed
      # group's second half starts from it, so "before" and "after" would be
      # one value and an undo restoring the wrong one could not be seen.
      t += NewGroupDelayMs * 2
      let (xAt, xEnd) = spanOf(doc, x)
      result.stream.steps.add StreamStep(
        tr: transaction(identityChangeSet(doc.len),
                        some(singleSelection(xAt, xEnd)),
                        @[],
                        @[Annotation(kind: anUserEvent, userEvent: ueSelect),
                          Annotation(kind: anTime, timeMs: t)]),
        docBefore: doc, docAfter: doc)
      # Every transaction of one event carries ONE timestamp, which is also
      # how `localMarkers` and `tokenEventKinds` read events back.
      t += 1
      var ev = TokenEvent(edits: @[])
      case kind
      of tekDeletion:
        ev.edits.add deleteToken(result.stream, doc, x, present, ueDelete, t)
      of tekReplacement:
        let fresh = freshTokenFor(d, freshCount)
        inc freshCount
        ev.edits.add replaceToken(result.stream, doc, x, fresh, ueInput, t)
        present.add fresh
        owned.add fresh
      of tekMixed:
        # One user event for both halves: grouping joins only edits of the
        # same kind, and the deletion's collapse point is the left edge of
        # `y`, so the replacement is ADJACENT to the deletion's inversion.
        ev.edits.add deleteToken(result.stream, doc, x, present, ueInput, t)
        let fresh = freshTokenFor(d, freshCount)
        inc freshCount
        ev.edits.add replaceToken(result.stream, doc, y, fresh, ueInput, t)
        present.add fresh
        owned.add fresh
      result.events.add ev
      inc events
    of stRemote:
      let k = result.remotes.len
      let site = TokenSiteOrder[k mod TokenSiteOrder.len]
      let anchors = eventAnchors(doc, result.events)
      var candidates: seq[int] = @[]
      for p in safeRemotePositions(doc, present, owned):
        if siteOf(p, anchors) == site: candidates.add p
      if candidates.len == 0:
        raise newException(ValueError,
          "token population: no position " & $site & " the local events in " &
          d.id)
      let at = candidates[r.rand(candidates.len - 1)]
      let tok = remoteToken(k)
      addTokenEdit(result.stream, doc, remoteTransaction(doc, at, at, tok))
      result.remotes.add tok
      result.sites.add site
      present.add tok
    of stSelection:
      discard

# ---------------------------------------------------------------------------
# Reading the second population back
# ---------------------------------------------------------------------------

proc tokenEventKinds*(ts: TokenStream): seq[TokenEditKind] =
  ## The kind of every local EVENT, read back from its transactions' own
  ## change sets: one event per timestamp, as `localMarkers` reads them. A
  ## changed range that removes bytes and inserts none is a deletion, one
  ## that removes and inserts is a replacement, and an event holding both is a
  ## mixed group. A range that only inserts has no class here and RAISES —
  ## this population has no insertions, and one arriving is the population
  ## regressing to the one above.
  var removes = 0
  var swaps = 0
  var open = false
  var currentTime = int64.low
  template flush() =
    if removes > 0 and swaps > 0: result.add tekMixed
    elif removes > 0: result.add tekDeletion
    elif swaps > 0: result.add tekReplacement
    else:
      raise newException(ValueError,
        "token population: an event that changes nothing")
    removes = 0
    swaps = 0
  for st in ts.stream.steps:
    if st.stepKind != stLocal: continue
    let t = timeOf(st.tr)
    if open and t != currentTime: flush()
    open = true
    currentTime = t
    for rg in changedRanges(st.tr.changes, individual = true):
      if rg.toA == rg.fromA:
        raise newException(ValueError,
          "token population: a local INSERTION in " & ts.stream.docId)
      if rg.inserted.len == 0: inc removes
      else: inc swaps
  if open: flush()

proc tokenRemoteSites*(ts: TokenStream): seq[TokenSite] =
  ## Where every remote edit landed, read back from the remote transaction's
  ## own change set and the document it applied to, relative to the local
  ## events already behind it.
  var behind = 0
  var lastTime = int64.low
  for st in ts.stream.steps:
    case st.stepKind
    of stLocal:
      let t = timeOf(st.tr)
      if t != lastTime:
        inc behind
        lastTime = t
    of stRemote:
      var at = -1
      for rg in changedRanges(st.tr.changes):
        at = rg.fromA
        break
      if at < 0:
        # `siteOf` would read "no position" as BEFORE every owned region and
        # agree with a constructor that meant `tsBefore`.
        raise newException(ValueError,
          "token population: a remote transaction that changes nothing in " &
          ts.stream.docId)
      if behind > ts.events.len:
        raise newException(ValueError,
          "token population: more local events than were recorded")
      result.add siteOf(at, eventAnchors(st.docBefore,
                                         ts.events.toOpenArray(0, behind - 1)))
    of stSelection:
      discard

proc tokenEditMismatches*(ts: TokenStream): seq[string] =
  ## Every way the recorded surgery disagrees with the transactions it
  ## describes. The oracle reads the record, so the record is CHECKED against
  ## the bytes each transaction actually removed and inserted, and a deletion's
  ## neighbours against the document it was made in.
  var edits: seq[TokenEdit] = @[]
  for ev in ts.events:
    for e in ev.edits: edits.add e
  var i = 0
  for st in ts.stream.steps:
    if st.stepKind != stLocal: continue
    if i >= edits.len:
      result.add "a local transaction with no recorded edit"
      continue
    let e = edits[i]
    inc i
    var ranges = 0
    for rg in changedRanges(st.tr.changes, individual = true):
      inc ranges
      let removed = st.docBefore[rg.fromA ..< rg.toA]
      if removed != e.token:
        result.add "removed " & removed & ", recorded " & e.token
      if rg.inserted != e.fresh:
        result.add "inserted " & rg.inserted & ", recorded " & e.fresh
      if e.fresh.len == 0:
        let l = rg.fromA - e.left.len
        let rEnd = rg.toA + e.right.len
        if l < 0 or st.docBefore[l ..< rg.fromA] != e.left:
          result.add e.token & ": recorded left neighbour " & e.left &
            " is not on its left"
        if rEnd > st.docBefore.len or st.docBefore[rg.toA ..< rEnd] != e.right:
          result.add e.token & ": recorded right neighbour " & e.right &
            " is not on its right"
    if ranges != 1:
      result.add "a local transaction with " & $ranges & " changed ranges"
  if i != edits.len:
    result.add $(edits.len - i) & " recorded edit(s) with no transaction"

proc tokenCollisions*(ts: TokenStream): seq[string] =
  ## Every document of the stream in which a token occurs more than once, and
  ## every token the final document holds a number of times other than the
  ## one the stream implies: once for a token nothing removed, never for one a
  ## local event removed. A remote edit that landed INSIDE a token splits it,
  ## and shows up here as a token that is not there.
  var removed: seq[string] = @[]
  var fresh: seq[string] = @[]
  for ev in ts.events:
    for e in ev.edits:
      removed.add e.token
      if e.fresh.len > 0: fresh.add e.fresh
  if ts.seeded.len != SeedTokens:
    result.add $ts.seeded.len & " seeded tokens, expected " & $SeedTokens
  let all = @[TokenGuardOpen, TokenGuardClose] & ts.seeded & fresh & ts.remotes
  var docs = @[ts.stream.start]
  for st in ts.stream.steps: docs.add st.docAfter
  for doc in docs:
    for tok in all:
      if doc.count(tok) > 1:
        result.add tok & " occurs " & $doc.count(tok) & " times"
  let final = docs[^1]
  for tok in all:
    let want = if tok in removed: 0 else: 1
    if final.count(tok) != want:
      result.add tok & " occurs " & $final.count(tok) & " times in the final " &
        "document, expected " & $want

func describe*(ts: TokenStream): string =
  ts.stream.docId & " " & $ts.drawn & " x " & $ts.stream.intended & " " &
    $ts.events.len & " events, " & $ts.remotes.len & " remote"
