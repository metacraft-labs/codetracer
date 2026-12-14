## test_real_slow_engine.nim — Tier 2. The terminal keeps answering while the
## replay engine is slow.
##
## ## THE RULE
##
## The TUI's loop is single-threaded, and every key, every frame and every
## plugin message waits for it. A step, a `continue` or a seek is silent until
## the move lands — seconds over a long recording or on a loaded host — so the
## loop must not wait for it: it sends the move, goes back to its wait with the
## engine's output among the descriptors that wake it, and draws the stop when
## the answer arrives. Opening a recording is the same: the handshake waits for
## the engine, and the terminal keeps repainting meanwhile.
##
## Each case below makes the engine slow ON PURPOSE and asserts what the user
## can still do before the move lands: the screen follows a resize, the
## recovery chord (Escape three times) opens its dialog, a second step key is
## held and then taken in order, and `Ctrl+c` drops the held keys. "Before the
## move lands" is never read off a clock: the relay below writes a line to a
## file at the moment it RELEASES a held request to the engine, and a case
## passes only if what it waited for was on the screen while that file was
## still empty — before the engine had even been asked, so before any answer
## could exist. Reading it off the screen alone is not enough: a blocked loop
## that wakes with the stop and the keys together can paint both in one
## frame, and the old loop did exactly that. A loaded host slows both arms
## and decides neither.
##
## ## THE ONE STAND-IN, AND WHY IT IS NOT A MOCK
##
## The engine is the real `replay-server` on a real recording. What makes it
## slow is a RELAY in front of it: this very test binary, started by the TUI as
## its `REPLAY_SERVER_BIN` (`SlowEngineRealEnv` set), which spawns the real
## engine with the arguments it was given, copies its output back unchanged,
## and forwards each request the TUI writes after a delay when its command is
## one of `SlowEngineCommandsEnv`, keeping their order. Every answer the TUI
## reads is the engine's own; the relay only moves the moment a request
## reaches it — which is what a slow engine looks like from the TUI's side of
## the pipe.

import std/[json, monotimes, options, os, osproc, posix, strutils, times, unittest]
import ../../../../common/assertion_tally

import term_assert

import ../fixtures/fixture_provider
import ./lifecycle_support
import ./screen_tick

# ---------------------------------------------------------------------------
# The relay (runs when the TUI starts this binary as its engine)
# ---------------------------------------------------------------------------

const
  SlowEngineRealEnv = "CT_TEST_SLOW_ENGINE_REAL"
    ## The real `replay-server` the relay starts. Set: this process IS the
    ## relay.
  SlowEngineDelayEnv = "CT_TEST_SLOW_ENGINE_DELAY_MS"
  SlowEngineCommandsEnv = "CT_TEST_SLOW_ENGINE_COMMANDS"
    ## Comma-separated DAP commands the relay holds for the delay.
  SlowEngineReleasedEnv = "CT_TEST_SLOW_ENGINE_RELEASED"
    ## A file the relay appends a line to whenever it releases a held request
    ## to the engine.
  SlowEngineArmedEnv = "CT_TEST_SLOW_ENGINE_ARMED"
    ## When set, a file: the relay holds the slow commands only once it
    ## exists, so a case can let the open run at full speed and slow only
    ## the requests a step makes.

proc writeAll(fd: cint; data: string) =
  var off = 0
  while off < data.len:
    let n = posix.write(fd, unsafeAddr data[off], data.len - off)
    if n < 0:
      if errno == EINTR: continue
      return
    off += n

