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
## `landedAt` is the ONE predicate both the rules and the controls call
## (Verification-Harness-Traps.md: "one predicate, one function"). The
## controls refocus a copy of a pinned value's moment with `rrTicks`
## dropped, and — on a native rr recording, where a call and its caller
## SHARE a tick and only `callstackDepth` tells their frames apart
## (`moment_jumps.calltraceJumpArgs`, Click-Navigation.md §2.2) — a
## remembered call's moment with its depth dropped; `landedAt` must answer
## false for both: the session is not back, or is in the caller's frame.
##
## ## The cases
##
##   * values and a remembered call on the materialized `src/db-backend/trace`;
##   * two loop iterations pinned FROM THE FLOW, without moving the session,
##     each keeping its own step's moment and refocused one by one (a Python
##     loop recorded with the real recorder when the case runs);
##   * a remembered call whose caller shares its tick, on the in-repo C rr
##     recording (`examples/recordings/c/flow_test`, through
##     `ct-native-replay`).
##
## ## Mutation arms (each must turn this suite RED)
##
##   * `-d:dmM3FalsifyDropMomentTicks` — every refocus is sent without the
##     pinned tick (`moment_jumps.momentJumpRequest`).
##   * `-d:dmM3FalsifyDropMomentCallKey` — every moment is pinned without its
##     frame identity (`moment_jumps.pinnedKey`).
##   * `-d:dmM3FalsifyFlowPinAtCurrentStop` — a flow value's menu forgets its
##     step's moment (`pane_clicks.flowValueContextMenu`).
##   * `-d:dmM3FalsifyDropFrameDepth` — a call jump names no depth
##     (`moment_jumps.calltraceJumpArgs`).
##
## `src/frontend/viewmodel/tests/run-dm-m3-m4-mutations.py` runs them.
##
## Compile + run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_scratchpad_moment_refocus_vm.nim
##
## Required environment: `REPLAY_SERVER_BIN`, or a replay-server at one of
## the standard checkout locations (`src/common/replay_server_path`);
## `ct-native-replay` (`CODETRACER_CT_NATIVE_REPLAY_CMD`, else the
## `codetracer-native-backend` sibling's build, else `PATH`) with an rr that
## can replay on this host (run on P-cores on a hybrid CPU); the Python
## recorder (`CODETRACER_PYTHON_INTERPRETER`, else `.python-recorder-venv`).
## A missing engine, recorder or fixture FAILS the suite; nothing skips.

import std/[json, os, strutils, unittest]

import isonim/core/signals

import std/tables

import ../../headless_session
import ../../../../common/replay_server_path
import ../../store/[replay_data_store, types]
import ../../viewmodels/[scratchpad_vm, calltrace_vm, flow_vm, moment_jumps]
import ../../../headless_app/pane_clicks
import ../../../view_vocabulary/editor_surface
import ./loop_recording_fixture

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

    # --- Negative control: a moment that lost its rrTicks -----------------
    # Same predicate (`landedAt`), on the moment with its tick dropped: it
    # must NOT satisfy it. (The frame-identity control is the rr case below:
    # on this materialized recording a call's entry step names its frame by
    # itself, so no frame shares a tick here.)
    var noTicks = entryA
    noTicks.moment.rrTicks = 0
    noTicks.sampleMoments = @[noTicks.moment]
    require a.ticks != 0   # else dropping the tick would change nothing
    scratchpad.entries.val = scratchpad.entries.val & @[noTicks]
    let noTicksIndex = scratchpad.entries.val.len - 1
    s.requireMovedAway(a.ticks)   # the session stands at C, not A
    try:
      s.refocusScratchpad(noTicksIndex)
    except CatchableError:
      discard   # a refused jump is also "not back at A"
    check not s.landedAt(a.ticks, a.callKey)
    echo "  MEASURED control (rrTicks dropped): now tick=",
         s.getCurrentRRTicks(), " (A was ", a.ticks, ")"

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

