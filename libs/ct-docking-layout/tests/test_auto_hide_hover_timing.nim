## test_auto_hide_hover_timing.nim — the docking-layout core's auto-hide
## pointer machine is timed by its CALLER, not by constants of its own.
##
## `auto_hide_hover` is part of the docking-layout package, so how long
## a hover waits before it previews and how long a preview survives the
## pointer leaving are parameters (`initAutoHideHover(previewDelayMs,
## leaveDelayMs)`). This suite drives the machine with delays CodeTracer does
## not use — 0, 1000, and the two different from each other — and checks that
## every timer it arms is exactly the caller's delay. A core that read its own
## constant for either delay arms the timer at that constant instead, and the
## boundary checks below (`due - 1` is quiet, `due` fires) go red.
##
## It imports the core and nothing of CodeTracer's ViewModel layer: the
## machine must be usable by a product that never heard of CodeTracer's
## values. The clock is the `nowMs` argument every call takes — a plain
## integer this suite advances by hand, so no real time passes and there is
## nothing to stand in for.

import std/[options, unittest]
import ./assertion_tally

import ct_docking_layout/[layout_model, auto_hide_hover]

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 31

var countedAssertions = 0

let
  output = paneId("output")
  log = paneId("log")
  vars = paneId("vars")
    ## Ids of this suite's own: the machine is timed by its caller whatever
    ## the caller's panes are called.

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc previewAfter(previewDelay, leaveDelay: int64; t0: int64) =
  ## Hover a label at `t0`: nothing until `t0 + previewDelay - 1`, the
  ## preview exactly at `t0 + previewDelay`.
  var h = initAutoHideHover(previewDelay, leaveDelay)
  ck h.previewDelayMs == previewDelay and h.leaveDelayMs == leaveDelay
  ck h.pointerAt(some(output), false, false, t0).cue == ahcNone
  ck h.nextDueMs == t0 + previewDelay
  if previewDelay > 0:
    ck h.tick(t0 + previewDelay - 1).cue == ahcNone
  let shown = h.tick(t0 + previewDelay)
  ck shown.cue == ahcPreview and shown.id == output

proc dismissAfter(previewDelay, leaveDelay: int64; t0: int64) =
  ## A preview is up; the pointer leaves the zone at `t0`: the overlay stays
  ## until `t0 + leaveDelay - 1` and closes exactly at `t0 + leaveDelay`.
  var h = initAutoHideHover(previewDelay, leaveDelay)
  discard h.pointerAt(some(log), false, false, 0)
  ck h.tick(previewDelay).cue == ahcPreview
  ck h.pointerAt(none(PaneId), false, false, t0).cue == ahcNone
  ck h.nextDueMs == t0 + leaveDelay
  if leaveDelay > 0:
    ck h.tick(t0 + leaveDelay - 1).cue == ahcNone
  let gone = h.tick(t0 + leaveDelay)
  ck gone.cue == ahcDismiss and gone.id == log

suite "the auto-hide machine is timed by its caller":

  test "a zero preview delay previews at the very next tick":
    previewAfter(0, 0, 500)

  test "a one-second preview delay previews after one second, not before":
    previewAfter(1000, 1000, 500)

  test "the two delays are independent: a long preview, a short leave":
    previewAfter(1000, 0, 7)
    dismissAfter(1000, 0, 2000)

  test "the two delays are independent: a short preview, a long leave":
    previewAfter(0, 1000, 7)
    dismissAfter(0, 1000, 2000)

  test "coming back into the zone before the leave delay cancels it":
    var h = initAutoHideHover(50, 1000)
    discard h.pointerAt(some(vars), false, false, 0)
    ck h.tick(50).cue == ahcPreview
    discard h.pointerAt(none(PaneId), false, false, 100)
    ck h.nextDueMs == 1100
    discard h.pointerAt(none(PaneId), true, false, 1099)
    ck h.nextDueMs < 0
    ck h.tick(5000).cue == ahcNone

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
