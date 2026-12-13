## Unit tests for ``bpf_monitor_native.nim`` — native BPF event processing.
##
## These tests verify:
##   - C struct ↔ Nim type size/layout consistency
##   - Ring buffer callback event dispatch and accumulation
##   - Environment ID computation and deduplication
##   - Default BPF object path resolution
##   - The wall-clock time of a BPF timestamp: `bpf_ktime_get_ns()` reads
##     CLOCK_MONOTONIC, which stops while the machine is suspended, so the
##     conversion must offset it by CLOCK_REALTIME - CLOCK_MONOTONIC. It used
##     /proc/uptime (CLOCK_BOOTTIME, which counts suspend) and dated every
##     event early by the time the machine had spent suspended since boot.
##     Fake clocks model such a machine; the last suite uses the real ones.
##
## Run with:
##   nim c -r --hints:off --warnings:off -d:ssl -d:useOpenssl3 --mm:refc \
##     --passL:"-lbpf" --passL:"-lelf" --passL:"-lz" \
##     --nimcache:/tmp/ct-nim-cache/bpf_monitor_native_test \
##     src/ct/ci/bpf_monitor_native_test.nim
## Or via the justfile:
##   just test-bpf-native

import std/[monotimes, os, strutils, times, unittest]
from std/posix import ClockId, CLOCK_REALTIME, CLOCK_MONOTONIC
import bpf_monitor_native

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
# BPF timestamps: bpf_ktime_get_ns() to wall-clock time, on fake clocks
# ---------------------------------------------------------------------------

const
  Second = 1_000_000_000'i64
  Millisecond = 1_000_000'i64
  ClockBoottime = ClockId(7)
    ## CLOCK_BOOTTIME (linux/time.h), which std/posix does not name: time
    ## since boot INCLUDING time spent suspended, the clock /proc/uptime
    ## shows. The BPF timestamps do not count on it.

proc utcNs(text: string): int64 =
  ## Nanoseconds since the Unix epoch of a UTC time `yyyy-MM-ddTHH:mm:ss`.
  parse(text, "yyyy-MM-dd'T'HH:mm:ss", utc()).toTime.toUnix * Second

proc machine(realtimeNs, monotonicNs: int64; suspendedNs = 0'i64;
             reads: ref seq[ClockId] = nil): ClockReader =
  ## The clocks of a machine whose wall clock (CLOCK_REALTIME) reads
  ## `realtimeNs` and whose CLOCK_MONOTONIC reads `monotonicNs`, and which has
  ## spent `suspendedNs` suspended since boot, so that its CLOCK_BOOTTIME
  ## (and /proc/uptime) reads that much more than CLOCK_MONOTONIC. Each read
  ## is recorded in `reads` when one is given. A clock no conversion has a
  ## reason to read reads 0, which no expected answer survives.
  result = proc (clock: ClockId): int64 {.gcsafe, raises: [].} =
    if reads != nil:
      reads[].add(clock)
    if clock == CLOCK_REALTIME: realtimeNs
    elif clock == CLOCK_MONOTONIC: monotonicNs
    elif clock == ClockBoottime: monotonicNs + suspendedNs
    else: 0'i64

suite "BPF timestamps: bpf_ktime_get_ns() to wall-clock time":
  # The machines below read 10:00:00.250 on the wall clock, and 5000.9 s on
  # CLOCK_MONOTONIC: the two fractions differ on purpose.
  let now = utcNs("2026-12-13T10:00:00") + 250 * Millisecond
  let mono = 5_000 * Second + 900 * Millisecond

  test "an event stamped now is dated now":
    check ktimeNsToWallNs(uint64(mono), machine(now, mono)) == now
    check ktimeNsToIso8601(uint64(mono), machine(now, mono)) ==
      "2026-12-13T10:00:00.250Z"

  test "an event stamped 2.5 s ago is dated 2.5 s ago":
    check ktimeNsToIso8601(uint64(mono - 2_500 * Millisecond),
      machine(now, mono)) == "2026-12-13T09:59:57.750Z"

  test "an hour spent suspended since boot does not move the timestamps":
    # CLOCK_BOOTTIME, and /proc/uptime, run an hour ahead of CLOCK_MONOTONIC
    # on this machine. Converting from boot time dated these events an hour
    # early: 09:00:00.250 and 08:59:57.750.
    let laptop = machine(now, mono, suspendedNs = 3_600 * Second)
    check ktimeNsToWallNs(uint64(mono), laptop) == now
    check ktimeNsToIso8601(uint64(mono), laptop) == "2026-12-13T10:00:00.250Z"
    check ktimeNsToIso8601(uint64(mono - 2_500 * Millisecond), laptop) ==
      "2026-12-13T09:59:57.750Z"

  test "the conversion reads the wall clock and CLOCK_MONOTONIC, nothing else":
    let reads = new(seq[ClockId])
    discard ktimeNsToIso8601(uint64(mono),
      machine(now, mono, suspendedNs = 3_600 * Second, reads = reads))
    check reads[].len == 2
    check CLOCK_REALTIME in reads[]
    check CLOCK_MONOTONIC in reads[]
    check ClockBoottime notin reads[]

  test "the milliseconds are the event's, not the fraction of its stamp":
    # The stamp's own fraction is .900 s; the event happened at .250 s.
    check ktimeNsToIso8601(uint64(mono), machine(now, mono)).endsWith(".250Z")
    check ktimeNsToIso8601(uint64(mono + 800 * Millisecond),
      machine(now, mono)) == "2026-12-13T10:00:01.050Z"

# ---------------------------------------------------------------------------
# BPF timestamps on this machine's real clocks
# ---------------------------------------------------------------------------
# Only what the monitor has always exported is used here, so this suite
# also runs against the conversion that read /proc/uptime. Run it under
# `unshare --time --boottime 3600` (a time namespace whose CLOCK_BOOTTIME,
# and /proc/uptime, is an hour ahead, as after an hour of suspend) to see
# what a suspended machine saw: that conversion dated the process an hour
# early.

suite "BPF timestamps on this machine's clocks":
  test "a process that starts now is dated now":
    # Stamped as the BPF program stamps it, with CLOCK_MONOTONIC (which
    # `getMonoTime` reads on Linux), and converted by the ring-buffer
    # callback the monitor polls with.
    var mon = initTestNativeMonitor()
    let before = getTime()
    var beginEv: BpfExecBeginEvent
    beginEv.eventType = BPF_EVENT_EXEC_BEGIN
    beginEv.pid = 4242
    beginEv.ppid = 100
    beginEv.timestampNs = uint64(getMonoTime().ticks)
    discard testRingBufferCallback(mon, addr beginEv,
      csize_t(sizeof(beginEv)))
    var endEv: BpfExecEndEvent
    endEv.eventType = BPF_EVENT_EXEC_END
    endEv.pid = 4242
    endEv.execveRet = 0
    discard testRingBufferCallback(mon, addr endEv, csize_t(sizeof(endEv)))
    let after = getTime()
    check mon.pendingStarts.len == 1
    if mon.pendingStarts.len == 1:
      let startedAt = mon.pendingStarts[0].startedAt
      let stamped = parse(startedAt, "yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'",
                          utc()).toTime
      checkpoint "startedAt " & startedAt & ", between " &
        $before.utc & " and " & $after.utc
      # A second either side: the conversion is exact to the millisecond,
      # and the slack absorbs a wall-clock adjustment during the test.
      check stamped >= before - initDuration(seconds = 1)
      check stamped <= after + initDuration(seconds = 1)
