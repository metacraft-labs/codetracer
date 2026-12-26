## test_native_record_job_poll.nim — Tier 1: `pollRecordJob` returns at once.
##
## The welcome tab's *Record new trace* and the top bar's run-tests poll their
## `ct record` / `ct record-test` child from the loop that reads input. The
## poll used `osproc.hasData`, which on POSIX is a `select` with NO timeout:
## it waited until the child wrote, so a recording that printed nothing for a
## while froze the window for that long.
##
## No mocks: a real child (`/bin/sh`) and a real pipe, wired into a real
## `NativeRecordJob` the way `startRecordJob` does. Only the child's
## behaviour (silence, then output) is arranged; it is the subject. The count
## of polls that returned while the child was silent is the load-bearing
## assertion (it is 0 with the blocking poll), the clock only corroborates.

import std/[monotimes, os, osproc, strutils, times, unittest]

import ../../host/native_host
import ../../recording_runs   # RunTestNotOwnMessage

const
  SilenceMs = 2000
  TickMs = 20
  MinPollsWhileSilent = 20

proc jobRunning(script: string; log: string): NativeRecordJob =
  writeFile(log, "")
  NativeRecordJob(
    program: "probe", logPath: log,
    process: startProcess("/bin/sh", args = @["-c", script],
                          options = {poStdErrToStdOut}))