proc runSlowEngineRelay() =
  let real = getEnv(SlowEngineRealEnv)
  let delayMs = parseInt(getEnv(SlowEngineDelayEnv, "0"))
  let slow = getEnv(SlowEngineCommandsEnv).split(',')
  let released = getEnv(SlowEngineReleasedEnv)
  let armed = getEnv(SlowEngineArmedEnv)
  let child = startProcess(real, args = commandLineParams(), options = {})
  let toChild = cint(child.inputHandle)
  let fromChild = cint(child.outputHandle)
  let errChild = cint(child.errorHandle)
  var pending = ""
  var held: seq[tuple[at: MonoTime, bytes: string, slow: bool]]
  var lastRelease = getMonoTime()
  var stdinOpen = true
  var childInOpen = true
  var errOpen = true
  var buf = newString(65536)
  while true:
    let now = getMonoTime()
    while held.len > 0 and held[0].at <= now:
      if held[0].slow and released.len > 0:
        let f = open(released, fmAppend)
        f.writeLine("released")
        f.close()
      writeAll(toChild, held[0].bytes)
      held.delete(0)
    if not stdinOpen and held.len == 0 and childInOpen:
      discard posix.close(toChild)
      childInOpen = false
    var rs: TFdSet
    FD_ZERO(rs)
    var maxFd = fromChild
    FD_SET(fromChild, rs)
    if stdinOpen: FD_SET(0, rs)
    if errOpen:
      FD_SET(errChild, rs)
      maxFd = max(maxFd, errChild)
    var waitMs = 200
    if held.len > 0:
      waitMs = max(0, min(waitMs, int((held[0].at - now).inMilliseconds) + 1))
    var tv = Timeval(tv_sec: posix.Time(waitMs div 1000),
                     tv_usec: Suseconds((waitMs mod 1000) * 1000))
    if posix.select(maxFd + 1, addr rs, nil, nil, addr tv) < 0:
      if errno == EINTR: continue
      break
    if stdinOpen and FD_ISSET(0, rs) != 0:
      let n = posix.read(0, addr buf[0], buf.len)
      if n <= 0:
        stdinOpen = false
      else:
        pending.add buf[0 ..< n]
        # Frame whole DAP messages; each is released whole, in order.
        while true:
          let headerEnd = pending.find("\r\n\r\n")
          if headerEnd < 0: break
          var length = -1
          for line in pending[0 ..< headerEnd].split("\r\n"):
            if line.toLowerAscii.startsWith("content-length:"):
              length = parseInt(line.split(':')[1].strip)
          if length < 0 or pending.len < headerEnd + 4 + length: break
          let total = headerEnd + 4 + length
          let body = pending[headerEnd + 4 ..< total]
          var command = ""
          try: command = parseJson(body){"command"}.getStr("")
          except CatchableError: discard
          var at = getMonoTime()
          let isSlow = command in slow and
                       (armed.len == 0 or fileExists(armed))
          if isSlow:
            at = at + initDuration(milliseconds = delayMs)
          if at < lastRelease: at = lastRelease
          lastRelease = at
          held.add (at: at, bytes: pending[0 ..< total], slow: isSlow)
          pending = pending[total .. ^1]
    if FD_ISSET(fromChild, rs) != 0:
      let n = posix.read(fromChild, addr buf[0], buf.len)
      if n <= 0: break
      writeAll(1, buf[0 ..< n])
    if errOpen and FD_ISSET(errChild, rs) != 0:
      let n = posix.read(errChild, addr buf[0], buf.len)
      if n <= 0: errOpen = false
      else: writeAll(2, buf[0 ..< n])
  quit(child.waitForExit())

if existsEnv(SlowEngineRealEnv):
  runSlowEngineRelay()

# ---------------------------------------------------------------------------
# The cases
# ---------------------------------------------------------------------------

# One line, deliberately: `ci/lib/run-nim-test-lane.sh` reads exactly this
# spelling as a RUNTIME assertion count, and inside a `const` block the
# declaration is invisible to it.
const ExpectedAssertions = 36

var countedAssertions = 0

template ck(condition: untyped) =
  inc countedAssertions
  check condition

const
  FixtureName = "calc"
  Cols = 200
    ## Wide, so the status line has room for its location (where the tick
    ## is) beside the notes these cases leave — the opening note, a clamped
    ## seek's, the dropped keys' — which keep every word over it.
  Rows = 40
  StepDelayMs = 8000
    ## How long the relay holds a step. Only has to make "the move has not
    ## landed yet" outlast what each case does meanwhile (a few hundred
    ## milliseconds of keys); every assertion races against the stop itself,
    ## not against this number.
  OpenDelayMs = 8000
  ContinueStepDelayMs = 60
  StepCommands = "next,stepIn,stepOut,continue,stepBack,reverseContinue"

