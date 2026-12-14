## test_desktop_structure.nim — the decision half of the desktop's structural
## tiling gestures (Layout-Gestures §7.1, `headless_app/desktop_structure`):
## a described GoldenLayout tree in, the arrangement to re-parent to out.
##
## Over a desktop-shaped tree (a two-tab stack, a column of two stacks and a
## stack, side by side):
##
##   * every structural operation that changes the tree answers a target
##     that reads back as the shape it promises, and holds every component
##     exactly once (re-parenting moves components, it never adds or drops
##     one);
##   * `toggle-tabbed` on a tab of the two-tab stack gives each tab its own
##     region, and `split-out-right` moves the focused tab out alone;
##   * `toggle-axis` turns the column into a row;
##   * at the window's edge a move is a note, not a change;
##   * an unreadable description is unavailable, and with nothing focused
##     the answer is a note.

import std/[algorithm, json, strutils, unittest]
import ../../../../common/assertion_tally

import headless_app/desktop_structure

const ExpectedAssertions = 9

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc described(focused: int): string =
  $(%*{"focused": focused, "tree": {"t": "row", "w": 100, "c": [
    {"t": "stack", "w": 30, "a": 0, "c": [{"t": "pane", "k": 0},
                                          {"t": "pane", "k": 1}]},
    {"t": "column", "w": 40, "c": [
      {"t": "stack", "w": 50, "a": 0, "c": [{"t": "pane", "k": 2}]},
      {"t": "stack", "w": 50, "a": 0, "c": [{"t": "pane", "k": 3}]}]},
    {"t": "stack", "w": 30, "a": 0, "c": [{"t": "pane", "k": 4}]}]}})

proc keysIn(target: string): seq[int] =
  proc walk(j: JsonNode; acc: var seq[int]) =
    if j{"t"}.getStr == "pane": acc.add j{"k"}.getInt
    for c in j{"c"}.getElems: walk(c, acc)
  walk(parseJson(target), result)
  result.sort()

proc readsBack(plan: StructuralPlan): bool =
  describedShape($(%*{"focused": plan.focused,
                      "tree": parseJson(plan.target)})) == plan.shape

suite "Layout-Gestures §7.1: the desktop's structural gestures, decided":

  test "every change reads back as promised and keeps every component once":
    var laws = true
    var changed = 0
    for focused in 0 .. 4:
      for op in ["layout.move-left", "layout.move-right", "layout.move-up",
                 "layout.move-down", "layout.swap-left", "layout.swap-right",
                 "layout.swap-up", "layout.swap-down", "layout.swap-next",
                 "layout.split-out-right", "layout.split-out-down",
                 "layout.toggle-axis", "layout.toggle-tabbed",
                 "layout.rotate", "layout.rotate-back", "layout.reverse",
                 "layout.move-to-edge-left", "layout.move-to-edge-down"]:
        let plan = structuralPlan(described(focused), op)
        if plan.kind != spMorph: continue
        inc changed
        inc lawChecks
        if not plan.readsBack or plan.target.keysIn != @[0, 1, 2, 3, 4]:
          laws = false
          checkpoint(op & " from " & $focused & ": " & plan.shape)
    ck changed >= 20
    ck laws

  test "toggle-tabbed unstacks a two-tab stack; split-out moves one tab out":
    let unstacked = structuralPlan(described(0), "layout.toggle-tabbed")
    ck unstacked.kind == spMorph
    ck "stack(gl/c0,gl/c1)" notin unstacked.shape and
       "gl/c0" in unstacked.shape and "gl/c1" in unstacked.shape
    let split = structuralPlan(described(1), "layout.split-out-right")
    ck split.kind == spMorph and "stack(gl/c0,gl/c1)" notin split.shape

  test "toggle-axis turns the column into a row":
    let toggled = structuralPlan(described(2), "layout.toggle-axis")
    ck toggled.kind == spMorph and "column(" notin toggled.shape

  test "a move at the edge is a note; unreadable or unfocused is not a change":
    ck structuralPlan(described(4), "layout.move-right").kind == spNote
    ck structuralPlan("not json", "layout.rotate").kind == spUnavailable
    ck structuralPlan(described(-1), "layout.rotate").kind == spNote

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
