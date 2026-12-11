## test_layout_codec_history.nim — the saved-layout codec's round trips and
## refusals, the one-line rendering of a `Layout`, and the history's
## `squashSince`.
##
## Laws, on layouts built from the sample product's panes:
##
##   * `saveLayout` writes every set field of a node and omits every unset
##     one, so a saved tree is the document a person would write by hand, and
##     `restoreLayoutDocument` gives back every node's `weight`;
##   * a leaf, or a docked entry, carrying both `pane` and `contributedPane`
##     is refused with `ldePaneAndContributedPane`; either key alone decodes;
##   * a document of every shape from 2 to `LayoutShapeVersion` keeps its
##     docked panes, read through `restoreLayoutDocument` (its `version` key)
##     or `restoreLayoutShape` (the shape the caller states);
##   * a saved zoom comes back only when its pane is placed in the decoded
##     tree: a zoom naming a docked or absent pane is dropped, and the
##     restored layout validates;
##   * `$` of a `Layout` names each docked pane with its edge and order, and
##     does not depend on `revealed`, which is not part of the layout;
##   * `squashSince` makes ONE entry of two or more entries since the mark,
##     and leaves the log alone with fewer, or with a mark the log has since
##     been undone past.

import std/[json, options, strutils, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 38

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc decodeFailure(doc: JsonNode): Option[LayoutDecodeErrorKind] =
  ## The kind `restoreLayoutDocument` refuses `doc` with, or none when it
  ## decodes.
  try:
    discard restoreLayoutDocument(doc)
  except LayoutDecodeError as e:
    return some(e.kind)
  none(LayoutDecodeErrorKind)

proc weighted(): Layout =
  ## A row whose leaf and stack carry weights and whose stack shows its
  ## second tab; the stack's tabs carry none.
  initLayout(row([
    pane(paneEditor, "Editor", weight = 3.0),
    stack([pane(paneState, "Variables"), pane(paneEventLog, "Event Log")],
          activeIndex = 1, weight = 1.5)]))

proc twoPanes(): Layout =
  initLayout(row([pane(paneEditor, "Editor"), pane(paneState, "Variables")]))

proc shellDocked(edge = leBottom; order = 0): DockedPane =
  DockedPane(id: paneId(paneShell), title: "Shell", edge: edge, order: order)

proc shapeTwoDocument(): JsonNode =
  ## A document as a shape-2 build wrote it: a tree and one docked pane.
  %*{
    "version": 2,
    "layout": {"kind": "row", "children": [
      {"kind": "pane", "pane": "editor", "title": "Editor"},
      {"kind": "pane", "pane": "state", "title": "Variables"}]},
    "docked": [
      {"pane": "shell", "title": "Shell", "edge": "bottom", "order": 0}]}

suite "saveLayout and restoreLayoutDocument keep every set field of a node":

  test "a saved tree is the hand-written document: set fields written, unset ones omitted":
    let handWritten = %*{
      "kind": "row",
      "children": [
        {"kind": "pane", "pane": "editor", "title": "Editor",
         "weight": 3.0},
        {"kind": "stack", "activeIndex": 1, "weight": 1.5,
         "children": [
           {"kind": "pane", "pane": "state", "title": "Variables"},
           {"kind": "pane", "pane": "eventLog", "title": "Event Log"}]}]}
    ck saveLayout(weighted())["layout"] == handWritten

  test "a restored tree carries every node's weight and active tab":
    let l = weighted()
    let back = restoreLayoutDocument(saveLayout(l))
    ck equalTrees(back.tree, l.tree)
    ck back.tree.find(paneEditor).weight == 3.0
    ck back.tree.children[1].weight == 1.5
    ck back.tree.children[1].activeIndex == 1

suite "the codec refuses a node claiming both namespaces":

  test "a leaf carrying both pane and contributedPane is refused by kind":
    var both = saveLayout(twoPanes())
    both["layout"]["children"][0]["contributedPane"] = %"acme/graph"
    ck decodeFailure(both) == some(ldePaneAndContributedPane)
    # Either key alone is a pane: the product's own, or the extension's.
    var outside = saveLayout(twoPanes())
    outside["layout"]["children"][0].delete("pane")
    outside["layout"]["children"][0]["contributedPane"] = %"acme/graph"
    ck decodeFailure(outside).isNone
    ck restoreLayoutDocument(outside).tree.contains(paneId("acme/graph"))

  test "a docked entry carrying both pane and contributedPane is refused by kind":
    var doc = saveLayout(initLayout(twoPanes().tree, @[shellDocked()]))
    doc["docked"][0]["contributedPane"] = %"acme/graph"
    ck decodeFailure(doc) == some(ldePaneAndContributedPane)

suite "a document of every readable shape keeps its docked panes":

  test "shapes 2 to the current one restore the docked pane a shape-2 build saved":
    var kept = true
    for shape in 2 .. LayoutShapeVersion:
      var doc = shapeTwoDocument()
      doc["version"] = %shape
      let l = restoreLayoutDocument(doc)
      checkpoint("shape " & $shape & ": " & $l)
      if l.version != LayoutShapeVersion or l.docked.len != 1 or
          l.docked[0].id != paneId(paneShell) or l.docked[0].edge != leBottom:
        kept = false
    ck kept
    # The shape the caller states is the one read, whatever `version` says.
    var relabelled = shapeTwoDocument()
    relabelled["version"] = %"the product's own numbering"
    let stated = restoreLayoutShape(relabelled, SamplePanes, 2)
    ck stated.docked.len == 1 and stated.docked[0].title == "Shell"
    ck stated.tree.allPanes() == @[paneEditor, paneState]

suite "a saved zoom is restored only on a pane the decoded tree places":

  test "a zoom naming a docked or an absent pane is dropped, and the layout validates":
    var doc = saveLayout(initLayout(twoPanes().tree, @[shellDocked()]))
    doc["zoom"] = %*{"mode": "region", "pane": "shell"}
    let onDocked = restoreLayoutDocument(doc)
    ck onDocked.zoom.mode == zmOff
    ck onDocked.isValid({})
    doc["zoom"] = %*{"mode": "window", "pane": "scratchpad"}
    let onAbsent = restoreLayoutDocument(doc)
    ck onAbsent.zoom.mode == zmOff
    ck onAbsent.isValid({})

  test "a zoom naming a placed pane is restored as it was saved":
    var doc = saveLayout(initLayout(twoPanes().tree, @[shellDocked()]))
    doc["zoom"] = %*{"mode": "window", "pane": "state"}
    let zoomed = restoreLayoutDocument(doc)
    ck zoomed.zoom.mode == zmWindow
    ck zoomed.zoom.pane == paneId(paneState)

suite "`$` of a Layout names its docked panes":

  test "each docked pane is named with its edge and order, revealed or not":
    let tree = twoPanes().tree
    let bottom = initLayout(tree, @[shellDocked(leBottom, 0)])
    ck "shell" in $bottom
    ck $bottom != $initLayout(tree, @[shellDocked(leLeft, 0)])
    ck $bottom != $initLayout(tree, @[shellDocked(leBottom, 3)])
    var other = shellDocked(leBottom, 0)
    other.id = paneId(paneScratchpad)
    ck $bottom != $initLayout(tree, @[other])
    var revealed = bottom
    revealed.docked[0].revealed = true
    ck $revealed == $bottom

suite "LayoutHistory.squashSince: two or more entries become one":

  test "a single entry since the mark is left as it was":
    var h = newLayoutHistory(twoPanes())
    let mark = h.mark
    ck h.dispatch(cmdRename(paneEditor, "Code")).kind == loApplied
    h.squashSince(mark)
    ck h.log.len == 1
    ck h.log[0].kind == lcRename
    ck h.cursor == 1

  test "no entry since the mark, or a mark undone past, leaves the log alone":
    var h = newLayoutHistory(twoPanes())
    ck h.dispatch(cmdRename(paneEditor, "One")).kind == loApplied
    ck h.dispatch(cmdRename(paneEditor, "Two")).kind == loApplied
    h.squashSince(h.mark)
    ck h.log.len == 2
    let beyond = h.mark
    ck h.undo()
    h.squashSince(beyond)
    ck h.log.len == 2 and h.log[1].kind == lcRename

  test "two entries since the mark become one sequence that one undo takes back":
    let start = twoPanes()
    var h = newLayoutHistory(start)
    let mark = h.mark
    ck h.dispatch(cmdRename(paneEditor, "One")).kind == loApplied
    ck h.dispatch(cmdRename(paneState, "Two")).kind == loApplied
    let after = $saveLayout(h.value)
    h.squashSince(mark)
    ck h.log.len == 1 and h.log[0].kind == lcSequence
    ck $saveLayout(h.value) == after
    ck h.undo()
    ck $saveLayout(h.value) == $saveLayout(start)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
