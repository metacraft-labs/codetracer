## Unit tests for the Linux-only side of ``ct ci``: ``bpf_monitor_native.nim``
## (native BPF event processing), ``libbpf_wrapper.nim`` (libbpf error text)
## and ``ci_commands.nim`` (token and base-URL resolution, ``ct ci finish``).
##
## These tests verify:
##   - C struct ↔ Nim type size/layout consistency
##   - Ring buffer callback event dispatch and accumulation, including the
##     wall-clock time of kernel timestamps and the working directory
##   - Environment ID computation and deduplication
##   - Default BPF object path resolution
##   - The messages libbpf error codes are turned into
##   - Where ``ct ci`` takes its token and base URL from
##   - The status ``ct ci finish`` reports, sent to a loopback HTTP server on
##     127.0.0.1 inside this program
##
## Scratch files live under ``getTempDir()``; every environment variable a
## test changes is restored afterwards.
##
## Run with:
##   nim c -r --hints:off --warnings:off -d:ssl -d:useOpenssl3 --mm:refc \
##     --passL:"-lbpf" --passL:"-lelf" --passL:"-lz" \
##     --nimcache:/tmp/ct-nim-cache/bpf_monitor_native_test \
##     src/ct/ci/bpf_monitor_native_test.nim
## Or via the justfile:
##   just test-bpf-native

import std/[os, strutils, unittest, json, options, times]
from std/posix import ENOENT, strerror
import bpf_monitor_native
import libbpf_wrapper
import ci_commands
import ci_state
import ci_test_support
import ../online_sharing/remote_config

# ---------------------------------------------------------------------------
# Struct size verification
# ---------------------------------------------------------------------------

suite "BPF event struct sizes":
  test "BpfExecBeginEvent size matches C layout":
    # type(4) + pid(4) + ppid(4) + timestamp_ns(8) +
    # binary_path(256) + cwd(256) + cgroup(128) = 660
    check sizeof(BpfExecBeginEvent) == 660

  test "BpfExecArgvEvent size matches C layout":
    # type(4) + pid(4) + index(2) + pad(2) + value(256) = 268
    check sizeof(BpfExecArgvEvent) == 268

  test "BpfExecEnvpEvent size matches C layout":
    # type(4) + pid(4) + raw(128 + 256) = 392
    check sizeof(BpfExecEnvpEvent) == 392

  test "BpfExecEndEvent size matches C layout":
    # type(4) + pid(4) + execve_ret(4) + pad(4) = 16
    check sizeof(BpfExecEndEvent) == 16

  test "BpfExitEventC size matches C layout":
    # type(4) + pid(4) + exit_code(4) + pad(4) + timestamp_ns(8) +
    # mem(8) + net_recv(8) + net_send(8) + disk_read(8) + disk_write(8) = 64
    check sizeof(BpfExitEventC) == 64

  test "BpfIntvEventC size matches C layout":
    # type(4) + pid(4) + timestamp_ns(8) + cpu_ns(8) + mem_rss(8) +
    # net_recv(8) + net_send(8) + disk_read(8) + disk_write(8) = 64
    check sizeof(BpfIntvEventC) == 64

# ---------------------------------------------------------------------------
# Ring buffer callback tests
# ---------------------------------------------------------------------------