# ---------------------------------------------------------------------------
# Flow values pinned at THEIR OWN step (DM-AREQ3, Scratchpad-Pane.md
# "Pinned Moments"): two iterations of one loop line, pinned from the flow
# without moving the session, keep two moments and refocus one by one.
# ---------------------------------------------------------------------------

const PinnedName = "total"

proc localText(s: HeadlessDebugSession; name: string): string =
  s.requestAndLoadLocals()
  for v in s.getLocals():
    if v.name == name:
      return v.value.strip()
  ""

proc flowValueAt(flow: FlowVM; path: string; tick: int): EditorValue =
  ## The value the EDITOR draws for `PinnedName` on the loop body line when
  ## its flow shows the iteration at `tick` — the shared producer every
  ## native editor draws from (`editor_surface.flowValuesByLine`).
  let byLine = flowValuesByLine(flow, path, tick, visible = true)
  for v in byLine.getOrDefault(LoopBodyLine):
    if v.name == PinnedName:
      return v
  raise newException(ValueError,
    "the flow shows no `" & PinnedName & "` on line " & $LoopBodyLine &
    " at tick " & $tick & "; the iteration pins would be vacuous")

proc pinFromFlowMenu(s: HeadlessDebugSession; path: string;
                     v: EditorValue) =
  ## "Add value to scratchpad" on an editor flow value, as GPUI's menu runs
  ## it (`gpui/main.nim` `caAddValueToScratchpad`, the terminal's host the
  ## same): the menu target names whose moment, and where.
  var menu = ContextMenuState()
  menu.openAt(flowValueContextMenu(path, LoopBodyLine, v.name, v.value,
                                   @[(v.name, v.value)], tick = v.rrTicks,
                                   hasTick = v.hasTick), 0, 0)
  var chosen = -1
  for i, e in menu.menu.entries:
    if e.action == caAddValueToScratchpad:
      chosen = i
  require chosen >= 0
  let (ok, action, target) = menu.choose(chosen)
  require ok and action == caAddValueToScratchpad
  let source = target.scratchpadMomentSourceOf()
  let place = target.scratchpadMomentPlaceOf()
  let moment = s.scratchpadMomentOf(source.behaviour, source.index,
                                    source.tick, place.path, place.line)
  for (name, value) in target.scratchpadSamplesOf(action):
    s.addToScratchpad(name, value, moment)

