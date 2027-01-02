## Lifecycle orchestration for the MCR visual replay HTTP player.
##
## The production pipeline is:
##   ct-mcr extract-gfx --ctfs-visual-streams -o <gfx_stream> trace.ct
##   ct-gfx-player --gfx-stream <gfx_stream> --http --port <port>
##
## Tests inject the port allocator, process starter, readiness probe, and
## sleeper so they never depend on real MCR/player binaries; the end-to-end
## suites get a stand-in player through `visual_replay_stand_in_player`. The
## defaults here start the real one only.

import std/[sequtils, strformat, strutils, tables]

import isonim/core/async_compat

when defined(js):
  import std/jsffi
  import ../../common/tool_lookup_node

type
  VisualReplayPlayerState* = enum
    vrpStopped,
    vrpStarting,
    vrpReady,
    vrpFailed

  VisualReplayPlayerProcess* = ref object
    pid*: int
    terminateProc*: proc()
    runningProc*: proc(): bool
    # Diagnostic snapshot of the player's accumulated stderr.  Optional —
    # tests may supply nil.  Used to surface "why did the player exit?"
    # context in failure messages without forcing a second probe of the
    # process state.
    stderrSnapshotProc*: proc(): string

  VisualReplayPlayerResult* = object
    ok*: bool
    url*: string
    error*: string

  VisualReplayPipelineCommand* = object
    ctMcr*: string
    ctMcrArgs*: seq[string]
    gfxPlayer*: string
    gfxPlayerArgs*: seq[string]

  VisualReplayPortAllocator* = proc(): PlatformFuture[int]
  VisualReplayProcessStarter* =
    proc(tracePath: string; port: int): PlatformFuture[VisualReplayPlayerProcess]
  VisualReplayReadinessProbe* = proc(url: string): PlatformFuture[bool]
  VisualReplaySleeper* = proc(ms: int): PlatformFuture[void]

  VisualReplayPlayerDeps* = object
    allocatePort*: VisualReplayPortAllocator
    startProcess*: VisualReplayProcessStarter
    probeInfo*: VisualReplayReadinessProbe
    sleep*: VisualReplaySleeper

  VisualReplayPlayerLifecycle* = ref object
    tracePath*: string
    port*: int
    url*: string
    state*: VisualReplayPlayerState
    error*: string
    process*: VisualReplayPlayerProcess
    readinessAttempts*: int
    readinessDelayMs*: int
    deps*: VisualReplayPlayerDeps

var visualReplayPlayers*: Table[int, VisualReplayPlayerLifecycle] =
  initTable[int, VisualReplayPlayerLifecycle]()

proc infoUrl*(playerUrl: string): string =
  playerUrl.strip(chars = {'/'}) & "/info"

proc createVisualReplayPipelineCommand*(
    tracePath: string;
    gfxStreamDir: string;
    port: int;
    ctMcr = "ct-mcr";
    gfxPlayer = "ct-gfx-player";
    gfxPlayerBackend = ""): VisualReplayPipelineCommand =
  var gfxPlayerArgs = @["--gfx-stream", gfxStreamDir, "--http", "--port", $port]
  if gfxPlayerBackend.strip.len > 0:
    gfxPlayerArgs.add(@["--backend", gfxPlayerBackend.strip])
  VisualReplayPipelineCommand(
    ctMcr: ctMcr,
    ctMcrArgs: @["extract-gfx", "--ctfs-visual-streams", "-o", gfxStreamDir,
      tracePath],
    gfxPlayer: gfxPlayer,
    gfxPlayerArgs: gfxPlayerArgs)

proc terminate*(process: VisualReplayPlayerProcess) =
  if process.isNil or process.terminateProc.isNil:
    return
  process.terminateProc()

proc isRunning*(process: VisualReplayPlayerProcess): bool =
  if process.isNil or process.runningProc.isNil:
    return false
  process.runningProc()

proc stderrSnapshot*(process: VisualReplayPlayerProcess): string =
  if process.isNil or process.stderrSnapshotProc.isNil:
    return ""
  process.stderrSnapshotProc()

proc shutdown*(lifecycle: VisualReplayPlayerLifecycle) =
  if lifecycle.isNil:
    return
  if not lifecycle.process.isNil:
    lifecycle.process.terminate()
    lifecycle.process = nil
  lifecycle.state = vrpStopped

