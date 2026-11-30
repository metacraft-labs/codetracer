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
## The fixture is that run's failure frame (`fixtures/calc-find-left-3-of-12.png`,
## the GPUI window stopped in `calc`'s main.py after Ctrl+F at `left` on line
## 31), read through the binding's own `readSurface` and the real OCR engine.
##
## Run: ci/test/scenarios.sh gui-binding-test

import std/[json, os, strutils, tables]
import demo_video_script_guiassert
import ./ct_gui_binding

const fixture = currentSourcePath().parentDir / "fixtures" / "calc-find-left-3-of-12.png"

var failures = 0

proc check(cond: bool; what: string) =
  ## A failed comparison counts; the test exits non-zero at the end.
  if cond: echo "  ok   ", what
  else:
    echo "  FAIL ", what
    inc failures

if not fileExists(fixture):
  # a missing fixture is a failure, never a skip
  echo "FAIL: the fixture frame is missing at ", fixture
  quit 1

let ctx = newOfflineContext(getTempDir() / ("find-field-test-" & $getCurrentProcessId()))
let t = readSurface(ctx, frameOf(fixture))

echo "the open find field, through readSurface and the OCR engine"
var field: SurfaceNode = nil
for n in t.kids(t.root):
  if n.role == "find-field": field = n
check(field != nil, "the find field is read while it is drawn")
if field != nil:
  check(field.props{"query"}.getStr == "left",
        "its query is `left` (read: " & field.props{"query"}.getStr & ")")
  # The counter is reported as read, or as unreadable; never a guessed digit.
  let count = field.props{"count"}.getStr
  if count.len > 0:
    check(count.contains(" of ") and count.endsWith("12"),
          "its count reads `n of 12` (read: " & count & ")")
  else:
    check(field.unreadable.hasKey("count"), "an unread count is said to be unreadable")

if failures > 0:
  echo failures, " check(s) failed"
  quit 1
echo "all checks passed"
