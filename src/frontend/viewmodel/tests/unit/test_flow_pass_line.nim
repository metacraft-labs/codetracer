## test_flow_pass_line.nim
##
## Which step stands beside a loop line while one pass is selected
## (`flow_layout.passStepForLine`), and which pass a nested loop shows within
## the selected passes of the loops enclosing it (`flow_layout.shownPass`).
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

  # The cases below ask `shownPass`, which decides by the tick at which the
  # loop's selected pass BEGAN: it must lie in the selected pass of every loop
  # enclosing that loop (by source lines).

  test "that pass lies outside the enclosing loop's selected pass, so the line shows nothing":
    let window = nestedWindow()
    # Inner pass 1 began at tick 33; outer pass 3 runs from 40.
    check window.shownPass(2, [-1, 3, 1, 3, 3, 0]) == NoPass
    # Outer pass 1 (ticks 20..30), where the inner loop did not run either;
    # inner pass 0 began at 13.
    check window.shownPass(2, [-1, 1, 0, 1, 1, 0]) == NoPass

  test "a nested loop that ran in the selected pass keeps its pass":
    let window = nestedWindow()
    check window.shownPass(2, [-1, 2, 1, 2, 2, 0]) == 1
    check window.shownPass(2, [-1, 0, 0, 0, 0, 0]) == 0
    # The last outer pass extends to the end of the loop: loop 4's pass 3
    # began at 46, after outer pass 3 began at 40 and loop 3's at 45.
    check window.shownPass(4, [-1, 3, 1, 3, 3, 0]) == 3

  test "three levels: the pass must lie in both enclosing loops' selected passes":
    let window = nestedWindow()
    # Loop 4's pass 1 began at 26: in outer pass 1 (20..30) and in loop 3's
    # pass 1 (25..35).
    check window.shownPass(4, [-1, 1, 0, 1, 1, 0]) == 1
    # Within the outer pass, but not the middle loop's selected pass (15..25).
    check window.shownPass(4, [-1, 1, 0, 0, 1, 0]) == NoPass
    # Loop 4's pass 2 began at 36: within the middle loop's pass 2 (35..45)
    # but outside the outer's pass 1.
    check window.shownPass(4, [-1, 1, 0, 2, 2, 0]) == NoPass

  test "loops beside each other, or outside, are not consulted":
    let window = nestedWindow()
    # Loop 3 (lines 9..12) does not enclose loop 2 (lines 5..7), and loop 5
    # lies after the outer loop: their selections change nothing.
    check window.shownPass(2, [-1, 2, 1, 0, 0, 0]) == 1
    # Loop 5's pass 0 began at 50, outside outer pass 0 (10..20); the outer
    # loop does not enclose it.
    check window.shownPass(5, [-1, 0, 0, 0, 0, 0]) == 0

  test "an enclosing loop with a single pass holds every pass begun after it began":
    var window = nestedWindow()
    window.loops[1].rrTicksForIterations = window.loops[1].rrTicksForIterations[0 .. 0]
    check window.shownPass(2, [-1, 0, 1, 0, 0, 0]) == 1

  test "an enclosing selection that names no pass leaves the loop's pass alone":
    let window = nestedWindow()
    check window.shownPass(2, [-1, -1, 1, -1, -1, -1]) == 1
    check window.shownPass(2, [-1, 9, 1, 0, 0, 0]) == 1

  test "a loop with no selection of its own, or no such loop, shows no pass":
    # Unlike the step rule this replaced, which left a step alone here,
    # `shownPass` has no pass to show when the loop itself is not selected.
    let window = nestedWindow()
    check window.shownPass(2, []) == NoPass
    check window.shownPass(7, [-1, 3, 1, 3, 3, 0]) == NoPass
    check window.shownPass(2, [-1, 3, NoPass, 3, 3, 0]) == NoPass
    check window.shownPass(2, [-1, 3, 2, 3, 3, 0]) == NoPass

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

  test "stopped on the check that ended the loop, its line has that check's step":
    let window = endedLoopWindow()
    check window.stepCountForTicks(2, 30, stopLine = true) == 4
    check window.stepCountForTicks(2, 29) == 2
    # A round's own line still has that round's step.
    check window.passStepForLine(1, 1, 2, window.stepCountForTicks(2, 20, stopLine = true)) == 2

  test "a line of the last round that shares its tick with that check: the round's step":
    var window = endedLoopWindow()
    window.steps[4].rrTicks = 22 # as line 4 in the last round
    check window.passStepForLine(1, 1, 2, window.stepCountForTicks(2, 22)) == 2
    check window.stepCountForTicks(2, 22, stopLine = true) == 4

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

