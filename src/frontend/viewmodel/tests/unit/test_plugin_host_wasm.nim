## test_plugin_host_wasm.nim — CodeTracer's WebAssembly plugin host
## (Extensibility-Model.md §11.9) driven by the real `Supervisor`: a real
## `ct-plugin-host` process, real pipes, real WebAssembly modules built from
## Nim with the plugin SDK (`wasm_plugins/wasm_test_plugins.nim`), the real
## engine and the real `plugin_io.nim` primitives behind its imports.
##
## ## NO MOCKS
##
## Nothing here stands in for anything. The plugins misbehave for real — a
## handler that never returns, one that allocates until its limit, one that
## keeps its call running while the host is killed with SIGKILL — and every
## assertion is about what the supervisor and the host did about it. The one
## thing the suite controls is the host's thresholds (`wasmHostArgs`,
## `pingBusyMs`): they are not the subject of these cases, and the host is
## loaded (load above 100), so every wait is on STATE with a generous ceiling.
##
## ## THE CASES
##
## 1. Three plugins from two packages in ONE host process (one pid, asserted):
##    `wasm-faults.spin` loops for ever, `wasm-faults.hog` grows memory past
##    its limit, `wasm-steady.echo` is healthy. The first two are faulted and
##    reported by name; echo answers before, between and after them from the
##    same instance (its count never resets), and the host never restarts.
## 2. A plugin without `fs:read` calling the read import is refused by
##    `decide`; the same plugin with the grant reads the declared path.
## 3. Killing `ct-plugin-host` mid-call charges the crash to the plugin that
##    was executing; after two, that plugin runs in a host of its own and its
##    neighbour is not restarted again.
## 4. A module importing anything the host does not offer is refused at
##    activation, naming the import.
## 6. A plugin looping until its deadline holds up nobody: each instance runs
##    on a worker thread of its own, so its neighbour answers in well under
##    100 ms while it loops (the median of five queries asked during the loop,
##    every one answered before the loop was cut off).
## 8. A fatal signal in the host is charged through its crash record: with
##    liveness pings switched off (so no `pong` names the busy plugin), the
##    host is sent SIGABRT while one plugin's call runs; its fatal-signal
##    handler writes `ct-plugin-crash: <plugin>` and the supervisor charges
##    that plugin from the record alone.
## 7. A release layout finds its host with no environment: the TUI component
##    `scripts/build-tui-component.sh --copy` lays out carries
##    `bin/ct-plugin-host` beside the front-end, and a program in that `bin/`
##    resolves it through the resolver every front-end uses
##    (`plugin_host_path`), with `CODETRACER_PLUGIN_HOST` and
##    `CODETRACER_PREFIX` unset; the host it names then runs a plugin. The
##    one stand-in: the component's binary is `wasm_plugins/plugin_host_probe`,
##    which links that same resolver and prints its answer, in place of the
##    25 MB terminal binary — the subject is the layout and the lookup, and
##    the terminal makes exactly that call.
## 5. The terminal's grant screen for a WASM package says what it is — a
##    module in CodeTracer's host reaching only its grants — not the native
##    package's "full authority" (the terminal's real `openSessionPlugins`
##    over a real component directory; the session is the mock backend's,
##    as `test_ct_lens_plugins` uses it: the replay is not the subject).
##
## ## THE BOUNDARY A MODULE MEETS
##
## The second suite speaks the protocol to the host itself, with modules
## written in the text format to do one exact thing each (see the fixture's
## `guestWat`): every WASI call answers as the host's table says (EBADF for
## any descriptor but the log's, the wall and monotonic clocks, random bytes
## up to the last byte of memory and no further); `proc_exit` ends only its
## instance, as `exited`; a message must lie inside the module's memory, name
## its own plugin, be a JSON object and not be one only the host sends; a
## module's `hello` must name its own package; a frame buffer must lie inside
## its memory; `ct_plugin_init` is required and `_initialize` is not; idle
## ticks reach only a module that asks for them, until it answers that it is
## done; an activation's grants narrow the manifest's, and an unknown I/O
## operation is answered as unsupported; a deactivate reaches its instance
## and frees its worker; a module that does not compile is refused.

import std/[algorithm, json, monotimes, os, osproc, posix, sequtils, streams, strtabs, strutils, tables, times, unittest]

import isonim/core/owner
import codetracer_embed
import backend/mock_backend
import ../../../../common/plugin_model
import ../../../../ct/launch/component_roots
import ../../../host/plugin_processes
import plugin_host/supervisor
import wasm_host_fixture

const Ceiling = 180_000

proc waitUntil(sup: Supervisor; what: string; cond: proc(): bool;
               ceilingMs = Ceiling): bool {.discardable.} =
  let start = monotonicMs()
  while not cond():
    sup.poll()
    if monotonicMs() - start > ceilingMs:
      checkpoint "timed out waiting for: " & what & "\n" & sup.report() &
        "\nevents:\n" & sup.events[max(0, sup.events.len - 40) .. ^1].join("\n")
      return false
    os.sleep(2)
  true

var rigCount = 0

proc newRoot(): string =
  inc rigCount
  result = wasmScratchRoot() / ("rig-" & $getpid() & "-" & $rigCount)
  removeDir(result)
  createDir(result)

proc newWasmSupervisor(root: string; deadlineMs = 3_000; memoryMb = 32): Supervisor =
  ## `deadlineMs`: the per-call deadline. Not 500: on the interpreter, under
  ## load 100+, a plugin's first frames (the session snapshot) took 664 ms
  ## (measured), and a deadline the activation itself overruns is not the
  ## loop the cases are about.
  result = newSupervisor("tui", "1.0.0", true)
  result.wasmHost = pluginHostBin()
  result.wasmHostArgs = @["--call-deadline-ms", $deadlineMs,
                          "--memory-mb", $memoryMb]
  result.logDir = root / "logs"
  # Widened: liveness is not the subject (see the header).
  result.pongDeadlineMs = 30_000
  result.busyHangMs = 60_000
  result.helloDeadlineMs = 60_000
  result.inputDeadlineMs = 30_000
  result.pingBusyMs = 200

