## Headless ViewModel tests against the REAL debugger core (`replay-server`):
##
## Proves two tightly coupled Omniscience / Timeline UX contracts end-to-end:
##
## 1. **Loop iteration selection moves the debugger cursor to the beginning of
##    that iteration's block** (its first body statement, NOT the `for` header).
##    Forward, backward, and direct iteration jumps all move the real replay
##    position via `FlowVM.selectLoopIteration` -> `ct/local-step-jump`, so
##    subsequent step operations (`stepForward`, `stepBack`) naturally walk
##    through that exact iteration.
## 2. **Click-to-enter-function (`sourceCallJump`) right after changing a loop
##    iteration naturally enters the clicked function AT THAT EXACT ITERATION** —
##    including when the clicked function call is on the VERY FIRST statement of
##    the loop block (where the debugger cursor is already parked!) AND when it
##    is on a later statement of the loop block, as well as across nested loops.
##
## Compile + run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_loop_iteration_cursor_and_call_jump_vm.nim
##
## Required environment for Suite 2 (real debugger core):
##   * `REPLAY_SERVER_BIN` (or standard build output via `locateReplayServer`)
##   * `nargo` on PATH (or `NARGO_PATH`) to record the Noir loop+call fixture.

import std/[json, options, os, osproc, strutils, unittest]

import isonim/core/[signals, owner]
import isonim/viewmodel

import ../../headless_session
import ../../../../common/replay_server_path
import ../../backend/[backend_service, mock_backend]
import ../../store/[replay_data_store, types]
import ../../viewmodels/[flow_vm, flow_layout]
import recorder_gate

const zkShieldsFixturePath = currentSourcePath().parentDir / ".." / "fixtures" /
  "flow" / "zk_shields_flow_window.json"
const zkShieldsFixtureText = staticRead(zkShieldsFixturePath)

# ---------------------------------------------------------------------------
# Suite 1: Pure ViewModel contract (C/JS, no external recorder needed)
# ---------------------------------------------------------------------------

suite "FlowVM loop iteration selection dispatches debugger cursor move":

  test "selectLoopIteration and selectIteration send ct/local-step-jump to the iteration's first body statement":
    let mock = newMockBackendService(autoRespond = true)
    let store = createReplayDataStore(mock.toBackendService())
    let vm = createFlowVM(store)
    defer: vm.dispose()

    let raw = parseJson(zkShieldsFixtureText)
    let envelope = %*{
      "finished": true,
      "location": raw["viewUpdate"]["location"],
      "viewUpdates": [raw["viewUpdate"]],
    }
    vm.applyFlowUpdate(envelope)

    let focused = vm.focusedLoop.val
    check focused == 1
    let loop = vm.layoutWindow.val.loops[focused]
    check loop.first == 4
    check loop.rrTicksForIterations.len == 9

    # Jump to iteration 3 -> must target the FIRST BODY STATEMENT (> loop.first), NOT the `for` header!
    mock.clearReceivedCommands()
    check vm.selectLoopIteration(focused, 3)
    check vm.selectedIteration.val == 3

    let cmd = mock.findCommand("ct/local-step-jump")
    check cmd.isSome
    let args = cmd.get.args
    check args["targetIteration"].getInt == 3
    check args["firstLoopLine"].getInt == loop.first
    check args["line"].getInt > loop.first
    check args["line"].getInt <= loop.last
    let expectedIdx = firstBodyStepForIteration(vm.layoutWindow.val, focused, 3)
    check expectedIdx != NoStep
    check args["rrTicks"].getInt == vm.layoutWindow.val.steps[expectedIdx].rrTicks
    check args["line"].getInt == vm.layoutWindow.val.steps[expectedIdx].line

    # `selectIteration` and `stepIterationForward` delegate through the same cursor-moving path!
    mock.clearReceivedCommands()
    vm.stepIterationForward()
    check vm.selectedIteration.val == 4
    let cmdNext = mock.findCommand("ct/local-step-jump")
    check cmdNext.isSome
    check cmdNext.get.args["targetIteration"].getInt == 4
    check cmdNext.get.args["line"].getInt > loop.first

# ---------------------------------------------------------------------------
# Suite 2: Real debugger core (`replay-server` + `nargo trace` + `HeadlessDebugSession`)
# ---------------------------------------------------------------------------

