## test_layout_gesture_ops.nim — what each tiling-gesture operation does
## (`headless_app/layout_gesture_ops`, Layout-Gestures §5.2), over
## CodeTracer's default layout and the layouts one gesture away from it,
## every placed pane focused in turn:
##
##   * every §5.2 operation a layout answers is a gesture (never
##     `gaNotGesture`), and every command it proposes APPLIES — the policy
##     never offers a command the core refuses;
##   * a swap exchanges the focused pane with the core's neighbour;
##   * `dock-toggle` twice puts the pane back in the layout;
##   * `next-tab` as many times as the stack has tabs comes back;
##   * `focus-last` names the previously focused pane;
##   * an operation that is not a layout gesture says so.

import std/[json, options, sets, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures]
import headless_app/codetracer_panes
import headless_app/layout_gesture_ops

const ExpectedAssertions = 11

var countedAssertions = 0
var lawChecks = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const LayoutOps = [
  "layout.move-left", "layout.move-right", "layout.move-up", "layout.move-down",
  "layout.move-to-edge-left", "layout.move-to-edge-right",
  "layout.move-to-edge-up", "layout.move-to-edge-down",
  "layout.swap-left", "layout.swap-right", "layout.swap-up", "layout.swap-down",
  "layout.swap-next",
  "layout.grow-left", "layout.grow-right", "layout.grow-up", "layout.grow-down",
  "layout.shrink-left", "layout.shrink-right", "layout.shrink-up",
  "layout.shrink-down",
  "layout.split-out-right", "layout.split-out-down",
  "layout.toggle-axis", "layout.toggle-tabbed",
  "layout.zoom", "layout.zoom-window",
  "layout.equalize", "layout.equalize-all",
  "layout.rotate", "layout.rotate-back", "layout.reverse",
  "layout.dock-toggle", "layout.next-tab", "layout.previous-tab",
  "layout.focus-last"]

proc key(l: Layout): string = $saveLayout(l)

proc corpus(): seq[Layout] =
  ## The default, and every layout one applied gesture away from it.
  let start = defaultReplayLayoutValue()
  result = @[start]
  var seen = initHashSet[string]()
  seen.incl key(start)
  for p in allPaneIds(start.tree):
    for op in LayoutOps:
      let a = gestureFor(op, start, initGestureContext(p))
      if a.kind == gaCommand:
        let o = apply(start, a.command.get)
        if o.kind == loApplied and not seen.containsOrIncl(key(o.layout)):
          result.add o.layout

let Corpus = corpus()

suite "Layout-Gestures §5.2: the gesture operations":

  test "every operation is a gesture, and every proposed command applies":
    var allGestures, allApply = true
    for l in Corpus:
      for p in allPaneIds(l.tree):
        for op in LayoutOps:
          let a = gestureFor(op, l, initGestureContext(p, @[p]))
          inc lawChecks
          if a.kind == gaNotGesture: allGestures = false
          if a.kind == gaCommand and apply(l, a.command.get).kind == loRefused:
            allApply = false
            echo "refused: ", op, " on ", $p, ": ", $a.command.get
    ck Corpus.len > 10
    ck allGestures
    ck allApply

  test "a swap exchanges the focused pane with the core's neighbour":
    var exchanged = true
    for l in Corpus:
      for p in allPaneIds(l.tree):
        for (op, d) in [("layout.swap-left", dirLeft), ("layout.swap-right", dirRight),
                        ("layout.swap-up", dirUp), ("layout.swap-down", dirDown)]:
          let a = gestureFor(op, l, initGestureContext(p))
          let n = neighbourOf(l, p, d, DefaultDockOpenSharePercent)
          inc lawChecks
          if a.kind == gaCommand:
            let c = a.command.get
            if c.kind != lcSwapPanes or n.isNone or c.swapB != n.get:
              exchanged = false
    ck exchanged

  test "dock-toggle twice puts the pane back; next-tab cycles":
    var back, cycles = true
    for l in Corpus:
      for p in allPaneIds(l.tree):
        let a = gestureFor("layout.dock-toggle", l, initGestureContext(p))
        if a.kind != gaCommand: continue
        let o = apply(l, a.command.get)
        if o.kind != loApplied: continue
        let b = gestureFor("layout.dock-toggle", o.layout, initGestureContext(p))
        inc lawChecks
        if b.kind != gaCommand or
           not apply(o.layout, b.command.get).layout.tree.contains(p):
          back = false
        var cur = l
        var n = 0
        for _ in 0 ..< 8:
          let t = gestureFor("layout.next-tab", cur, initGestureContext(p))
          if t.kind != gaCommand: break
          cur = apply(cur, t.command.get).layoutOr(cur)
          inc n
          if key(cur) == key(l): break
        inc lawChecks
        if n > 0 and key(cur) != key(l): cycles = false
    ck back
    ck cycles

  test "the edge fallback: at the outer edge a step acts on the opposite divider":
    var falls, onlyAtEdge = true
    var cases = 0
    for l in Corpus:
      for p in allPaneIds(l.tree):
        for (op, opposite) in [("layout.grow-down", "layout.grow-up"),
                               ("layout.shrink-down", "layout.shrink-up"),
                               ("layout.grow-right", "layout.grow-left"),
                               ("layout.shrink-right", "layout.shrink-left")]:
          var ctx = initGestureContext(p)
          let plain = gestureFor(op, l, ctx)
          ctx.edgeFallback = true
          let fb = gestureFor(op, l, ctx)
          inc lawChecks
          if plain.kind == gaCommand:
            # Not at the edge: the fallback changes nothing.
            if fb.kind != gaCommand or $fb.command.get != $plain.command.get:
              onlyAtEdge = false
          else:
            let other = gestureFor(opposite, l, initGestureContext(p))
            if other.kind == gaCommand:
              inc cases
              if fb.kind != gaCommand or $fb.command.get != $other.command.get:
                falls = false
    ck cases > 0
    ck falls
    ck onlyAtEdge

  test "focus-last, and an operation that is not a gesture":
    let l = defaultReplayLayoutValue()
    let a = gestureFor("layout.focus-last", l,
                       initGestureContext(toPaneId(paneEditor),
                                          @[toPaneId(paneEditor),
                                            toPaneId(paneState)]))
    ck a.kind == gaFocus and a.focus == some(toPaneId(paneState))
    ck gestureFor("debugger.step-over", l,
                  initGestureContext(toPaneId(paneEditor))).kind == gaNotGesture

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions, " (", lawChecks, " law evaluations)"
  check countedAssertions == ExpectedAssertions