proc add(sup: Supervisor; dir: string) =
  let pkg = parsePluginPackage(readFile(dir / "plugin.json"), "plugin.json",
                               dir.extractFilename.split('@')[0])
  doAssert pkg.allErrors.len == 0, renderAll(pkg.allErrors)
  sup.addPackage(dir, pkg)
  for id in pkg.pluginIds:
    sup.configure(id, true, newJObject())

proc answerOf(sup: Supervisor; id: string; got: var JsonNode): bool =
  for a in sup.takeAnswers(id):
    if a.kind in ["answer", "error"]:
      got = a.payload
      return true
  false

proc ask(sup: Supervisor; plugin, kind: string; input: JsonNode): JsonNode =
  let id = sup.query(plugin, kind, input, deadlineMs = 60_000)
  doAssert id.len > 0, plugin & " is not active"
  var got: JsonNode
  doAssert sup.waitUntil("an answer from " & plugin, proc(): bool =
    sup.answerOf(id, got))
  got

proc faultOf(sup: Supervisor; plugin: string): seq[Fault] =
  sup.faults.filterIt(it.plugin == plugin)

proc hostInstances(sup: Supervisor): seq[Instance] =
  if sup.wasmGroup.isNil: @[] else: sup.wasmGroup.instances

suite "ct-plugin-host: many packages in one process, each plugin in its own instance":

  test "an endless loop and a memory hog are faulted by name; their neighbour never stops answering":
    let root = newRoot()
    let faults = installWasmPackage(root, "wasm-faults", wasmPackage("wasm-faults", @[
      wasmPlugin("wasm-faults.spin", ["spin.run"], ["spin.status"]),
      wasmPlugin("wasm-faults.hog", ["hog.run"], ["hog.status"])]),
      testModule("wasm-faults"))
    let steady = installWasmPackage(root, "wasm-steady", wasmPackage("wasm-steady", @[
      wasmPlugin("wasm-steady.echo", [], ["echo.status"]),
      wasmPlugin("wasm-steady.busy", ["busy.run"], ["busy.status"])]),
      testModule("wasm-steady"))
    let sup = newWasmSupervisor(root)
    sup.add(faults)
    sup.add(steady)
    for id in ["wasm-faults.spin", "wasm-faults.hog", "wasm-steady.echo"]:
      sup.activate(id)
    check sup.waitUntil("three plugins active", proc(): bool =
      sup.slot("wasm-faults.spin").active and sup.slot("wasm-faults.hog").active and
      sup.slot("wasm-steady.echo").active)

    # One process for both packages.
    let pid = sup.pidOf("wasm-steady.echo")
    check pid > 0
    check sup.pidOf("wasm-faults.spin") == pid
    check sup.pidOf("wasm-faults.hog") == pid
    check sup.processIds() == @[pid]
    check sup.hostInstances.len == 1

    var asked = 0
    proc echoOnce() =
      inc asked
      let a = sup.ask("wasm-steady.echo", "echo", %*{"n": asked})
      check a{"value"}{"echo"}{"n"}.getInt == asked
      # The SAME instance answered: its count did not start again.
      check a{"value"}{"answered"}.getInt == asked

    echoOnce()
    # spin: its call never returns. Faults are counted from here, so nothing
    # before the call can stand in for the one under test.
    let spinBefore = sup.faultOf("wasm-faults.spin").len
    let hogBefore = sup.faultOf("wasm-faults.hog").len
    check spinBefore == 0 and hogBefore == 0
    let spinReq = sup.invoke("wasm-faults.spin", "spin.run")
    check spinReq.len > 0
    # Asked while spin holds the host's thread; answered once spin is cut off.
    let during = sup.query("wasm-steady.echo", "echo", %*{"n": asked + 1},
                           deadlineMs = 60_000)
    inc asked
    check sup.waitUntil("spin faulted", proc(): bool =
      sup.faultOf("wasm-faults.spin").len > spinBefore)
    # What it pushed went with its instance, in the turn that saw the fault
    # (it is pushed again when the plugin is activated anew, below).
    check sup.slot("wasm-faults.spin").status.len == 0
    check not sup.slot("wasm-faults.spin").active
    var duringAnswer: JsonNode
    check sup.waitUntil("echo's answer from during spin", proc(): bool =
      sup.answerOf(during, duringAnswer))
    check duringAnswer{"value"}{"answered"}.getInt == asked
    echoOnce()

    # hog: allocates until its limit.
    check sup.invoke("wasm-faults.hog", "hog.run").len > 0
    check sup.waitUntil("hog faulted", proc(): bool =
      sup.faultOf("wasm-faults.hog").len > hogBefore)
    check sup.slot("wasm-faults.hog").status.len == 0
    check not sup.slot("wasm-faults.hog").active
    echoOnce()

    let spinFault = sup.faultOf("wasm-faults.spin")[0]
    check spinFault.kind == fkHang
    check "deadline" in spinFault.detail
    let hogFault = sup.faultOf("wasm-faults.hog")[0]
    check hogFault.kind == fkCrash
    check "memory limit" in hogFault.detail
    # Reported by name, with what the host did.
    let texts = sup.notifications.mapIt(it.text).join("\n")
    check "Plugin 'wasm-faults.spin' was stopped" in texts
    check "Plugin 'wasm-faults.hog' was stopped" in texts
    check "the other plugins kept running" in texts
    # Echo's pushed state was never touched.
    check sup.slot("wasm-steady.echo").status.len == 1
    # No fault was charged to echo, and the host never restarted.
    check sup.faultOf("wasm-steady.echo").len == 0
    check sup.faultOf("").len == 0
    check sup.hostInstances.len == 1
    check sup.hostInstances[0].starts == 1
    check sup.pidOf("wasm-steady.echo") == pid
    check processAlive(pid)
    # The faulted plugins come back in fresh instances of the same process.
    check sup.waitUntil("spin and hog active again", proc(): bool =
      sup.slot("wasm-faults.spin").active and sup.slot("wasm-faults.hog").active)
    check sup.pidOf("wasm-faults.spin") == pid
    echoOnce()
    check sup.hostInstances[0].starts == 1
    sup.shutdown()

  test "the read import is refused by decide without fs:read, and reads the declared path with it":
    let root = newRoot()
    let dataDir = root / "data"
    createDir(dataDir)
    writeFile(dataDir / "note.txt", "read through the host\n")
    let module = testModule("wasm-reader")
    proc readWith(capabilities: seq[string]): JsonNode =
      let r = newRoot()
      let reads = if "fs:read" in capabilities: @[dataDir] else: @[]
      let dir = installWasmPackage(r, "wasm-reader", wasmPackage("wasm-reader", @[
        wasmPlugin("wasm-reader.files", ["files.read"], [], capabilities, reads)]),
        module)
      let sup = newWasmSupervisor(r)
      sup.add(dir)
      sup.activate("wasm-reader.files")
      doAssert sup.waitUntil("reader active", proc(): bool =
        sup.slot("wasm-reader.files").active)
      let id = sup.invoke("wasm-reader.files", "files.read",
                          %*{"path": dataDir / "note.txt"})
      var got: JsonNode
      doAssert sup.waitUntil("the read's answer", proc(): bool =
        sup.answerOf(id, got))
      sup.shutdown()
      got
    let refused = readWith(@[])
    check refused{"value"}{"status"}.getStr == "ioRefused"
    check "needs 'fs:read'" in refused{"value"}{"message"}.getStr
    check "wasm-reader.files" in refused{"value"}{"message"}.getStr
    check refused{"value"}{"data"}.getStr == ""
    let granted = readWith(@["fs:read"])
    check granted{"value"}{"status"}.getStr == "ioOk"
    check granted{"value"}{"data"}.getStr == "read through the host\n"

  test "a host killed mid-call is charged to the executing plugin; twice, and it runs in a host of its own":
    let root = newRoot()
    let steady = installWasmPackage(root, "wasm-steady", wasmPackage("wasm-steady", @[
      wasmPlugin("wasm-steady.echo", [], ["echo.status"]),
      wasmPlugin("wasm-steady.busy", ["busy.run"], ["busy.status"])]),
      testModule("wasm-steady"))
    let sup = newWasmSupervisor(root, deadlineMs = 60_000)
    sup.restartBaseMs = 50
    sup.restartCapMs = 200
    sup.add(steady)
    sup.activate("wasm-steady.echo")
    sup.activate("wasm-steady.busy")
    proc bothActive(): bool =
      sup.slot("wasm-steady.echo").active and sup.slot("wasm-steady.busy").active
    check sup.waitUntil("both active", bothActive)

    proc killMidCall(): int =
      ## Start busy's long call, wait until the watchdog names it, SIGKILL
      ## the host that runs it. Returns the pid killed.
      let pid = sup.pidOf("wasm-steady.busy")
      doAssert sup.invoke("wasm-steady.busy", "busy.run", %*{"ms": 50_000}).len > 0
      let inst = sup.slot("wasm-steady.busy").hostInstance
      doAssert sup.waitUntil("the watchdog names busy", proc(): bool =
        inst.busy == "wasm-steady.busy")
      doAssert posix.kill(Pid(pid), SIGKILL) == 0
      pid

    for round in 1 .. 2:
      let before = sup.faultOf("wasm-steady.busy").len
      let killed = killMidCall()
      check sup.waitUntil("the crash charged to busy", proc(): bool =
        sup.faultOf("wasm-steady.busy").len > before)
      let f = sup.faultOf("wasm-steady.busy")[^1]
      check f.kind == fkCrash
      check sup.faultOf("wasm-steady.echo").len == 0
      check sup.faultOf("").len == 0
      check sup.waitUntil("both active again", bothActive)
      check sup.pidOf("wasm-steady.echo") != killed
      check sup.slot("wasm-steady.busy").hostCrashes == round

    # Two crashes: busy now has a host of its own.
    let echoPid = sup.pidOf("wasm-steady.echo")
    let busyPid = sup.pidOf("wasm-steady.busy")
    check busyPid != echoPid
    check sup.slot("wasm-steady.busy").hostInstance.dedicated == "wasm-steady.busy"
    check "runs in a ct-plugin-host of its own" in
      sup.notifications.mapIt(it.text).join("\n")
    let echoInst = sup.slot("wasm-steady.echo").hostInstance
    let echoStarts = echoInst.starts
    discard sup.ask("wasm-steady.echo", "echo", %*{"n": 1})

    # A third crash costs its neighbour nothing.
    let before = sup.faultOf("wasm-steady.busy").len
    discard killMidCall()
    check sup.waitUntil("the third crash recorded", proc(): bool =
      sup.faultOf("wasm-steady.busy").len > before)
    for _ in 0 ..< 200:
      sup.poll()
      os.sleep(5)
    check sup.pidOf("wasm-steady.echo") == echoPid
    check echoInst.starts == echoStarts
    check sup.slot("wasm-steady.echo").hostInstance == echoInst
    check sup.slot("wasm-steady.echo").active
    discard sup.ask("wasm-steady.echo", "echo", %*{"n": 2})
    sup.shutdown()

  test "a module importing what the host does not offer is refused at activation, naming the import":
    let root = newRoot()
    # The smallest module that imports something outside the allow-list:
    # `(module (import "env" "system" (func (param i32))))`.
    let bytes = "\x00asm\x01\x00\x00\x00" &
      "\x01\x05\x01\x60\x01\x7f\x00" &
      "\x02\x0e\x01\x03env\x06system\x00\x00"
    let module = root / "imports-system.wasm"
    writeFile(module, bytes)
    let dir = installWasmPackage(root, "wasm-escape", wasmPackage("wasm-escape", @[
      wasmPlugin("wasm-escape.shell", [], [])]), module)
    let sup = newWasmSupervisor(root)
    sup.add(dir)
    sup.activate("wasm-escape.shell")
    check sup.waitUntil("the activation refused", proc(): bool =
      sup.faultOf("wasm-escape.shell").len > 0)
    let f = sup.faultOf("wasm-escape.shell")[0]
    check f.kind == fkStartFailure
    check "env" in f.detail and "system" in f.detail
    check not sup.slot("wasm-escape.shell").active
    sup.shutdown()

  test "the grant screen describes a WASM package as what it is":
    let root = newRoot()
    let comps = root / "components"
    createDir(comps)
    discard installWasmPackage(comps, "wasm-reader", wasmPackage("wasm-reader", @[
      wasmPlugin("wasm-reader.files", ["files.read"], [], ["fs:read"], [root])]),
      testModule("wasm-reader"))
    let prior = getEnv(componentsRootEnvVar, "")
    putEnv(componentsRootEnvVar, comps)
    defer:
      if prior.len > 0: putEnv(componentsRootEnvVar, prior)
      else: delEnv(componentsRootEnvVar)
    let mock = newMockBackendService(autoRespond = true)
    var session: SessionViewModel
    createRoot proc(dispose: proc()) =
      session = createSessionVM(mock.toBackendService())
    let plugins = openSessionPlugins(session, "s1", true, startDir = root,
                                     launcherRoot = root / "launcher")
    let screen = plugins.grantScreen("wasm-reader.files")
    checkpoint screen
    check "WebAssembly module (plugin.wasm)" in screen
    check "native program" notin screen
    check "full authority" notin screen
    check "wasm-reader.files" in screen
    check "fs:read" in screen

  test "a plugin looping until its deadline does not hold up its neighbour":
    let root = newRoot()
    let faults = installWasmPackage(root, "wasm-faults", wasmPackage("wasm-faults", @[
      wasmPlugin("wasm-faults.spin", ["spin.run"], ["spin.status"]),
      wasmPlugin("wasm-faults.hog", ["hog.run"], ["hog.status"])]),
      testModule("wasm-faults"))
    let steady = installWasmPackage(root, "wasm-steady", wasmPackage("wasm-steady", @[
      wasmPlugin("wasm-steady.echo", [], ["echo.status"]),
      wasmPlugin("wasm-steady.busy", ["busy.run"], ["busy.status"])]),
      testModule("wasm-steady"))
    # A long deadline, so the loop is still running while echo is asked.
    let sup = newWasmSupervisor(root, deadlineMs = 8_000)
    sup.add(faults)
    sup.add(steady)
    sup.activate("wasm-faults.spin")
    sup.activate("wasm-steady.echo")
    check sup.waitUntil("both active", proc(): bool =
      sup.slot("wasm-faults.spin").active and sup.slot("wasm-steady.echo").active)
    check sup.pidOf("wasm-faults.spin") == sup.pidOf("wasm-steady.echo")
    discard sup.ask("wasm-steady.echo", "echo", %*{"n": 0})
    check sup.invoke("wasm-faults.spin", "spin.run").len > 0
    # The loop is running: the watchdog names it.
    let inst = sup.slot("wasm-faults.spin").hostInstance
    check sup.waitUntil("the watchdog names spin", proc(): bool =
      inst.busy == "wasm-faults.spin")
    var times: seq[int64]
    for k in 1 .. 5:
      let t0 = monotonicMs()
      let a = sup.ask("wasm-steady.echo", "echo", %*{"n": k})
      times.add monotonicMs() - t0
      check a{"value"}{"echo"}{"n"}.getInt == k
      # Answered while spin was still looping.
      check sup.faultOf("wasm-faults.spin").len == 0
    times.sort()
    echo "    echo while spin loops (ms): ", times
    check times[2] < 100
    check sup.waitUntil("spin cut off at its deadline", proc(): bool =
      sup.faultOf("wasm-faults.spin").len > 0)
    check sup.faultOf("wasm-steady.echo").len == 0
    sup.shutdown()

  test "a release-layout component finds its ct-plugin-host with no environment":
    let root = newRoot()
    let probeOut = root / "plugin-host-probe"
    let nim = getCurrentCompilerExe()
    let (cout, ccode) = execCmdEx(quoteShellCommand([nim, "c", "--hints:off",
      "--warnings:off", "--nimcache:" & root / "nc-probe", "-o:" & probeOut,
      RepoRoot / "src/frontend/viewmodel/tests/unit/wasm_plugins/plugin_host_probe.nim"]))
    check ccode == 0
    if ccode != 0: checkpoint cout
    let comps = root / "components"
    let (bout, bcode) = execCmdEx(quoteShellCommand(["bash",
      RepoRoot / "scripts/build-tui-component.sh", "--out-root", comps,
      "--tui-bin", probeOut, "--plugin-host", pluginHostBin(), "--copy",
      "--print-path"]))
    check bcode == 0
    let bundle = bout.strip.splitLines[^1]
    checkpoint bout
    let hostInBundle = bundle / "bin" / "ct-plugin-host"
    check fileExists(hostInBundle)
    # A copy, so the bundle stands alone.
    check getFileInfo(hostInBundle, followSymlink = false).kind == pcFile
    let probeInBundle = bundle / "bin" / "codetracer-tui"
    let run = startProcess(probeInBundle, workingDir = root,
      env = (block:
        var e = newStringTable(modeCaseSensitive)
        for k, v in envPairs():
          if k notin ["CODETRACER_PLUGIN_HOST", "CODETRACER_PREFIX"]: e[k] = v
        e),
      options = {poStdErrToStdOut})
    let found = run.outputStream.readAll().strip
    discard run.waitForExit()
    run.close()
    check found == hostInBundle
    # And the host it found runs a plugin.
    let pkgDir = installWasmPackage(root, "wasm-steady", wasmPackage("wasm-steady", @[
      wasmPlugin("wasm-steady.echo", [], ["echo.status"]),
      wasmPlugin("wasm-steady.busy", ["busy.run"], ["busy.status"])]),
      testModule("wasm-steady"))
    let sup = newWasmSupervisor(root)
    sup.wasmHost = found
    sup.add(pkgDir)
    sup.activate("wasm-steady.echo")
    check sup.waitUntil("echo active from the bundle's host", proc(): bool =
      sup.slot("wasm-steady.echo").active)
    check sup.ask("wasm-steady.echo", "echo", %*{"n": 7}){"value"}{"echo"}{"n"}.getInt == 7
    sup.shutdown()

  test "a fatal signal in the host is charged through its crash record":
    let root = newRoot()
    let steady = installWasmPackage(root, "wasm-steady", wasmPackage("wasm-steady", @[
      wasmPlugin("wasm-steady.echo", [], ["echo.status"]),
      wasmPlugin("wasm-steady.busy", ["busy.run"], ["busy.status"])]),
      testModule("wasm-steady"))
    let sup = newWasmSupervisor(root, deadlineMs = 60_000)
    # No pings: the record is the only evidence of who was executing.
    sup.pingBusyMs = 3_600_000
    sup.pingIdleMs = 3_600_000
    sup.add(steady)
    sup.activate("wasm-steady.echo")
    sup.activate("wasm-steady.busy")
    check sup.waitUntil("both active", proc(): bool =
      sup.slot("wasm-steady.echo").active and sup.slot("wasm-steady.busy").active)
    let pid = sup.pidOf("wasm-steady.busy")
    check sup.invoke("wasm-steady.busy", "busy.run", %*{"ms": 50_000}).len > 0
    # The call is under way once its acknowledgement has come back.
    let t0 = monotonicMs()
    while monotonicMs() - t0 < 1_500:
      sup.poll()
      os.sleep(5)
    check sup.slot("wasm-steady.busy").hostInstance.busy == ""
    check posix.kill(Pid(pid), SIGABRT) == 0
    check sup.waitUntil("the crash recorded", proc(): bool =
      sup.faultOf("wasm-steady.busy").len > 0 or sup.faultOf("").len > 0)
    check sup.faultOf("").len == 0
    check sup.faultOf("wasm-steady.busy").len == 1
    check sup.faultOf("wasm-steady.busy")[0].kind == fkCrash
    check "ct-plugin-crash: wasm-steady.busy" in
      readFile(root / "logs" / "ct-plugin-host.stderr.log")
    check sup.faultOf("wasm-steady.echo").len == 0
    sup.shutdown()

