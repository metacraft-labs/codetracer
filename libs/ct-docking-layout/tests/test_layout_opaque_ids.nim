## test_layout_opaque_ids.nim — the docking-layout core is not closed over
## CodeTracer's pane catalogue.
##
## The core names a pane by an opaque `PaneId` its caller mints. This suite
## builds, edits, validates and round-trips layouts whose panes are ids no
## CodeTracer pane is spelled as ("alpha", "beta", "vendor/gamma", …), under a
## vocabulary of its own. A core whose nodes, commands or codec could only hold
## CodeTracer's built-in panes cannot run any of it.
##
## It imports the core modules and nothing of CodeTracer's ViewModel layer.
## There is nothing to stand in for: every value is built here, and the codec
## reads and writes in-memory JSON.

import std/[json, options, sets, unittest]
import ./assertion_tally

import ct_docking_layout/layout_model
import ct_docking_layout/layout_interaction

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 33

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

let
  alpha = paneId("alpha")
  beta = paneId("beta")
  delta = paneId("delta")
  gamma = paneId("vendor/gamma")
    ## An id in the vocabulary's OPEN namespace (written under its own key).

func vendorIdProblem(id: string): string {.nimcall.} =
  ## This suite's own grammar for open ids: `vendor/<word>`.
  if id.len > 7 and id[0 .. 6] == "vendor/": "" else: "not a vendor id"

let vocab = initPaneVocabulary([alpha, beta, delta], vendorIdProblem)

proc sample(): Layout =
  initLayout(row([leaf(alpha, "A", weight = 2.0),
                  column([leaf(beta, "B"), leaf(gamma, "G")])]))

suite "a layout of ids the core has never heard of":

  test "queries answer in the caller's ids":
    let l = sample()
    ck l.tree.allPaneIds == @[alpha, beta, gamma]
    ck l.tree.visiblePaneIds == @[alpha, beta, gamma]
    ck l.tree.contains(gamma) and not l.tree.contains(delta)
    ck l.placement(beta) == plPlaced and l.placement(delta) == plAbsent
    ck validate(l, vocab, [alpha, beta, gamma].toHashSet).len == 0
    ck $l.tree == "row(pane:alpha, column(pane:beta, pane:vendor/gamma))"

  test "commands take ids: add, split, dock, restore, remove":
    var l = sample()
    l = apply(l, cmdAddPane(delta, "D", after = some(alpha)), vocab).layoutOr(l)
    ck l.placement(delta) == plPlaced
    l = apply(l, cmdDock(beta, leLeft), vocab).layoutOr(l)
    ck l.placement(beta) == plDocked and l.docked[0].id == beta
    l = apply(l, cmdRestoreDocked(beta), vocab).layoutOr(l)
    ck l.placement(beta) == plPlaced
    let moved = apply(l, cmdSplitMove(alpha, gamma, saColumn, ssAfter), vocab)
    ck moved.kind == loApplied
    l = moved.layout
    let removed = apply(l, cmdRemovePane(delta), vocab)
    ck removed.kind == loApplied and removed.layout.placement(delta) == plAbsent

  test "a new id the vocabulary does not know is refused; an outside id must be open":
    let unknown = apply(sample(), cmdAddPane(paneId("omega")), vocab)
    ck unknown.kind == loRefused and unknown.problem.kind == lpUnknownPane
    # `delta` is one of this vocabulary's own ids, so an OUTSIDE request for
    # it is refused rather than placing it — the outside cannot claim it.
    let claimed = apply(sample(), cmdAddPane(delta, fromOutside = true), vocab)
    ck claimed.kind == loRefused and claimed.problem.kind == lpUnknownPane
    let outside = apply(sample(),
                        cmdAddPane(paneId("vendor/epsilon"), fromOutside = true),
                        vocab)
    ck outside.kind == loApplied

  test "a refusal names the caller's id":
    let o = apply(sample(), cmdActivateTab(delta), vocab)
    ck o.kind == loRefused
    ck o.problem.kind == lpPaneNotPlaced and o.problem.id == some(delta)

  test "duplicates and placed-and-docked are found by id":
    let dup = initLayout(row([leaf(alpha), leaf(alpha)]))
    var kinds: seq[LayoutProblemKind]
    for p in validate(dup, vocab, initHashSet[PaneId]()): kinds.add p.kind
    ck lpDuplicatePane in kinds
    let both = initLayout(row([leaf(alpha), leaf(beta)]),
                          @[DockedPane(id: beta, edge: leLeft, order: 0)])
    kinds.setLen 0
    for p in validate(both, vocab, initHashSet[PaneId]()): kinds.add p.kind
    ck lpPaneBothPlacedAndDocked in kinds

  test "an owned id that is nowhere is reported; an id outside the vocabulary too":
    var kinds: seq[LayoutProblemKind]
    for p in validate(sample(), vocab, [delta].toHashSet): kinds.add p.kind
    ck lpPaneNeitherPlacedNorDocked in kinds
    let stray = initLayout(row([leaf(alpha), leaf(paneId("omega"))]))
    kinds.setLen 0
    for p in validate(stray, vocab, initHashSet[PaneId]()): kinds.add p.kind
    ck lpUnknownPane in kinds

  test "the codec round-trips under the caller's vocabulary":
    let l = apply(sample(), cmdDock(alpha, leBottom), vocab).layoutOr(sample())
    let doc = saveLayout(l, vocab)
    # Docking `alpha` collapsed the root row onto its column (§2.4 rule 1).
    ck doc["layout"]["kind"].getStr == "column"
    ck doc["layout"]["children"][1]["contributedPane"].getStr == "vendor/gamma"
    ck doc["layout"]["children"][0]["pane"].getStr == "beta"
    ck doc["docked"][0]["pane"].getStr == "alpha"
    let back = restoreLayoutDocument(doc, vocab)
    ck equalTrees(back.tree, l.tree)
    ck back.docked.len == 1 and back.docked[0].id == alpha
    ck $saveLayout(back, vocab) == $doc

  test "the codec refuses an id its vocabulary does not know":
    var doc = saveLayout(sample(), vocab)
    doc["layout"]["children"][0]["pane"] = %"omega"
    var kind = ldeNotAnObject
    try:
      discard restoreLayoutDocument(doc, vocab)
    except LayoutDecodeError as e:
      kind = e.kind
    ck kind == ldeUnknownPane
    var bad = saveLayout(sample(), vocab)
    bad["layout"]["children"][1]["children"][1]["contributedPane"] = %"other/x"
    kind = ldeNotAnObject
    try:
      discard restoreLayoutDocument(bad, vocab)
    except LayoutDecodeError as e:
      kind = e.kind
    ck kind == ldeBadContributedPane

  test "a drag of a caller's id is a command over that id":
    let l = sample()
    let drag = beginDragTab(l, gamma)
    ck drag.isSome and drag.get.source == gamma
    let alphaPath = panePath(l, alpha).get
    let targets = dropTargetsFor(l, gamma,
                                 LayoutPointer(path: alphaPath, zone: dzRightEdge))
    ck targets.len >= 1
    let cmd = commandFor(l, gamma, targets[0])
    ck cmd.isSome and cmd.get.subjectId == gamma and
      cmd.get.anchorId == some(alpha)
    ck apply(l, cmd.get, vocab).kind == loApplied

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
