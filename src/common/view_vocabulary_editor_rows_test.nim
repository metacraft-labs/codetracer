## Behaviour tests for `view_vocabulary/editor_rows`: the medium-free row
## model a source editor draws from, on every front-end.
##
## Written against a mutation pass over the module (one small change at a
## time to its source, the existing suites run, the survivors read): every
## case below fails on at least one change that kept the rest of the tree
## green, and asserts a promise the module's own documentation makes — the
## whole-word rule for inline values, the mark ranking (armed breakpoint >
## tracepoint > disabled breakpoint), the execution pointer winning over the
## inspection cursor, and the filed producer-gap register answering for
## itself.

import std/unittest
import assertion_tally

import view_vocabulary/editor_rows

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const ExpectedAssertions = 73
  ## Written from a run; the whole-run check at the end of the file compares.

func bp(path: string; line: int; enabled = true): EditorPoint =
  EditorPoint(path: path, line: line, kind: epkBreakpoint, enabled: enabled)

func tp(path: string; line: int): EditorPoint =
  EditorPoint(path: path, line: line, kind: epkTracepoint, enabled: true)

func ev(name, value: string): EditorValue =
  EditorValue(name: name, value: value)

suite "editor_rows: the four concerns and the filed producer gaps":

  test "the concerns are PLAT-22's four, spelled as the milestone spells them":
    ck EditorConcerns.card == 4
    ck EditorConcerns == {ecExecutionPointer, ecLineStatus, ecInlineValues,
                          ecFlowOverlay}
    ck $ecExecutionPointer == "execution pointer"
    ck $ecLineStatus == "per-line status"
    ck $ecInlineValues == "inline values"
    ck $ecFlowOverlay == "flow overlay"

  test "each filed gap answers to its own id, under its filed name":
    ck $pgMarksHaveNoProducer == "PLAT22-PG1"
    ck $pgInlineValuesDiverge == "PLAT22-PG3"
    for id in EditorProducerGapId:
      ck filedGap(id).id == id
      ck FiledEditorGaps[id].id == id

  test "each filed gap names its concern and the layer that owes the producer":
    ck filedGap(pgMarksHaveNoProducer).concern == ecLineStatus
    ck filedGap(pgMarksHaveNoProducer).subject == "viewmodel"
    ck filedGap(pgInlineValuesDiverge).concern == ecInlineValues
    ck filedGap(pgInlineValuesDiverge).subject == "front-end"

  test "a filed gap carries a measurement and a remedy, not an opinion":
    for id in EditorProducerGapId:
      ck filedGap(id).measurement.len > 0
      ck filedGap(id).remedy.len > 0

  test "the concerns with a filed gap are read out of the register":
    ck concernsWithFiledGap() == {ecLineStatus, ecInlineValues}
    ck ecExecutionPointer notin concernsWithFiledGap()
    ck ecFlowOverlay notin concernsWithFiledGap()

suite "editor_rows: inline values attach to whole words only":

  test "a name matches as a whole word, at the start, middle and end of a line":
    ck mentionsWord("sum = 1", "sum")
    ck mentionsWord("let total = sum + 1", "sum")
    ck mentionsWord("return sum", "sum")
    ck mentionsWord("f(sum)", "sum")

  test "a name inside a longer identifier is not a mention":
    ck not mentionsWord("let summary = 1", "sum")
    ck not mentionsWord("let checksum = 1", "sum")
    ck not mentionsWord("let resumed = 1", "sum")

  test "letters of either case, digits and underscore all continue a word":
    ck not mentionsWord("Xsum = 1", "sum")
    ck not mentionsWord("sumX = 1", "sum")
    ck not mentionsWord("x1 = 2", "x")
    ck not mentionsWord("my_sum = 1", "sum")
    ck not mentionsWord("sum_of = 1", "sum")

  test "a later whole-word occurrence is found after an embedded one":
    ck mentionsWord("summary = sum", "sum")
    ck mentionsWord("checksum(sum)", "sum")

  test "the empty name mentions nothing":
    ck not mentionsWord("a + b", "")
    ck not mentionsWord("", "")

  test "values are filtered to the line's names, in the producer's order":
    let values = @[ev("b", "2"), ev("a", "1"), ev("c", "3")]
    ck valuesForLine("let x = a + b", values) == @[ev("b", "2"), ev("a", "1")]
    ck valuesForLine("echo c", values) == @[ev("c", "3")]
    ck valuesForLine("let abc = 0", values).len == 0
    ck valuesForLine("", values).len == 0