proc fail(lifecycle: VisualReplayPlayerLifecycle; message: string):
    VisualReplayPlayerResult =
  lifecycle.error = message
  lifecycle.state = vrpFailed
  if not lifecycle.process.isNil:
    lifecycle.process.terminate()
    lifecycle.process = nil
  VisualReplayPlayerResult(ok: false, url: "", error: message)

proc startAsync(lifecycle: VisualReplayPlayerLifecycle):
    Future[VisualReplayPlayerResult] {.async.} =
  if lifecycle.isNil:
    return VisualReplayPlayerResult(
      ok: false,
      error: "Visual replay player lifecycle is not initialized")

  lifecycle.state = vrpStarting
  lifecycle.error = ""

  try:
    lifecycle.port = await lifecycle.deps.allocatePort()
    if lifecycle.port <= 0:
      return lifecycle.fail("Unable to allocate a visual replay player port.")

    lifecycle.url = fmt"http://127.0.0.1:{lifecycle.port}"
    lifecycle.process = await lifecycle.deps.startProcess(
      lifecycle.tracePath, lifecycle.port)
    if lifecycle.process.isNil:
      return lifecycle.fail("Unable to start the visual replay player.")

    for attempt in 0 ..< lifecycle.readinessAttempts:
      if not lifecycle.process.isRunning():
        let stderrTail = lifecycle.process.stderrSnapshot()
        var msg = "Visual replay player exited before becoming ready at " &
          infoUrl(lifecycle.url)
        if stderrTail.len > 0:
          msg.add(": ")
          msg.add(stderrTail)
        return lifecycle.fail(msg)
      let ready = await lifecycle.deps.probeInfo(infoUrl(lifecycle.url))
      if ready:
        lifecycle.state = vrpReady
        return VisualReplayPlayerResult(ok: true, url: lifecycle.url, error: "")
      if attempt < lifecycle.readinessAttempts - 1:
        await lifecycle.deps.sleep(lifecycle.readinessDelayMs)

    return lifecycle.fail(
      "Visual replay player did not become ready at " & infoUrl(lifecycle.url))
  except CatchableError as e:
    return lifecycle.fail(e.msg)

when defined(js):
  proc requireCompleted[T](future: PlatformFuture[T]; label: string): T =
    if future.isSyncResolved:
      future.getSyncValue
    elif future.isSyncFailed:
      raise newException(CatchableError, future.getSyncError)
    else:
      raise newException(CatchableError,
        label & " returned an async Promise in completed-dependencies mode")

  proc requireCompleted(future: PlatformFuture[void]; label: string) =
    if future.isSyncResolved:
      return
    elif future.isSyncFailed:
      raise newException(CatchableError, future.getSyncError)
    else:
      raise newException(CatchableError,
        label & " returned an async Promise in completed-dependencies mode")

  proc startWithCompletedDeps(lifecycle: VisualReplayPlayerLifecycle):
      VisualReplayPlayerResult =
    if lifecycle.isNil:
      return VisualReplayPlayerResult(
        ok: false,
        error: "Visual replay player lifecycle is not initialized")

    lifecycle.state = vrpStarting
    lifecycle.error = ""

    try:
      lifecycle.port = lifecycle.deps.allocatePort().requireCompleted(
        "allocatePort")
      if lifecycle.port <= 0:
        return lifecycle.fail("Unable to allocate a visual replay player port.")

      lifecycle.url = fmt"http://127.0.0.1:{lifecycle.port}"
      lifecycle.process = lifecycle.deps.startProcess(
        lifecycle.tracePath, lifecycle.port).requireCompleted("startProcess")
      if lifecycle.process.isNil:
        return lifecycle.fail("Unable to start the visual replay player.")

      for attempt in 0 ..< lifecycle.readinessAttempts:
        if not lifecycle.process.isRunning():
          let stderrTail = lifecycle.process.stderrSnapshot()
          var msg = "Visual replay player exited before becoming ready at " &
            infoUrl(lifecycle.url)
          if stderrTail.len > 0:
            msg.add(": ")
            msg.add(stderrTail)
          return lifecycle.fail(msg)
        let ready = lifecycle.deps.probeInfo(infoUrl(lifecycle.url)).
          requireCompleted("probeInfo")
        if ready:
          lifecycle.state = vrpReady
          return VisualReplayPlayerResult(ok: true, url: lifecycle.url, error: "")
        if attempt < lifecycle.readinessAttempts - 1:
          lifecycle.deps.sleep(lifecycle.readinessDelayMs).
            requireCompleted("sleep")

      return lifecycle.fail(
        "Visual replay player did not become ready at " & infoUrl(lifecycle.url))
    except CatchableError as e:
      return lifecycle.fail(e.msg)