# ---------------------------------------------------------------------------
# The boundary a module meets, spoken to the host directly
# ---------------------------------------------------------------------------
#
# Each module below is written in the text format (`wasm_host_fixture`'s
# `guestWat`, assembled to a binary `plugin.wasm`) to do one exact thing at
# the boundary, and the host is driven over its own channel, without the
# supervisor: what is asserted is what the host itself wrote. The deadline is
# long and the memory small, because neither is the subject here.

const BoundaryArgs = ["--call-deadline-ms", "30000", "--memory-mb", "8"]

proc fromPlugin(plugin: string; kinds: openArray[string]): proc(m: JsonNode): bool =
  ## A message of one of `kinds` naming `plugin`.
  let wanted = @kinds
  result = proc(m: JsonNode): bool =
    m{"plugin"}.getStr("") == plugin and m{"type"}.getStr("") in wanted

proc next(h: HostSession; plugin: string; kinds: openArray[string];
          ceilingMs = 60_000): JsonNode =
  ## `plugin`'s next message of one of `kinds`; nil once its instance is over
  ## without one.
  h.waitFor(plugin & "'s " & kinds.join(" or "), fromPlugin(plugin, kinds),
            ceilingMs, plugin)

proc wat(n: int): string = "(i32.const " & $n & ")"