suite "editor_rows: the mark on a line":

  test "only the points of this file on this line mark it":
    let points = @[bp("other.nim", 3), tp("other.nim", 3), bp("main.nim", 4)]
    ck markFor(points, "main.nim", 3) == emNone
    ck markFor(points, "main.nim", 4) == emBreakpoint
    ck markFor(points, "other.nim", 3) == emBreakpointTracepoint

  test "a line number below 1 names no line, so it carries no mark":
    ck markFor(@[bp("main.nim", 0)], "main.nim", 0) == emNone
    ck markFor(@[tp("main.nim", -1)], "main.nim", -1) == emNone

  test "each kind of point alone draws its own mark":
    ck markFor(@[bp("m.nim", 1)], "m.nim", 1) == emBreakpoint
    ck markFor(@[bp("m.nim", 1, enabled = false)], "m.nim", 1) ==
      emBreakpointDisabled
    ck markFor(@[tp("m.nim", 1)], "m.nim", 1) == emTracepoint
    ck markFor(newSeq[EditorPoint](), "m.nim", 1) == emNone

  test "the ranking is armed breakpoint, then tracepoint, then disabled":
    # An armed breakpoint and a tracepoint share the one glyph lane.
    ck markFor(@[tp("m.nim", 2), bp("m.nim", 2)], "m.nim", 2) ==
      emBreakpointTracepoint
    # A line carrying an armed and a disabled breakpoint is a line that stops.
    ck markFor(@[bp("m.nim", 2, enabled = false), bp("m.nim", 2)], "m.nim", 2) ==
      emBreakpoint
    ck markFor(@[bp("m.nim", 2), bp("m.nim", 2, enabled = false)], "m.nim", 2) ==
      emBreakpoint
    # A tracepoint records; a disabled breakpoint does nothing.
    ck markFor(@[tp("m.nim", 2), bp("m.nim", 2, enabled = false)], "m.nim", 2) ==
      emTracepoint
    ck markFor(@[bp("m.nim", 2, enabled = false), tp("m.nim", 2)], "m.nim", 2) ==
      emTracepoint

suite "editor_rows: the execution pointer and the inspection cursor":

  test "the stopped line carries the execution pointer":
    ck pointerFor(5, 5, 0) == eptExecution
    ck pointerFor(4, 5, 0) == eptNone

  test "the inspected line carries the inspection cursor":
    ck pointerFor(7, 5, 7) == eptInspection
    ck pointerFor(5, 5, 7) == eptExecution

  test "execution wins on a line that is both":
    ck pointerFor(5, 5, 5) == eptExecution

  test "no execution pointer when the debugger is not stopped in this file":
    ck pointerFor(5, 0, 5) == eptInspection
    ck pointerFor(5, 0, 0) == eptNone
    ck pointerFor(5, -1, 0) == eptNone

  test "a line number below 1 carries neither cursor":
    ck pointerFor(0, 0, 0) == eptNone
    ck pointerFor(-1, -1, -1) == eptNone

suite "editor_rows: a medium's support table":

  test "supportOf reads the concern asked about":
    let table: EditorConcernSupport =
      [esRendered, esDegraded, esAbsent, esRendered]
    ck supportOf(table, ecExecutionPointer) == esRendered
    ck supportOf(table, ecLineStatus) == esDegraded
    ck supportOf(table, ecInlineValues) == esAbsent
    ck supportOf(table, ecFlowOverlay) == esRendered

  test "rendered concerns are exactly the drawn ones, not the reported ones":
    let table: EditorConcernSupport =
      [esRendered, esDegraded, esAbsent, esRendered]
    ck renderedConcerns(table) == {ecExecutionPointer, ecFlowOverlay}
    let none: EditorConcernSupport =
      [esDegraded, esDegraded, esAbsent, esAbsent]
    ck renderedConcerns(none) == {}

whenEveryTestRan "every assertion above ran":
  echo "CHECKS: " & $countedAssertions
  check countedAssertions == ExpectedAssertions
