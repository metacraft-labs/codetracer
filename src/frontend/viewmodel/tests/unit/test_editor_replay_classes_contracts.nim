## test_editor_replay_classes_contracts.nim — promises of the replay facts'
## decorations (`view_vocabulary/editor_replay_classes`) that its main suite
## (`test_editor_replay_classes.nim`) does not reach, held through the
## exported procs:
##
##   * a breakpoint condition on a line with no glyph adds no glyph;
##   * a line style starts at the line's first non-blank column when the line
##     is indented with tabs (Monaco's `getLineFirstNonWhitespaceColumn`);
##   * the facts of a file's last line become decorations too, when the file
##     ends without a newline and its last line is code.
##
## No mocks: every value is the shipped type, built by the shipped code over a
## real line index.

import std/unittest
import ../../../../common/assertion_tally

import ../../../../common/view_vocabulary/editor_rows
import ../../../view_vocabulary/[editor_dom_frame, editor_replay_classes]
import ../../editor/document_version

var countedAssertions = 0
const ExpectedAssertions = 11

template ck(condition: untyped) =
  inc countedAssertions
  check condition

suite "glyphs":
  test "a condition on a line with no glyph adds no glyph":
    ck conditionalGlyphClass(glyphMarginClassOf(emNone, traced = false),
                             "x > 1") == ""
    # a line that only traces keeps its glyph, with or without a condition
    ck conditionalGlyphClass(glyphMarginClassOf(emNone, traced = true),
                             "x > 1") == "gutter-glyph-tracepoint"

suite "line styles":
  test "a tab-indented line is styled from its first non-blank column":
    const text = "fn main() {\n\tlet x = 1;\n\t  y\n}\n"
    let ix = buildLineIndex(text, DocumentVersion(0))
    let r = lineStyleRequest(ix, text, 2, "highlight", "", classSet = true)
    ck r.fromOffset == ix.lineStart(1) + 1 and r.toOffset == ix.lineEnd(1)
    let mixed = lineStyleRequest(ix, text, 3, "highlight", "", classSet = true)
    ck mixed.fromOffset == ix.lineStart(2) + 3
    # the execution line on it, through the rows' facts
    let reqs = replayRowRequests(@[EditorRow(line: 2, held: true,
      text: "\tlet x = 1;", pointer: eptExecution)], ix, text)
    ck reqs.len == 1 and reqs[0].fromOffset == ix.lineStart(1) + 1

suite "the rows' facts":
  test "the last line's facts are decorated when the file ends without a newline":
    const text = "fn main() {\n  return 1\n}"
    let ix = buildLineIndex(text, DocumentVersion(0))
    ck ix.lineCount == 3
    let reqs = replayRowRequests(@[EditorRow(line: 3, held: true, text: "}",
      pointer: eptExecution, mark: emBreakpoint, flow: efsTaken)], ix, text)
    ck reqs.len == 3
    if reqs.len == 3:
      ck reqs[0].options.className == "on on-3" and
         reqs[0].fromOffset == ix.lineStart(2)
      ck reqs[1].options.glyphMarginClassName == "gutter-glyph-breakpoint"
      ck reqs[2].options.inlineClassName == "line-flow-hit"
    # a row past the end is still no decoration
    ck replayRowRequests(@[EditorRow(line: 4, held: true,
      pointer: eptExecution)], ix, text).len == 0

whenEveryTestRan "the file's assertions all ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
