## find_field_test.nim — the GPUI binding reads the editor's find field when
## it is open, though OCR loses the field's counter.
##
## The defect (codetracer-pm issues/2026-11-30-gpui-find-ctrl-f-scenario-
## reads-no-find-field-while-the-field-is-drawn.md): `gpui/find-ctrl-f-seeds-
## and-walks` waited 120 s for `find-field` with the field open, its query
## `left` and its counter `3 of 12`. The counter is drawn dim and small; the
## gray reading took it as `Z0f12` and every ink reading lost its 3 (`of12`),
## so no reading gave `n of m` and the binding reported no field at all.
##
## Under it: the ink readings began at a fixed `right - 150`, inside the
## counter's first digit (x 565 to the span's 570), so they could not read
## it. They now read the run just left of the field's `Aa` toggle.
##
## The fixtures are failure frames of real runs of that scenario: the GPUI
## window in `calc`'s main.py after Ctrl+F at `left` on line 31
## (`fixtures/calc-find-left-3-of-12.png`, step 4), and after typing `right`
## and F3 (`fixtures/calc-find-right-3-of-11.png`, step 8). Both are read
## through the binding's own `readSurface` and the real OCR engine.
##
## Run: ci/test/scenarios.sh gui-binding-test

import std/[json, os, strutils, tables]
import demo_video_script_guiassert
import ./ct_gui_binding

const fixtures = currentSourcePath().parentDir / "fixtures"

var failures = 0

proc check(cond: bool; what: string) =
  ## A failed comparison counts; the test exits non-zero at the end.
  if cond: echo "  ok   ", what
  else:
    echo "  FAIL ", what
    inc failures

let ctx = newOfflineContext(getTempDir() / ("find-field-test-" & $getCurrentProcessId()))

# (frame, query, the count as drawn, whether OCR must give its digits exactly)
for (file, query, drawn, exact) in [("calc-find-left-3-of-12.png", "left", "3 of 12", true),
                                     ("calc-find-right-3-of-11.png", "right", "3 of 11", false)]:
  let path = fixtures / file
  if not fileExists(path):
    # a missing fixture is a failure, never a skip
    echo "FAIL: the fixture frame is missing at ", path
    quit 1
  echo file, ": the open find field, through readSurface and the OCR engine"
  let t = readSurface(ctx, frameOf(path))
  var field: SurfaceNode = nil
  for n in t.kids(t.root):
    if n.role == "find-field": field = n
  check(field != nil, "the find field is read while it is drawn")
  if field == nil: continue
  check(field.props{"query"}.getStr == query,
        "its query is `" & query & "` (read: " & field.props{"query"}.getStr & ")")
  # The counter is reported as read, never with a digit guessed: where OCR
  # takes the dim 3 for an S, the count still reads `n of m`.
  let count = field.props{"count"}.getStr
  if exact:
    check(count == drawn, "its count is `" & drawn & "` (read: " & count & ")")
  else:
    check(count.contains(" of ") and count.endsWith(drawn.split(" of ")[1]),
          "its count reads `n of " & drawn.split(" of ")[1] & "` (read: " & count & ")")

if failures > 0:
  echo failures, " check(s) failed"
  quit 1
echo "all checks passed"
