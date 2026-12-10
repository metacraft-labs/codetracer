## test_desktop_layout_settings.nim — the desktop/web front end's layout
## settings (Layout-Gestures §5.5), as the renderer keeps them
## (`ui/layout_preference.nim`) over `viewmodels/layout_settings`.
##
##   * the desktop offers the word separators and the resize step, one
##     palette entry per offered value, labelled as the native omnibox
##     labels it;
##   * nothing stored, or a stored text that cannot be read, is the
##     defaults (a 5% step);
##   * a value set and stored reads back — word separators, whose value
##     holds `=` and `#`, included — and a value outside 1–50 is refused
##     with nothing changed.

import std/[strutils, unittest]
import ../../../../common/assertion_tally

import ../../editor/word_classifier
import ../../viewmodels/layout_settings

const ExpectedAssertions = 13

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "Layout-Gestures §5.5: the desktop's layout settings":

  test "the word separators and the resize step, one entry per offered value":
    let choices = desktopSettingChoices()
    var labels: seq[string] = @[]
    for c in choices:
      ck c.setting in {lsWordSeparators, lsResizeStep}
      labels.add c.label
    ck labels == @["Word separators: " & UsualWordSeparators,
                   "Word separators: " & UsualWordSeparators.replace("-", ""),
                   "Resize step: 5", "Resize step: 10", "Resize step: 20"]

  test "nothing stored, or an unreadable text, is the defaults":
    ck storedLayoutSettings("").resizeStepPercent == DefaultResizeStep
    ck storedLayoutSettings("resize-step=banana\n").resizeStepPercent ==
       DefaultResizeStep

  test "a value set and stored reads back; one outside 1–50 is refused":
    var s = storedLayoutSettings("")
    ck s.assignValue(lsResizeStep, "20")
    ck storedLayoutSettings(encodeLayoutSettings(s)).resizeStepPercent == 20
    ck not s.assignValue(lsResizeStep, "51")
    let kebab = UsualWordSeparators.replace("-", "")
    ck s.assignValue(lsWordSeparators, kebab)
    ck storedLayoutSettings(encodeLayoutSettings(s)).wordSeparators == kebab

whenEveryTestRan "assertion count":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