var tracePath = ""
var realEngine = ""
var ticksAfter: seq[int]   ## the stop's tick after 0, 1 and 2 steps, unslowed
var recordingEnd = -1      ## the recording's last tick, measured unslowed
var releasedMark = ""      ## this session's relay release file
var armedMark = ""         ## this session's relay arming file
var sessionSerial = 0

proc tickShown(screen: string): int =
  ## The stop's tick as the status line reads it: its location
  ## (`…:<line>#<ticks>`, `screen_tick`), else a note's `tick <n>` (the
  ## opening one, a seek's) — the status row's only, as a pane may show a
  ## `tick` of its own; -1 for none.
  var row = ""
  for line in screen.splitLines():
    if line.strip().len > 0: row = line
  result = locationTick(row)
  if result >= 0:
    return
  let at = row.find(" tick ")
  if at >= 0:
    var digits = ""
    var i = at + " tick ".len
    while i < row.len and row[i] in Digits:
      digits.add row[i]
      inc i
    if digits.len > 0:
      return parseInt(digits)

proc slowSession(delayMs: int; commands: string; cols = Cols,
                 rows = Rows; armLater = false;
                 extraEnv: seq[(string, string)] = @[]): TuiTestSession =
  ## The TUI on the fixture, with this binary as its engine's relay.
  inc sessionSerial
  releasedMark = getTempDir() / ("ct-slow-engine-" & $getCurrentProcessId() &
                                 "-" & $sessionSerial & ".released")
  removeFile(releasedMark)
  armedMark = releasedMark & ".armed"
  removeFile(armedMark)
  var builder = newTuiTest(tuiBinary(), @[tracePath])
    .width(cols).height(rows)
    .envRemove("COLORTERM", "TERM_PROGRAM", "NO_COLOR", "LC_ALL", "LC_CTYPE",
               HandshakeEnvVar)
    .envSet("TERM", "xterm-256color")
    .envSet("LANG", "en_US.UTF-8")
    .envSet("REPLAY_SERVER_BIN", getAppFilename())
    .envSet(SlowEngineRealEnv, realEngine)
    .envSet(SlowEngineDelayEnv, $delayMs)
    .envSet(SlowEngineCommandsEnv, commands)
    .envSet(SlowEngineReleasedEnv, releasedMark)
    .envSet(SlowEngineArmedEnv, (if armLater: armedMark else: ""))
    .carryRunMark()
  for (k, v) in extraEnv:
    builder = builder.envSet(k, v)
  builder.spawn()

proc screenNow(sess: var TuiTestSession): string =
  discard sess.drainOutput(20)
  sess.screenContents()

proc waitTick(sess: var TuiTestSession; tick: int; ceilingMs = 120_000): bool =
  ## Until the status line's location shows `tick`.
  let deadline = getMonoTime() + initDuration(milliseconds = ceilingMs)
  while getMonoTime() < deadline:
    if tickShown(sess.screenNow()) == tick: return true
    sleep(50)
  checkpoint "tick " & $tick & " never shown:\n" & sess.screenContents()
  false

type Race = enum
  rcFirst    ## what the case waited for came first
  rcLanded   ## the move's stop came first
  rcNeither  ## neither, within the ceiling

proc arm() =
  ## From now on the relay holds the slow commands.
  writeFile(armedMark, "armed")

proc engineAsked(): bool =
  ## The relay has released a held request to the engine.
  fileExists(releasedMark) and readFile(releasedMark).len > 0

proc beforeLanding(sess: var TuiTestSession; fromTick: int;
                   seen: proc(screen: string; bytes: int): bool;
                   ceilingMs = 120_000): Race =
  ## Wait for `seen`, or for the stop to leave `fromTick`, whichever first.
  ## `seen` counts only while the relay still holds the move: once it has
  ## released it, an answer can exist, and the race is the stop's.
  let deadline = getMonoTime() + initDuration(milliseconds = ceilingMs)
  while getMonoTime() < deadline:
    let bytes = sess.drainOutput(20)
    let screen = sess.screenContents()
    # Read AFTER the bytes: if the relay had not released the move by now,
    # nothing just drained can have been drawn from its answer.
    let asked = engineAsked()
    if seen(screen, bytes):
      return (if asked: rcLanded else: rcFirst)
    if asked: return rcLanded
    let t = tickShown(screen)
    if t >= 0 and t != fromTick: return rcLanded
    sleep(30)
  rcNeither

