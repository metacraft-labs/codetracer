## Recorded test runs: the executor's parsing, verdicts and retention
## (codetracer-specs spec/Planned-Features/CT-Test-Recorded-Runs.md).
##
## The recorder is replaced by a script that answers as ``ct-mcr`` does, so
## these run without recording anything. ``recording_real_recorder_test.nim``
## exercises a real recorder.

import std/[json, options, os, strutils, unittest]

import recording

let scratch = getTempDir() / ("ct-test-recording-" & $getCurrentProcessId())

proc writeScript(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc fakeMcr(name: string; replayStop = "rsrExit"; replayExit = 0;
             recordedExit = 0): string =
  ## Answers ``record -o <trace> -- <argv>`` by running argv and writing a
  ## trace, and ``replay-worker --verify --emulator <trace>`` with the given
  ## stop.
  result = scratch / name / "ct-mcr"
  writeScript(result, """
case "$1" in
record)
  trace="$3"; shift 4
  "$@" > /dev/null; rc=$?
  head -c 4096 /dev/zero > "$trace"
  echo "recording complete: $trace"
  echo "exit_code: """ & $recordedExit & """"
  exit 0 ;;
replay-worker)
  echo "M-RTI-3: stop=""" & replayStop & """ steps=12"
  echo "replay completed (""" & replayStop & """, exit=""" & $replayExit & """)"
  exit 0 ;;
esac
exit 2
""")

proc passingTest(): TestExecution =
  TestExecution(argv: @["/bin/true"], cwd: scratch, timeoutMs: 60_000,
    nativeExit: 0)

suite "recorded test runs":
  setup:
    createDir(scratch)

  teardown:
    removeDir(scratch)

  test "the request's record member names each recorder's program":
    let rs = parseRecordSet(parseJson("""
      {"recorders": [{"name": "mcr", "program": "/x/ct-mcr", "build": "3a39a33b5"},
                     {"name": "rr", "program": "/x/rr"}],
       "keep": "never", "gate": "pass"}"""))
    check rs.recorders.len == 2
    check rs.recorders[0].name == rnMcr
    check rs.recorders[0].build == "3a39a33b5"
    check rs.keep == rkNever
    check rs.gate == rgPass
    expect ValueError:
      discard parseRecordSet(parseJson("""{"recorders": [{"name": "mcr"}]}"""))
    expect ValueError:
      discard parseRecordSet(parseJson("""{"recorders": [{"name": "gdb", "program": "/x"}]}"""))

  test "an absent record member is an ordinary run that keeps failed traces":
    let rs = parseRecordSet(newJNull())
    check rs.recorders.len == 0
    check rs.keep == rkFailed
    check rs.gate == rgNone

  test "--record lists recorders once each":
    check parseRecordFlag("mcr,rr,lang") == @[rnMcr, rnRr, rnLang]
    expect ValueError:
      discard parseRecordFlag("mcr,mcr")

  test "command lines":
    let mcr = RecorderSpec(name: rnMcr, program: "/b/ct-mcr")
    check recordCommand(mcr, "/t/trace.ct", ["prog", "--x"]) ==
      @["/b/ct-mcr", "record", "-o", "/t/trace.ct", "--", "prog", "--x"]
    check replayCommand(mcr, "/t/trace.ct") ==
      @["/b/ct-mcr", "replay-worker", "--verify", "--emulator", "/t/trace.ct"]
    let rr = RecorderSpec(name: rnRr, program: "/b/rr")
    check recordCommand(rr, "/t/trace", ["prog"]) ==
      @["/b/rr", "record", "--output-trace-dir", "/t/trace", "prog"]
    check replayCommand(rr, "/t/trace") == @["/b/rr", "replay", "-a", "/t/trace"]

  test "MCR record output: complete trace and the recorded exit":
    let r = parseMcrRecordOutput("noise\nrecording complete: /t\nexit_code: 3\n")
    check r.complete
    check r.exitCode == some(3)
    check not parseMcrRecordOutput("exit_code: 0\n").complete
    check parseMcrRecordOutput("recording complete: /t\n").exitCode.isNone

  test "MCR replay output: the program's exit is the end":
    let r = parseMcrReplayOutput(
      "M-RTI-3: stop=rsrExit steps=9\nreplay completed (rsrExit, exit=0)\n", false)
    check r.reachedEnd
    check r.stop == "rsrExit"
    check r.exitCode == some(0)
    let d = parseMcrReplayOutput("M-RTI-3: stop=rsrDivergence at=12\n", false)
    check not d.reachedEnd
    check d.stop == "rsrDivergence"
    check parseMcrReplayOutput("", true).stop == "timeout"

  test "MCR replay of a recording that ends in a signal death is faithful":
    let r = parseMcrReplayOutput(
      "M-RTI-3: stop=rsrTerminatedBySignal signum=6\n" &
      "every recorded event and turn is consumed\n", false)
    check r.reachedEnd
    check r.exitCode == some(-6)

  test "MCR replay reports captured output, unescaped":
    let r = parseMcrReplayOutput(
      "M-RTI-3: capturedOutput=\"a\\nb\\x21\"\nM-RTI-3: stop=rsrExit\n", false)
    check r.capturedOutput == some("a\nb!")

  test "rr ps and rr replay":
    check parseRrPsOutput("PID\tPPID\tEXIT\tCMD\n123\t--\t0\tprog\n") == some(0)
    check parseRrPsOutput("PID PPID EXIT CMD\n") == none(int)
    check parseRrReplayOutput(0, "", false).reachedEnd
    check not parseRrReplayOutput(0, "[FATAL src/x.cc:1] boom", false).reachedEnd
    check not parseRrReplayOutput(0, "Assertion `x' failed to hold", false).reachedEnd
    check parseRrReplayOutput(137, "", true).stop == "timeout"

  test "verdicts follow Recorder-Compatibility-Sweep section 2":
    var ok = JudgeInput(recorder: rnMcr, nativeExit: 0, recordOk: true,
      recordedExit: some(0),
      replay: ReplayResult(reachedEnd: true, stop: "rsrExit", exitCode: some(0)))
    check judge(ok).verdict == rvPass
    check judge(ok).failureClass == ""

    var noTrace = ok
    noTrace.recordOk = false
    check judge(noTrace).verdict == rvRecordFail
    check judge(noTrace).failureClass == "recorder-mcr"

    var slow = ok
    slow.recordTimedOut = true
    check judge(slow).verdict == rvTimeout
    check judge(slow).failureClass == "timeout-under-load"

    var diverged = ok
    diverged.replay = ReplayResult(reachedEnd: false, stop: "rsrDivergence")
    check judge(diverged).verdict == rvReplayFail
    check judge(diverged).failureClass == "replay-mcr"

    var differs = ok
    differs.recordedExit = some(1)
    check judge(differs).verdict == rvOutcomeDiffers
    check judge(differs).failureClass == "timing"

    var crashed = ok
    crashed.recordedExit = some(-11)
    check judge(crashed).failureClass == "crash-under-mcr"
    crashed.recordedOutput = "tests/t.nim(3) Check failed: x == 1"
    check judge(crashed).failureClass == "timing"

    var wrongEnd = ok
    wrongEnd.replay.exitCode = some(2)
    check judge(wrongEnd).verdict == rvReplayFail

  test "keep=failed keeps only evidence of a recorder defect":
    check not keepTrace(rkFailed, rvPass)
    check not keepTrace(rkFailed, rvExcluded)
    check not keepTrace(rkFailed, rvNotRun)
    check keepTrace(rkFailed, rvReplayFail)
    check keepTrace(rkAlways, rvPass)
    check not keepTrace(rkNever, rvRecordFail)

  test "outcomes fail a test only under a gate":
    let bad = @[RecordingOutcome(verdict: rvRecordFail)]
    let fine = @[RecordingOutcome(verdict: rvPass),
                 RecordingOutcome(verdict: rvNotRun)]
    check not gateFails(rgNone, bad)
    check gateFails(rgPass, bad)
    check not gateFails(rgPass, fine)

  test "a test that fails natively is not recorded":
    var exec = passingTest()
    exec.nativeExit = 1
    let o = recordExecution(exec, RecorderSpec(name: rnMcr,
      program: fakeMcr("excluded")), rkFailed, scratch / "w-excluded")
    check o.verdict == rvExcluded
    check o.failureClass == "native-fail"
    check not dirExists(scratch / "w-excluded")

  test "a missing recorder and lang on a native program are not run":
    let missing = recordExecution(passingTest(), RecorderSpec(name: rnRr,
      program: scratch / "nowhere" / "rr"), rkFailed, scratch / "w-missing")
    check missing.verdict == rvNotRun
    check missing.failureClass == "unsupported"
    let lang = recordExecution(passingTest(), RecorderSpec(name: rnLang),
      rkFailed, scratch / "w-lang")
    check lang.verdict == rvNotRun

  test "a passing recording reports its size and deletes the trace":
    let o = recordExecution(passingTest(), RecorderSpec(name: rnMcr,
      program: fakeMcr("pass"), build: "abc"), rkFailed, scratch / "w-pass")
    check o.verdict == rvPass
    check o.traceBytes == 4096
    check o.replayStop == "rsrExit"
    check o.replayExit == some(0)
    check o.trace == ""
    check not fileExists(scratch / "w-pass" / "trace.ct")
    let j = o.toJson()
    check j["recorder"].getStr == "mcr"
    check j["recorderBuild"].getStr == "abc"
    check j["traceBytes"].getInt == 4096
    check j["trace"].kind == JNull

  test "a replay that stops early keeps its trace under keep=failed":
    let o = recordExecution(passingTest(), RecorderSpec(name: rnMcr,
      program: fakeMcr("diverge", replayStop = "rsrDivergence")), rkFailed,
      scratch / "w-diverge")
    check o.verdict == rvReplayFail
    check o.trace == scratch / "w-diverge" / "trace.ct"
    check fileExists(o.trace)
    check o.toJson(relativeTo = scratch / "w-diverge")["trace"].getStr == "trace.ct"

  test "the RunQuota row carries the sweep's columns":
    let o = recordExecution(passingTest(), RecorderSpec(name: rnMcr,
      program: fakeMcr("row"), build: "abc"), rkNever, scratch / "w-row")
    let row = extCodetracerTestRow(o, passingTest(), RowContext(runId: "r1",
      repo: "nim-pty", mainline: "agents", repoSha: "a9ea4c8",
      testId: "test_utf8_split"))
    for column in ["sweep_id", "repo", "mainline", "repo_sha", "test_id",
        "runner", "backend", "recorder_build", "native_rc", "record_rc",
        "record_wall_ms", "replay_rc", "replay_exit", "replay_stop",
        "output_match", "trace_bytes", "verdict", "failure_class",
        "first_error", "contaminated", "load1", "load_end"]:
      check row.hasKey(column)
    check row["runner"].getStr == "ct-test"
    check row["backend"].getStr == "mcr"
    check row["trace_bytes"].getInt == 4096
    check row["verdict"].getStr == "pass"
    check row["replay_ok"].getInt == 1

  test "a recorder named by its tool is found on PATH, and reported by path":
    let tool = fakeMcr("onpath")
    let saved = getEnv("PATH")
    putEnv("PATH", tool.parentDir & ":" & saved)
    defer: putEnv("PATH", saved)
    let o = recordExecution(passingTest(), RecorderSpec(name: rnMcr,
      program: "ct-mcr"), rkFailed, scratch / "w-onpath")
    check o.verdict == rvPass
    check o.recorderBuild == tool
