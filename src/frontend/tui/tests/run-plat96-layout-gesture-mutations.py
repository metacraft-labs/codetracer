"""The tiling gestures of the docking-layout core — the mutation harness.

Each arm plants ONE defect in the gesture code (`layout_gestures.nim`, the new
commands in `layout_model.nim`) and must be killed by the law that states its
absence, in the package's law suite or in the terminal/core differential:

  * neighbour: a region overlapping the pane counted as beyond it; the
    farthest candidate preferred over the nearest;
  * move: the pane put on the near side of the pane it passes; an outermost
    pane lifted instead of being at the edge;
  * swap: the occupants not exchanged;
  * resize: a shrink that grows; the divider searched on the wrong axis;
  * axis: a toggled container left nested in a container of its own axis;
  * tabbed ⇄ split: the panes stacked in the wrong order;
  * zoom: a command removing the zoomed pane leaving the zoom behind; zoom
    entering the undo log; zoom not written to the saved layout;
  * equalize: shares that are not equal (so a second equalize changes them);
  * rotate and reverse: a rotation that duplicates a child; a reversal that
    drops one;
  * the edge query: a zoom past the widest mode not at the edge; a move at the
    edge reported as refused.

The engine — committed control digests over subjects AND suites, the needle
scan gating a re-record, `because` derived from a run and then required, rc
124 a hang, per-arm restore verification — is `plat71_mutation_engine.py`.

Usage:
    run-plat96-layout-gesture-mutations.py [--only ID,ID] [--derive]
    run-plat96-layout-gesture-mutations.py --needle-scan
    run-plat96-layout-gesture-mutations.py --record-control-hashes
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from plat71_mutation_engine import Harness  # noqa: E402

GESTURES = "libs/ct-docking-layout/src/ct_docking_layout/layout_gestures.nim"
MODEL = "libs/ct-docking-layout/src/ct_docking_layout/layout_model.nim"

LAWS = "libs/ct-docking-layout/tests/test_layout_gesture_laws.nim"
DIFF = "src/frontend/tui/app/tests/test_neighbour_differential.nim"

SUBJECTS = [GESTURES, MODEL]
SUITES = [LAWS, DIFF]
IN_BINARY = set()

NEIGHBOUR = "*::neighbour: none exactly when nothing lies beyond; the layout agrees with its regions"
AGREE = "*::every visible pane, every direction, every layout"
MOVE = "*::move: at the edge exactly when the region spans that side; otherwise further that way"
SWAP = "*::swap: twice is the identity, and the geometry does not change"
RESIZE = "*::resize: none exactly at the outer edge; grow then shrink restores"
AXIS = "*::axis: the result validates; toggling back restores when nothing flattened"
TABBED = "*::tabbed and split: unstacking a stacked region keeps the panes and their order"
ZOOM = "*::zoom: projection only; leaving is exact; removal clears it; it persists; undo never sees it"
EQUAL = "*::equalize: the second one is a no-op"
ROTATE = "*::rotate n times on n children, and reverse twice, are the identity"
EDGE = "*::edge query: at the edge exactly when the op's own query says so"

ARMS = [
    ("G1", [(GESTURES, "  of dirLeft: other.x + other.w <= cur.x + Eps",
             "  of dirLeft: other.x + other.w <= cur.x + 0.5")],
     [(LAWS, NEIGHBOUR)],
     "a region overlapping the pane on the left counts as beyond it"),
    ("G2", [(GESTURES, "    if nb > na + Eps:\n      result = i",
             "    if nb < na - Eps:\n      result = i")],
     [(DIFF, AGREE)],
     "the farthest candidate wins over the nearest facing edge"),
    ("G3", [(GESTURES, "      cmdSplitMove(n.get, pane, axisOf(dir), farSide(dir))))",
             "      cmdSplitMove(n.get, pane, axisOf(dir),\n"
             "                   (if farSide(dir) == ssBefore: ssAfter else: ssBefore))))")],
     [(LAWS, MOVE)],
     "a move puts the pane on the near side of the pane it should pass"),
    ("G4", [(GESTURES, "  if spans:\n    MoveAnswer(kind: maAtEdge)",
             "  if false:\n    MoveAnswer(kind: maAtEdge)")],
     [(LAWS, MOVE)],
     "an outermost pane is lifted instead of being at the edge"),
    ("G5", [(MODEL, "    swap(la.id, lb.id)",
             "    discard")],
     [(LAWS, SWAP)],
     "a swap applies and exchanges nothing"),
    ("G6", [(GESTURES, "        let delta = stepPercent / 100.0 * total * (if grow: 1.0 else: -1.0)",
             "        let delta = stepPercent / 100.0 * total")],
     [(LAWS, RESIZE)],
     "a shrink step grows the region"),
    ("G7", [(GESTURES, "  let want = if axisOf(dir) == saRow: lnRow else: lnColumn",
             "  let want = if axisOf(dir) == saRow: lnColumn else: lnRow")],
     [(LAWS, RESIZE)],
     "the divider is searched for on the wrong axis"),
    ("G8", [(MODEL, "    spliceSameAxis(parent, indexIn(parent, node))",
             "    discard indexIn(parent, node)")],
     [(LAWS, AXIS)],
     "a toggled container stays nested in a container of its own axis"),
    ("G9", [(MODEL, "      of lnPane:\n        tabs.add child",
             "      of lnPane:\n        tabs.insert(child, 0)")],
     [(LAWS, TABBED)],
     "stacking a region puts its panes in the wrong order"),
    ("G10", [(MODEL, "      not result.layout.tree.contains(result.layout.zoom.pane):\n"
                     "    result.layout.zoom = LayoutZoom(mode: zmOff)",
              "      not result.layout.tree.contains(result.layout.zoom.pane):\n"
              "    discard")],
     [(LAWS, ZOOM)],
     "docking the zoomed pane leaves the zoom naming a pane not in the tree"),
    ("G11", [(MODEL, "  if cmd.kind == lcSetZoom:",
              "  if false:")],
     [(LAWS, ZOOM)],
     "zoom toggles enter the undo log"),
    ("G12", [(MODEL, "    result[\"zoom\"] = z",
              "    discard z")],
     [(LAWS, ZOOM)],
     "the zoom is not written to the saved layout"),
    ("G13", [(MODEL, "        c.weight = mean",
              "        c.weight = mean * 1.01")],
     [(LAWS, EQUAL)],
     "equalize gives shares that are not equal, so a second one changes them"),
    ("G14", [(MODEL, "      let last = t.children.pop()",
              "      let last = t.children[^1]")],
     [(LAWS, ROTATE)],
     "a rotation duplicates the last child instead of moving it"),
    ("G15", [(MODEL, "      for i in countdown(t.children.high, 0):",
              "      for i in countdown(t.children.high, 1):")],
     [(LAWS, ROTATE)],
     "a reversal drops the first child"),
    ("G16", [(GESTURES, "    of zmWindow: EdgeAnswer(kind: eaAtEdge)",
              "    of zmWindow: EdgeAnswer(kind: eaInside)")],
     [(LAWS, EDGE)],
     "a zoom past the widest mode is not passed outwards"),
    ("G17", [(GESTURES, "    of maAtEdge: EdgeAnswer(kind: eaAtEdge)",
              "    of maAtEdge: EdgeAnswer(kind: eaRefused)")],
     [(LAWS, EDGE)],
     "a move at the edge is reported refused instead of passed outwards"),
]


HARNESS = Harness("plat96-layout-gesture", Path(__file__).resolve().parent,
                  SUBJECTS, SUITES, ARMS, IN_BINARY)

if __name__ == "__main__":
    sys.exit(HARNESS.main(sys.argv[1:], globals()))
