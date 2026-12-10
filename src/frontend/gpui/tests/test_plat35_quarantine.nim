## test_plat35_quarantine.nim — **WHEN PLAT-35'S TIER-4 QUARANTINE EXPIRES.**
##
## Run from the repository root (no shim, no recording, no window — it reads
## one JSON file):
##   nim c -r --hints:off src/frontend/gpui/tests/test_plat35_quarantine.nim
## In CI the `gpui-shell` lane runs it, as it runs every `test_*.nim` here.
##
## `test_cross_renderer_visual_alignment.nim`'s case `the quarantine has not
## expired` asks `quarantineExpired` (`plat35_quarantine.nim`) about the
## committed `knownRed` block of `src/tests/visual/tier4-review.json` and about
## today. That suite cannot start without a `replay-server` and a recording,
## and its answer moves with the calendar, so a wrong expiry rule shows there
## only on the day it bites. Here the rule is asked about explicit dates, so
## every case below gives the same answer on every day it runs.
##
## The rule: a quarantine that names a scenario is a permission in use, and it
## expires on the day after its `expiresOn`; a quarantine that names none never
## expires, whatever date it still carries. The second half is the one that
## was missing. Once both quarantined defects were fixed and their entries
## deleted, the block read `"expiresOn": "2026-12-31", "scenarios": {}`, and
## the gate's case would have failed from 2027-01-01 with nothing quarantined.
## The last case below reads that committed block.
##
## No mocks: the procs under test are the ones the gate suite calls.

import std/[json, times, unittest]
import ../../../common/assertion_tally
import plat35_quarantine

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as the file's assertion count.
const ExpectedAssertions = 16

const Tier4Rel = "src/tests/visual/tier4-review.json"
  ## Relative to the repository root, which is where the lane runs its files.

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

proc quarantine(expiresOn: string; scenarioIds: openArray[string]): JsonNode =
  ## A `knownRed` block in the committed shape, quarantining `scenarioIds`.
  ## Each entry carries the fields the gate suite asks of one.
  let scenarios = newJObject()
  for id in scenarioIds:
    scenarios[id] = %*{
      "defect": "PLAT35-PD" & $(scenarios.len + 1),
      "subject": "front-end",
      "owner": "the front-end team that owns the '" & id & "' pane",
      "measurement": "the '" & id & "' reading scored 3/10: an expected " &
                     "element is clipped",
      "remedy": "repair the clipped element, re-take the reading and " &
                "delete this entry"}
  %*{"declaredKnownRed": scenarioIds.len,
     "expiresOn": expiresOn,
     "scenarios": scenarios}

suite "PLAT-35: the quarantine's date expires a permission in use":

  test "an empty quarantine past its date has not expired":
    # THE COMMITTED SHAPE, read the way the gate reads it. The block is
    # PRESENT, so `knownRedOrEmpty` returns it with its own date rather than
    # the far default; what keeps it from expiring is that it names nothing.
    let knownRed = knownRedOrEmpty(%*{"knownRed": quarantine("2026-12-31", [])})
    ck knownRed["expiresOn"].getStr == "2026-12-31"
    ck not quarantineExpired(knownRed, "2027-01-01")
    ck not quarantineExpired(knownRed, "9999-12-31")

  test "a quarantine that names a scenario has expired past its date":
    # THE OTHER DIRECTION, and the one that keeps the first honest: a rule
    # that never expired anything would pass the case above as well.
    let knownRed = quarantine("2026-12-31", ["breakpoint-editor"])
    ck quarantineExpired(knownRed, "2027-01-01")
    ck quarantineExpired(knownRed, "2030-06-15")
    let two = quarantine("2026-12-31", ["breakpoint-editor", "advanced-state"])
    ck quarantineExpired(two, "2027-01-01")

  test "a quarantine in use lasts through its own date":
    let knownRed = quarantine("2026-12-31", ["breakpoint-editor"])
    ck not quarantineExpired(knownRed, "2026-12-10")
    ck not quarantineExpired(knownRed, "2026-12-31")

  test "an absent block is an empty quarantine and never expires":
    let knownRed = knownRedOrEmpty(%*{"reviews": {}})
    ck knownRed["scenarios"].len == 0
    ck not quarantineExpired(knownRed, "2027-01-01")
    ck not quarantineExpired(knownRed, "9999-12-31")

  test "a block that cannot show it is empty is still dated":
    # ONLY AN OBJECT WITH NO ENTRIES IS "NOTHING QUARANTINED". A `scenarios`
    # that is missing, `null` or an array cannot show that, so the date still
    # applies to it, and the block fails closed.
    for unreadable in [%*{"expiresOn": "2026-12-31"},
                       %*{"expiresOn": "2026-12-31", "scenarios": nil},
                       %*{"expiresOn": "2026-12-31", "scenarios": []}]:
      ck quarantineExpired(unreadable, "2027-01-01")
    # And a block in use with no date at all has nothing to last until.
    let undated = quarantine("2026-12-31", ["breakpoint-editor"])
    undated.delete("expiresOn")
    ck quarantineExpired(undated, "2026-12-10")

  test "the committed quarantine expires the day after its date only in use":
    # THE REPRODUCER, ON ANY DAY. The committed block is read through the
    # reader the gate uses, and asked about the first day its date no longer
    # covers. That day is expired exactly when the block still names a
    # scenario, whichever scenarios a later edit quarantines.
    let knownRed = knownRedOrEmpty(parseJson(readFile(Tier4Rel)))
    let expires = knownRed["expiresOn"].getStr
    let dayAfter = (parse(expires, "yyyy-MM-dd", utc()) + 1.days).format(
      "yyyy-MM-dd")
    let inUse = knownRed["scenarios"].len > 0
    checkpoint(Tier4Rel & ": quarantine expires " & expires & ", " &
               $knownRed["scenarios"].len & " scenario(s) quarantined; " &
               "asked about " & dayAfter)
    ck quarantineExpired(knownRed, dayAfter) == inUse

whenEveryTestRan "every case ran":
  echo "CHECKS: ", countedAssertions
  check countedAssertions == ExpectedAssertions
