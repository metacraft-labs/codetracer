## The sessions bar's top line in the GPUI frame starts and ends where the
## web's does, at every size the web record measured it.
##
## Under `top` the bar's line runs along the caption bar, from the omnibox's
## end to the window buttons' reserve (`ah_sessions_bar_frame.lineSpan`,
## reached through `sessionsBarFrameGeometry`). How wide that line is decides
## which regime the active tab is drawn in (`sessions_bar_fit`: drawn, shrunk
## with the chip, or alone), so a line narrower than the web's draws a
## different strip from the same tabs: at 1440 px GPUI's line was 317 px
## against the web's 375, and `top` and `top-popup` fell into `alone` where
## the web draws the active tab whole with its chip.
##
## The reference is the web record, `src/tests/visual/agent-harbor-web-regions.json`,
## taken from the StoryBook DOM (`ci/test/ctf-p1b-web-capture.sh`): its
## `sessions-bar-line-top` region for every `sessions-bar-<fixture>` story whose
## fixture places the bar at the top, at each size and theme it holds. The
## GPUI side is the frame's own geometry for that story's setting at the
## record's viewport -- pure layout arithmetic, so the check needs no window.
## Both ends are held, within the cross-renderer layout tolerance of 2 px
## (`spec/Testing/Cross-Renderer-Visual-Alignment.md` §6: the Electron
## front-end is the reference).
##
## The comparison cannot pass vacuously: it must find top-line regions to
## compare, and a line planted 10 px off must be reported.
##
## No mocks: the committed web record and the frame's real geometry.

import std/[json, os, strutils, unittest]

import ../agent_harbor/ah_sessions_bar_frame
import ../../../common/assertion_tally

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads this spelling
# as the suite's RUNTIME assertion count.
const ExpectedAssertions = 4

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  TolerancePx = 2
  WebRecord = currentSourcePath().parentDir / ".." / ".." / ".." / "tests" /
    "visual" / "agent-harbor-web-regions.json"
  Prefix = "agent-harbor-sessions-bar-"

type
  LineCase = object
    capture: string
    fixture: string
    width, height: int
    webX, webW: int

proc topLineCases(record: JsonNode): seq[LineCase] =
  ## Every capture of a top-placed sessions-bar story that records the
  ## bar's top line.
  for name, cap in record["captures"].pairs:
    if not name.startsWith(Prefix): continue
    let regions = cap{"regions"}
    if regions.isNil or not regions.hasKey("sessions-bar-line-top"): continue
    var fixture = ""
    for f in sessionsBarStoryFixtures:
      # `top-popup-laptop-dark` is `top-popup`, not `top`: the longest
      # fixture whose name the capture continues with a size wins.
      if name.startsWith(Prefix & f & "-") and f.len > fixture.len:
        fixture = f
    if fixture.len == 0: continue
    if sessionsBarStoryOf(fixture).setting.placement != sbpTop: continue
    let line = regions["sessions-bar-line-top"]
    result.add LineCase(capture: name, fixture: fixture,
                        width: cap["viewport"]["width"].getInt,
                        height: cap["viewport"]["height"].getInt,
                        webX: line["x"].getInt, webW: line["w"].getInt)

proc disagreement(c: LineCase; shiftPx = 0): string =
  ## Empty when GPUI's top line is within tolerance of the web's at both
  ## ends; else what differs. `shiftPx` plants a GPUI line that far off.
  let line = sessionsBarFrameGeometry(sessionsBarStoryOf(c.fixture).setting,
                                      0, c.width, c.height).line
  let gx = line.x + shiftPx
  let gEnd = line.x + line.w
  let wEnd = c.webX + c.webW
  if abs(gx - c.webX) > TolerancePx or abs(gEnd - wEnd) > TolerancePx:
    result = c.capture & ": GPUI's top line runs x " & $gx & " to " & $gEnd &
      " (w " & $(gEnd - gx) & "), the web's x " & $c.webX & " to " & $wEnd &
      " (w " & $c.webW & ")"

suite "the sessions bar's top line is the web's":
  let cases = topLineCases(parseJson(readFile(WebRecord)))

  test "the web record holds top-line captures to compare":
    ck cases.len >= 4

  test "a GPUI line 10 px off the web's is reported":
    ck cases.len > 0
    if cases.len > 0:
      ck disagreement(cases[0], shiftPx = 10).len > 0

  test "GPUI's top line starts and ends where the web's does":
    var bad: seq[string]
    for c in cases:
      let d = disagreement(c)
      if d.len > 0: bad.add d
    if bad.len > 0:
      checkpoint bad.join("\n")
    ck bad.len == 0

whenEveryTestRan "assertion count":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