proc skippedInnerWindow(): FlowLayoutWindow =
  ## The steps the window received for `cond_while` (test-programs/python/
  ## nested_loops.py) in its first three outer passes: a `while` over lines
  ## 28..30 inside a `for` over lines 24..31, under an `if` the second outer
  ## pass did not take. Step 12 is the check that ended the inner loop in the
  ## first outer pass; it belongs to that pass, on the inner loop's line.
  FlowLayoutWindow(
    loops: @[
      FlowLayoutLoop(),
      FlowLayoutLoop(first: 24, last: 31, registeredLine: 24,
                     rrTicksForIterations: @[217, 229, 233],
                     iterationSteps: @[
                       @[(line: 24, stepCount: 0), (line: 25, stepCount: 1)],
                       @[(line: 24, stepCount: 6), (line: 25, stepCount: 7)],
                       @[(line: 24, stepCount: 8), (line: 25, stepCount: 9)]]),
      FlowLayoutLoop(first: 28, last: 30, registeredLine: 28,
                     rrTicksForIterations: @[221, 224, 237],
                     iterationSteps: @[
                       @[(line: 28, stepCount: 2), (line: 29, stepCount: 3)],
                       @[(line: 28, stepCount: 4), (line: 29, stepCount: 5)],
                       @[(line: 28, stepCount: 10), (line: 29, stepCount: 11)]])],
    steps: @[
      st(0, 24, 1, 0, 217), st(1, 25, 1, 0, 218),
      st(2, 28, 2, 0, 221), st(3, 29, 2, 0, 222),
      st(4, 28, 2, 1, 224), st(5, 29, 2, 1, 225),
      st(6, 24, 1, 1, 229), st(7, 25, 1, 1, 230),
      st(8, 24, 1, 2, 233), st(9, 25, 1, 2, 234),
      st(10, 28, 2, 2, 237), st(11, 29, 2, 2, 238),
      st(12, 28, 1, 0, 227)])

suite "Omniscience — the pass a loop shows, and the step its control is built from":

  test "a nested loop the selected outer pass skipped shows no pass":
    # Stopped on line 25 in the second outer pass: the inner loop's last pass
    # begun is its second, of the first outer pass.
    let window = skippedInnerWindow()
    check window.shownPass(2, [NoPass, 1, 1]) == NoPass
    check window.shownPass(1, [NoPass, 1, 1]) == 1

  test "a nested loop shows its pass within the selected outer pass":
    let window = skippedInnerWindow()
    check window.shownPass(2, [NoPass, 0, 0]) == 0
    check window.shownPass(2, [NoPass, 0, 1]) == 1
    check window.shownPass(2, [NoPass, 2, 2]) == 2
    # Stopped in the third outer pass before its inner loop: the second
    # inner pass is the last begun, and it is another outer pass's.
    check window.shownPass(2, [NoPass, 2, 1]) == NoPass

  test "choosing an inner pass of another outer pass takes the outer loop along":
    let window = innerAgainWindow()
    # Stopped in the first outer pass; the inner loop's third pass ran in the
    # second, its fifth in the third.
    check window.selectionWithPass(2, 2, [NoPass, 0, 1]) == @[NoPass, 1, 2]
    check window.selectionWithPass(2, 4, [NoPass, 0, 1]) == @[NoPass, 2, 4]
    check window.selectionWithPass(2, 0, [NoPass, 2, 5]) == @[NoPass, 0, 0]
    check window.shownPass(2, window.selectionWithPass(2, 2, [NoPass, 0, 1])) == 2
    # The outer loop's own choice leaves the inner one where it is.
    check window.selectionWithPass(1, 2, [NoPass, 0, 1]) == @[NoPass, 2, 1]
    # No such pass, no such loop, a loop without a selection.
    check window.selectionWithPass(2, 6, [NoPass, 0, 1]) == @[NoPass, 0, 1]
    check window.selectionWithPass(2, NoPass, [NoPass, 0, 1]) == @[NoPass, 0, 1]
    check window.selectionWithPass(3, 0, [NoPass, 0, 1]) == @[NoPass, 0, 1]
    check window.selectionWithPass(2, 2, [NoPass, 0]) == @[NoPass, 0]

  test "no pass selected, or none that exists":
    let window = skippedInnerWindow()
    check window.shownPass(2, [NoPass, 0, NoPass]) == NoPass
    check window.shownPass(2, [NoPass, 0, 3]) == NoPass
    check window.shownPass(2, [NoPass, 0]) == NoPass
    check window.shownPass(3, [NoPass, 0, 0]) == NoPass
    check window.shownPass(NoPass, [NoPass, 0, 0]) == NoPass

  test "after the loop, its control is built from its last pass, not from the ending check":
    let window = endedLoopWindow()
    let control = window.loopControlStep(1, 1)
    check control != NoStep
    check window.steps[control].loopIndex == 1
    check window.steps[control].iteration == 1
    check window.steps[control].line == window.loops[1].registeredLine

  test "a pass without a step on the registered line takes the last one before it":
    var window = skippedInnerWindow()
    window.loops[2].iterationSteps[2] = @[(line: 29, stepCount: 11)]
    window.steps[10].line = 29
    check window.loopControlStep(2, 2) == 4
    check window.loopControlStep(2, 1) == 4
    check window.loopControlStep(2, 0) == 2
    # No pass selected: the first there is.
    check window.loopControlStep(2, NoPass) == 2

  test "a loop whose registered line never ran, and a loop that does not exist":
    var window = skippedInnerWindow()
    window.loops[2].registeredLine = 27
    check window.loopControlStep(2, 1) == NoStep
    # Only the ending check stands on the registered line: not its own step.
    window.loops[2].registeredLine = 28
    for own in [2, 4, 10]:
      window.steps[own].line = 29
    for pass in window.loops[2].iterationSteps.mitems:
      pass = @[]
    check window.loopControlStep(2, 1) == NoStep
    check window.loopControlStep(3, 0) == NoStep
    check window.loopControlStep(NoPass, 0) == NoStep

