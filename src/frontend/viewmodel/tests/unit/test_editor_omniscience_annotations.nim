## The main code editor's Inline and Timeline values
## (`viewmodels/editor_omniscience_annotations`): what each line carries, and
## which pass of a loop the Timeline's table shows.

import std/unittest
import ../../viewmodels/[diff_document, editor_omniscience_annotations, flow_layout,
                         review_flow_overlay]
import ../../../ui/review_flow_adapter
from ../../json_ints import Tick

proc loopWindow(): FlowLayoutWindow =
  ## A total set before a loop, then a loop of five passes over one body line.
  ## Every step also records `unused`, as a Ruby recording records every local
  ## on every line.
  var steps = @[
    FlowLayoutStep(stepCount: 0, line: 2, loopIndex: 0, iteration: 0,
                   rrTicks: 5, exprOrder: @["total", "unused"],
                   beforeValues: @[
                     FlowValueText(expression: "total", text: "nil"),
                     FlowValueText(expression: "unused", text: "nil")],
                   afterValues: @[
                     FlowValueText(expression: "total", text: "0")])]
  var iterationSteps: seq[seq[tuple[line: int, stepCount: int]]] = @[]
  var ticks: seq[Tick] = @[]
  for pass in 0 .. 4:
    let index = steps.len
    steps.add(FlowLayoutStep(
      stepCount: index, line: 4, loopIndex: 1, iteration: pass,
      rrTicks: 10 * (pass + 1) + 1, exprOrder: @["total", "i", "unused"],
      beforeValues: @[
        FlowValueText(expression: "total", text: $(pass * 10)),
        FlowValueText(expression: "i", text: $pass),
        FlowValueText(expression: "unused", text: "nil")],
      afterValues: @[
        FlowValueText(expression: "total", text: $((pass + 1) * 10))]))
    iterationSteps.add(@[(line: 4, stepCount: index)])
    ticks.add(Tick(10 * (pass + 1)))
  FlowLayoutWindow(
    tabSize: 4,
    sourceLines: @[
      "def run",
      "  total = 0",
      "  5.times do |i|",
      "    total += 10",
      "  end",
      "end"],
    loops: @[
      FlowLayoutLoop(),
      FlowLayoutLoop(first: 3, last: 5, registeredLine: 3,
                     stepCounts: @[1, 2, 3, 4, 5],
                     rrTicksForIterations: ticks,
                     iterationSteps: iterationSteps)],
    steps: steps)

proc chipNames(chips: seq[ReviewValueChip]): seq[string] =
  for chip in chips:
    result.add(chip.name)

suite "Editor Omniscience — Inline and Timeline values":

  test "the whole file is a document of context lines numbered as in the file":
    let doc = wholeFileDocument(["a", "b"])
    check doc.lines.len == 2
    check doc.lines[1].text == "b"
    check doc.lines[1].newNumber == 2
    check doc.lines[1].kind == dlkContext

  test "a value's chip text says whether the line read it, wrote it or changed it":
    check chipOfLabel(FlowLabel(expression: "x", beforeText: "1",
                                afterText: "2", mode: fvmBeforeAndAfter)).text == "1 => 2"
    check chipOfLabel(FlowLabel(expression: "x", afterText: "2",
                                mode: fvmAfter)).text == "=> 2"
    check chipOfLabel(FlowLabel(expression: "x", beforeText: "1",
                                mode: fvmBefore)).text == "1"

  test "only names written on the line are kept, as whole names":
    check nameOnLine("  order.state = 1", "order")
    check not nameOnLine("  orders.each do", "order")
    check not nameOnLine("  puts total2", "total")
    check nameOnLine("end", "<return_value>")

  test "a line outside every loop has one column with its values":
    let anns = editorOmniscienceAnnotations(
      loopWindow(), locationTicks = 51, sourceLines = loopWindow().sourceLines)
    check anns.len == 2
    check anns[0].modelLine == 2
    check chipNames(anns[0].values) == @["total"]   # `unused` is not on the line
    check anns[0].values[0].text == "nil => 0"
    check anns[0].columns.len == 1
    check anns[0].columns[0].selected

  test "a loop line shows the selected pass, and its table starts a few passes before":
    let anns = editorOmniscienceAnnotations(
      loopWindow(), locationTicks = 51,
      selectedIterations = [(loopIndex: 1, iteration: 4)],
      sourceLines = loopWindow().sourceLines)
    let body = anns[1]
    check body.modelLine == 4
    check body.loop == 1
    check body.iteration == 4
    check chipNames(body.values) == @["total"]
    check body.values[0].text == "40 => 50"
    check body.columns.len == 1 + EditorTimelinePassesBefore
    check body.columns[0].iteration == 4 - EditorTimelinePassesBefore
    check body.columns[^1].iteration == 4
    check body.columns[^1].selected
    check not body.columns[0].selected

  test "the loop control's pass moves the table and the values":
    let anns = editorOmniscienceAnnotations(
      loopWindow(), locationTicks = 51,
      selectedIterations = [(loopIndex: 1, iteration: 1)],
      sourceLines = loopWindow().sourceLines)
    let body = anns[1]
    check body.values[0].text == "10 => 20"
    check body.columns[0].iteration == 0
    check body.columns[1].selected
    check body.columns.len == 5

  test "the table is capped at its column budget":
    let anns = editorOmniscienceAnnotations(
      loopWindow(), locationTicks = 51,
      selectedIterations = [(loopIndex: 1, iteration: 0)],
      sourceLines = loopWindow().sourceLines, maxColumns = 2)
    check anns[1].columns.len == 2

  test "a line past the editor's text is not annotated":
    let anns = editorOmniscienceAnnotations(
      loopWindow(), locationTicks = 51, sourceLines = ["def run", "  total = 0"])
    check anns.len == 1