const NoirLoopCallsSource = """fn compute(val: u32) -> u32 {
    let doubled = val * 2;
    doubled + 1
}

fn finalize(x: u32, iter: u32) -> u32 {
    let shifted = x + iter * 10;
    shifted
}

fn inner_work(outer_i: u32, inner_j: u32) -> u32 {
    let tag = outer_i * 100 + inner_j;
    tag
}

fn main() -> pub u32 {
    let mut total: u32 = 0;
    for i in 0..4 {
        let x = compute(i);
        let y = finalize(x, i);
        total += y;
    }
    let mut nested_sum: u32 = 0;
    for b in 0..2 {
        let base = b * 10;
        for j in 0..3 {
            let w = inner_work(b, j);
            nested_sum += w + base;
        }
    }
    total + nested_sum
}
"""

proc lineOfSnippet(src, snippet: string): int =
  let lines = src.splitLines()
  for idx, ln in lines:
    if snippet in ln:
      return idx + 1
  doAssert false, "snippet not found: " & snippet

proc findNargo(): string =
  let envPath = getEnv("NARGO_PATH", "")
  if envPath.len > 0 and fileExists(envPath):
    return envPath
  let onPath = findExe("nargo")
  if onPath.len > 0 and fileExists(onPath):
    return onPath
  ""

proc findReplayServerBin(): string =
  result = locateReplayServer()
  if result.len == 0:
    raise newException(IOError, missingReplayServerMessage())

proc materializeAndRecordNoirLoopTrace(nargoPath: string):
    tuple[dir, traceDir, sourcePath: string] =
  let dir = getTempDir() / ("ct_loop_cursor_call_jump_" & $getCurrentProcessId())
  if dirExists(dir): removeDir(dir)
  let projectDir = dir / "proj"
  let traceDir = dir / "trace"
  let nargoTmp = dir / "nargo_tmp"
  createDir(projectDir / "src")
  createDir(traceDir)
  createDir(nargoTmp)
  writeFile(projectDir / "Nargo.toml", """[package]
name = "loop_cursor_test"
type = "bin"
authors = [""]

[dependencies]
""")
  writeFile(projectDir / "Prover.toml", "")
  let sourcePath = projectDir / "src" / "main.nr"
  writeFile(sourcePath, NoirLoopCallsSource)

  let prevCwd = getCurrentDir()
  putEnv("TMPDIR", nargoTmp)
  setCurrentDir(projectDir)
  let (output, code) = execCmdEx(quoteShell(nargoPath) & " trace --out-dir " & quoteShell(traceDir))
  setCurrentDir(prevCwd)
  doAssert code == 0, "nargo trace failed (exit " & $code & "):\n" & output
  (dir: dir, traceDir: traceDir, sourcePath: sourcePath)

proc findLoopByHeaderLine(window: FlowLayoutWindow; headerLine: int): int =
  for idx in 1 ..< window.loops.len:
    if window.loops[idx].first == headerLine:
      return idx
  -1

proc findLocalValue(session: HeadlessDebugSession; name: string): string =
  session.requestAndLoadLocals()
  for v in session.getLocals():
    if v.name == name:
      return v.value.strip()
  ""