suite "Omniscience — a stop in the window's own call, or in another one":

  let window = FlowLayoutWindow(steps: @[
    FlowLayoutStep(line: 1, rrTicks: 1), FlowLayoutStep(line: 30, rrTicks: 280)])

  func at(key: string; first, last, ticks: int; line = 12; path = "a.rb"): FlowStopPlace =
    FlowStopPlace(key: key, path: path, functionFirst: first, functionLast: last,
                  rrTicks: ticks, line: line)

  test "a function called from a script's top level is another call":
    # The top level has no lines of its own, and its ticks span the call.
    check not window.sameCallAsWindow(at("0", 0, 0, 1), at("1", 12, 21, 32))
    check not window.sameCallAsWindow(at("", 0, 0, 1), at("", 12, 21, 32))
    check not window.sameCallAsWindow(at("1", 12, 21, 32), at("0", 0, 0, 41))

  test "a second call of the same function is another call":
    check not window.sameCallAsWindow(at("1", 12, 21, 32), at("2", 12, 21, 60))

  test "a step within one call stays in its window":
    check window.sameCallAsWindow(at("1", 12, 21, 32), at("1", 12, 21, 36))
    check window.sameCallAsWindow(at("0", 0, 0, 1), at("0", 0, 0, 41))
    # An engine that names no calls: the function's lines decide.
    check window.sameCallAsWindow(at("", 12, 21, 32), at("", 12, 21, 36))
    check not window.sameCallAsWindow(at("", 12, 21, 32), at("", 23, 33, 36))

  test "a script's top level on a function's `def` line is still the top level":
    # The engine names one call for both and reports the function's lines there.
    check window.sameCallAsWindow(at("0", 0, 0, 1), at("0", 12, 21, 2))
    check window.sameCallAsWindow(at("0", 12, 21, 2), at("0", 0, 0, 3))
    check not window.sameCallAsWindow(at("0", 0, 0, 1), at("0", 12, 21, 300))
    # The emulator's key is only the depth: other lines are another function.
    check not window.sameCallAsWindow(at("1", 12, 21, 32), at("1", 23, 33, 60))

  test "neither call nor function known: what the window covers":
    check window.sameCallAsWindow(at("", 0, 0, 1), at("", 0, 0, 280))
    check not window.sameCallAsWindow(at("", 0, 0, 1), at("", 0, 0, 281))
    check window.sameCallAsWindow(at("", 0, 0, 0), at("", 0, 0, 0, line = 30))
    check not window.sameCallAsWindow(at("", 0, 0, 0), at("", 0, 0, 0, line = 31))
    check not FlowLayoutWindow().sameCallAsWindow(at("", 0, 0, 1), at("", 0, 0, 1))

  test "another file is another window":
    check not window.sameCallAsWindow(at("1", 12, 21, 32), at("1", 12, 21, 36, path = "b.rb"))
