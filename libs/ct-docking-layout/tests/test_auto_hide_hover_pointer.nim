## test_auto_hide_hover_pointer.nim — what arms and what ends an auto-hide
## preview, pending or shown, in the pointer machine `auto_hide_hover`.
##
## Laws, driven through `pointerAt`, `tick`, `clicked` and `overlayClosed`
## with a clock this suite advances by hand (the `nowMs` argument):
##
##   * entering a label arms its pane's preview, due the preview delay later;
##     moving on to another label arms that one's instead, timed from the
##     move;
##   * leaving the label before the preview delay cancels the preview:
##     nothing is due (`nextDueMs` answers -1) and no `tick` shows it;
##   * a label whose pane is already docked open previews nothing;
##   * a click on a label (`clicked`) ends the preview that is pending and
##     the one that is up, with their timers: nothing shows or closes after;
##   * the overlay closing for another reason (`overlayClosed`) ends the
##     preview and its leave timer: no dismissal follows.

import std/[options, unittest]
import ./assertion_tally

import ct_docking_layout/[layout_model, auto_hide_hover]

const ExpectedAssertions = 16

var countedAssertions = 0

let
  output = paneId("output")
  log = paneId("log")
  vars = paneId("vars")
    ## Ids of this suite's own.

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "the auto-hide machine ends what the pointer abandons":

  test "moving on to another label previews that one, timed from the move":
    var h = initAutoHideHover(300, 200)
    discard h.pointerAt(some(output), false, false, 0)
    discard h.pointerAt(some(log), false, false, 100)
    ck h.nextDueMs == 400
    ck h.tick(300).cue == ahcNone
    let shown = h.tick(400)
    ck shown.cue == ahcPreview and shown.id == log

  test "leaving the label before the preview delay cancels the preview":
    var h = initAutoHideHover(300, 200)
    discard h.pointerAt(some(output), false, false, 0)
    ck h.nextDueMs == 300
    ck h.pointerAt(none(PaneId), false, false, 299).cue == ahcNone
    ck h.nextDueMs == -1
    ck h.tick(300).cue == ahcNone and h.tick(10_000).cue == ahcNone

  test "a label whose pane is docked open previews nothing":
    var h = initAutoHideHover(0, 0)
    ck h.pointerAt(some(output), false, true, 0).cue == ahcNone
    ck h.nextDueMs == -1 and h.tick(0).cue == ahcNone

  test "a click ends the pending preview and the one that is up":
    var h = initAutoHideHover(200, 300)
    discard h.pointerAt(some(output), false, false, 0)
    h.clicked()
    ck h.nextDueMs == -1
    ck h.tick(200).cue == ahcNone
    # A preview that is up, and a click on its label: the pointer then
    # leaving the zone has nothing left to close.
    discard h.pointerAt(some(log), false, false, 1000)
    ck h.tick(1200).cue == ahcPreview
    h.clicked()
    discard h.pointerAt(none(PaneId), false, false, 1300)
    ck h.nextDueMs == -1 and h.tick(10_000).cue == ahcNone

  test "the overlay closing for another reason ends the preview and its leave timer":
    var h = initAutoHideHover(0, 500)
    discard h.pointerAt(some(vars), false, false, 0)
    ck h.tick(0).cue == ahcPreview
    discard h.pointerAt(none(PaneId), false, false, 10)
    ck h.nextDueMs == 510
    h.overlayClosed()
    ck h.nextDueMs == -1 and h.tick(510).cue == ahcNone

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
