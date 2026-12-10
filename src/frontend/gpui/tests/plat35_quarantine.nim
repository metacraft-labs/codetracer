## plat35_quarantine.nim — PLAT-35's tier-4 QUARANTINE, read and dated by
## pure procs, so its rules can be exercised without the live replay engine.
##
## `src/tests/visual/tier4-review.json` may carry a `knownRed` block: the
## tier-4 readings below the blocking floor that are quarantined rather than
## landed red, each naming a filed defect (`scenarios`), how many there are
## (`declaredKnownRed`) and the date the permission runs to (`expiresOn`).
## `test_cross_renderer_visual_alignment.nim` grades that block in both
## directions, but it needs a `replay-server` and a recording before its first
## case runs. The two rules that decide what the block MEANS — an absent block
## is an empty quarantine, and only a quarantine in use can expire — are kept
## here, where `test_plat35_quarantine.nim` exercises them with explicit dates
## on any host. `corpus_row_pins.nim` is the same arrangement for the corpus
## pins.
##
## Trap 13: every proc here returns a value and calls `check` nowhere.

import std/json

proc knownRedOrEmpty*(doc: JsonNode): JsonNode =
  ## The `knownRed` block of a parsed `tier4-review.json`, as it is.
  ##
  ## AN ABSENT BLOCK IS AN EMPTY QUARANTINE, not an absent check. The gate's
  ## cases then assert that NOTHING scores below 4, which is the right thing to
  ## assert about a tree with nothing quarantined, and `quarantineExpired`
  ## answers "not expired" for it on every date, because a permission nobody
  ## is using cannot expire. The far date is kept so that the date the gate
  ## prints for an absent block reads as no deadline at all. A `KeyError` here
  ## instead would be a crash that reads as a harness fault rather than as a
  ## verdict.
  ##
  ## A PRESENT block is returned unchanged, with its own date, even when its
  ## `scenarios` map has emptied: the far date above is not what keeps an
  ## emptied quarantine from expiring. `quarantineExpired` is.
  if doc.hasKey("knownRed"): return doc["knownRed"]
  result = newJObject()
  result["declaredKnownRed"] = newJInt(0)
  result["expiresOn"] = newJString("9999-12-31")
  result["scenarios"] = newJObject()

proc quarantinesNothing(knownRed: JsonNode): bool =
  ## Whether the block positively names no scenario: `scenarios` is an object
  ## with no entries.
  ##
  ## Only that shape counts. A block whose `scenarios` is missing, `null` or
  ## not an object cannot show that nothing is quarantined, so it is NOT
  ## treated as empty, and the date still applies to it (it fails closed).
  let scenarios = knownRed{"scenarios"}
  not scenarios.isNil and scenarios.kind == JObject and scenarios.len == 0

proc quarantineExpired*(knownRed: JsonNode; today: string): bool =
  ## Whether the quarantine `knownRed` (as `knownRedOrEmpty` returns it) has
  ## expired on `today`, a `yyyy-MM-dd` date.
  ##
  ## **THE DATE EXPIRES A PERMISSION THAT IS IN USE.** `expiresOn` dates the
  ## permission to keep the named scenarios below the blocking floor, so that
  ## somebody has to fix their defects or re-file the quarantine with a new
  ## owner and a new date. A quarantine that names no scenario grants nothing
  ## and has nothing to fix or re-file, so it never expires, whatever date it
  ## still carries. That is the shape the block is left in when its last
  ## defect is fixed and its entry deleted, and that block must not turn the
  ## gate red on the day after its old date.
  ##
  ## A quarantine that names a scenario lasts through `expiresOn` itself and
  ## has expired from the day after. A missing `expiresOn` reads as the empty
  ## string, which every date follows, so such a block has expired.
  ##
  ## The dates are compared as strings. For zero-padded `yyyy-MM-dd` dates
  ## (ISO 8601 calendar dates, the format `now().format("yyyy-MM-dd")` writes;
  ## https://nim-lang.org/docs/times.html#parsing-and-formatting-dates) string
  ## order is date order.
  if quarantinesNothing(knownRed):
    return false
  today > knownRed{"expiresOn"}.getStr("")
