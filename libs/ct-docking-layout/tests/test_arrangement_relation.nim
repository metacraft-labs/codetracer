## test_arrangement_relation.nim — the unit-free relation front ends'
## arrangements are compared in: `ofRegions` (a medium's, reduced from the
## regions it drew), `ofTree` (the model's) and `sameArrangement`.
##
## Laws, on the sample product's default arrangement and small trees:
##
##   * the regions a layout projects to, drawn at any scale — touching, with
##     a splitter between them, or running into each other by a rounding
##     within `tolerance` — reduce to the tree's own relation;
##   * `canonical` spells the structure as `row(…)` and `column(…)`, each
##     region a bare pane or `stack[a*,b]` with the active tab starred;
##   * `before` holds `a<b` exactly when visible pane `a` comes first along
##     the axis of the lowest container holding both, whatever order the
##     regions were listed in; `visible` holds the visible panes and
##     `groups` every region's tabs, sorted;
##   * a cut may run into a region's edge by `tolerance` and no further;
##     rectangles that no straight cut separates are refused with a
##     `problem` rather than given an invented structure;
##   * two different arrangements are never the same, and an arrangement
##     with a `problem` is the same as nothing, itself included.

import std/[sets, unittest]
import ./assertion_tally

import ct_docking_layout
import ./sample_panes

const ExpectedAssertions = 27

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc drawn(l: Layout; scale, gap: float): seq[RegionRect] =
  ## The regions `l` projects to, as a medium would draw them: `scale` units
  ## to the side, each region `gap` units short of its right and bottom
  ## neighbours (a splitter; a negative gap is a rounding that runs into
  ## them), holding its stack's tabs.
  for r in unitRegionsOf(l, DefaultDockOpenSharePercent):
    var tabs: seq[string] = @[]
    var active = 0
    let parent = parentOf(l.tree, l.tree.find(r.id))
    if not parent.isNil and parent.kind == lnStack:
      for c in parent.children:
        tabs.add $c.id
      active = parent.activeIndex
    else:
      tabs.add $r.id
    result.add RegionRect(x: r.x * scale, y: r.y * scale,
                          w: r.w * scale - gap, h: r.h * scale - gap,
                          tabs: tabs, active: active)

proc box(x, y, w, h: float; name: string): RegionRect =
  RegionRect(x: x, y: y, w: w, h: h, tabs: @[name], active: 0)

proc sideBySide(overlap: float): seq[RegionRect] =
  ## Editor left of Shell, Editor's right edge `overlap` units into Shell.
  @[box(0.0, 0.0, 100.0 + overlap, 50.0, "editor"),
    box(100.0, 0.0, 100.0, 50.0, "shell")]

proc layouts(): seq[Layout] =
  @[defaultReplayLayoutValue(),
    initLayout(row([pane(paneEditor),
                    column([pane(paneCalltrace), pane(paneState)]),
                    pane(paneShell)])),
    initLayout(column([row([pane(paneEditor),
                            stack([pane(paneState), pane(paneEventLog)],
                                  activeIndex = 1)]),
                       pane(paneShell)]))]

proc editorShellRow(): Arrangement =
  ofTree(row([pane(paneEditor), pane(paneShell)]))

suite "ofRegions and ofTree: a medium's regions reduce to the model's relation":

  test "drawn at any scale, touching, split or rounded, the regions give the tree's relation":
    var reduced, same = true
    for l in layouts():
      let model = ofTree(l.tree)
      for (scale, gap) in [(1000.0, 0.0), (1334.0, 4.0), (80.0, 1.0),
                           (1000.0, -0.3)]:
        let medium = ofRegions(drawn(l, scale, gap))
        if medium.problem.len > 0:
          reduced = false
        if not sameArrangement(medium, model):
          same = false
    ck reduced
    ck same

  test "the default's canonical form, BEFORE relation, visible panes and groups":
    let a = ofTree(defaultReplayLayout())
    ck a.problem.len == 0
    ck a.canonical == "column(debugControls,row(editor," &
                      "column(calltrace,stack[state*,eventLog])))"
    ck a.before == toHashSet(["debugControls<editor",
                              "debugControls<calltrace",
                              "debugControls<state", "editor<calltrace",
                              "editor<state", "calltrace<state"])
    ck a.visible == toHashSet(["debugControls", "editor", "calltrace",
                               "state"])
    ck a.groups == @["calltrace", "debugControls", "editor",
                     "stack[state*,eventLog]"]

  test "a stack stars its active tab, and only that tab is visible":
    let s = ofTree(stack([pane(paneState), pane(paneEventLog)],
                         activeIndex = 1))
    ck s.canonical == "stack[state,eventLog*]"
    ck s.visible == toHashSet(["eventLog"]) and s.before.len == 0

  test "BEFORE runs along the container's axis, from its position, not the listing":
    let r = editorShellRow()
    let c = ofTree(column([pane(paneEditor), pane(paneShell)]))
    ck r.canonical == "row(editor,shell)" and
       c.canonical == "column(editor,shell)"
    ck r.before == toHashSet(["editor<shell"]) and c.before == r.before
    # Listed right-to-left, or bottom-up: the left, or upper, one is first.
    let side = ofRegions(@[box(100.0, 0.0, 100.0, 50.0, "shell"),
                           box(0.0, 0.0, 100.0, 50.0, "editor")])
    ck side.canonical == "row(editor,shell)" and side.before == r.before
    let above = ofRegions(@[box(0.0, 50.0, 100.0, 50.0, "shell"),
                            box(0.0, 0.0, 100.0, 50.0, "editor")])
    ck above.canonical == "column(editor,shell)" and above.before == r.before

suite "ofRegions: tolerance, and what is not a guillotine tiling":

  test "a cut may run into a region's edge by the tolerance, and no further":
    let touching = ofRegions(sideBySide(0.0))
    ck touching.problem.len == 0
    ck touching.canonical == "row(editor,shell)"
    ck ofRegions(sideBySide(0.3)).problem.len == 0
    ck ofRegions(sideBySide(-4.0)).problem.len == 0
    ck ofRegions(sideBySide(0.3), tolerance = 0.1).problem.len > 0

suite "sameArrangement: the same panes in the same places, or not":

  test "different arrangements are not the same, and a refused one is like nothing":
    let r = editorShellRow()
    ck sameArrangement(r, r)
    ck not sameArrangement(r, ofTree(column([pane(paneEditor),
                                             pane(paneShell)])))
    ck not sameArrangement(r, ofTree(row([pane(paneShell),
                                          pane(paneEditor)])))
    ck not sameArrangement(r, ofTree(row([pane(paneEditor),
                                          stack([pane(paneShell),
                                                 pane(paneState)])])))
    # A pinwheel: five rectangles no straight cut separates.
    let pinwheel = ofRegions(@[box(0.0, 0.0, 200.0, 100.0, "editor"),
                               box(200.0, 0.0, 100.0, 200.0, "calltrace"),
                               box(100.0, 200.0, 200.0, 100.0, "state"),
                               box(0.0, 100.0, 100.0, 200.0, "shell"),
                               box(100.0, 100.0, 100.0, 100.0, "flow")])
    ck pinwheel.problem.len > 0
    ck not sameArrangement(r, pinwheel) and not sameArrangement(pinwheel, r)
    ck not sameArrangement(pinwheel, pinwheel)
    let noRegions = ofRegions(newSeq[RegionRect]())
    let noTree = ofTree(nil)
    ck noRegions.problem.len > 0 and noTree.problem.len > 0
    ck not sameArrangement(noRegions, noTree)

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