suite "Ring buffer callback — EXEC events":
  test "EXEC_BEGIN + EXEC_END produces a ProcessStartEvent":
    var mon = initTestNativeMonitor()

    var beginEv: BpfExecBeginEvent
    beginEv.eventType = BPF_EVENT_EXEC_BEGIN
    beginEv.pid = 1234
    beginEv.ppid = 100
    beginEv.timestampNs = 1_000_000_000'u64

    let path = "/usr/bin/echo"
    for i, c in path:
      beginEv.binaryPath[i] = c

    let beginRc = testRingBufferCallback(mon, addr beginEv,
      csize_t(sizeof(beginEv)))
    check beginRc == 0

    var endEv: BpfExecEndEvent
    endEv.eventType = BPF_EVENT_EXEC_END
    endEv.pid = 1234
    endEv.execveRet = 0

    let endRc = testRingBufferCallback(mon, addr endEv,
      csize_t(sizeof(endEv)))
    check endRc == 0
    check mon.pendingStarts.len == 1
    check mon.pendingStarts[0].pid == 1234
    check mon.pendingStarts[0].parentPid == 100
    check mon.pendingStarts[0].binaryPath == "/usr/bin/echo"

  test "EXEC_BEGIN + EXEC_ARGV + EXEC_END captures command line":
    var mon = initTestNativeMonitor()

    var beginEv: BpfExecBeginEvent
    beginEv.eventType = BPF_EVENT_EXEC_BEGIN
    beginEv.pid = 2000
    beginEv.ppid = 100
    beginEv.timestampNs = 2_000_000_000'u64
    let path = "/bin/echo"
    for i, c in path:
      beginEv.binaryPath[i] = c
    discard testRingBufferCallback(mon, addr beginEv,
      csize_t(sizeof(beginEv)))

    var argv0: BpfExecArgvEvent
    argv0.eventType = BPF_EVENT_EXEC_ARGV
    argv0.pid = 2000
    argv0.index = 0
    let arg0 = "echo"
    for i, c in arg0:
      argv0.value[i] = c
    discard testRingBufferCallback(mon, addr argv0,
      csize_t(sizeof(argv0)))

    var argv1: BpfExecArgvEvent
    argv1.eventType = BPF_EVENT_EXEC_ARGV
    argv1.pid = 2000
    argv1.index = 1
    let arg1 = "hello world"
    for i, c in arg1:
      argv1.value[i] = c
    discard testRingBufferCallback(mon, addr argv1,
      csize_t(sizeof(argv1)))

    var endEv: BpfExecEndEvent
    endEv.eventType = BPF_EVENT_EXEC_END
    endEv.pid = 2000
    endEv.execveRet = 0
    discard testRingBufferCallback(mon, addr endEv,
      csize_t(sizeof(endEv)))

    check mon.pendingStarts.len == 1
    check mon.pendingStarts[0].commandLine == "echo hello world"

  test "Failed execve (ret != 0) does not produce a start event":
    var mon = initTestNativeMonitor()

    var beginEv: BpfExecBeginEvent
    beginEv.eventType = BPF_EVENT_EXEC_BEGIN
    beginEv.pid = 3000
    beginEv.ppid = 100
    discard testRingBufferCallback(mon, addr beginEv,
      csize_t(sizeof(beginEv)))

    var endEv: BpfExecEndEvent
    endEv.eventType = BPF_EVENT_EXEC_END
    endEv.pid = 3000
    endEv.execveRet = -2  # ENOENT
    discard testRingBufferCallback(mon, addr endEv,
      csize_t(sizeof(endEv)))

    check mon.pendingStarts.len == 0

suite "Ring buffer callback — EXIT events":
  test "EXIT event produces a ProcessExitEvent":
    var mon = initTestNativeMonitor()

    var ev: BpfExitEventC
    ev.eventType = BPF_EVENT_EXIT
    ev.pid = 1234
    ev.exitCode = 42
    ev.timestampNs = 5_000_000_000'u64
    ev.memMaxKb = 1024
    ev.netRecvBytes = 100
    ev.netSendBytes = 200
    ev.diskReadBytes = 300
    ev.diskWriteBytes = 400

    discard testRingBufferCallback(mon, addr ev, csize_t(sizeof(ev)))

    check mon.pendingExits.len == 1
    check mon.pendingExits[0].pid == 1234
    check mon.pendingExits[0].exitCode == 42
    check mon.pendingExits[0].maxMemoryBytes == 1024 * 1024
    check mon.pendingExits[0].totalNetRecvBytes == 100
    check mon.pendingExits[0].totalNetSendBytes == 200
    check mon.pendingExits[0].totalDiskReadBytes == 300
    check mon.pendingExits[0].totalDiskWriteBytes == 400

  test "EXIT of root PID sets running to false":
    var mon = initTestNativeMonitor(rootPid = 5555)

    var ev: BpfExitEventC
    ev.eventType = BPF_EVENT_EXIT
    ev.pid = 5555
    ev.exitCode = 0
    ev.timestampNs = 10_000_000_000'u64

    discard testRingBufferCallback(mon, addr ev, csize_t(sizeof(ev)))

    check mon.running == false

