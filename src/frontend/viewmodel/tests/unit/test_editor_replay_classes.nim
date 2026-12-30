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
import ../../../view_vocabulary/[editor_dom_frame, editor_replay_classes]
import ../../editor/document_version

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
    # D-56: a branch mark covers the condition's text, not the whole row.
    check not isWholeLineStyle("flow-taken", classSet = true)
    check not isWholeLineStyle("flow-not-taken", classSet = true)
    check not isWholeLineStyle("highlight", classSet = true)
    check not isWholeLineStyle("", classSet = true)
    check flowRowInlineClass(efsTaken) == "line-flow-hit"
    check flowRowInlineClass(efsNotTaken) == "line-flow-skip"
    check flowRowInlineClass(efsUnknown) == ""

  test "a row's facts become the desktop's decorations":
    let text = "fn main() {\n    let x = 1;\n\n}\n"
    let ix = buildLineIndex(text, DocumentVersion(0))
    let rows = @[
      EditorRow(line: 2, held: true, text: "    let x = 1;", pointer: eptExecution,
                mark: emBreakpoint, flow: efsTaken),
      EditorRow(line: 3, held: true, pointer: eptInspection, mark: emNone,
                flow: efsNotTaken),
      EditorRow(line: 9, held: true, pointer: eptExecution)]   # past the end
    let reqs = replayRowRequests(rows, ix, text)
    check reqs.len == 4
    # The execution line: whole-line, from the first non-blank column.
    check reqs[0].options.className == "on on-2"
    check reqs[0].options.isWholeLine
    check reqs[0].fromOffset == ix.lineStart(1) + 4
    check reqs[0].toOffset == ix.lineEnd(1)
    # The breakpoint: an empty range at the line's start, in the glyph margin.
    check reqs[1].options.glyphMarginClassName == "gutter-glyph-breakpoint"
    check reqs[1].fromOffset == ix.lineStart(1) and reqs[1].toOffset == ix.lineStart(1)
    # The flow: an inline class with no class, so whole-line.
    check reqs[2].options.inlineClassName == "line-flow-hit"
    check reqs[2].options.className == "" and reqs[2].options.isWholeLine
    # The blank line not taken: no execution class for the inspection cursor.
    check reqs[3].options.inlineClassName == "line-flow-skip"
    check reqs[3].fromOffset == ix.lineStart(2)
    var t = initDecorationTable(DocumentVersion(0))
    discard t.deltaDecorations([], reqs)
    let byLine = t.decorationsByLine(ix, 0, ix.lineCount - 1)
    check "on on-2" in byLine[1].lineClasses
    check "gutter-glyph-breakpoint" in byLine[1].glyphClasses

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
