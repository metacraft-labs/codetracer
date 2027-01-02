## Headless tests for M2 visual replay player lifecycle orchestration.

import std/unittest

import isonim/core/async_compat
import vm_test_helpers

import ../../../../frontend/index/visual_replay_player
import ../../../../frontend/index/visual_replay_stand_in_player

suite "Visual replay player lifecycle":
  test "pipeline command keeps trace path as argv data":
    let tracePath = "/tmp/trace dir/trace'; touch injected #.ct"
    let command = createVisualReplayPipelineCommand(
      tracePath,
      "/tmp/gfx stream",
      41237,
      "/opt/tools/ct mcr",
      "/opt/tools/ct gfx player")

    check command.ctMcr == "/opt/tools/ct mcr"
    check command.ctMcrArgs == @["extract-gfx", "--ctfs-visual-streams",
      "-o", "/tmp/gfx stream", tracePath]
    check command.gfxPlayer == "/opt/tools/ct gfx player"
    check command.gfxPlayerArgs == @[
      "--gfx-stream", "/tmp/gfx stream", "--http", "--port", "41237"]

  test "pipeline command can pin the player backend":
    let command = createVisualReplayPipelineCommand(
      "/tmp/trace.ct",
      "/tmp/gfx",
      41237,
      "ct-mcr",
      "ct-gfx-player",
      "software")

    check command.gfxPlayerArgs == @[
      "--gfx-stream", "/tmp/gfx", "--http", "--port", "41237",
      "--backend", "software"]

  test "test_visual_player_lifecycle_ready_and_shutdown":
    var allocatedPorts: seq[int] = @[]
    var startedTracePath = ""
    var startedPort = 0
    var probeUrls: seq[string] = @[]
    var sleepCalls: seq[int] = @[]
    var terminated = false

    let deps = VisualReplayPlayerDeps(
      allocatePort: proc(): PlatformFuture[int] =
        allocatedPorts.add(41237)
        newCompletedFuture(41237),
      startProcess: proc(tracePath: string; port: int):
          PlatformFuture[VisualReplayPlayerProcess] =
        startedTracePath = tracePath
        startedPort = port
        newCompletedFuture(VisualReplayPlayerProcess(
          pid: 99,
          terminateProc: proc() = terminated = true,
          runningProc: proc(): bool = not terminated)),
      probeInfo: proc(url: string): PlatformFuture[bool] =
        probeUrls.add(url)
        newCompletedFuture(probeUrls.len >= 2),
      sleep: proc(ms: int): PlatformFuture[void] =
        sleepCalls.add(ms)
        newCompletedFuture())

    let lifecycle = createVisualReplayPlayerLifecycle(
      "/tmp/trace.ct",
      deps,
      readinessAttempts = 3,
      readinessDelayMs = 7)

    let result = waitForTest lifecycle.start(completedDepsOnly = true)

    check result.ok
    check result.url == "http://127.0.0.1:41237"
    check result.error == ""
    check allocatedPorts == @[41237]
    check startedTracePath == "/tmp/trace.ct"
    check startedPort == 41237
    check probeUrls == @[
      "http://127.0.0.1:41237/info",
      "http://127.0.0.1:41237/info"]
    check sleepCalls == @[7]
    check lifecycle.state == vrpReady
    check lifecycle.process.isRunning()

    registerVisualReplayPlayer(42, lifecycle)
    stopVisualReplayPlayer(42)

    check terminated
    check lifecycle.state == vrpStopped
    check lifecycle.process.isNil


