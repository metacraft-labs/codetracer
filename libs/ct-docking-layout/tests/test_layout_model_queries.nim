## test_layout_model_queries.nim — what the layout model's vocabulary and tree
## queries answer, and the shares its collapse rules leave behind.
##
## Laws, each over a small layout built here or from the sample product:
##
##   * the vocabulary's two namespaces never overlap: `openProblem` refuses an
##     id of the CLOSED namespace even under an open grammar that accepts
##     every spelling, so `apply` refuses `cmdAddPane(id, fromOutside = true)`
##     for it by kind (`lpUnknownPane`) and `restoreLayoutDocument` refuses it
##     under the `contributedPane` key (`ldeBadContributedPane`); an open id
##     the grammar accepts is placed, saved under `contributedPane` and read
##     back;
##   * `visiblePaneIds` is the whole tree minus the non-active tabs of every
##     stack — whichever tab is active, the first included — and agrees with
##     `isVisible` on every placed pane; the `Layout` overload answers for the
##     tree alone, so a docked pane is never visible, revealed or not;
##   * a row or column left with one child is replaced by it, and the survivor
##     takes the collapsed container's share, so every share of the parent is
##     unchanged — through `apply` and through `normaliseInPlace` alike;
##   * a stack's tabs share one region, so they are exempt from
##     renormalisation: removing, docking or moving out one tab leaves the
##     other tabs' weights exactly as they were, while a row's survivors are
##     rescaled to keep the row's total.
##
## (`cmdEqualize`'s reach is held by `test_layout_commands.nim`.)

