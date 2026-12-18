## Recorded test runs against real recorders
## (codetracer-specs spec/Planned-Features/CT-Test-Recorded-Runs.md §1-§4).
##
## Records a small test process under each recorder named in the
## environment, replays it to its end and checks the outcome:
##
## * ``CT_TEST_RECORD_MCR`` — path to ``ct-mcr`` (or ``ct_cli``);
## * ``CT_TEST_RECORD_RR`` — path to ``rr``.
##
## A recorder that is not named is skipped, so the suite runs where neither
## is installed. Each recording is a real recording: run it where recordings
## are allowed to start.

import std/[json, options, os, unittest]

import recording

let scratch = getTempDir() / ("ct-test-recording-real-" & $getCurrentProcessId())

proc execution(argv: seq[string]; nativeExit = 0): TestExecution =
  TestExecution(argv: argv, cwd: scratch, timeoutMs: 120_000,
    nativeExit: nativeExit)

proc recorderFromEnv(name: RecorderName; variable: string): Option[RecorderSpec] =
  let program = getEnv(variable)
  if program.len == 0: none(RecorderSpec)
  else: some(RecorderSpec(name: name, program: program, build: "test"))

suite "recorded test runs, real recorders":
  setup:
    createDir(scratch)

  teardown:
    removeDir(scratch)

  for (name, variable) in [(rnMcr, "CT_TEST_RECORD_MCR"),
                           (rnRr, "CT_TEST_RECORD_RR")]:
    let spec = recorderFromEnv(name, variable)

    test $name & ": a passing test records, replays to its exit and is measured":
      if spec.isNone:
        skip()
      else:
        let o = recordExecution(execution(@["/bin/sh", "-c", "echo hello"]),
          spec.get, rkFailed, scratch / ($name & "-pass"))
        checkpoint "outcome: " & $o.toJson()
        check o.verdict == rvPass
        check o.traceBytes > 0
        check o.trace == ""
        check o.replayExit == some(0)

    test $name & ": a recorded exit that differs from the native one is outcome_differs":
      if spec.isNone:
        skip()
      else:
        # The native run is said to have exited 0; the recorded process exits
        # 3, as a test whose result changes under recording would.
        let o = recordExecution(execution(@["/bin/sh", "-c", "exit 3"]),
          spec.get, rkFailed, scratch / ($name & "-differs"))
        checkpoint "outcome: " & $o.toJson()
        check o.verdict == rvOutcomeDiffers
        check o.trace.len > 0