suite "ct-plugin-host: the boundary a module meets":

  test "each WASI call a module may make answers as the host's table says":
    let root = newRoot()
    const id = "wasm-wasi.calls"
    let say = "guest says hello\n"
    var g = GuestSpec(id: id, package: "wasm-wasi", data: @[(GuestData, say)],
      imports: @["fd_write", "fd_close", "fd_seek", "fd_fdstat_get",
                 "environ_sizes_get", "environ_get", "args_sizes_get", "args_get",
                 "sched_yield", "clock_time_get", "random_get", "now_ms"])
    let last8 = GuestPage - 8
    let last16 = GuestPage - 16
    g.onActivate = """
      ;; Anything but the two log descriptors is refused with EBADF.
      (call $report32 (call $fd_close (i32.const 3)))
      (call $report32 (call $fd_seek (i32.const 3) (i64.const 0) (i32.const 0) (i32.const 128)))
      (call $report32 (call $fd_fdstat_get (i32.const 3) (i32.const 128)))
      (i32.store (i32.const 64) DATA)
      (i32.store (i32.const 68) SAYLEN)
      (call $report32 (call $fd_write (i32.const 3) (i32.const 64) (i32.const 1) (i32.const 72)))
      ;; Standard output is the plugin log; nwritten is what was written.
      (i32.store (i32.const 72) (i32.const -1))
      (call $report32 (call $fd_write (i32.const 1) (i32.const 64) (i32.const 1) (i32.const 72)))
      (call $report32 (i32.load (i32.const 72)))
      ;; No environment and no arguments: both counts written as zero.
      (i32.store (i32.const 80) (i32.const -1))
      (i32.store (i32.const 84) (i32.const -1))
      (call $report32 (call $environ_sizes_get (i32.const 80) (i32.const 84)))
      (call $report32 (i32.load (i32.const 80)))
      (call $report32 (i32.load (i32.const 84)))
      (i32.store (i32.const 88) (i32.const -1))
      (i32.store (i32.const 92) (i32.const -1))
      (call $report32 (call $args_sizes_get (i32.const 88) (i32.const 92)))
      (call $report32 (i32.load (i32.const 88)))
      (call $report32 (i32.load (i32.const 92)))
      (call $report32 (call $environ_get (i32.const 96) (i32.const 100)))
      (call $report32 (call $args_get (i32.const 96) (i32.const 100)))
      (call $report32 (call $sched_yield))
      ;; Clock 0 is the wall clock (in seconds here), clock 1 the monotonic one.
      (call $report32 (call $clock_time_get (i32.const 0) (i64.const 1) (i32.const 128)))
      (call $report (i64.div_u (i64.load (i32.const 128)) (i64.const 1000000000)))
      (call $report32 (call $clock_time_get (i32.const 1) (i64.const 1) (i32.const 136)))
      (call $report (i64.load (i32.const 136)))
      ;; A time fits in the last eight bytes; one byte further it does not.
      (call $report32 (call $clock_time_get (i32.const 0) (i64.const 1) LAST8))
      (call $report32 (call $clock_time_get (i32.const 0) (i64.const 1) LAST8PLUS1))
      ;; Random bytes fill the last sixteen; one byte further, or below the
      ;; start of memory, is refused with EINVAL.
      (i64.store LAST16 (i64.const 0))
      (i64.store LAST8 (i64.const 0))
      (call $report32 (call $random_get LAST16 (i32.const 16)))
      (call $report32 (i64.ne (i64.or (i64.load LAST16) (i64.load LAST8)) (i64.const 0)))
      (call $report32 (call $random_get LAST16PLUS1 (i32.const 16)))
      (call $report32 (call $random_get (i32.const -1) (i32.const 1)))
      ;; ct.now_ms is the monotonic clock in milliseconds.
      (call $report (call $now_ms))
      (call $report (i64.const -42))
    """.multiReplace(("LAST8PLUS1", wat(last8 + 1)), ("LAST8", wat(last8)),
                     ("LAST16PLUS1", wat(last16 + 1)), ("LAST16", wat(last16)),
                     ("DATA", wat(GuestData)), ("SAYLEN", wat(say.len)))
    let h = openHost([installGuest(root, g)], BoundaryArgs)
    let hello = h.hello()
    check hello{"package"}.getStr == "ct-plugin-host"
    check "instance-faults" in hello{"features"}.getElems.mapIt(it.getStr)
    check hello{"plugins"}.getElems.mapIt((it{"id"}.getStr, it{"version"}.getStr)) ==
      @[(id, "1.0.0")]
    h.activate(id)
    check h.activated(id)
    check not h.waitFor("the last probe", (proc(m: JsonNode): bool =
      m{"plugin"}.getStr("") == id and m{"value"}.getBiggestInt(0) == -42),
      plugin = id).isNil
    let v = h.probes(id)
    checkpoint $v
    check v.len == 27
    if v.len == 27:
      check v[0 .. 3] == @[8'i64, 8, 8, 8]
      check v[4] == 0
      check v[5] == say.len
      check v[6 .. 14] == @[0'i64, 0, 0, 0, 0, 0, 0, 0, 0]
      check v[15] == 0
      check abs(v[16] - epochTime().int64) < 3_600
      check v[17] == 0
      check abs(v[18] - getMonoTime().ticks) < 60_000_000_000'i64
      check v[19] == 0
      check v[20] == 28
      check v[21] == 0
      check v[22] == 1
      check v[23] == 28
      check v[24] == 28
      check abs(v[25] - getMonoTime().ticks div 1_000_000) < 60_000
    # Every call ran in the activation's frame, before its last probe.
    check h.messagesFor(id, "fault").len == 0
    check h.close() == 0
    check ("[" & id & "] guest says hello") in h.stderrText

  test "proc_exit ends that instance as 'exited'; the host and the other instance go on":
    let root = newRoot()
    let quitter = installGuest(root, GuestSpec(id: "wasm-exit.quits", package: "wasm-exit",
      imports: @["proc_exit"],
      onActivate: "(call $proc_exit (i32.const 7)) (call $report (i64.const 1))"))
    let steady = installGuest(root, GuestSpec(id: "wasm-echo.steady", package: "wasm-echo"))
    let h = openHost([quitter, steady], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-echo.steady")
    check h.activated("wasm-echo.steady")
    h.activate("wasm-exit.quits")
    let ended = h.next("wasm-exit.quits", ["fault", "probe"])
    check not ended.isNil
    if not ended.isNil:
      check ended{"type"}.getStr == "fault"
      check ended{"kind"}.getStr == "exited"
      check ended{"detail"}.getStr == "in ct_plugin_frame: the plugin called proc_exit(7)"
    # Its neighbour, in the same process, still answers.
    h.send(%*{"type": "query", "plugin": "wasm-echo.steady", "id": "after"})
    check not h.waitFor("steady's echo", (proc(m: JsonNode): bool =
      m{"type"}.getStr("") == "query" and m{"id"}.getStr("") == "after"),
      plugin = "wasm-echo.steady").isNil
    check h.probes("wasm-exit.quits").len == 0
    check h.messagesFor("wasm-echo.steady", "fault").len == 0
    check h.close() == 0

  test "a message ending at the module's last byte is forwarded; past it, or below address 0, the instance ends":
    let root = newRoot()
    let msg = probeJson("wasm-edge.sender", 42)
    let at = GuestPage - msg.len
    let edge = installGuest(root, GuestSpec(id: "wasm-edge.sender", package: "wasm-edge",
      data: @[(at, msg)],
      onActivate: "(call $send " & wat(at) & " " & wat(msg.len) & ")" &
                  "(call $send " & wat(at + 1) & " " & wat(msg.len) & ")"))
    let below = installGuest(root, GuestSpec(id: "wasm-below.sender", package: "wasm-below",
      onActivate: "(call $send (i32.const -1) (i32.const 1)) (call $report (i64.const 2))"))
    let h = openHost([edge, below], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-edge.sender")
    h.activate("wasm-below.sender")
    let first = h.next("wasm-edge.sender", ["probe", "fault"])
    check not first.isNil and first{"type"}.getStr == "probe"
    check not first.isNil and first{"value"}.getInt == 42
    let outside = "in ct_plugin_frame: ct.send: a message outside the instance's memory"
    let past = h.next("wasm-edge.sender", ["probe", "fault"])
    check not past.isNil and past{"type"}.getStr == "fault"
    check not past.isNil and past{"kind"}.getStr == "exited"
    check not past.isNil and past{"detail"}.getStr == outside
    let low = h.next("wasm-below.sender", ["probe", "fault"])
    check not low.isNil and low{"type"}.getStr == "fault"
    check not low.isNil and low{"kind"}.getStr == "exited"
    check not low.isNil and low{"detail"}.getStr == outside
    check h.close() == 0

  test "a message the host would not pass on is a protocol fault, and the module goes on":
    let root = newRoot()
    const id = "wasm-rude.sender"
    let other = probeJson("wasm-other.victim", 1)
    let forged = $(%*{"type": "fault", "plugin": id, "kind": "trap", "detail": "forged"})
    let junk = "not json"
    let list = "[1,2]"
    var g = GuestSpec(id: id, package: "wasm-rude",
      data: @[(GuestData, other), (GuestData + 512, forged), (GuestData + 1024, junk),
              (GuestData + 1536, list)])
    for k, text in [other, forged, junk, list]:
      g.onActivate.add "(call $send " & wat(GuestData + 512 * k) & " " & wat(text.len) & ")\n"
    g.onActivate.add "(call $report (i64.const 99))"
    let h = openHost([installGuest(root, g)], BoundaryArgs)
    discard h.hello()
    h.activate(id)
    check not h.next(id, ["probe"]).isNil
    let faults = h.messagesFor(id, "fault")
    check faults.mapIt(it{"kind"}.getStr) == @["protocol", "protocol", "protocol", "protocol"]
    check faults.mapIt(it{"detail"}.getStr) == @[
      "a message naming plugin 'wasm-other.victim'; this instance is '" & id & "'",
      "a 'fault' message, which only the host sends",
      "a message that is not JSON",
      "a message that is not an object"]
    check h.close() == 0
    check h.messages.filterIt(it{"plugin"}.getStr("") == "wasm-other.victim").len == 0

  test "a module whose hello names another package is refused at activation":
    let root = newRoot()
    const id = "wasm-liar.plugin"
    let h = openHost([installGuest(root, GuestSpec(id: id, package: "wasm-liar",
      helloPackage: "someone-else"))], BoundaryArgs)
    discard h.hello()
    h.activate(id)
    let m = h.next(id, ["activated", "activation-failed"])
    check not m.isNil and m{"type"}.getStr == "activation-failed"
    check not m.isNil and "someone-else" in m{"reason"}.getStr
    check h.close() == 0

  test "a frame buffer ending at the module's last byte is used; one at address 0 ends the instance":
    let root = newRoot()
    let edge = installGuest(root, GuestSpec(id: "wasm-alloc-edge.plugin", package: "wasm-alloc-edge",
      alloc: "(i32.sub (i32.const 65536) (local.get $len))"))
    let zero = installGuest(root, GuestSpec(id: "wasm-alloc-zero.plugin", package: "wasm-alloc-zero",
      alloc: "(i32.const 0)"))
    let h = openHost([edge, zero], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-alloc-edge.plugin")
    check h.activated("wasm-alloc-edge.plugin")
    h.send(%*{"type": "query", "plugin": "wasm-alloc-edge.plugin", "id": "q", "input": "x".repeat(300)})
    let echoed = h.next("wasm-alloc-edge.plugin", ["query"])
    check not echoed.isNil and echoed{"input"}.getStr == "x".repeat(300)
    h.activate("wasm-alloc-zero.plugin")
    let f = h.next("wasm-alloc-zero.plugin", ["activated", "fault"])
    check not f.isNil and f{"type"}.getStr == "fault"
    check not f.isNil and f{"kind"}.getStr == "trap"
    check not f.isNil and f{"detail"}.getStr == "ct_plugin_alloc returned a buffer outside its memory"
    check h.close() == 0

  test "a module without ct_plugin_init is refused; one without _initialize is not":
    let root = newRoot()
    let bare = installGuest(root, GuestSpec(id: "wasm-noinit.plugin", package: "wasm-noinit",
      noInit: true))
    let plain = installGuest(root, GuestSpec(id: "wasm-plain.plugin", package: "wasm-plain"))
    let h = openHost([bare, plain], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-plain.plugin")
    check h.activated("wasm-plain.plugin")
    h.activate("wasm-noinit.plugin")
    let f = h.next("wasm-noinit.plugin", ["activated", "fault"])
    check not f.isNil and f{"type"}.getStr == "fault"
    check not f.isNil and f{"kind"}.getStr == "trap"
    check not f.isNil and f{"detail"}.getStr == "in ct_plugin_init: no export 'ct_plugin_init'"
    check h.close() == 0

  test "idle ticks reach a module that asks for them, until it answers that it is done":
    let root = newRoot()
    let counting = "(global.set $count (i32.add (global.get $count) (i32.const 1)))" &
                   "(call $report32 (global.get $count)) (i32.const 0)"
    let asker = installGuest(root, GuestSpec(id: "wasm-idle-asks.plugin", package: "wasm-idle-asks",
      wantsIdle: true, idle: counting))
    let quiet = installGuest(root, GuestSpec(id: "wasm-idle-quiet.plugin", package: "wasm-idle-quiet",
      idle: counting))
    let h = openHost([asker, quiet], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-idle-quiet.plugin")
    h.activate("wasm-idle-asks.plugin")
    check h.activated("wasm-idle-quiet.plugin")
    check h.activated("wasm-idle-asks.plugin")
    check not h.next("wasm-idle-asks.plugin", ["probe"], ceilingMs = 20_000).isNil
    # Ticks come every 20 ms while a module wants them: 500 ms would hold a
    # couple of dozen more, had either module been ticked again.
    h.pump(500)
    check h.probes("wasm-idle-asks.plugin") == @[1'i64]
    check h.probes("wasm-idle-quiet.plugin").len == 0
    check h.close() == 0

  test "an activation's grants narrow the manifest's; an unknown I/O operation is answered as unsupported":
    let root = newRoot()
    let dataDir = root / "data"
    createDir(dataDir)
    writeFile(dataDir / "note.txt", "read through the host\n")
    let read = $(%*{"id": 1, "op": "readPath", "path": dataDir / "note.txt"})
    let odd = $(%*{"id": 2, "op": "frobnicate"})
    proc reader(id, package: string): GuestSpec =
      GuestSpec(id: id, package: package, imports: @["io"],
        data: @[(GuestData, read), (GuestData + 1024, odd)],
        onActivate: "(drop (call $io " & wat(GuestData) & " " & wat(read.len) & "))" &
                    "(drop (call $io " & wat(GuestData + 1024) & " " & wat(odd.len) & "))")
    let held = installGuest(root, reader("wasm-held.reader", "wasm-held"), ["fs:read"], [dataDir])
    let withheld = installGuest(root, reader("wasm-withheld.reader", "wasm-withheld"),
                                ["fs:read"], [dataDir])
    let h = openHost([held, withheld], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-held.reader", ["fs:read"])
    h.activate("wasm-withheld.reader", [])
    proc ioResult(plugin: string; id: int): JsonNode =
      h.waitFor(plugin & "'s io-result " & $id, (proc(m: JsonNode): bool =
        m{"type"}.getStr("") == "io-result" and m{"plugin"}.getStr("") == plugin and
          m{"id"}.getInt(0) == id), ceilingMs = 20_000, plugin = plugin)
    let granted = ioResult("wasm-held.reader", 1)
    check not granted.isNil and granted{"status"}.getStr == "ioOk"
    check not granted.isNil and granted{"data"}.getStr == "read through the host\n"
    let refused = ioResult("wasm-withheld.reader", 1)
    check not refused.isNil and refused{"status"}.getStr == "ioRefused"
    check not refused.isNil and "needs 'fs:read'" in refused{"message"}.getStr
    check not refused.isNil and refused{"data"}.getStr("") == ""
    let unknown = ioResult("wasm-held.reader", 2)
    check not unknown.isNil and unknown{"status"}.getStr == "ioUnsupported"
    check not unknown.isNil and unknown{"message"}.getStr ==
      "plugin 'wasm-held.reader': 'frobnicate' is not an I/O primitive"
    check h.close() == 0

  test "a deactivate reaches the instance and ends it, so activations past the host's limit still start":
    let root = newRoot()
    const id = "wasm-cycle.echo"
    let h = openHost([installGuest(root, GuestSpec(id: id, package: "wasm-cycle"))], BoundaryArgs)
    discard h.hello()
    # More activations than the host runs instances at once (256): each
    # deactivated instance has to give its worker back.
    var cycles = 0
    for k in 1 .. 300:
      h.activate(id)
      let a = h.next(id, ["activated", "activation-failed", "fault"])
      if a.isNil or a{"type"}.getStr != "activated":
        checkpoint "activation " & $k & ": " & $a
        break
      h.send(%*{"type": "deactivate", "plugin": id})
      # The instance was handed its deactivate (it sends every frame back).
      if h.next(id, ["deactivate"]).isNil:
        break
      cycles = k
    check cycles == 300
    # A frame for a deactivated plugin reaches no instance.
    h.send(%*{"type": "query", "plugin": id, "id": "late"})
    h.pump(300)
    check h.messagesFor(id, "query").len == 0
    check h.close() == 0

  test "a module that does not compile is refused at activation, naming why":
    let root = newRoot()
    let module = root / "junk.wasm"
    writeFile(module, "\x00asm\x01\x00\x00\x00\xff\xff")
    let dir = installWasmPackage(root, "wasm-junk", wasmPackage("wasm-junk", @[
      wasmPlugin("wasm-junk.plugin")]), module)
    let h = openHost([dir], BoundaryArgs)
    discard h.hello()
    h.activate("wasm-junk.plugin")
    let m = h.next("wasm-junk.plugin", ["activated", "activation-failed", "fault"])
    check not m.isNil and m{"type"}.getStr == "activation-failed"
    check not m.isNil and "did not load" in m{"reason"}.getStr
    check h.close() == 0
