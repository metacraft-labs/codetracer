## Headless ViewModel test — Scratchpad moment pinning and refocus
## (`GUI/Core-Panes/Scratchpad-Pane.md` DM-AREQ3) and Call Trace's
## "Remember Moment" (`GUI/Core-Panes/Call-Trace-Pane.md` DM-AREQ4), against
## a REAL `replay-server`.
##
## Milestone DM-M3 (`codetracer-pm`
## `milestones/Debugger-Motions-And-Async-Continuations.milestones.org`),
## verification `test_scratchpad_moment_pin_and_refocus_e2e`.
##
## ## What is measured, and why on a real engine
##
## `ScratchpadVM.refocusMoment` and `HeadlessDebugSession.refocusScratchpad`
## send a jump the engine must serve: `ct/history-jump` for a value's stop,
## `ct/calltrace-jump` for a remembered call. Over a mock either send would
## pass whatever it carried. So nothing here asserts a dispatch: every
## assertion reads the position back out of `ReplayDataStore` AFTER the real
## engine moved and emitted its `ct/complete-move` — the tick, the line, and
## the call the stop is in (`store.stop.key`, the frame identity).
##
## ## Self-calibration (no arm can go vacuous)
##
## No line or tick is hardcoded. The pinned positions are discovered by
## stepping the trace, and each refocus starts from a position that differs
## from its target in tick (`requireMovedAway`), so a "return" to where the
## session already stands cannot pass. The remembered call is a call-trace
## row at depth >= 1 whose tick differs from every other pinned moment.
##
## ## Negative control (live, same predicate)
##
## `landedAt` is the ONE predicate both the rule and the control call
## (Verification-Harness-Traps.md: "one predicate, one function"). The
## control refocuses copies of the pinned moments with `rrTicks` dropped and
## with `callKey` dropped, and requires `landedAt` to answer false for them:
## a moment that lost either field does not bring the session back.
##
## ## Mutation arms (each must turn this suite RED)
##
##   * `-d:dmM3FalsifyDropMomentTicks` — every refocus is sent without the
##     pinned tick (`moment_jumps.momentJumpRequest`).
##   * `-d:dmM3FalsifyDropMomentCallKey` — every moment is pinned without its
##     frame identity (`moment_jumps.pinnedKey`).
##
## Compile + run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_scratchpad_moment_refocus_vm.nim
##
## Required environment: `REPLAY_SERVER_BIN`, or a replay-server at one of
## the standard checkout locations (`src/common/replay_server_path`). The
## trace is the in-repo `src/db-backend/trace` fixture; no recorder is used.
## A missing engine or fixture FAILS the suite; nothing here skips.

import std/[json, os, strutils, unittest]

import isonim/core/signals

import ../../headless_session
import ../../../../common/replay_server_path
import ../../store/[replay_data_store, types]
import ../../viewmodels/[scratchpad_vm, calltrace_vm]

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if dirExists(dir / "src" / "db-backend") and dirExists(dir / "src" / "frontend"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "could not locate codetracer repo root from " & currentSourcePath())

proc findReplayServer(): string =
  result = locateReplayServer()
  if result.len == 0:
    raise newException(IOError, missingReplayServerMessage())

proc tracePath(): string =
  let p = repoRoot() / "src" / "db-backend" / "trace"
  if not fileExists(p / "trace.ct"):
    raise newException(IOError, "missing trace fixture at " & p)
  p

type
  Position = object
    ## Where the session stands, as the STORE reports it.
    ticks: uint64
    line: int
    file: string
    callKey: string

proc positionOf(s: HeadlessDebugSession): Position =
  Position(ticks: s.getCurrentRRTicks(), line: s.getCurrentLine(),
           file: s.getCurrentFile(), callKey: s.session.store.stop.val.key)

proc landedAt(s: HeadlessDebugSession; tick: uint64; callKey: string): bool =
  ## THE arrival predicate: the session stands at `tick`, inside the call
  ## `callKey`. The rule and the negative control both call it.
  let here = s.positionOf()
  here.ticks == tick and here.callKey == callKey