suite "Real Debugger Core — Loop Iteration Cursor Sync & Click-to-Enter Function":

  test "changing loop iterations moves cursor to block start, steps naturally, and enters functions at that exact iteration":
    let nargoPath = findNargo()
    requireRecorderOrSkip(nargoPath, "nargo", "NARGO_PATH",
        "Ensure nargo is on PATH or set NARGO_PATH."):
      let replayServer = findReplayServerBin()
      let fx = materializeAndRecordNoirLoopTrace(nargoPath)
      defer:
        if dirExists(fx.dir):
          removeDir(fx.dir)

      let lineForI       = lineOfSnippet(NoirLoopCallsSource, "for i in 0..4 {")
      let lineCallComp   = lineOfSnippet(NoirLoopCallsSource, "let x = compute(i);")
      let lineCallFin    = lineOfSnippet(NoirLoopCallsSource, "let y = finalize(x, i);")
      let lineForB       = lineOfSnippet(NoirLoopCallsSource, "for b in 0..2 {")
      let lineOuterBase  = lineOfSnippet(NoirLoopCallsSource, "let base = b * 10;")
      let lineForJ       = lineOfSnippet(NoirLoopCallsSource, "for j in 0..3 {")
      let lineCallInner  = lineOfSnippet(NoirLoopCallsSource, "let w = inner_work(b, j);")
      let lineComputeBody = lineOfSnippet(NoirLoopCallsSource, "let doubled = val * 2;")
      let lineFinBody     = lineOfSnippet(NoirLoopCallsSource, "let shifted = x + iter * 10;")
      let lineInnerBody   = lineOfSnippet(NoirLoopCallsSource, "let tag = outer_i * 100 + inner_j;")

      var session = newHeadlessDebugSession(fx.traceDir, replayServer)
      defer: session.close()

      # Load main()'s Omniscience flow window from the real replay-server!
      session.loadFlow()
      let win = session.session.flowVM.layoutWindow.val
      let srcFile = session.getCurrentFile()
      check srcFile.endsWith("main.nr")

      let loop1 = findLoopByHeaderLine(win, lineForI)
      let loopOuter = findLoopByHeaderLine(win, lineForB)
      let loopInner = findLoopByHeaderLine(win, lineForJ)
      check loop1 > 0
      check loopOuter > 0
      check loopInner > 0

      # 1. Jump directly to iteration 2 of `for i in 0..4`:
      #    Cursor MUST land on the FIRST STATEMENT of the loop block (`let x = compute(i);`),
      #    NOT on the `for i` header, with `i == 2`!
      session.selectLoopIteration(loop1, 2)
      check session.getCurrentLine() == lineCallComp
      check session.findLocalValue("i") == "2"

      # 2. Step forward right after changing iteration -> walks naturally inside iteration 2!
      session.stepForward()
      check session.getCurrentLine() == lineCallFin
      check session.findLocalValue("i") == "2"
      check session.findLocalValue("x") == "5"  # compute(2) == 2*2 + 1 == 5

      # 3. Jump BACKWARD to iteration 1 -> cursor moves back to beginning of iteration 1's block!
      session.selectLoopIteration(loop1, 1)
      check session.getCurrentLine() == lineCallComp
      check session.findLocalValue("i") == "1"

      # 4. Click-to-enter `compute` on the FIRST statement of iteration 1 (where cursor ALREADY sits!):
      #    MUST enter `compute` at iteration 1 (`val == 1`), NOT skip ahead to iteration 2!
      session.sourceCallJump(srcFile, lineCallComp, "compute")
      check session.getCurrentLine() >= lineComputeBody - 1 and
            session.getCurrentLine() <= lineComputeBody + 1
      check session.findLocalValue("val") == "1"

      # 5. Now select iteration 2 again (moving cursor back to `main` iteration 2's block start)
      #    and click-to-enter `compute` on line 19 -> MUST enter `compute(2)` (`val == 2`)!
      session.selectLoopIteration(loop1, 2)
      check session.getCurrentLine() == lineCallComp
      session.sourceCallJump(srcFile, lineCallComp, "compute")
      check session.getCurrentLine() >= lineComputeBody - 1 and
            session.getCurrentLine() <= lineComputeBody + 1
      check session.findLocalValue("val") == "2"

      # 6. Return to iteration 2's block start and click-to-enter `finalize` on the SECOND
      #    statement of iteration 2's block -> MUST enter `finalize` with `iter == 2, x == 5`!
      session.selectLoopIteration(loop1, 2)
      check session.getCurrentLine() == lineCallComp
      session.sourceCallJump(srcFile, lineCallFin, "finalize")
      check session.getCurrentLine() >= lineFinBody - 1 and
            session.getCurrentLine() <= lineFinBody + 1
      check session.findLocalValue("iter") == "2"
      check session.findLocalValue("x") == "5"

      # 7. Nested loops: select outer iteration `b = 1` -> cursor lands on `let base = b * 10;`!
      session.selectLoopIteration(loopOuter, 1)
      check session.getCurrentLine() == lineOuterBase
      check session.findLocalValue("b") == "1"

      # 8. Select inner iteration 5 (`b = 1, j = 1`; Noir records 3 body passes +
      #    1 exit header visit per outer `b`, so `b=0` occupies 0..3 and `b=1`
      #    starts at 4 for `j=0`, 5 for `j=1`):
      #    Cursor lands on `let w = inner_work(b, j);`, and clicking `inner_work` enters
      #    `inner_work(1, 1)` (`outer_i == 1`, `inner_j == 1`)!
      session.selectLoopIteration(loopInner, 5)
      check session.getCurrentLine() == lineCallInner
      check session.findLocalValue("b") == "1"
      check session.findLocalValue("j") == "1"

      session.sourceCallJump(srcFile, lineCallInner, "inner_work")
      check session.getCurrentLine() >= lineInnerBody - 1 and
            session.getCurrentLine() <= lineInnerBody + 1
      check session.findLocalValue("outer_i") == "1"
      check session.findLocalValue("inner_j") == "1"