proc quitSession(sess: var TuiTestSession) =
  sess.send(":quit\r")
  discard sess.waitExit(initDuration(seconds = 60))
  sess.close()

suite "a slow replay engine does not freeze the terminal":

  test "the binary, the fixture and the engine this lane needs":
    if not fileExists(tuiBinary()):
      checkpoint("missing " & tuiBinary() & " — run `just build-tui`")
    ck fileExists(tuiBinary())
    let resolved = resolveFixture(FixtureName)
    if resolved.outcome != foRecorded:
      checkpoint("the `" & FixtureName & "` fixture is unavailable: " &
                 resolved.detail)
    ck resolved.outcome == foRecorded
    tracePath = resolved.tracePath
    realEngine = requireReplayServer()
    ck fileExists(realEngine)

  test "unslowed, through the relay: the ticks two steps reach":
    # The relay with no delay is the control: it must change nothing, and the
    # ticks it reports are what the slowed cases must end on.
    var sess = slowSession(0, StepCommands)
    settleOnDebugger(sess, Cols, Rows)
    ticksAfter = @[tickShown(sess.screenNow())]
    for i in 1 .. 2:
      sess.send("n")
      let deadline = getMonoTime() + initDuration(seconds = 120)
      var t = ticksAfter[^1]
      while t == ticksAfter[^1] and getMonoTime() < deadline:
        sleep(50)
        t = tickShown(sess.screenNow())
      ticksAfter.add t
    checkpoint("ticks: " & $ticksAfter)
    ck ticksAfter[0] >= 0
    ck ticksAfter[1] != ticksAfter[0]
    ck ticksAfter[2] != ticksAfter[1]
    # The recording's last tick, which the screen no longer draws (the top
    # bar's `tick: N / M` went with the session header, 2026-11-29): a seek
    # past the end clamps to it, and the location then shows it.
    sess.send(":goto 999999999\r")
    let deadline = getMonoTime() + initDuration(seconds = 120)
    var t = ticksAfter[^1]
    while (t < 0 or t == ticksAfter[^1] or "stable: " in sess.screenNow()) and
          getMonoTime() < deadline:
      sleep(50)
      t = tickShown(sess.screenNow())
    recordingEnd = t
    checkpoint("the recording ends at tick " & $recordingEnd)
    ck recordingEnd > ticksAfter[2]
    quitSession(sess)

  test "a step in flight: the screen follows a resize before the stop lands":
    var sess = slowSession(StepDelayMs, StepCommands)
    settleOnDebugger(sess, Cols, Rows)
    ck tickShown(sess.screenNow()) == ticksAfter[0]
    sess.send("n")
    # The frame the move starts with (its busy state, `stable: next`) is drawn BEFORE
    # the move is sent, on every build; it is waited for and drained, so the
    # bytes counted below can only be the resize's.
    ck sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = "stable: next" in screen) == rcFirst
    discard sess.drainOutput(500)
    sess.setWindowSize(Cols - 30, Rows - 5)
    let race = sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = bytes > 0)
    checkpoint("resize race: " & $race)
    ck race == rcFirst
    # At full width again: the narrower row gives the note its words and
    # may leave the location, where the tick is, no room.
    sess.setWindowSize(Cols, Rows)
    ck sess.waitTick(ticksAfter[1])
    quitSession(sess)

  test "a step in flight: three Escapes open the recovery dialog before it lands":
    var sess = slowSession(StepDelayMs, StepCommands)
    settleOnDebugger(sess, Cols, Rows)
    sess.send("n")
    sleep(300)
    for _ in 0 ..< 3:
      sess.send("\e")
      sleep(150)
    let race = sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = "RECOVER INPUT" in screen)
    checkpoint("chord race: " & $race & "\n" & sess.screenContents())
    ck race == rcFirst
    ck sess.waitTick(ticksAfter[1])
    quitSession(sess)

  test "two Escapes held behind a step are counted once, not again when taken":
    # Each Escape is counted towards the chord when it is PRESSED, and then
    # held with the other keys. Counted again when the held key is taken
    # after the stop, two presses would count four times — the chord, which
    # the user never pressed.
    var sess = slowSession(StepDelayMs, StepCommands)
    settleOnDebugger(sess, Cols, Rows)
    sess.send("n")
    sleep(300)
    for _ in 0 ..< 2:
      sess.send("\e")
      sleep(150)
    ck sess.waitTick(ticksAfter[1])
    sleep(1500)
    let screen = sess.screenNow()
    checkpoint(screen)
    ck "RECOVER INPUT" notin screen
    quitSession(sess)

  test "Ctrl+c stops a long continue where it has got to":
    # The engine's own test hook makes `continue` walk every step of the
    # recording, CONTINUE_STEP_DELAY_MS a step, so over calc it runs for
    # seconds. `Ctrl+c` asks the engine to stop (DAP `pause`): the move lands
    # where the walk had got to — past the start, short of the end — long
    # before the walk would have finished.
    var sess = slowSession(0, StepCommands, extraEnv = @[
      ("CODETRACER_IN_UI_TEST", "1"),
      ("CODETRACER_TEST_CONTINUE_STEP_DELAY_MS", $ContinueStepDelayMs)])
    settleOnDebugger(sess, Cols, Rows)
    let start = tickShown(sess.screenNow())
    let total = recordingEnd
    checkpoint("start tick " & $start & " of " & $total)
    ck total > start
    sess.send(":continue\r")
    sleep(1500)
    let pressed = getMonoTime()
    sess.send("\x03")
    var landed = -1
    let deadline = getMonoTime() + initDuration(seconds = 120)
    while getMonoTime() < deadline:
      let screen = sess.screenNow()
      if "stable: " notin screen and tickShown(screen) != start:
        landed = tickShown(screen)
        break
      sleep(50)
    let took = (getMonoTime() - pressed).inMilliseconds
    checkpoint("landed at tick " & $landed & ", " & $took & " ms after Ctrl+c")
    ck landed > start and landed < total
    # The whole walk takes `total` steps at the delay; the stop came far
    # sooner than its remainder.
    ck took < (total * ContinueStepDelayMs) div 2
    quitSession(sess)

  test "a second step key is held behind the first, and taken in order":
    var sess = slowSession(StepDelayMs, StepCommands)
    settleOnDebugger(sess, Cols, Rows)
    let started = getMonoTime()
    sess.send("n")
    sleep(300)
    sess.send("n")
    # The first stop, then the second: the held key was not lost, not
    # coalesced into the first, and not sent while the first was in flight
    # (the relay holds each `next` for the whole delay, so a second step sent
    # early would land with the first).
    ck sess.waitTick(ticksAfter[1])
    let firstLanded = getMonoTime()
    ck sess.waitTick(ticksAfter[2])
    let secondLanded = getMonoTime()
    checkpoint("landed at " & $(firstLanded - started).inMilliseconds &
               " ms and " & $(secondLanded - started).inMilliseconds & " ms")
    ck (secondLanded - firstLanded).inMilliseconds >= StepDelayMs - 500
    quitSession(sess)

  test "Ctrl+c during a step drops the held keys; the move still lands":
    var sess = slowSession(StepDelayMs, StepCommands)
    settleOnDebugger(sess, Cols, Rows)
    sess.send("n")
    sleep(300)
    sess.send("n")
    sleep(200)
    sess.send("\x03")
    let race = sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = "dropped 1 key" in screen)
    checkpoint("cancel race: " & $race & "\n" & sess.screenContents())
    ck race == rcFirst
    ck sess.waitTick(ticksAfter[1])
    # The dropped step never runs: the stop stays at the first.
    sleep(StepDelayMs + 2000)
    ck tickShown(sess.screenNow()) == ticksAfter[1]
    quitSession(sess)

  test "the call trace asked for as a step starts: the screen follows a resize meanwhile":
    # The store asks for the call-trace section as it marks the debugger
    # stepping, BEFORE the step is sent; a loop that waited for that answer
    # was held before the step had even started. The relay holds it (and,
    # keeping the order, the step behind it).
    var sess = slowSession(StepDelayMs, "ct/load-calltrace-section",
                           armLater = true)
    settleOnDebugger(sess, Cols, Rows)
    arm()
    sess.send("n")
    sleep(300)
    discard sess.drainOutput(500)
    sess.setWindowSize(Cols - 30, Rows - 5)
    let race = sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = bytes > 0)
    checkpoint("call-trace race: " & $race)
    ck race == rcFirst
    # At full width again: the narrower row gives the note its words and
    # may leave the location, where the tick is, no room.
    sess.setWindowSize(Cols, Rows)
    ck sess.waitTick(ticksAfter[1])
    quitSession(sess)

  test "a landed stop's stack and locals: the screen follows a resize meanwhile":
    # The move lands at full speed; the panes its stop asks for do not. The
    # stop is drawn once they are all in, and the loop answers meanwhile.
    var sess = slowSession(StepDelayMs, "stackTrace,ct/load-locals",
                           armLater = true)
    settleOnDebugger(sess, Cols, Rows)
    arm()
    sess.send("n")
    ck sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = "stable: next" in screen) == rcFirst
    sleep(300)
    discard sess.drainOutput(500)
    sess.setWindowSize(Cols - 30, Rows - 5)
    let race = sess.beforeLanding(ticksAfter[0],
      proc(screen: string; bytes: int): bool = bytes > 0)
    checkpoint("stop panes race: " & $race)
    ck race == rcFirst
    # At full width again: the narrower row gives the note its words and
    # may leave the location, where the tick is, no room.
    sess.setWindowSize(Cols, Rows)
    ck sess.waitTick(ticksAfter[1])
    quitSession(sess)

  test "keys typed while a recording opens are kept, and run once it has":
    var sess = slowSession(OpenDelayMs, "launch")
    waitForOpeningFrame(sess, Cols, Rows)
    sess.send("n")
    ck not engineAsked()   # typed while the relay still held `launch`
    settleOnDebugger(sess, Cols, Rows)
    ck sess.waitTick(ticksAfter[1])
    quitSession(sess)

  test "Ctrl+c while a recording opens cancels the open at once":
    var sess = slowSession(OpenDelayMs * 4, "launch")
    waitForOpeningFrame(sess, Cols, Rows)
    let started = getMonoTime()
    sess.send("\x03")
    discard sess.waitExit(initDuration(seconds = 60))
    let took = (getMonoTime() - started).inMilliseconds
    checkpoint("cancelled after " & $took & " ms, exit " & $sess.exitCode())
    ck not engineAsked()
    ck sess.exitCode() == some(0)
    sess.close()

  test "opening a slow recording: the screen stays live (resize, seconds counted)":
    var sess = slowSession(OpenDelayMs, "launch")
    waitForOpeningFrame(sess, Cols, Rows)
    discard sess.drainOutput(300)
    sess.setWindowSize(Cols - 20, Rows - 4)
    # Bytes while the relay still holds `launch` are a repaint during the
    # open: no engine answer can exist yet, so nothing else can draw them.
    var repainted = false
    let deadline = getMonoTime() + initDuration(seconds = 120)
    while getMonoTime() < deadline:
      let bytes = sess.drainOutput(20)
      if engineAsked():
        break   # the engine was asked to launch: the race is over
      if bytes > 0:
        repainted = true
        break
      sleep(30)
    checkpoint("repainted while opening: " & $repainted & "\n" &
               sess.screenContents())
    ck repainted
    settleOnDebugger(sess, Cols - 20, Rows - 4)
    # The debugger arrived; at full width again its status line names the
    # stop (a narrower one may leave the location no room).
    sess.setWindowSize(Cols, Rows)
    ck sess.waitTick(ticksAfter[0])
    quitSession(sess)

  test "no engine outlives the cases":
    ck noSurvivingReplayServer()

  whenEveryTestRan "every assertion ran":
    echo "CHECKS: " & $countedAssertions
    checkpoint("counted assertions: " & $countedAssertions)
    check countedAssertions == ExpectedAssertions