suite "DM-M3: flow values keep their own step's moment (real replay-server)":

  test "test_scratchpad_flow_iteration_pins_keep_their_own_moments":
    let trace = recordLoopProgram()
    defer: removeDir(trace.parentDir)
    let s = newHeadlessDebugSession(trace, findReplayServer())
    defer: s.close()
    let scratchpad = s.session.scratchpadVM
    require not scratchpad.isNil
    # Into `accumulate`, on its loop body, then its flow.
    s.requestAndLoadCalltrace()
    let file = block:
      var f = ""
      for line in s.getCalltraceLines():
        if line.location.file.endsWith(LoopSourceName):
          f = line.location.file
          break
      if f.len == 0: f = s.getCurrentFile()
      f
    require file.endsWith(LoopSourceName)
    s.sourceLineJump(file, LoopBodyLine, "forward")
    require s.getCurrentLine() == LoopBodyLine
    s.loadFlow()
    let flow = s.session.flowVM
    var loop = FlowLoopInfo()
    for l in flow.loops.val:
      if l.first <= LoopBodyLine and LoopBodyLine <= l.last and
         l.rrTicksForIterations.len >= 5:
        loop = l
    checkpoint("the flow's loops: " & $flow.loops.val)
    require loop.rrTicksForIterations.len >= 5
    let here = s.getCurrentRRTicks()
    echo "  MEASURED stop before the pins: ", file.extractFilename, ":",
         s.getCurrentLine(), " tick ", here, "; loop ", loop.first, "..",
         loop.last, " with ", loop.rrTicksForIterations.len, " iterations"

    # Two iterations the session is NOT at, as the editor draws them.
    let first = flowValueAt(flow, file, int(loop.rrTicksForIterations[2]))
    let second = flowValueAt(flow, file, int(loop.rrTicksForIterations[4]))
    require first.hasTick and second.hasTick
    require first.rrTicks != second.rrTicks
    require first.rrTicks != here and second.rrTicks != here
    require first.value != second.value   # two iterations, two values
    echo "  MEASURED flow values: ", PinnedName, "=", first.value, " @tick ",
         first.rrTicks, ", ", PinnedName, "=", second.value, " @tick ",
         second.rrTicks

    # --- Pin both from the flow menu: the session does not move ----------
    s.pinFromFlowMenu(file, first)
    s.pinFromFlowMenu(file, second)
    check s.getCurrentRRTicks() == here
    require scratchpad.entries.val.len == 1
    let entry = scratchpad.entries.val[0]
    let samples = entry.sampleMoments
    require samples.len == 2
    echo "  MEASURED samples: ", momentLabel(samples[0]), " | ",
         momentLabel(samples[1])
    # Each sample keeps ITS OWN step's moment, not the stop's.
    check samples[0].captured and samples[1].captured
    check samples[0].rrTicks == first.rrTicks
    check samples[1].rrTicks == second.rrTicks
    check samples[0].rrTicks != samples[1].rrTicks
    check samples[0].rrTicks != here
    # And a place, not a bare tick (DM-AREQ3 Observation 4).
    check samples[0].location.line == LoopBodyLine
    check (LoopSourceName & ":" & $LoopBodyLine) in momentLabel(samples[1])

    # --- Refocus each sample: back at ITS iteration ----------------------
    s.refocusScratchpad(0, sampleIndex = 0)
    let atFirst = s.getCurrentRRTicks()
    let firstTotal = s.localText(PinnedName)
    echo "  MEASURED refocus sample 0: tick ", atFirst, " line ",
         s.getCurrentLine(), " ", PinnedName, "=", firstTotal
    check atFirst == first.rrTicks
    check s.getCurrentLine() == LoopBodyLine
    check firstTotal == first.value.strip()

    s.refocusScratchpad(0, sampleIndex = 1)
    let atSecond = s.getCurrentRRTicks()
    let secondTotal = s.localText(PinnedName)
    echo "  MEASURED refocus sample 1: tick ", atSecond, " line ",
         s.getCurrentLine(), " ", PinnedName, "=", secondTotal
    check atSecond == second.rrTicks
    check s.getCurrentLine() == LoopBodyLine
    check secondTotal == second.value.strip()

# ---------------------------------------------------------------------------
# A remembered call whose caller SHARES ITS TICK (Click-Navigation.md §2.2):
# on a native (rr) recording every frame of the stack loaded at one moment
# has the same `rrTicks`; only `callstackDepth` and `replayPosition` tell
# them apart, so a refocus that keeps them lands in the remembered frame and
# one that loses the frame's identity lands in another.
# ---------------------------------------------------------------------------

proc nativeTracePath(): string =
  ## The in-repo C `flow_test` rr recording (`examples/recordings/c`).
  let p = repoRoot() / "examples" / "recordings" / "c" / "flow_test"
  if not fileExists(p / "trace.ct") or not dirExists(p / "rr"):
    raise newException(IOError, "missing the rr fixture at " & p)
  p

proc requireNativeReplay() =
  ## `replay-server` replays an rr recording through `ct-native-replay`
  ## (`CODETRACER_CT_NATIVE_REPLAY_CMD`, else `PATH`). Unset, the sibling
  ## checkout's build is named; absent, the case FAILS with the remedy.
  const Var = "CODETRACER_CT_NATIVE_REPLAY_CMD"
  if getEnv(Var).len > 0 and fileExists(getEnv(Var)):
    return
  let sibling = repoRoot().parentDir / "codetracer-native-backend" /
    "target" / "debug" / "ct-native-replay"
  if fileExists(sibling):
    putEnv(Var, sibling)
    return
  if findExe("ct-native-replay").len > 0:
    return
  raise newException(IOError, "missing ct-native-replay: set " & Var &
    " or build the codetracer-native-backend sibling " &
    "(scripts/build-siblings.sh --only codetracer-native-backend)")

