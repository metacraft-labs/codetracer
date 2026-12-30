## test_flow_pass_line.nim
##
## Which step stands beside a loop line while one pass is selected
## (`flow_layout.passStepForLine`), and whether a nested loop's step lies in
## the selected passes of the loops enclosing it
## (`flow_layout.inSelectedEnclosingPasses`).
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

proc nestedWindow(): FlowLayoutWindow =
  ## An outer loop over lines 2..14 with four passes (ticks 10, 20, 30, 40).
  ## An inner loop over lines 5..7 runs under an `if`, only in outer passes 0
  ## and 2; its two passes begin at ticks 13 and 33. A third loop over lines
  ## 9..12 holds a fourth over 10..11; both run in every outer pass. A last
  ## loop over lines 16..18 is outside the outer one.
  FlowLayoutWindow(
    loops: @[
      FlowLayoutLoop(),
      FlowLayoutLoop(first: 2, last: 14, registeredLine: 3,
                     rrTicksForIterations: @[10, 20, 30, 40]),
      FlowLayoutLoop(first: 5, last: 7, registeredLine: 6,
                     rrTicksForIterations: @[13, 33],
                     iterationSteps: @[@[(line: 6, stepCount: 0)],
                                       @[(line: 6, stepCount: 1)]]),
      FlowLayoutLoop(first: 9, last: 12, registeredLine: 10,
                     rrTicksForIterations: @[15, 25, 35, 45]),
      FlowLayoutLoop(first: 10, last: 11, registeredLine: 11,
                     rrTicksForIterations: @[16, 26, 36, 46]),
      FlowLayoutLoop(first: 16, last: 18, registeredLine: 17,
                     rrTicksForIterations: @[50])],
    steps: @[
      st(0, 6, 2, 0, 14), st(1, 6, 2, 1, 34),
      st(2, 11, 4, 0, 17), st(3, 11, 4, 1, 27), st(4, 11, 4, 2, 37),
      st(5, 11, 4, 3, 47), st(6, 17, 5, 0, 51)])

suite "Omniscience — a nested loop whose selected pass is not in the enclosing loop's":

  test "the inner loop's own selection answers with an earlier outer pass's step":
    # Stopped in outer pass 3 (tick 42), where the inner loop did not run.
    # Its selected pass is the last begun before the stop, pass 1, from outer
    # pass 2: the value the window used to show.
    let window = nestedWindow()
    check window.passStepForLine(2, 1, 6, intervalStep = 1) == 1
    check window.steps[1].rrTicks < 40

  test "that step lies outside the enclosing loop's selected pass, so the line shows nothing":
    let window = nestedWindow()
    check not window.inSelectedEnclosingPasses(2, 1, [-1, 3, 1, 3, 3, 0])
    # Outer pass 1, where the inner loop did not run either.
    check not window.inSelectedEnclosingPasses(2, 0, [-1, 1, 0, 1, 1, 0])

  test "a nested loop that ran in the selected pass keeps its step":
    let window = nestedWindow()
    check window.inSelectedEnclosingPasses(2, 1, [-1, 2, 1, 2, 2, 0])
    check window.inSelectedEnclosingPasses(2, 0, [-1, 0, 0, 0, 0, 0])
    # The last outer pass extends to the end of the loop.
    check window.inSelectedEnclosingPasses(4, 5, [-1, 3, 1, 3, 3, 0])

  test "three levels: the step must lie in both enclosing loops' selected passes":
    let window = nestedWindow()
    check window.inSelectedEnclosingPasses(4, 3, [-1, 1, 0, 1, 1, 0])
    # Within the outer pass, but not the middle loop's selected pass.
    check not window.inSelectedEnclosingPasses(4, 3, [-1, 1, 0, 0, 1, 0])
    # Within the middle loop's pass but outside the outer's.
    check not window.inSelectedEnclosingPasses(4, 4, [-1, 1, 0, 2, 2, 0])

  test "loops beside each other, or outside, are not consulted":
    let window = nestedWindow()
    # Loop 3 (lines 9..12) does not enclose loop 2 (lines 5..7), and loop 5
    # lies after the outer loop: their selections change nothing.
    check window.inSelectedEnclosingPasses(2, 1, [-1, 2, 1, 0, 0, 0])
    check window.inSelectedEnclosingPasses(5, 6, [-1, 0, 0, 0, 0, 0])

  test "an enclosing loop with a single pass holds every step after it began":
    var window = nestedWindow()
    window.loops[1].rrTicksForIterations = window.loops[1].rrTicksForIterations[0 .. 0]
    check window.inSelectedEnclosingPasses(2, 1, [-1, 0, 1, 0, 0, 0])

  test "a selection that names no pass, or no loop, leaves the step alone":
    let window = nestedWindow()
    check window.inSelectedEnclosingPasses(2, 1, [-1, -1, 1, -1, -1, -1])
    check window.inSelectedEnclosingPasses(2, 1, [-1, 9, 1, 0, 0, 0])
    check window.inSelectedEnclosingPasses(2, 1, [])
    check window.inSelectedEnclosingPasses(7, 1, [-1, 3, 1, 3, 3, 0])
    check window.inSelectedEnclosingPasses(2, NoStep, [-1, 3, 1, 3, 3, 0])

