## test_flow_pass_line.nim
##
## Which step stands beside a loop line while one pass is selected
## (`flow_layout.passStepForLine`).
##
## Spec: `Omniscience-Flow.md`, "A loop line the selected pass did not run":
## such a line shows nothing, never a value of another pass.
##
## The window asked the tick search first. For a line the selected pass did
## not run, that search lands on the line's step in ANOTHER pass, usually the
## previous one, and the editor showed it as this pass's value: after a
## `continue`, on an arm the pass did not take, and on the lines of a pass the
## replay server had split in two. The first case below pins that hazard; the
## others pin the answer.
##
## Imports only `flow_layout`, so it compiles with no sibling checkout, on the
## C and the JS backend.

import std/unittest

import ../../viewmodels/flow_layout

proc st(count, line, loop, iteration, ticks: int): FlowLayoutStep =
  FlowLayoutStep(stepCount: count, line: line, loopIndex: loop,
                 iteration: iteration, rrTicks: ticks)

proc skippedLineWindow(): FlowLayoutWindow =
  ## One loop over lines 2..10 with three passes; pass 1 ends at a `continue`
  ## on line 4, so it never runs line 6. Lines 9..10 are an inner loop that
  ## runs in pass 2, and line 12 runs after the loop.
  FlowLayoutWindow(
    loops: @[
      FlowLayoutLoop(),
      FlowLayoutLoop(first: 2, last: 10, registeredLine: 2,
                     rrTicksForIterations: @[10, 20, 30],
                     iterationSteps: @[
                       @[(line: 3, stepCount: 0), (line: 4, stepCount: 1),
                         (line: 6, stepCount: 2)],
                       @[(line: 3, stepCount: 3), (line: 4, stepCount: 4)],
                       @[(line: 3, stepCount: 5), (line: 6, stepCount: 6)]]),
      FlowLayoutLoop(first: 9, last: 10, registeredLine: 9,
                     rrTicksForIterations: @[33],
                     iterationSteps: @[@[(line: 10, stepCount: 7)]])],
    steps: @[
      st(0, 3, 1, 0, 11), st(1, 4, 1, 0, 12), st(2, 6, 1, 0, 13),
      st(3, 3, 1, 1, 21), st(4, 4, 1, 1, 22),
      st(5, 3, 1, 2, 31), st(6, 6, 1, 2, 32), st(7, 10, 2, 0, 34),
      st(8, 12, 0, 0, 40)])

suite "Omniscience — a loop line the selected pass did not run":

  test "the tick search alone answers with another pass's step":
    # Stopped in pass 1 at tick 22, line 6's tick search lands on its pass-0
    # step. That is the value the window used to show as pass 1's.
    let window = skippedLineWindow()
    check window.stepCountForTicks(6, 22) == 2
    check window.steps[2].iteration == 0

  test "a line of the loop the pass did not run shows nothing":
    let window = skippedLineWindow()
    check window.passStepForLine(1, 1, 6, intervalStep = 2) == NoStep

  test "a line the pass ran shows that pass's step, whatever the tick search said":
    let window = skippedLineWindow()
    check window.passStepForLine(1, 1, 4, intervalStep = 1) == 4
    check window.passStepForLine(1, 2, 6, intervalStep = 2) == 6
    check window.passStepForLine(1, 0, 6, intervalStep = 6) == 2

  test "a line outside the selected loop keeps its own step":
    let window = skippedLineWindow()
    # After the loop.
    check window.passStepForLine(1, 1, 12, intervalStep = 8) == 8
    # An inner loop's line is the inner loop's to decide.
    check window.passStepForLine(1, 1, 10, intervalStep = 7) == 7

  test "a selection that names no pass leaves the step alone":
    let window = skippedLineWindow()
    check window.passStepForLine(1, 7, 6, intervalStep = 2) == 2
    check window.passStepForLine(5, 0, 6, intervalStep = 2) == 2
    check window.passStepForLine(1, 1, 6, intervalStep = NoStep) == NoStep
