## test_real_layout_arrange_zoom.nim — the arrange mode and zoom, Tier 2.
##
## Layout-Gestures §5.3 and §6 through a real pty: `apps/app_layout_gestures`
## hosts the same `TuiRuntime` the product builds, with the layout binding on,
## and this file types the arrange mode's keys into it one byte at a time. An
## in-process twin built by the app's own constructor is handed the same
## tokens, and every screen is compared with the twin's row by row (a
## DIFFERENTIAL check), beside ABSOLUTE checks read off the terminal alone, so
## both tiers being wrong together is still caught:
##
##   * `Ctrl+K A` (the CUA base's entry chord) puts `ARRANGE` on the status
##     line;
##   * `z` zooms the focused pane's REGION: the Files stack fills the body with
##     every tab on its strip, and the panes beside it are gone; `z` again
##     puts them back exactly;
##   * `r`, two `Right`s and `Enter` make one resize session: the layout
##     changes, the undo log gains ONE entry, and the mode's `u` takes the
##     whole session back to the screen it started from;
##   * `Enter` leaves the mode.

import std/[options, strutils, times, unittest]
import ../../../../common/assertion_tally

import term_assert

import ct_docking_layout/layout_model
import headless_app/codetracer_panes

import ../../app/runtime
import ../../testing/dual_snap
import ../../testing/test_app_runtime
import ../apps/app_layout_gestures as gestureApp

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count.
const ExpectedAssertions = 26

const
  Stem = "app_layout_gestures"
  Cols = gestureApp.Cols
  Rows = gestureApp.Rows
  FrameTimeoutMs = 20000
  CtrlK = "\x0b"
  Right = "\x1b[C"
  Enter = "\r"

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc paneRow(sess: var TuiTestSession; row: int): string =
  strutils.strip(sess.regionText(row, 0, Cols, 1).split('\n')[0],
                 leading = false)

proc spawnChild(): TuiTestSession =
  compileChildApp(Stem)
  newTuiTest(appBinaryPath(Stem),
             @["--cols=" & $Cols, "--rows=" & $Rows])
    .width(Cols).height(Rows)
    .spawn()

proc mismatches(sess: var TuiTestSession; want: seq[string];
                bodyOnly = false): seq[string] =
  ## Rows that differ; `bodyOnly` leaves out the status row, whose note says
  ## what the last key did.
  for row in 0 ..< (if bodyOnly: Rows - 1 else: Rows):
    let got = paneRow(sess, row)
    let expected = strutils.strip(want[row], leading = false)
    if got != expected:
      result.add "row " & $row & ":\n  model:    '" & expected &
        "'\n  terminal: '" & got & "'"

proc settle(sess: var TuiTestSession; model: TuiRuntime): seq[string] =
  ## THE BARRIER: poll until the terminal shows what the twin painted (or the
  ## timeout passes), and answer the rows that still differ.
  let deadline = epochTime() + FrameTimeoutMs / 1000
  while true:
    result = sess.mismatches(model.shellScreenOf().rows)
    if result.len == 0 or epochTime() > deadline:
      return
    discard sess.waitForRender(maxWaitMs = 200)

proc both(sess: var TuiTestSession; model: TuiRuntime;
          tokens: varargs[string]) =
  ## The same tokens to the child, as bytes, and to the twin.
  for t in tokens:
    sess.send(t)
    discard model.handleToken(t, 0'i64)

template ckMatches(sess: var TuiTestSession; model: TuiRuntime;
                   label: string) =
  block:
    let stale = sess.settle(model)
    if stale.len > 0:
      checkpoint(label & ":\n" & stale[0 .. min(4, stale.high)].join("\n"))
    ck stale.len == 0

suite "Layout-Gestures §5.3 and §6, Tier 2: the arrange mode through a real pty":

  test "Ctrl+K A, then z: the region zooms with its tab strip, and z restores":
    var sess = spawnChild()
    try:
      waitForCompleteFrame(sess, Cols, Rows, FrameTimeoutMs)
      ck sess.screenContents().strip().len > 0
      let model = gestureApp.newBoundRuntime(Cols, Rows)
      let (had, focused) = model.focus.focusedPane()
      ck had and focused == paneFileTree
      ckMatches(sess, model, "the starting screen")
      let before = sess.screenContents()
      ck before.contains(" Variables ")

      both(sess, model, CtrlK, "a")
      ckMatches(sess, model, "after Ctrl+K A")
      ck sess.screenContents().contains("ARRANGE")

      both(sess, model, "z")
      ckMatches(sess, model, "after z")
      ck model.app.layoutBinding.layout.zoom.mode == zmRegion
      let zoomed = sess.screenContents()
      ck zoomed.contains(" Files ") and zoomed.contains(" VCS ")
      ck not zoomed.contains(" Variables ")

      both(sess, model, "z")
      ckMatches(sess, model, "after z again")
      ck model.app.layoutBinding.layout.zoom.mode == zmOff
      ck sess.screenContents().contains(" Variables ")

      # `Enter` leaves the mode. (A lone `Escape` reaches a real terminal
      # program only after the escape delay, which is the input framer's
      # business and `test_esc_delay`'s; the Tier-1 suite asserts `Escape`.)
      both(sess, model, Enter)
      ckMatches(sess, model, "after Enter")
      ck not sess.screenContents().contains("ARRANGE")

      sess.send($TestAppQuitByte)
      let status = sess.waitExit(initDuration(seconds = 10))
      ck status.isSome and status.get() == TestAppExitOk
    finally:
      sess.terminate()
      sess.close()

  test "r, Right, Right, Enter is one undo entry, and u takes it back":
    var sess = spawnChild()
    try:
      waitForCompleteFrame(sess, Cols, Rows, FrameTimeoutMs)
      let model = gestureApp.newBoundRuntime(Cols, Rows)
      ckMatches(sess, model, "the starting screen")
      let start = model.shellScreenOf().rows
      both(sess, model, CtrlK, "a", "r")
      ckMatches(sess, model, "in the resize sub-mode")
      ck sess.screenContents().contains("RESIZE")
      both(sess, model, Right, Right, Enter)
      ckMatches(sess, model, "after the session")
      ck model.app.layoutBinding.history.log.len == 1
      ck sess.mismatches(start, bodyOnly = true).len > 0   # the dividers moved
      both(sess, model, "u")
      ckMatches(sess, model, "after u")
      ck sess.mismatches(start, bodyOnly = true).len == 0
      both(sess, model, Enter)
      ckMatches(sess, model, "after Enter")
      sess.send($TestAppQuitByte)
      let status = sess.waitExit(initDuration(seconds = 10))
      ck status.isSome and status.get() == TestAppExitOk
    finally:
      sess.terminate()
      sess.close()

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