proc start*(lifecycle: VisualReplayPlayerLifecycle;
            completedDepsOnly = false): PlatformFuture[VisualReplayPlayerResult] =
  when defined(js):
    if completedDepsOnly:
      return newCompletedFuture(lifecycle.startWithCompletedDeps())
  lifecycle.startAsync()

proc createVisualReplayPlayerLifecycle*(
    tracePath: string;
    deps: VisualReplayPlayerDeps;
    readinessAttempts = 50;
    readinessDelayMs = 100): VisualReplayPlayerLifecycle =
  VisualReplayPlayerLifecycle(
    tracePath: tracePath,
    state: vrpStopped,
    readinessAttempts: readinessAttempts,
    readinessDelayMs: readinessDelayMs,
    deps: deps)

when defined(js):
  proc envOrDefault(name, fallback: cstring): cstring {.importjs: """
    ((function(name, fallback) {
      return (typeof process !== "undefined" &&
              process.env &&
              process.env[name] &&
              process.env[name].length > 0)
        ? process.env[name]
        : fallback;
    })(#, #))
  """.}

  proc setTimeoutJs(resolve: proc(); ms: int): int {.importjs: "setTimeout(#, #)".}

  proc allocateTcpPortJs(): PlatformFuture[int] {.importjs: """
    (new Promise((resolve) => {
      const net = require("net");
      const server = net.createServer();
      server.on("error", () => resolve(0));
      server.listen(0, "127.0.0.1", () => {
        const address = server.address();
        const port = address && address.port ? address.port : 0;
        server.close(() => resolve(port));
      });
    }))
  """.}

  proc fetchOkJs(url: cstring): PlatformFuture[bool] {.importjs: """
    ((async function(url) {
      try {
        const response = await fetch(url);
        return !!response && response.ok;
      } catch (_) {
        return false;
      }
    })(#))
  """.}

  proc startExtractedVisualReplayProcessJs(
      ctMcr, gfxPlayer, tracePath, backend: cstring; port: int):
      PlatformFuture[VisualReplayPlayerProcess] {.importjs: """
    (new Promise((resolve) => {
      const childProcess = require("child_process");
      const fs = require("fs");
      const os = require("os");
      const path = require("path");
      const ctMcrPath = String(#);
      const gfxPlayerPath = String(#);
      const tracePathString = String(#);
      const backendName = String(# || "");
      const portNumber = Number(#);
      // A recording whose folder already holds the extracted stream
      // (`gfx_stream/` beside the container, as `ct-mcr extract-gfx` writes
      // it) is served as it is — the native hosts' rule (PLAT-59) — instead
      // of extracting it again into a temporary directory.
      const existingStream = path.join(path.dirname(tracePathString), "gfx_stream");
      const reuseStream = fs.existsSync(path.join(existingStream, "gfx_frames.idx")) &&
        fs.existsSync(path.join(existingStream, "gfx_commands.dat"));
      const gfxStreamDir = reuseStream ? existingStream : fs.mkdtempSync(
        path.join(os.tmpdir(), "codetracer-visual-replay-")
      );
      let extractor = null;
      let player = null;
      let playerExited = false;
      let settled = false;

      function cleanupDir() {
        if (reuseStream) return;
        try { fs.rmSync(gfxStreamDir, { recursive: true, force: true }); } catch (_) {}
      }

      function killBoth() {
        try { if (extractor) extractor.kill(); } catch (_) {}
        try { if (player) player.kill(); } catch (_) {}
      }

      function fail(reason) {
        if (settled) return;
        settled = true;
        if (reason) {
          console.error("visual replay player start failed: " + reason);
        }
        killBoth();
        cleanupDir();
        resolve(null);
      }

      try {
        if (reuseStream) {
          // Nothing to extract: an extractor that has already succeeded.
          const EventEmitter = require("events");
          extractor = new EventEmitter();
          extractor.kill = function() {};
          extractor.stderr = null;
          setImmediate(() => extractor.emit("exit", 0));
        } else {
        extractor = childProcess.spawn(
          ctMcrPath,
          ["extract-gfx", "--ctfs-visual-streams", "-o", gfxStreamDir, tracePathString],
          { stdio: ["ignore", "ignore", "pipe"], windowsHide: true }
        );
        }
      } catch (error) {
        fail(
          "could not spawn extractor " + ctMcrPath +
          " for trace " + tracePathString +
          ": " + (error && error.message ? error.message : String(error))
        );
        return;
      }

      let extractorErr = { value: "" };
      extractor.stderr && extractor.stderr.on("data", (chunk) => {
        extractorErr.value += chunk.toString();
      });
      extractor.on("error", (error) => fail("extractor error: " + error.message));
      extractor.on("exit", (code) => {
        if (settled) return;
        if (code !== 0) {
          fail("extractor exit " + code + ": " + extractorErr.value);
          return;
        }
        try {
          const playerArgs = [
            "--gfx-stream", gfxStreamDir,
            "--http",
            "--port", String(portNumber),
          ];
          if (backendName.trim().length > 0) {
            playerArgs.push("--backend", backendName.trim());
          }
          // Chromium's renderer process strips LD_LIBRARY_PATH from the
          // env it inherits from the Electron main, so spawning
          // ct_gfx_player with the raw renderer env loses the dynamic-
          // linker paths that the player and its ct-native-replay
          // entitlement checker need (liblldb, libzstd, gcc-libs, mesa
          // libs, etc.).  Rebuild a fully-qualified LD_LIBRARY_PATH
          // from the non-LD_ env vars Chromium *does* preserve
          // (CT_LD_LIBRARY_PATH, CODETRACER_EXTRA_LD_LIBRARY_PATH,
          // CODETRACER_LD_LIBRARY_PATH) and pass that explicitly to
          // the child.  When all those are unset (production GPU host
          // with a correct RUNPATH), this falls back to the renderer's
          // (possibly empty) LD_LIBRARY_PATH and the spawn behaves
          // exactly as before.
          const ldSegments = [];
          const pushSeg = (raw) => {
            if (!raw) return;
            for (const seg of String(raw).split(":")) {
              if (seg && ldSegments.indexOf(seg) < 0) ldSegments.push(seg);
            }
          };
          pushSeg(process.env.CT_LD_LIBRARY_PATH);
          pushSeg(process.env.CODETRACER_EXTRA_LD_LIBRARY_PATH);
          pushSeg(process.env.CODETRACER_LD_LIBRARY_PATH);
          pushSeg(process.env.LD_LIBRARY_PATH);
          const childEnv = Object.assign({}, process.env);
          if (ldSegments.length > 0) {
            childEnv.LD_LIBRARY_PATH = ldSegments.join(":");
          }
          player = childProcess.spawn(
            gfxPlayerPath,
            playerArgs,
            {
              stdio: ["ignore", "ignore", "pipe"],
              windowsHide: true,
              env: childEnv,
            }
          );
        } catch (error) {
          fail(
            "could not spawn player " + gfxPlayerPath +
            ": " + (error && error.message ? error.message : String(error))
          );
          return;
        }
        let playerErr = { value: "" };
        // Optional: mirror player stderr to a debug log file when the
        // CODETRACER_TEST_GFX_PLAYER_OUTPUT_PATH env knob is set, or when
        // running under CODETRACER_TEST=1 (fallback to a fixed path so the
        // test harness always sees the spawn, even if env propagation got
        // stripped at the renderer-process boundary).
        let gfxStderrLogPath = process.env.CODETRACER_TEST_GFX_PLAYER_OUTPUT_PATH;
        if (!gfxStderrLogPath && process.env.CODETRACER_TEST) {
          gfxStderrLogPath = "/tmp/codetracer-gfx-player-test.log";
        }
        let gfxStderrFd = null;
        if (gfxStderrLogPath) {
          try {
            gfxStderrFd = fs.openSync(gfxStderrLogPath, "a");
          } catch (_) {
            gfxStderrFd = null;
          }
        }
        if (gfxStderrFd !== null) {
          // Build the banner one piece at a time and catch each step so a
          // bad property access (e.g., a sandboxed process.env field that
          // throws on read) never silently nukes the entire diagnostic.
          const safeEnv = (key) => {
            try { return String(process.env[key] || ""); } catch (_) { return "<throw>"; }
          };
          const writeLine = (line) => {
            try { fs.writeSync(gfxStderrFd, line + "\n"); } catch (_) {}
          };
          writeLine("");
          writeLine("===== ct_gfx_player pid=" + ((player && player.pid) || 0) +
            " spawn @ " + new Date().toISOString() + " =====");
          try {
            writeLine("argv: " + JSON.stringify([gfxPlayerPath].concat(playerArgs)));
          } catch (_) {
            writeLine("argv: <stringify failed>");
          }
          writeLine("LD_LIBRARY_PATH=" + safeEnv("LD_LIBRARY_PATH"));
          try {
            writeLine("child LD_LIBRARY_PATH=" + (childEnv.LD_LIBRARY_PATH || ""));
          } catch (_) {}
          writeLine("__EGL_VENDOR_LIBRARY_DIRS=" + safeEnv("__EGL_VENDOR_LIBRARY_DIRS"));
          writeLine("LIBGL_DRIVERS_PATH=" + safeEnv("LIBGL_DRIVERS_PATH"));
          writeLine("LIBGL_ALWAYS_SOFTWARE=" + safeEnv("LIBGL_ALWAYS_SOFTWARE"));
          writeLine("EGL_PLATFORM=" + safeEnv("EGL_PLATFORM"));
          writeLine("CODETRACER_LICENSE_FILE=" + safeEnv("CODETRACER_LICENSE_FILE"));
          writeLine("CODETRACER_DEV_LICENSE_VERIFYING_KEY_BASE64=" +
            safeEnv("CODETRACER_DEV_LICENSE_VERIFYING_KEY_BASE64"));
          writeLine("CODETRACER_TEST=" + safeEnv("CODETRACER_TEST"));
          writeLine("CODETRACER_TEST_GFX_PLAYER_OUTPUT_PATH=" +
            safeEnv("CODETRACER_TEST_GFX_PLAYER_OUTPUT_PATH"));
          writeLine("CODETRACER_EXTRA_LD_LIBRARY_PATH=" +
            safeEnv("CODETRACER_EXTRA_LD_LIBRARY_PATH"));
          writeLine("CT_LD_LIBRARY_PATH=" + safeEnv("CT_LD_LIBRARY_PATH"));
          writeLine("CODETRACER_LD_LIBRARY_PATH=" +
            safeEnv("CODETRACER_LD_LIBRARY_PATH"));
        }
        player.stderr && player.stderr.on("data", (chunk) => {
          const text = chunk.toString();
          playerErr.value += text;
          if (gfxStderrFd !== null) {
            try { fs.writeSync(gfxStderrFd, text); } catch (_) {}
          }
        });
        player.on("error", (error) => fail("player error: " + error.message));
        player.on("exit", (code, signal) => {
          playerExited = true;
          if (gfxStderrFd !== null) {
            try {
              fs.writeSync(
                gfxStderrFd,
                "\n===== ct_gfx_player exited code=" + code +
                " signal=" + signal + " @ " + new Date().toISOString() + " =====\n"
              );
              fs.closeSync(gfxStderrFd);
            } catch (_) {}
            gfxStderrFd = null;
          }
          cleanupDir();
          if (!settled) fail("player exited before spawn settled: " + playerErr.value);
        });
        player.on("spawn", () => {
          if (settled) return;
          settled = true;
          const playerRef = player;
          resolve({
            pid: (playerRef && playerRef.pid) || 0,
            terminateProc: function() {
              killBoth();
              cleanupDir();
            },
            runningProc: function() {
              return !!playerRef && !playerExited && !playerRef.killed;
            },
            stderrSnapshotProc: function() {
              return playerErr.value || "";
            },
          });
        });
      });
    }))
  """.}

  proc jsOn(target: JsObject; eventName: cstring; handler: proc()) {.
    importjs: "#.on(#, #)".}

  proc jsKill(target: JsObject): bool {.importjs: "#.kill()".}
  proc jsPid(target: JsObject): int {.
    importjs: "((function(child) { return (child && child.pid) || 0; })(#))".}
  proc jsKilled(target: JsObject): bool {.
    importjs: "((function(child) { return (child && child.killed) || false; })(#))".}

  proc fsExistsSync(path: cstring): bool {.importjs: "require('fs').existsSync(#)".}
  proc fsReaddirSync(path: cstring): seq[cstring] {.importjs: "require('fs').readdirSync(#)".}

  proc joinPath(left, right: string): string =
    if left.endsWith("/") or left.endsWith("\\"):
      left & right
    else:
      left & "/" & right

  proc findTraceContainerPath*(traceOutputFolder: string): string =
    let ctPath = joinPath(traceOutputFolder, "trace.ct")
    if fsExistsSync(cstring(ctPath)):
      ctPath
    else:
      let entries = fsReaddirSync(cstring(traceOutputFolder))
      for entry in entries:
        let candidateName = $entry
        if candidateName.endsWith(".ct"):
          let candidatePath = joinPath(traceOutputFolder, candidateName)
          if fsExistsSync(cstring(candidatePath)):
            return candidatePath
      traceOutputFolder

  proc visualReplayPipelineCommand(tracePath: string; gfxStreamDir: string; port: int):
      VisualReplayPipelineCommand =
    let ctMcr = configuredProgram("CODETRACER_CT_MCR_CMD",
      $envOrDefault(cstring"CODETRACER_CT_MCR_CMD", cstring"ct-mcr"))
    let gfxPlayer = configuredProgram("CODETRACER_CT_GFX_PLAYER_CMD",
      $envOrDefault(cstring"CODETRACER_CT_GFX_PLAYER_CMD", cstring"ct-gfx-player"))
    let gfxPlayerBackend = $envOrDefault(
      cstring"CODETRACER_CT_GFX_PLAYER_BACKEND", cstring"")
    createVisualReplayPipelineCommand(
      tracePath, gfxStreamDir, port, ctMcr, gfxPlayer, gfxPlayerBackend)

  proc defaultSleep(ms: int): PlatformFuture[void] =
    newPromise proc(resolve: proc()) =
      discard setTimeoutJs(resolve, ms)

  proc defaultAllocatePort*(): PlatformFuture[int] =
    allocateTcpPortJs()

  proc defaultProbeInfo*(url: string): PlatformFuture[bool] =
    ## Ask the player's `/info` whether it is up.
    fetchOkJs(cstring(url))

  proc defaultStartProcess*(tracePath: string; port: int):
      PlatformFuture[VisualReplayPlayerProcess] =
    ## Extract the trace's graphics stream and start the player on it.
    let command = visualReplayPipelineCommand(tracePath, "", port)
    startExtractedVisualReplayProcessJs(
      cstring(command.ctMcr),
      cstring(command.gfxPlayer),
      cstring(tracePath),
      cstring($envOrDefault(cstring"CODETRACER_CT_GFX_PLAYER_BACKEND", cstring"")),
      port)

  proc defaultVisualReplayPlayerDeps*(): VisualReplayPlayerDeps =
    ## The production player: the real port, process, probe and timer. A
    ## stand-in player is `visual_replay_stand_in_player`'s, chosen where the
    ## host composes its dependencies.
    VisualReplayPlayerDeps(
      allocatePort: defaultAllocatePort,
      startProcess: defaultStartProcess,
      probeInfo: defaultProbeInfo,
      sleep: defaultSleep)

proc registerVisualReplayPlayer*(replayId: int;
                                  lifecycle: VisualReplayPlayerLifecycle) =
  if replayId < 0 or lifecycle.isNil:
    return
  visualReplayPlayers[replayId] = lifecycle

proc stopVisualReplayPlayer*(replayId: int) =
  if replayId notin visualReplayPlayers:
    return
  visualReplayPlayers[replayId].shutdown()
  visualReplayPlayers.del(replayId)

proc stopAllVisualReplayPlayers*() =
  for replayId in toSeq(visualReplayPlayers.keys):
    stopVisualReplayPlayer(replayId)