proc endedLoopWindow(): FlowLayoutWindow =
  ## A `while (k < n or` / `total < 0):` loop over lines 2..4 (header 2..3,
  ## body 4) with two rounds, beginning at ticks 10 and 20. The check that
  ## ended it, at ticks 30 (line 2) and 31 (line 3, which only that check
  ## reached), is no round: the replay server gives it to no loop. Line 6
  ## runs after the loop, at tick 40.
  FlowLayoutWindow(
    loops: @[
      FlowLayoutLoop(),
      FlowLayoutLoop(first: 2, last: 4, registeredLine: 2,
                     rrTicksForIterations: @[10, 20],
                     iterationSteps: @[@[(line: 2, stepCount: 0), (line: 4, stepCount: 1)],
                                       @[(line: 2, stepCount: 2), (line: 4, stepCount: 3)]])],
    steps: @[
      st(0, 2, 1, 0, 10), st(1, 4, 1, 0, 12), st(2, 2, 1, 1, 20),
      st(3, 4, 1, 1, 22), st(4, 2, 0, 0, 30), st(5, 3, 0, 0, 31),
      st(6, 6, 0, 0, 40)])

proc innerAgainWindow(): FlowLayoutWindow =
  ## An outer loop over lines 2..8 with three rounds (ticks 0, 100, 200),
  ## and an inner loop over lines 4..6 that runs two rounds in each (ticks
  ## 10, 20; 110, 120; 210, 220). Each entry's ending check, on line 4, is a
  ## step of the outer round it ran in, in no table: ticks 30, 130 and 230.
  FlowLayoutWindow(
    loops: @[
      FlowLayoutLoop(),
      FlowLayoutLoop(first: 2, last: 8, registeredLine: 2,
                     rrTicksForIterations: @[0, 100, 200],
                     iterationSteps: @[@[(line: 2, stepCount: 0)],
                                       @[(line: 2, stepCount: 4)],
                                       @[(line: 2, stepCount: 8)]]),
      FlowLayoutLoop(first: 4, last: 6, registeredLine: 4,
                     rrTicksForIterations: @[10, 20, 110, 120, 210, 220],
                     iterationSteps: @[@[(line: 4, stepCount: 1)], @[(line: 4, stepCount: 2)],
                                       @[(line: 4, stepCount: 5)], @[(line: 4, stepCount: 6)],
                                       @[(line: 4, stepCount: 9)], @[(line: 4, stepCount: 10)]])],
    steps: @[
      st(0, 2, 1, 0, 0), st(1, 4, 2, 0, 10), st(2, 4, 2, 1, 20), st(3, 4, 1, 0, 30),
      st(4, 2, 1, 1, 100), st(5, 4, 2, 2, 110), st(6, 4, 2, 3, 120), st(7, 4, 1, 1, 130),
      st(8, 2, 1, 2, 200), st(9, 4, 2, 4, 210), st(10, 4, 2, 5, 220), st(11, 4, 1, 2, 230)])

suite "Omniscience — the check that ended a loop, shown once the debugger has passed it":

  test "stopped before the loop: neither the check nor a line only it reached":
    let window = endedLoopWindow()
    check window.beforeItsLoopEnded(4, 5)
    check window.beforeItsLoopEnded(5, 5)

  test "stopped inside the last round, on the header as it begins included":
    let window = endedLoopWindow()
    check window.beforeItsLoopEnded(4, 22)
    check window.beforeItsLoopEnded(5, 22)
    check window.beforeItsLoopEnded(4, 20)

  test "stopped on the check, or after the loop: it is shown":
    let window = endedLoopWindow()
    check not window.beforeItsLoopEnded(4, 30)
    check window.beforeItsLoopEnded(5, 30)
    check not window.beforeItsLoopEnded(4, 31)
    check not window.beforeItsLoopEnded(5, 40)

  test "the loop's own steps and the lines outside it are never held back":
    let window = endedLoopWindow()
    for step in 0 .. 3:
      check not window.beforeItsLoopEnded(step, 5)
    check not window.beforeItsLoopEnded(6, 5)
    check not window.beforeItsLoopEnded(NoStep, 5)
    check not window.beforeItsLoopEnded(99, 5)

  test "an inner loop run again: stopped in the second outer round, no other round's check":
    let window = innerAgainWindow()
    # Before the inner loop, inside its last round, and after it.
    check window.beforeItsLoopEnded(7, 105)
    check window.beforeItsLoopEnded(11, 105)
    check window.beforeItsLoopEnded(7, 125)
    check window.beforeItsLoopEnded(11, 125)
    check not window.beforeItsLoopEnded(7, 135)
    check window.beforeItsLoopEnded(11, 135)
    # The first round's check has been passed: the outer round's own
    # selection decides whether it is shown, as for any outer step.
    check not window.beforeItsLoopEnded(3, 105)
    # The inner loop's own steps are never held back.
    check not window.beforeItsLoopEnded(10, 105)

  test "after the inner loop, its header shows its ending check through the outer round":
    let window = innerAgainWindow()
    # Stopped after the inner loop in the second outer round: the tick search
    # on line 4 chose that round's ending check, step 7.
    check window.passStepForLine(1, 1, 4, intervalStep = 7) == 7
    check not window.beforeItsLoopEnded(7, 135)
    # Another outer round selected: not its value.
    check window.passStepForLine(1, 2, 4, intervalStep = 7) == NoStep
    check window.passStepForLine(1, 0, 4, intervalStep = 7) == NoStep