suite "pollRecordJob never blocks on a quiet child":
  test "a child silent for two seconds does not hold the loop":
    let log = getTempDir() / ("native-record-poll-" & $getCurrentProcessId())
    let job = jobRunning("sleep 2; echo first; printf tail-no-newline", log)
    defer: removeFile(log)
    var polls, whileRunning, worstMs = 0
    let start = getMonoTime()
    while (getMonoTime() - start).inMilliseconds < SilenceMs * 5:
      let before = getMonoTime()
      let finished = pollRecordJob(job)
      worstMs = max(worstMs, int((getMonoTime() - before).inMilliseconds))
      inc polls
      if finished:
        break
      inc whileRunning
      sleep(TickMs)
    checkpoint "polls=" & $polls & " whileRunning=" & $whileRunning &
               " worstMs=" & $worstMs
    check job.done
    check whileRunning >= MinPollsWhileSilent
    check worstMs < SilenceMs div 3
    # Non-blocking must not be lossy: the whole output reached the log,
    # including the unterminated tail.
    check readFile(log) == "first\ntail-no-newline"

  test "a quiet `ct record-test` run is polled to its recording id":
    # The whole run-tests path (`startRecordTestJob` -> `findCtBinary` ->
    # `ownRecordingAt` -> `pollRecordJob`), with `CT_BIN` naming a stand-in
    # for `ct`: a script that says the recording is one made here, then is
    # quiet, then prints the marker `recordingId:` line the host reads back
    # from the log. The stand-in only supplies the child's behaviour; the
    # job, the pipe and the log are the real ones.
    let dir = getTempDir() / ("native-record-test-job-" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let fakeCt = dir / "ct"
    writeFile(fakeCt, "#!/bin/sh\ncase \"$1\" in trace-metadata) " &
      "echo '{\"ownRecording\":true}';; *) sleep 2; " &
      "echo recordingId: abc123;; esac\n")
    setFilePermissions(fakeCt, {fpUserRead, fpUserWrite, fpUserExec})
    let prior = getEnv("CT_BIN")
    putEnv("CT_BIN", fakeCt)
    defer:
      if prior.len > 0: putEnv("CT_BIN", prior) else: delEnv("CT_BIN")
    let job = startRecordTestJob(dir / "some_test.nim", dir / "trace")
    defer: removeFile(job.logPath)
    check job.process != nil
    var whileRunning, worstMs = 0
    let start = getMonoTime()
    while (getMonoTime() - start).inMilliseconds < SilenceMs * 5:
      let before = getMonoTime()
      let finished = pollRecordJob(job)
      worstMs = max(worstMs, int((getMonoTime() - before).inMilliseconds))
      if finished:
        break
      inc whileRunning
      sleep(TickMs)
    checkpoint "whileRunning=" & $whileRunning & " worstMs=" & $worstMs
    check job.done
    check job.ok
    check job.recordingId == "abc123"
    check whileRunning >= MinPollsWhileSilent
    check worstMs < SilenceMs div 3

proc runTestWith(answer: string; traceFolder = "trace"): tuple[
    job: NativeRecordJob; calls: string] =
  ## `startRecordTestJob` with `CT_BIN` naming a stand-in for `ct` that writes
  ## each command it is given to a file and answers `trace-metadata` with
  ## `answer`; a test run it starts leaves a `record-test` line there. The
  ## run, if one started, has ended when this returns.
  let dir = getTempDir() / ("native-run-test-own-" & $getCurrentProcessId())
  createDir(dir)
  defer: removeDir(dir)
  let fakeCt = dir / "ct"
  let calls = dir / "calls"
  writeFile(calls, "")
  writeFile(fakeCt, "#!/bin/sh\necho \"$1\" >> '" & calls & "'\n" &
    "case \"$1\" in trace-metadata) " & answer & ";; *) " &
    "echo recordingId: abc123;; esac\n")
  setFilePermissions(fakeCt, {fpUserRead, fpUserWrite, fpUserExec})
  let prior = getEnv("CT_BIN")
  putEnv("CT_BIN", fakeCt)
  defer:
    if prior.len > 0: putEnv("CT_BIN", prior) else: delEnv("CT_BIN")
  let folder = if traceFolder.len > 0: dir / traceFolder else: ""
  result.job = startRecordTestJob(dir / "some_test.nim", folder)
  if not result.job.process.isNil:
    discard result.job.process.waitForExit()
    result.job.process.close()
    removeFile(result.job.logPath)
  result.calls = readFile(calls)

suite "a test run only from a recording made on this machine":
  test "a recording the store says was not made here":
    let (job, calls) = runTestWith("echo '{\"ownRecording\":false}'")
    check job.done
    check not job.ok
    check job.message == RunTestNotOwnMessage
    check job.process.isNil
    check "trace-metadata" in calls
    check "record-test" notin calls

  test "a recording the store does not hold":
    let (job, calls) = runTestWith("echo null")
    check job.message == RunTestNotOwnMessage
    check job.process.isNil
    check "record-test" notin calls

  test "an answer that fails, or names no own mark":
    for answer in ["echo '{\"ownRecording\":true}'; exit 3",
                   "echo '{\"program\":\"x\"}'",
                   "echo '{\"ownRecording\":\"yes\"}'"]:
      let (job, calls) = runTestWith(answer)
      checkpoint answer
      check job.message == RunTestNotOwnMessage
      check "record-test" notin calls

  test "a JSON log line before the row is passed over":
    let (refusedJob, refusedCalls) = runTestWith(
      "echo '{\"level\":\"info\"}'; echo '{\"ownRecording\":false}'")
    check refusedJob.message == RunTestNotOwnMessage
    check "record-test" notin refusedCalls
    let (job, calls) = runTestWith(
      "echo '{\"level\":\"info\"}'; echo '{\"ownRecording\":true}'")
    check job.message == ""
    check "record-test" in calls

  test "no recording folder":
    let (job, calls) = runTestWith("echo '{\"ownRecording\":true}'", "")
    check job.message == RunTestNotOwnMessage
    check calls == ""

  test "control: a recording made here starts the run":
    let (job, calls) = runTestWith("echo '{\"ownRecording\":true}'")
    check job.message == ""
    check not job.process.isNil
    check "trace-metadata" in calls
    check "record-test" in calls

suite "pollRecordJob reads the recording from the recordingId line":
  # `ct record` exits with the recorded program's code, so a program that
  # failed still has a recording. `CT_BIN` names a stand-in for `ct` that
  # supplies the child's output, its exit code and the recording's folder.
  proc recordWith(body: string): NativeRecordJob =
    let dir = getTempDir() / ("native-record-job-" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let fakeCt = dir / "ct"
    # `ct record -o <folder> <program>`
    writeFile(fakeCt, "#!/bin/sh\nmkdir -p \"$3\"\n: > \"$3/trace.ct\"\n" & body)
    setFilePermissions(fakeCt, {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(dir / "program", "")
    let prior = getEnv("CT_BIN")
    putEnv("CT_BIN", fakeCt)
    defer:
      if prior.len > 0: putEnv("CT_BIN", prior) else: delEnv("CT_BIN")
    result = startRecordJob(dir / "program", @[], dir / "recorded")
    var polls = 0
    while not pollRecordJob(result) and polls < 1000:
      sleep(10)
      inc polls

  test "a failed program's recording is there to open":
    let job = recordWith("echo recordingId:abc123\nexit 42\n")
    checkpoint job.message
    check job.done
    check job.ok

  test "a recording that failed is not opened, and its reason is shown":
    let job = recordWith("echo refused\nexit 78\n")
    check job.done
    check not job.ok
    check "refused" in job.message