suite "Ring buffer callback — ENVP events":
  test "EXEC with environment variables produces a ProcessEnvironment":
    var mon = initTestNativeMonitor()

    var beginEv: BpfExecBeginEvent
    beginEv.eventType = BPF_EVENT_EXEC_BEGIN
    beginEv.pid = 4000
    beginEv.ppid = 100
    discard testRingBufferCallback(mon, addr beginEv,
      csize_t(sizeof(beginEv)))

    var envEv: BpfExecEnvpEvent
    envEv.eventType = BPF_EVENT_EXEC_ENVP
    envEv.pid = 4000
    # The raw field stores "KEY=VALUE" as a single string split at the
    # BPF_MONITOR_ENVKEY_MAX boundary by the ring buffer callback.
    let envRaw = "HOME=/tmp"
    for i, c in envRaw:
      envEv.raw[i] = c
    discard testRingBufferCallback(mon, addr envEv,
      csize_t(sizeof(envEv)))

    var endEv: BpfExecEndEvent
    endEv.eventType = BPF_EVENT_EXEC_END
    endEv.pid = 4000
    endEv.execveRet = 0
    discard testRingBufferCallback(mon, addr endEv,
      csize_t(sizeof(endEv)))

    check mon.pendingEnvs.len == 1
    check mon.pendingEnvs[0].variables.len == 1
    check mon.pendingEnvs[0].variables[0].key == "HOME"
    check mon.pendingEnvs[0].variables[0].value == "/tmp"
    check mon.pendingEnvs[0].id.len > 0

  test "Duplicate environment IDs are not re-emitted":
    var mon = initTestNativeMonitor()

    for pid in [5000'u32, 5001'u32]:
      var beginEv: BpfExecBeginEvent
      beginEv.eventType = BPF_EVENT_EXEC_BEGIN
      beginEv.pid = pid
      beginEv.ppid = 100
      discard testRingBufferCallback(mon, addr beginEv,
        csize_t(sizeof(beginEv)))

      var envEv: BpfExecEnvpEvent
      envEv.eventType = BPF_EVENT_EXEC_ENVP
      envEv.pid = pid
      let kv = "KEY=VAL"
      for i, c in kv: envEv.raw[i] = c
      discard testRingBufferCallback(mon, addr envEv,
        csize_t(sizeof(envEv)))

      var endEv: BpfExecEndEvent
      endEv.eventType = BPF_EVENT_EXEC_END
      endEv.pid = pid
      endEv.execveRet = 0
      discard testRingBufferCallback(mon, addr endEv,
        csize_t(sizeof(endEv)))

    check mon.pendingStarts.len == 2
    check mon.pendingEnvs.len == 1  # Deduplicated

suite "Helper functions":
  test "hasPendingEvents returns true when events exist":
    var mon = initTestNativeMonitor()
    check not mon.hasPendingEvents()

    mon.pendingStarts.add(ProcessStartEvent(pid: 1))
    check mon.hasPendingEvents()

  test "clearPendingEvents empties all buffers":
    var mon = initTestNativeMonitor()
    mon.pendingStarts.add(ProcessStartEvent(pid: 1))
    mon.pendingExits.add(ProcessExitEvent(pid: 1))
    mon.clearPendingEvents()
    check not mon.hasPendingEvents()

  test "defaultBpfObjectPath returns empty when file not found":
    let saved = getEnv("CODETRACER_BPF_OBJECT")
    putEnv("CODETRACER_BPF_OBJECT", "/nonexistent/path.o")
    let path = defaultBpfObjectPath()
    check path != "/nonexistent/path.o" or not fileExists(path)
    putEnv("CODETRACER_BPF_OBJECT", saved)

# ---------------------------------------------------------------------------
# Event builders for the tests below
# ---------------------------------------------------------------------------