proc stepUntilNewTick(s: HeadlessDebugSession; avoid: seq[uint64];
                      maxSteps = 60): Position =
  ## Step forward until the tick is none of `avoid`. Raises rather than
  ## returning a position the assertions could not tell apart.
  for _ in 0 ..< maxSteps:
    s.stepForward()
    let p = s.positionOf()
    if p.ticks notin avoid:
      return p
  raise newException(ValueError,
    "the trace offered no new tick within " & $maxSteps & " steps; the " &
    "refocus assertions would be vacuous, so failing instead")

template requireMovedAway(s: HeadlessDebugSession; target: uint64) =
  ## Vacuity guard: the session must NOT already be at the tick a refocus is
  ## about to return to.
  let before = s.getCurrentRRTicks()
  checkpoint("refocus starts at tick " & $before & ", target " & $target)
  require before != target

proc pickRememberedCall(s: HeadlessDebugSession;
                        avoid: seq[uint64]): CallLine =
  ## A loaded call-trace row inside another call (depth >= 1) whose entry
  ## tick is none of `avoid`, so returning to it is a move to a moment of its
  ## own.
  s.requestAndLoadCalltrace()
  for line in s.getCalltraceLines():
    if line.depth >= 1 and line.callKey.len > 0 and line.rrTicks notin avoid:
      return line
  raise newException(ValueError,
    "the fixture's call trace has no nested call with a tick of its own; " &
    "the Remember Moment arm would be vacuous, so failing instead")

