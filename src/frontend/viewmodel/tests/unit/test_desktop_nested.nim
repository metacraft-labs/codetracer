## test_desktop_nested.nim — the desktop's decisions as a nested-tiling app
## (Nested-Tiling-Protocol §6, PLAT-98 deliverable 3;
## `headless_app/desktop_structure`), over a described GoldenLayout tree:
## a two-tab stack (components 0, 1), a column of two stacks (2, 3) and a
## stack (4), side by side.
##
##   * a host's focus gesture is at-edge on the outer side and handled
##     inside, with the component to focus;
##   * a move at the right edge is at-edge, a move inside re-parents to a
##     target that holds every component once;
##   * the zoom ladder reads GoldenLayout's maximised stack and the window
##     zoom's class: off → maximise, maximised → window, window → at-edge;
##   * `enter` from the left focuses the left stack's active component;
##   * the desktop's own directional focus and the structural gestures'
##     edge, which go out as `pass`.

import std/[json, options, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures, nested_tiling_wire]
import headless_app/desktop_structure

const ExpectedAssertions = 12

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc described(focused: int; maxKey = -1; zoomWindow = false): string =
  $(%*{"focused": focused, "maxKey": maxKey, "zoomWindow": zoomWindow,
       "tree": {"t": "row", "w": 100, "c": [
    {"t": "stack", "w": 30, "a": 0, "c": [{"t": "pane", "k": 0},
                                          {"t": "pane", "k": 1}]},
    {"t": "column", "w": 40, "c": [
      {"t": "stack", "w": 50, "a": 0, "c": [{"t": "pane", "k": 2}]},
      {"t": "stack", "w": 50, "a": 0, "c": [{"t": "pane", "k": 3}]}]},
    {"t": "stack", "w": 30, "a": 0, "c": [{"t": "pane", "k": 4}]}]}})

proc gesture(op: NtOp; d: NtDirection): NtMessage =
  NtMessage(kind: nmGesture, gestureId: 1, gestureWindow: "w", gestureOp: op,
            gestureDirection: d)

suite "PLAT-98: the desktop's answers to a window manager":

  test "focus: at-edge outside, handled inside with the component":
    ck nestedDecisionOf(described(0), gesture(ntoFocus, ntdLeft), 5).result ==
       ntrAtEdge
    let right = nestedDecisionOf(described(0), gesture(ntoFocus, ntdRight), 5)
    ck right.result == ntrHandled and right.action.kind == dnaFocus and
       right.action.key in [2, 3]

  test "move: at-edge on the right, a re-parenting target inside":
    ck nestedDecisionOf(described(4), gesture(ntoMove, ntdRight), 5).result ==
       ntrAtEdge
    let left = nestedDecisionOf(described(4), gesture(ntoMove, ntdLeft), 5)
    ck left.result == ntrHandled and left.action.kind == dnaMorph
    var keys: seq[int] = @[]
    proc walk(j: JsonNode) =
      if j{"t"}.getStr == "pane": keys.add j{"k"}.getInt
      for c in j{"c"}.getElems: walk(c)
    walk(parseJson(left.action.target))
    ck keys.len == 5 and describedShape($(%*{"focused": 4,
         "tree": parseJson(left.action.target)})) == left.action.shape

  test "the zoom ladder over GoldenLayout's maximise and the window class":
    let first = nestedDecisionOf(described(2), gesture(ntoZoom, ntdNone), 5)
    ck first.action.kind == dnaZoom and first.action.zoomMode == zmRegion
    let second = nestedDecisionOf(described(2, maxKey = 2),
                                  gesture(ntoZoom, ntdNone), 5)
    ck second.action.kind == dnaZoom and second.action.zoomMode == zmWindow
    ck nestedDecisionOf(described(2, maxKey = 2, zoomWindow = true),
                        gesture(ntoZoom, ntdNone), 5).result == ntrAtEdge

  test "enter, the desktop's own focus, and the structural edge":
    ck enterKeyOf(described(4), NtMessage(kind: nmEnter, enterWindow: "w",
                                          fromSide: ntdLeft,
                                          enterAlong: 32768)) == 0
    let r = directionalFocusOf(described(0), dirRight)
    ck not r.atEdge and r.key in [2, 3]
    ck directionalFocusOf(described(0), dirLeft).atEdge
    ck edgeOfStructural(described(0), "layout.move-left") and
       not edgeOfStructural(described(0), "layout.move-right")

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