suite "Visual replay stand-in player":
  # The production dependencies below are recording stubs: each records that
  # it was asked, so a case can show which of them the stand-in replaced.
  type Asked = ref object
    started, probed: int

  proc productionDeps(asked: Asked): VisualReplayPlayerDeps =
    VisualReplayPlayerDeps(
      allocatePort: proc(): PlatformFuture[int] = newCompletedFuture(41240),
      startProcess: proc(tracePath: string; port: int):
          PlatformFuture[VisualReplayPlayerProcess] =
        inc asked.started
        newCompletedFuture(VisualReplayPlayerProcess(pid: 7,
          runningProc: proc(): bool = true)),
      probeInfo: proc(url: string): PlatformFuture[bool] =
        inc asked.probed
        newCompletedFuture(true),
      sleep: proc(ms: int): PlatformFuture[void] = newCompletedFuture())

  test "the variable's values name the stand-ins; anything else is the real player":
    check parseVisualReplayStandIn("ready") == vrsReady
    check parseVisualReplayStandIn("fail") == vrsFail
    check parseVisualReplayStandIn("") == vrsNone
    check parseVisualReplayStandIn("Ready") == vrsNone
    check VisualReplayStandInVariable == "CODETRACER_VISUAL_REPLAY_FAKE_PLAYER"

  test "a ready stand-in starts in place of the player and is ready without a probe":
    let asked = Asked()
    var standInPorts: seq[int] = @[]
    let deps = productionDeps(asked).withVisualReplayStandIn(vrsReady,
      proc(tracePath: string; port: int): PlatformFuture[VisualReplayPlayerProcess] =
        standInPorts.add port
        newCompletedFuture(VisualReplayPlayerProcess(pid: 0,
          runningProc: proc(): bool = true)))
    let lifecycle = createVisualReplayPlayerLifecycle("/tmp/trace.ct", deps,
      readinessAttempts = 1, readinessDelayMs = 1)
    let result = waitForTest lifecycle.start(completedDepsOnly = true)
    check result.ok
    check result.url == "http://127.0.0.1:41240"
    check standInPorts == @[41240]
    check asked.started == 0
    check asked.probed == 0

  test "a failing stand-in starts nothing, so the start fails":
    let asked = Asked()
    let deps = productionDeps(asked).withVisualReplayStandIn(vrsFail,
      proc(tracePath: string; port: int): PlatformFuture[VisualReplayPlayerProcess] =
        newCompletedFuture(VisualReplayPlayerProcess(pid: 0)))
    let lifecycle = createVisualReplayPlayerLifecycle("/tmp/trace.ct", deps,
      readinessAttempts = 1, readinessDelayMs = 1)
    let result = waitForTest lifecycle.start(completedDepsOnly = true)
    check not result.ok
    check result.error == "Unable to start the visual replay player."
    check lifecycle.state == vrpFailed
    check asked.started == 0

  test "no stand-in leaves the production player":
    let asked = Asked()
    let deps = productionDeps(asked).withVisualReplayStandIn(vrsNone,
      proc(tracePath: string; port: int): PlatformFuture[VisualReplayPlayerProcess] =
        newCompletedFuture(VisualReplayPlayerProcess(pid: 0)))
    let lifecycle = createVisualReplayPlayerLifecycle("/tmp/trace.ct", deps,
      readinessAttempts = 1, readinessDelayMs = 1)
    let result = waitForTest lifecycle.start(completedDepsOnly = true)
    check result.ok
    check asked.started == 1
    check asked.probed == 1

when defined(js):
  proc setProcessEnv(name, value: cstring) {.importjs: "process.env[#] = #".}
  proc deleteProcessEnv(name: cstring) {.importjs: "delete process.env[#]".}

  suite "Visual replay player production defaults":
    test "the default probe asks the player even when a stand-in is named":
      # Nothing listens on port 9 (discard); a probe that asks the player
      # cannot be ready at once. A probe that answers ready without asking
      # is a stand-in living in the production default.
      setProcessEnv(cstring"CODETRACER_VISUAL_REPLAY_FAKE_PLAYER", cstring"ready")
      let probe = defaultProbeInfo("http://127.0.0.1:9/info")
      deleteProcessEnv(cstring"CODETRACER_VISUAL_REPLAY_FAKE_PLAYER")
      check not (isSyncResolved(probe) and getSyncValue[bool](probe))

    test "the host's player is the stand-in the environment names":
      setProcessEnv(cstring(VisualReplayStandInVariable), cstring"ready")
      let standIn = visualReplayPlayerDepsForHost()
      deleteProcessEnv(cstring(VisualReplayStandInVariable))
      let ready = standIn.probeInfo("http://127.0.0.1:9/info")
      check isSyncResolved(ready) and getSyncValue[bool](ready)
      check visualReplayStandInFromEnvironment() == vrsNone