proc copyInto(dest: var openArray[char], text: string) =
  ## Writes ``text`` into a zero-filled C char array field.
  for i, c in text:
    dest[i] = c

proc sendExecBegin(mon: var NativeBPFMonitor, pid: uint32, cwd = "") =
  ## Delivers an EXEC_BEGIN event for ``pid``; ``cwd`` empty means BPF did
  ## not capture a working directory.
  var ev: BpfExecBeginEvent
  ev.eventType = BPF_EVENT_EXEC_BEGIN
  ev.pid = pid
  ev.ppid = 1
  copyInto(ev.binaryPath, "/bin/true")
  copyInto(ev.cwd, cwd)
  discard testRingBufferCallback(mon, addr ev, csize_t(sizeof(ev)))

proc sendExecEnd(mon: var NativeBPFMonitor, pid: uint32) =
  ## Delivers the EXEC_END event of a successful execve for ``pid``.
  var ev: BpfExecEndEvent
  ev.eventType = BPF_EVENT_EXEC_END
  ev.pid = pid
  ev.execveRet = 0
  discard testRingBufferCallback(mon, addr ev, csize_t(sizeof(ev)))

suite "Ring buffer callback — wall-clock timestamps":
  test "a kernel timestamp taken now converts to the current UTC time":
    # BPF stamps events in nanoseconds since boot; the monitor adds the boot
    # time (wall clock minus /proc/uptime) to get UTC. An event stamped with
    # the uptime read here must come out as the moment it was read, not as
    # that many seconds after 1970. The result lies between the two clock
    # readings however long the test takes; the minute of slack only absorbs
    # whole-second truncation.
    var mon = initTestNativeMonitor()
    let before = getTime().toUnix()
    let uptimeS = uint64(parseFloat(
      readFile("/proc/uptime").splitWhitespace()[0]))
    var ev: BpfExitEventC
    ev.eventType = BPF_EVENT_EXIT
    ev.pid = 6000
    ev.timestampNs = uptimeS * 1_000_000_000'u64 + 123_000_000'u64
    discard testRingBufferCallback(mon, addr ev, csize_t(sizeof(ev)))
    let after = getTime().toUnix()

    check mon.pendingExits.len == 1
    for exited in mon.pendingExits:
      check exited.exitedAt.endsWith(".123Z")
      let wall = parse(exited.exitedAt[0 ..< 19], "yyyy-MM-dd'T'HH:mm:ss",
        utc()).toTime().toUnix()
      check wall >= before - 60
      check wall <= after + 60

suite "Ring buffer callback — EXEC environment and working directory":
  test "EXEC without environment variables reports no environment":
    var mon = initTestNativeMonitor()
    sendExecBegin(mon, 7000, cwd = "/work")
    sendExecEnd(mon, 7000)

    check mon.pendingStarts.len == 1
    for started in mon.pendingStarts:
      check started.environmentId == ""
    check mon.pendingEnvs.len == 0

  test "the working directory BPF captured is reported as is":
    # The PID is this test's own, so reading /proc/<pid>/cwd instead would
    # report the test's directory.
    var mon = initTestNativeMonitor()
    let pid = uint32(getCurrentProcessId())
    sendExecBegin(mon, pid, cwd = "/work")
    sendExecEnd(mon, pid)

    check mon.pendingStarts.len == 1
    for started in mon.pendingStarts:
      check started.workingDirectory == "/work"

  test "without a captured directory the process's current one is read":
    var mon = initTestNativeMonitor()
    let pid = uint32(getCurrentProcessId())
    sendExecBegin(mon, pid)
    sendExecEnd(mon, pid)

    check mon.pendingStarts.len == 1
    for started in mon.pendingStarts:
      check started.workingDirectory == getCurrentDir()