suite "DM-M3: Scratchpad moments return the session there (real replay-server)":

  test "test_scratchpad_moment_pin_and_refocus_e2e":
    let s = newHeadlessDebugSession(tracePath(), findReplayServer())
    defer: s.close()
    let scratchpad = s.session.scratchpadVM
    require not scratchpad.isNil

    # --- Pin a value at moment A -------------------------------------------
    let a = s.stepUntilNewTick(@[s.getCurrentRRTicks()])
    require a.callKey.len > 0   # the stop names its call (frame identity)
    s.addToScratchpad("pinnedAtA", "1")
    let entryA = scratchpad.entries.val[0]
    check entryA.moment.captured
    check entryA.moment.kind == smkStop
    check entryA.moment.rrTicks == a.ticks
    check entryA.moment.callKey == a.callKey
    # Printed, not only checkpointed: unittest shows a checkpoint only for
    # a FAILING case, so a green run would otherwise carry no measurement.
    echo "  MEASURED pinned A: tick=", a.ticks, " ", a.file, ":", a.line,
         " call=", a.callKey

    # --- A second sample of the same expression at moment B ---------------
    let b = s.stepUntilNewTick(@[a.ticks])
    s.addToScratchpad("pinnedAtA", "2")
    check scratchpad.entries.val.len == 1
    let samples = scratchpad.entries.val[0].sampleMoments
    check samples.len == 2
    require samples.len == 2
    check samples[0].rrTicks == a.ticks
    check samples[1].rrTicks == b.ticks
    echo "  MEASURED sample B: tick=", b.ticks, " ", b.file, ":", b.line,
         " call=", b.callKey

    # --- Remember a call's moment C (DM-AREQ4) ------------------------------
    let call = s.pickRememberedCall(@[a.ticks, b.ticks])
    check s.rememberCallMoment(call.index) == ""
    check scratchpad.entries.val.len == 2
    let entryC = scratchpad.entries.val[1]
    check entryC.isMoment
    check entryC.moment.kind == smkCall
    check entryC.moment.callKey == call.callKey
    check entryC.moment.rrTicks == call.rrTicks
    check entryC.moment.functionName.len > 0
    echo "  MEASURED remembered C: ", entryC.expression, " call=",
         entryC.moment.callKey, " depth=", call.depth

    # --- Move away, then refocus A through the ViewModel -------------------
    discard s.stepUntilNewTick(@[a.ticks, b.ticks, call.rrTicks])
    s.requireMovedAway(a.ticks)
    check scratchpad.refocusMoment(0) == ""
    var emitted = false
    for ev in s.backend.eventQueue:
      if ev.getOrDefault("event").getStr("") == "ct/complete-move":
        emitted = true
    require emitted   # the engine served the refocus (no move => no event)
    s.consumeNextCompleteMove()
    check s.landedAt(a.ticks, a.callKey)
    check s.getCurrentLine() == a.line
    echo "  MEASURED refocus A (ViewModel): now tick=", s.getCurrentRRTicks(),
         " line=", s.getCurrentLine(), " call=", s.session.store.stop.val.key

    # --- Refocus sample 1 (moment B) through the session -------------------
    s.requireMovedAway(b.ticks)
    s.refocusScratchpad(0, sampleIndex = 1)
    check s.landedAt(b.ticks, b.callKey)
    check s.getCurrentLine() == b.line
    echo "  MEASURED refocus sample 1: now tick=", s.getCurrentRRTicks(),
         " line=", s.getCurrentLine()

    # --- Refocus the remembered call C: lands IN that frame ----------------
    s.requireMovedAway(call.rrTicks)
    s.refocusScratchpad(1)
    check s.landedAt(call.rrTicks, call.callKey)
    let callStop = s.positionOf()
    echo "  MEASURED refocus C (call): now tick=", callStop.ticks, " ",
         callStop.file, ":", callStop.line, " call=", callStop.callKey

    # --- The panes followed: the call trace reloads around the new stop ---
    s.requestAndLoadCalltrace()
    var sawCall = false
    for line in s.getCalltraceLines():
      if line.callKey == call.callKey:
        sawCall = true
    check sawCall

    # --- Negative control: a moment that lost rrTicks or callKey -----------
    # Same predicate (`landedAt`), on moments with one field dropped. Each
    # must NOT satisfy it.
    var noTicks = entryA
    noTicks.moment.rrTicks = 0
    noTicks.sampleMoments = @[noTicks.moment]
    var noKey = entryC
    noKey.moment.callKey = ""
    noKey.sampleMoments = @[noKey.moment]
    require a.ticks != 0   # else dropping the tick would change nothing
    scratchpad.entries.val = scratchpad.entries.val & @[noTicks, noKey]
    let noTicksIndex = scratchpad.entries.val.len - 2
    let noKeyIndex = scratchpad.entries.val.len - 1
    s.requireMovedAway(a.ticks)   # the session stands at C, not A
    try:
      s.refocusScratchpad(noTicksIndex)
    except CatchableError:
      discard   # a refused jump is also "not back at A"
    check not s.landedAt(a.ticks, a.callKey)
    echo "  MEASURED control (rrTicks dropped): now tick=",
         s.getCurrentRRTicks(), " (A was ", a.ticks, ")"
    try:
      s.refocusScratchpad(noKeyIndex)
    except CatchableError:
      discard
    # The tick is still the call's, so the move lands at its moment — but the
    # pinned frame identity is gone, so the arrival predicate cannot accept it.
    check not s.landedAt(call.rrTicks, noKey.moment.callKey)
    check s.landedAt(call.rrTicks, call.callKey)   # the control's own premise

  test "an entry pinned with no moment refuses refocus and does not move":
    let s = newHeadlessDebugSession(tracePath(), findReplayServer())
    defer: s.close()
    let scratchpad = s.session.scratchpadVM
    let start = s.positionOf()
    scratchpad.entries.val = @[ScratchpadValueEntry(expression: "x",
      valueText: "1", moment: ScratchpadMoment(captured: false),
      sampleMoments: @[ScratchpadMoment(captured: false)])]
    check scratchpad.refocusMoment(0).len > 0
    var raised = false
    try:
      s.refocusScratchpad(0)
    except CatchableError as e:
      raised = true
      check "without a moment" in e.msg
    check raised
    check s.getCurrentRRTicks() == start.ticks