import std/[json, options, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 71

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const Eps = 1e-9

# ---------------------------------------------------------------------------
# Readers. Plain procs that compute values; every assertion stays a `ck` in a
# test body.
# ---------------------------------------------------------------------------

proc near(a, b: seq[float]): bool =
  ## Element-wise equality within `Eps`.
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if abs(a[i] - b[i]) > Eps:
      return false
  true

proc childWeights(n: LayoutNode): seq[float] =
  ## The stored weights of `n`'s children, in order.
  for c in n.children:
    result.add c.weight

proc childShares(n: LayoutNode): seq[float] =
  ## The fraction of `n`'s axis each child takes: its effective weight over
  ## the children's total, as a renderer divides it.
  var total = 0.0
  for c in n.children:
    total += effectiveWeight(c)
  for c in n.children:
    result.add effectiveWeight(c) / total

proc idsOf(kinds: openArray[PaneKind]): seq[PaneId] =
  ## The sample product's panes as the core's ids, in order.
  for k in kinds:
    result.add paneId(k)

proc decodeError(doc: JsonNode;
                 vocab: PaneVocabulary): Option[LayoutDecodeErrorKind] =
  ## The kind `restoreLayoutDocument` refuses `doc` with, or `none` when it
  ## decodes.
  try:
    discard restoreLayoutDocument(doc, vocab)
  except LayoutDecodeError as e:
    return some(e.kind)
  none(LayoutDecodeErrorKind)

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

func everySpelling(id: string): string {.nimcall.} =
  ## An open grammar that accepts every non-empty spelling, the closed
  ## namespace's own included: only the closed check itself can then keep an
  ## outside id from being one of the product's panes.
  if id.len > 0: "" else: "an empty id"

let
  alpha = paneId("alpha")
  beta = paneId("beta")
  gamma = paneId("gamma")
  outsider = paneId("vendor.delta")
    ## Not closed, and accepted by the open grammar: an extension's pane.
  lenient = initPaneVocabulary([alpha, beta, gamma], everySpelling)

proc docWithSecond(key, spelling: string): JsonNode =
  ## A saved row of `alpha` and one more leaf, spelled `spelling` under `key`.
  result = %*{"version": LayoutShapeVersion,
              "layout": {"kind": "row", "children": [
                {"kind": "pane", "pane": "alpha"}, {"kind": "pane"}]},
              "docked": []}
  result["layout"]["children"][1][key] = %spelling

proc nestedStacks(): LayoutNode =
  ## Two stacks at different depths, one showing its second tab and one its
  ## first.
  column([
    stack([pane(paneState), pane(paneEventLog)], activeIndex = 1),
    row([pane(paneEditor),
         stack([pane(paneFlow), pane(paneSearch)], activeIndex = 0)])])

proc shareNotTotal(): Layout =
  ## A row whose share of its column (5) is not its children's total (2):
  ## the case where "the survivor takes the container's share" and "the
  ## survivor keeps its own rescaled weight" give different answers.
  initLayout(column([
    pane(paneDebugControls, weight = 1.0),
    row([pane(paneEditor, weight = 1.0), pane(paneState, weight = 1.0)],
        weight = 5.0)]))

proc weightedTabs(): Layout =
  ## A row whose middle region is a stack of tabs carrying explicit weights,
  ## as a pane moved or restored into a stack can, and a one-tab stack to
  ## move a tab into.
  initLayout(row([
    pane(paneEditor, weight = 2.0),
    stack([pane(paneState, weight = 1.0), pane(paneEventLog, weight = 1.0),
           pane(paneFlow, weight = 2.0)], weight = 1.0),
    stack([pane(paneSearch)], weight = 1.0)]))

# ---------------------------------------------------------------------------
# The vocabulary
# ---------------------------------------------------------------------------

suite "the vocabulary's closed and open namespaces never overlap":

  test "openProblem refuses a closed id although the open grammar accepts it":
    for id in [alpha, beta, gamma]:
      # The premise: the grammar alone would take the spelling.
      ck everySpelling($id) == ""
      ck lenient.openProblem(id).len > 0
      ck lenient.isClosed(id) and lenient.accepts(id)
    ck lenient.openProblem(outsider) == ""
    ck lenient.accepts(outsider) and not lenient.isClosed(outsider)
    ck lenient.openProblem(paneId("")).len > 0
    ck not lenient.accepts(paneId(""))

  test "apply refuses a closed id from outside by kind and places an open one":
    let l = initLayout(row([leaf(alpha, "A"), leaf(beta, "B")]))
    let claimed = apply(l, cmdAddPane(gamma, fromOutside = true), lenient)
    ck claimed.kind == loRefused and claimed.problem.kind == lpUnknownPane
    ck claimed.kind == loRefused and claimed.problem.id == some(gamma)
    # The product itself may place its own pane.
    let own = apply(l, cmdAddPane(gamma, "G"), lenient)
    ck own.kind == loApplied and own.layoutOr(l).tree.contains(gamma)
    # An outside id of the open namespace is placed, under its own key.
    let outside = apply(l, cmdAddPane(outsider, fromOutside = true), lenient)
    ck outside.kind == loApplied
    let saved = saveLayout(outside.layoutOr(l), lenient)["layout"]["children"]
    ck saved.len == 3
    ck saved[2]{"contributedPane"}.getStr == $outsider and
       not saved[2].hasKey("pane")
    ck saved[0]{"pane"}.getStr == $alpha

  test "a closed spelling under the contributedPane key is refused on restore":
    ck decodeError(docWithSecond("contributedPane", "beta"), lenient) ==
       some(ldeBadContributedPane)
    ck decodeError(docWithSecond("contributedPane", "gamma"), lenient) ==
       some(ldeBadContributedPane)
    # The mirror: an open id under the closed key is no product pane either.
    ck decodeError(docWithSecond("pane", $outsider), lenient) ==
       some(ldeUnknownPane)
    let back = restoreLayoutDocument(
      docWithSecond("contributedPane", $outsider), lenient)
    ck back.tree.allPaneIds == @[alpha, outsider]
    ck saveLayout(back, lenient)["layout"]["children"][1]{
      "contributedPane"}.getStr == $outsider

# ---------------------------------------------------------------------------
# Visibility
# ---------------------------------------------------------------------------

suite "visiblePaneIds is the tree minus every stack's non-active tabs":

  test "a stack shows exactly its active tab, whichever it is, the first too":
    let tabs = [paneState, paneEventLog, paneFlow]
    for active in 0 .. 2:
      let tree = row([pane(paneEditor),
                      stack([pane(tabs[0]), pane(tabs[1]), pane(tabs[2])],
                            activeIndex = active)])
      ck visiblePaneIds(tree) == idsOf([paneEditor, tabs[active]])
      ck allPaneIds(tree) ==
         idsOf([paneEditor, paneState, paneEventLog, paneFlow])
    # A stack at the root shows its active tab and nothing else.
    ck visiblePaneIds(stack([pane(paneState), pane(paneEventLog)])) ==
       idsOf([paneState])

  test "every stack of a nested tree shows its active tab; isVisible agrees":
    ck visiblePaneIds(defaultReplayLayout()) ==
       idsOf([paneDebugControls, paneEditor, paneCalltrace, paneState])
    ck visiblePaneIds(nestedStacks()) ==
       idsOf([paneEventLog, paneEditor, paneFlow])
    for tree in [defaultReplayLayout(), nestedStacks()]:
      let visible = visiblePaneIds(tree)
      var agreeing = 0
      for id in allPaneIds(tree):
        if tree.isVisible(id) == (id in visible):
          inc agreeing
      ck agreeing == allPaneIds(tree).len

  test "the Layout overload answers for the tree: a docked pane is not visible":
    let l = initLayout(
      row([pane(paneEditor), stack([pane(paneState), pane(paneEventLog)])]),
      @[DockedPane(id: paneId(paneShell), title: "Shell", edge: leBottom,
                   order: 0, revealed: true)])
    ck visiblePaneIds(l) == idsOf([paneEditor, paneState])
    ck paneId(paneShell) notin visiblePaneIds(l)
    ck allPaneIds(l) == idsOf([paneEditor, paneState, paneEventLog, paneShell])

# ---------------------------------------------------------------------------
# Collapse: the survivor's share
# ---------------------------------------------------------------------------

suite "a row or column left with one child hands its share to the survivor":

  test "removing or docking a pane leaves every share of the parent as it was":
    let l = shareNotTotal()
    for cmd in [cmdRemovePane(paneState), cmdDock(paneState, leBottom)]:
      let o = apply(l, cmd)
      ck o.kind == loApplied
      let after = o.layoutOr(l).tree
      ck after.kind == lnColumn and after.children.len == 2
      ck after.children[1].kind == lnPane and
         after.children[1].pane == paneEditor
      ck after.children[1].weight == 5.0
      ck near(childShares(after), childShares(l.tree))

  test "normaliseInPlace replaces a one-child container at its share":
    let tree = column([pane(paneDebugControls, weight = 1.0),
                       row([pane(paneEditor, weight = 2.0)], weight = 5.0)])
    let kept = normaliseInPlace(tree)
    ck kept
    ck tree.children.len == 2 and tree.children[1].kind == lnPane
    ck tree.children[1].pane == paneEditor and tree.children[1].weight == 5.0
    # A surviving CONTAINER takes the share the same way, and its own
    # children keep their weights: they are denominated in its units.
    let nested = column([
      pane(paneDebugControls, weight = 1.0),
      column([row([pane(paneEditor, weight = 1.0),
                   pane(paneState, weight = 3.0)], weight = 2.0)],
             weight = 5.0)])
    let keptNested = normaliseInPlace(nested)
    ck keptNested
    ck nested.children[1].kind == lnRow and nested.children[1].weight == 5.0
    ck childWeights(nested.children[1]) == @[1.0, 3.0]
    ck validate(initLayout(tree), {}).len == 0 and
       validate(initLayout(nested), {}).len == 0

# ---------------------------------------------------------------------------
# Collapse: a stack's tabs are exempt from renormalisation
# ---------------------------------------------------------------------------

suite "a stack's tabs keep their weights when one of them leaves":

  test "removing, docking or moving out a tab leaves the others' weights":
    let l = weightedTabs()
    for cmd in [cmdRemovePane(paneFlow), cmdDock(paneFlow, leBottom),
                cmdMoveTab(paneFlow, paneSearch, 0)]:
      let o = apply(l, cmd)
      ck o.kind == loApplied
      let after = o.layoutOr(l).tree
      let tabs = parentOf(after, after.find(paneState))
      ck not tabs.isNil and tabs.kind == lnStack
      ck childWeights(tabs) == @[1.0, 1.0]
      # The row around the stack divides exactly as before.
      ck childWeights(after) == childWeights(l.tree)

  test "a root stack, and the in-place removePane, keep the others' weights":
    let rootStack = initLayout(stack([pane(paneState, weight = 1.0),
                                      pane(paneEventLog, weight = 3.0),
                                      pane(paneFlow, weight = 2.0)]))
    let after =
      apply(rootStack, cmdRemovePane(paneFlow)).layoutOr(rootStack).tree
    ck after.kind == lnStack and childWeights(after) == @[1.0, 3.0]
    let inPlace = stack([pane(paneState, weight = 1.0),
                         pane(paneEventLog, weight = 3.0),
                         pane(paneFlow, weight = 2.0)])
    let removed = inPlace.removePane(paneFlow)
    ck removed and childWeights(inPlace) == @[1.0, 3.0]

  test "a row's survivors, unlike a stack's tabs, keep the row's total":
    let l = initLayout(row([pane(paneEditor, weight = 2.0),
                            pane(paneState, weight = 1.0),
                            pane(paneFlow, weight = 1.0)]))
    let after = apply(l, cmdRemovePane(paneFlow)).layoutOr(l).tree
    ck near(childWeights(after), @[8.0 / 3.0, 4.0 / 3.0])

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