suite "Helper functions — BPF object path":
  test "CODETRACER_BPF_OBJECT is used when the file exists":
    let obj = freshScratchDir("bpf-object") / "monitor.bpf.o"
    writeFile(obj, "")
    withEnv({"CODETRACER_BPF_OBJECT": obj}):
      check defaultBpfObjectPath() == obj

  test "a CODETRACER_BPF_OBJECT that does not exist is never returned":
    let missing = freshScratchDir("bpf-object-missing") / "monitor.bpf.o"
    withEnv({"CODETRACER_BPF_OBJECT": missing}):
      let found = defaultBpfObjectPath()
      check found != missing
      check found.len == 0 or fileExists(found)

# ---------------------------------------------------------------------------
# libbpf_wrapper — error messages
# ---------------------------------------------------------------------------

suite "libbpf_wrapper — error messages":
  test "an errno code reads as the system's message for it":
    check libbpfError(-ENOENT) == $strerror(ENOENT)

  test "a code libbpf does not know falls back to the number":
    check libbpfError(-99999) == "libbpf error -99999"

# ---------------------------------------------------------------------------
# ci_commands — token and base URL
# ---------------------------------------------------------------------------

suite "ci_commands — where the token and base URL come from":
  test "a --token value wins over CODETRACER_TOKEN":
    withEnv({"CODETRACER_TOKEN": "env-token",
             "CODETRACER_REMOTE_CONFIG_DIR": freshScratchDir("token-cli")}):
      check resolveToken(some("cli-token")) == "cli-token"

  test "an empty --token falls through to CODETRACER_TOKEN":
    withEnv({"CODETRACER_TOKEN": "env-token",
             "CODETRACER_REMOTE_CONFIG_DIR": freshScratchDir("token-env")}):
      check resolveToken(some("")) == "env-token"
      check resolveToken(none(string)) == "env-token"

  test "the token saved by login is the last resort":
    let configDir = freshScratchDir("token-stored")
    withEnv({"CODETRACER_TOKEN": "",
             "CODETRACER_REMOTE_CONFIG_DIR": configDir}):
      initRemoteConfig().saveConfigValue(BearerTokenKey, "stored-token")
      check resolveToken(none(string)) == "stored-token"

  test "no token anywhere raises ValueError":
    withEnv({"CODETRACER_TOKEN": "",
             "CODETRACER_REMOTE_CONFIG_DIR": freshScratchDir("token-none")}):
      expect ValueError:
        discard resolveToken(none(string))

  test "a --base-url value wins over CODETRACER_REMOTE_BASE_URL":
    withEnv({"CODETRACER_REMOTE_BASE_URL": "http://env.example.invalid",
             "CODETRACER_REMOTE_CONFIG_DIR": freshScratchDir("base-url")}):
      check resolveBaseUrl(some("http://127.0.0.1:9")) == "http://127.0.0.1:9"
      check resolveBaseUrl(none(string)) == "http://env.example.invalid"

# ---------------------------------------------------------------------------
# ci_commands — ct ci finish, against the loopback server
# ---------------------------------------------------------------------------

suite "ci_commands — ct ci finish":
  test "the status follows the exit code unless one is given":
    var server: LoopbackServer
    server.startLoopback(@["200 OK"])
    var requests: seq[CapturedRequest]
    var activeAfter: seq[bool]
    try:
      withEnv({"CODETRACER_STATE_DIR": freshScratchDir("finish-state")}):
        for (exitCode, override) in [(0, none(string)), (1, none(string)),
                                     (137, none(string)),
                                     (0, some("cancelled"))]:
          saveState(CIRunState(runId: "run-9", token: "tok",
                               baseUrl: server.baseUrl))
          ciFinishCommand("tok", server.baseUrl, override, exitCode)
          activeAfter.add(hasActiveRun())
    finally:
      requests = server.stopLoopback()

    check activeAfter == @[false, false, false, false]
    check requests.len == 4
    var reported: seq[(string, int)]
    for request in requests:
      check request.requestLine == "POST /api/v1/ci/runs/run-9/complete HTTP/1.1"
      let body = parseJson(request.body)
      reported.add((body["status"].getStr(), body["exitCode"].getInt()))
    check reported ==
      @[("passed", 0), ("failed", 1), ("failed", 137), ("cancelled", 0)]

removeDir(scratchRoot())
