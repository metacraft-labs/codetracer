## test_editor_replay_classes.nim — the class names the desktop's editor gives
## a replay's facts (`view_vocabulary/editor_replay_classes`), which the zgui
## front end gives them too.
##
## The cases hold:
##
##   * each name, byte for byte as the desktop's stylesheets, the screen oracle
##     and the scenario captures read it;
##   * the desktop's editor, gutter-mark and flow code take the names from the
##     shared module rather than spelling them, so the two front ends cannot
##     drift apart: a source file that spells one of the names again fails.

import std/[os, strutils, tables, unittest]

import ../../../../common/view_vocabulary/editor_rows
import ../../../view_vocabulary/editor_replay_classes

const FrontendDir = currentSourcePath().parentDir / "../../.."
const Guarded = ["ui/editor.nim", "ui/trace.nim", "ui/flow.nim",
                 "storybook_components.nim", "stories/story_mount.nim"]

proc readSources(): Table[string, string] {.compileTime.} =
  # Read when the test is compiled, so the C and the JS builds read the same
  # sources (node has no file reading through `readFile`).
  for f in Guarded: result[f] = staticRead(FrontendDir / f)

const sources = readSources()

suite "the replay facts' class names":
  test "the execution line is `on on-<n>`; the call view's is `on`":
    check executionLineClass(1) == "on on-1"
    check executionLineClass(42) == "on on-42"
    check ExecutionLineCallClass == "on"

  test "each gutter mark draws the desktop's glyph class":
    check glyphMarginClassOf(emBreakpoint, false) == "gutter-glyph-breakpoint"
    check glyphMarginClassOf(emBreakpoint, true) == "gutter-glyph-breakpoint-tracepoint"
    check glyphMarginClassOf(emBreakpointTracepoint, false) == "gutter-glyph-breakpoint-tracepoint"
    check glyphMarginClassOf(emBreakpointDisabled, false) == "gutter-glyph-breakpoint-disabled"
    check glyphMarginClassOf(emBreakpointDisabled, true) == "gutter-glyph-breakpoint-disabled"
    check glyphMarginClassOf(emTracepoint, false) == "gutter-glyph-tracepoint"
    check glyphMarginClassOf(emNone, true) == "gutter-glyph-tracepoint"
    check glyphMarginClassOf(emNone, false) == ""

  test "a breakpoint's condition is said in its glyph, a tracepoint's is not":
    check conditionalGlyphClass("gutter-glyph-breakpoint", "x > 1") ==
      "gutter-glyph-breakpoint gutter-glyph-conditional"
    check conditionalGlyphClass("gutter-glyph-breakpoint-disabled", "x > 1") ==
      "gutter-glyph-breakpoint-disabled gutter-glyph-conditional"
    check conditionalGlyphClass("gutter-glyph-tracepoint", "x > 1") == "gutter-glyph-tracepoint"
    check conditionalGlyphClass("gutter-glyph-breakpoint", "") == "gutter-glyph-breakpoint"
    check conditionHover("x > 1") == "Breakpoint condition: x > 1"

  test "a flow value's anchor is `flow-inline-decoration <expression>`":
    check flowInlineAnchorClass("total") == "flow-inline-decoration total"

  test "the desktop's whole-line rule and the flow rows' classes":
    check isWholeLineStyle("", classSet = false)
    check isWholeLineStyle(executionLineClass(3), classSet = true)
    check isWholeLineStyle(ExecutionLineCallClass, classSet = true)
    check isWholeLineStyle("diff-added", classSet = true)
    check isWholeLineStyle("line-diff-removed", classSet = true)
    check isWholeLineStyle("flow-taken", classSet = true)
    check isWholeLineStyle("flow-not-taken", classSet = true)
    check not isWholeLineStyle("highlight", classSet = true)
    check not isWholeLineStyle("", classSet = true)
    check flowRowInlineClass(efsTaken) == "line-flow-hit"
    check flowRowInlineClass(efsNotTaken) == "line-flow-skip"
    check flowRowInlineClass(efsUnknown) == ""

  test "the desktop takes the names from the shared module":
    # The literals as the desktop spelled them before the module named them.
    const spelled = [
      ("ui/editor.nim", "fmt\"on on-{"),
      ("ui/editor.nim", "class: cstring\"on\")"),
      ("ui/trace.nim", "cstring\"gutter-glyph-breakpoint"),
      ("ui/trace.nim", "cstring\"gutter-glyph-tracepoint\""),
      ("ui/trace.nim", "\" gutter-glyph-conditional\""),
      ("ui/flow.nim", "\"flow-inline-decoration {"),
      ("ui/editor.nim", "line.class == \"flow-taken\""),
      ("storybook_components.nim", "\"on on-\" &"),
      ("stories/story_mount.nim", "\"on on-\" &")]
    for (file, literal) in spelled:
      let text = sources[file]
      checkpoint file & " spells " & literal
      check literal notin text
    for file in Guarded:
      checkpoint file & " imports the shared names"
      check "editor_replay_classes" in sources[file]
