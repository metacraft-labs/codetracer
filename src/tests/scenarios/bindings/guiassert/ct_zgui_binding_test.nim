## ct_zgui_binding_test.nim — what the zgui binding reads off the zgui
## window's pixels: the session strip and the editor's caret.
##
## The fixtures are real frames of the window, read through the binding's own
## `readSurface` and the real OCR engine. Nothing is mocked: the surface under
## test is pixels and OCR, and the frames are the window's.
##
## * `fixtures/zgui-calc-caret.png`: `codetracer-zgui --headless
##   --capture-dir --clicks=line:3 --width=1600 --height=1000` on the `calc`
##   recording, drawn by zgui's own renderer through the shared editor's
##   frame, after a press on line 3's code;
## * `fixtures/zgui-nim-static-block.png`: the window on GuiAssert's display
##   (a zgui-lane run's surface), open on a trace of a Nim `static:` block
##   whose event log holds one row — under a selected tick cell, where the
##   OCR engine once joined the header's `kind` and the row's `stdout` into
##   one box two rows tall and the row was read as part of the header.
##
## Run: ci/test/scenarios.sh gui-binding-test

import std/[json, os, strutils, tables]
import demo_video_script_guiassert
import ./ct_zgui_binding

const fixture = currentSourcePath().parentDir / "fixtures" / "zgui-calc-caret.png"
const staticBlock = currentSourcePath().parentDir / "fixtures" / "zgui-nim-static-block.png"

var failures = 0

proc check(cond: bool; what: string) =
  ## A failed comparison counts; the test exits non-zero at the end.
  if cond: echo "  ok   ", what
  else:
    echo "  FAIL ", what
    inc failures

proc first(t: Tree; role: string): SurfaceNode =
  for n in t.kids(t.root):
    if n.role == role: return n
  nil

for f in [fixture, staticBlock]:
  if not fileExists(f):
    # a missing fixture is a failure, never a skip
    echo "FAIL: the fixture frame is missing at ", f
    quit 1

let ctx = newOfflineContext(getTempDir() / ("zgui-binding-test-" & $getCurrentProcessId()))
let frame = frameOf(fixture)
let t = readSurface(ctx, frame)

echo "the session strip: one tab, the recording's, in front"
let strip = t.first("session-strip")
check(strip != nil, "a session strip is read")
if strip != nil:
  check(strip.props{"count"}.getInt == 1, "it holds one tab (read " & $strip.props{"count"} & ")")
  check(strip.props{"active"}.getStr.startsWith("calc-"),
        "the tab in front is the recording's (read '" & strip.props{"active"}.getStr & "')")
  let tabs = t.kids(strip)
  check(tabs.len == 1 and tabs[0].role == "session-tab", "its one child is a session tab")

echo "the editor: stopped on line 1, the caret on line 3"
let ed = t.first("editor")
check(ed != nil, "an editor is read")
if ed != nil:
  check(ed.props{"file"}.getStr == "main.py", "it shows main.py (read " & $ed.props{"file"} & ")")
  check(ed.props{"current-line"}.getInt == 1, "stopped on line 1 (read " & $ed.props{"current-line"} & ")")
  check(not ed.unreadable.hasKey("caret-line"), "the caret line is readable")
  check(ed.props{"caret-line"}.getInt == 3, "the caret is on line 3 (read " & $ed.props{"caret-line"} & ")")
  var caretLines = 0
  var line29: SurfaceNode = nil
  for ln in t.kids(ed):
    if ln.props{"caret"}.getBool: inc caretLines
    if ln.props{"number"}.getInt == 29: line29 = ln
  check(caretLines == 1, "exactly one line carries the caret (read " & $caretLines & ")")
  # a line's text-start anchor is its code's first letter, where a press
  # puts the caret: `def add(left, right):` starts at the code column, which
  # the frame draws at x 405 in this capture
  check(line29 != nil and line29.props{"$x0"}.getInt in 401 .. 409 and
        line29.props{"$codeLeft"}.getInt in 401 .. 409,
        "line 29's code starts at the code column (read " &
        (if line29 == nil: "none" else: $line29.props{"$x0"}) & ")")

echo "the event log's one row, under its header"
let nim = readSurface(ctx, frameOf(staticBlock))
let log = nim.first("event-log")
check(log != nil, "an event log is read")
if log != nil:
  check(log.props{"count"}.getInt == 1, "it holds one row (read " & $log.props{"count"} & ")")
  let rows = nim.kids(log)
  check(rows.len == 1 and rows[0].props{"text"}.getStr == "compiling the demo",
        "its output is the static block's echo (read " &
        (if rows.len > 0: rows[0].props{"text"}.getStr else: "none") & ")")
let nimStrip = nim.first("session-strip")
check(nimStrip != nil and nimStrip.props{"active"}.getStr == "nim-start",
      "the strip names the recording in front")

removeDir(ctx.workDir)
if failures > 0:
  echo failures, " check(s) failed"
  quit 1
echo "all checks passed"
