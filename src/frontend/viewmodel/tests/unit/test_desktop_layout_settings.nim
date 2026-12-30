## test_desktop_layout_settings.nim — the desktop/web front end's layout
## settings (Layout-Gestures §5.5), as the renderer keeps them
## (`ui/layout_preference.nim`) over `viewmodels/layout_settings`.
##
##   * the desktop offers the resize step, one palette entry per offered
##     value, labelled as the native omnibox labels it;
##   * nothing stored, or a stored text that cannot be read, is the
##     defaults (a 5% step);
##   * a value set and stored reads back, and a value outside 1–50 is
##     refused with nothing changed.

import std/unittest
import ../../../../common/assertion_tally

import ../../viewmodels/layout_settings

const ExpectedAssertions = 9

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "Layout-Gestures §5.5: the desktop's layout settings":

  test "the resize step, one entry per offered value":
    let choices = desktopSettingChoices()
    var labels: seq[string] = @[]
    for c in choices:
      ck c.setting == lsResizeStep
      labels.add c.label
    ck labels == @["Resize step: 5", "Resize step: 10", "Resize step: 20"]

  test "nothing stored, or an unreadable text, is the defaults":
    ck storedLayoutSettings("").resizeStepPercent == DefaultResizeStep
    ck storedLayoutSettings("resize-step=banana\n").resizeStepPercent ==
       DefaultResizeStep

  test "a value set and stored reads back; one outside 1–50 is refused":
    var s = storedLayoutSettings("")
    ck s.assignValue(lsResizeStep, "20")
    ck storedLayoutSettings(encodeLayoutSettings(s)).resizeStepPercent == 20
    ck not s.assignValue(lsResizeStep, "51")

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
