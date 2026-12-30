## test_layout_focus_history.nim — the per-window focus history the tiling
## gestures read: `layout.focus-last` and directional focus's tie-break.
##
## Real values only: the shared default layout and the docking core's own
## commands; nothing is stood in for.

import std/[options, unittest]
import ../../../../common/assertion_tally

import ct_docking_layout/[layout_model, layout_gestures]
import headless_app/codetracer_panes
import headless_app/layout_focus_history

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 10

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "the focus history":

  test "focus-last is the pane before the current one, per window":
    var h = initFocusHistory()
    ck h.focusLast(0).isNone
    h.noteFocus(0, paneEditor)
    h.noteFocus(0, paneState)
    h.noteFocus(1, paneCalltrace)
    ck h.focusLast(0) == some(paneId(paneEditor))
    ck h.focusLast(1).isNone
    h.noteFocus(0, paneEditor)
    ck h.focusLast(0) == some(paneId(paneState))
    ck h.preferredOf(0) == @[paneId(paneEditor), paneId(paneState)]

  test "a pane the layout no longer holds is forgotten":
    var h = initFocusHistory()
    h.noteFocus(0, paneState)
    h.noteFocus(0, paneEditor)
    let l = apply(defaultReplayLayoutValue(), cmdRemovePane(paneState)).layout
    h.prune(0, l)
    ck h.preferredOf(0) == @[paneId(paneEditor)]
    ck h.focusLast(0).isNone

  test "the history is bounded":
    var h = initFocusHistory()
    for k in [paneEditor, paneState, paneCalltrace, paneEventLog]:
      h.noteFocus(0, k, limit = 3)
    ck h.preferredOf(0).len == 3

  test "it breaks directional focus's tie on the facing edge":
    # Two panes stacked on the right of the editor tie on the facing edge;
    # without history the one nearer the centre wins, with history the more
    # recently focused one does.
    let l = initLayout(row([pane(paneEditor),
                            column([pane(paneCalltrace), pane(paneState)])]))
    let plain = neighbourOf(l, paneEditor, dirRight, DefaultDockOpenSharePercent)
    ck plain == some(paneId(paneCalltrace))
    var h = initFocusHistory()
    h.noteFocus(0, paneState)
    let withHistory = neighbourOf(l, paneEditor, dirRight,
                                  DefaultDockOpenSharePercent, h.preferredOf(0))
    ck withHistory == some(paneId(paneState))

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