suite "DM-M3: a remembered call sharing its caller's tick (real rr replay)":

  test "test_scratchpad_remembered_call_sharing_a_tick_lands_in_its_frame":
    requireNativeReplay()
    let s = newHeadlessDebugSession(nativeTracePath(), findReplayServer())
    defer: s.close()
    let scratchpad = s.session.scratchpadVM
    require not scratchpad.isNil
    # Into a call: step in until the stack is at least two frames deep.
    var nested: seq[CallLine] = @[]
    for _ in 0 ..< 40:
      s.stepIn()
      s.requestAndLoadCalltrace()
      let lines = s.getCalltraceLines()
      checkpoint("at " & s.getCurrentFile().extractFilename & ":" &
                 $s.getCurrentLine() & " rows " & $lines.len)
      nested = @[]
      for line in lines:
        if line.depth >= 1 and line.callKey.len > 0:
          for caller in lines:
            if caller.depth == line.depth - 1 and
               caller.rrTicks == line.rrTicks and caller.callKey != line.callKey:
              nested = @[caller, line]
      if nested.len == 2:
        break
    require nested.len == 2
    let (caller, call) = (nested[0], nested[1])
    echo "  MEASURED caller ", caller.name, " depth ", caller.depth, " tick ",
         caller.rrTicks, " pos '", caller.location.replayPosition, "' key ",
         caller.callKey
    echo "  MEASURED callee ", call.name, " depth ", call.depth, " tick ",
         call.rrTicks, " pos '", call.location.replayPosition, "' key ",
         call.callKey
    # The premise: two frames, one tick.
    require caller.rrTicks == call.rrTicks

    # --- Remember the inner call; move out of it --------------------------
    check s.rememberCallMoment(call.index) == ""
    let remembered = scratchpad.entries.val[^1]
    require remembered.isMoment and remembered.moment.kind == smkCall
    check remembered.moment.location.callstackDepth ==
      call.location.callstackDepth
    for _ in 0 ..< 20:
      s.stepForward()
      if s.positionOf().callKey != call.callKey:
        break
    require s.positionOf().callKey != call.callKey   # vacuity guard
    echo "  MEASURED moved to ", s.getCurrentFile().extractFilename, ":",
         s.getCurrentLine(), " tick ", s.getCurrentRRTicks(), " key ",
         s.positionOf().callKey

    # --- Refocus: in the REMEMBERED frame, not its caller's ---------------
    s.refocusScratchpad(scratchpad.entries.val.len - 1)
    let back = s.positionOf()
    echo "  MEASURED refocus: tick ", back.ticks, " ", back.file.extractFilename,
         ":", back.line, " key ", back.callKey
    check s.landedAt(call.rrTicks, call.callKey)

    # --- Negative control: the frame identity dropped ---------------------
    # The same moment with the caller's depth in place of its own (and the
    # caller's stop, which is the callee's too here): everything that still
    # names the shared tick, nothing that names the inner frame. The same predicate must
    # refuse it — the jump lands in the caller's frame, never in the
    # remembered one.
    for _ in 0 ..< 20:
      s.stepForward()
      if s.positionOf().callKey != call.callKey:
        break
    require s.positionOf().callKey != call.callKey
    var frameless = remembered
    frameless.moment.location.callstackDepth = caller.location.callstackDepth
    require caller.location.callstackDepth != call.location.callstackDepth
    frameless.moment.location.replayPosition = caller.location.replayPosition
    frameless.sampleMoments = @[frameless.moment]
    require frameless.moment.rrTicks == call.rrTicks   # the tick is kept
    scratchpad.entries.val = scratchpad.entries.val & @[frameless]
    try:
      s.refocusScratchpad(scratchpad.entries.val.len - 1)
    except CatchableError as e:
      echo "  MEASURED control refused: ", e.msg
    let wrong = s.positionOf()
    echo "  MEASURED control: tick ", wrong.ticks, " ",
         wrong.file.extractFilename, ":", wrong.line, " key ", wrong.callKey
    check not s.landedAt(call.rrTicks, call.callKey)
    # ...because it is in the CALLER's frame: the wrong frame.
    check wrong.callKey == caller.callKey
