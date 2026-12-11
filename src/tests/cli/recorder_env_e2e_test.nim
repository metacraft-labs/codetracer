## recorder_env_e2e_test.nim
##
## `ct record`'s recorder options reach ct-mcr, through the REAL chain, as
## environment twins -- and the recorded program's argv stays exactly what the
## user wrote.  codetracer-specs `CLI/ct/record.md`, "Recorder options".
##
## ## Why end to end
##
## An MCR recording runs `ct` -> `db-backend-record` -> `ct-native-replay
## record --backend mcr` -> `ct-mcr record -o <out> -- <program> <args>`.
## `ct record --use-interpose` used to append `--interpose` to that chain,
## where it travelled behind `--` and was handed to the recorded PROGRAM; the
## recorder never saw it.  The pure table test (`recorder_env_test.nim`)
## cannot see that: only the binaries in between decide where an argument
## lands.  So this runs the shipped `ct`, the real `db-backend-record` and the
## real `ct-native-replay`, with the recorder replaced at the end of the chain.
##
## ## What it covers
##
## * The switches `--use-interpose` and `--portable` arrive as
##   `CT_INTERPOSE=on` and `CT_PORTABLE=on`.  No recorder option is in the
##   recorder's argv, before `--` or after it, alone or as `<option>=<value>`
##   (that argv carries the recorded program's argv after `--`, which is where
##   an option appended anywhere up the chain lands), and the program and
##   exactly its arguments follow `--`.
## * `ct record` refuses `--mode`, in either spelling, and never starts the
##   recorder.  ct-mcr does not act on a recording mode (it reads no
##   `CT_MODE`), so a `--mode` that `ct` passed on would make an ordinary
##   recording that its user takes for the mode they asked for.  `ct record`
##   keeps refusing the option until the recorder acts on a mode.
##
## Every `ct record` line runs with `CT_MODE`, `CT_INTERPOSE` and
## `CT_PORTABLE` removed from its environment.  Each process in the chain
## passes its environment on, so one of them exported by the caller would
## reach the recorder by itself and pass the delivered case although `ct`
## forwarded nothing.
##
## Mocking justification (workspace policy on mock objects): the RECORDER is
## replaced, through `ct-native-replay`'s own override `CODETRACER_CT_MCR_CMD`,
## by a shell script that writes the argv and the environment it receives to
## a file and exits.  What is under test is what arrives at the recorder's
## door, which a real recorder would consume rather than report; the real one
## is exercised by codetracer-native-recorder's own `CT_INTERPOSE` and
## `CT_PORTABLE` tests.  Everything before the recorder is real.  The
## recording itself then fails (the stub writes no trace), which this test
## does not assert on.
##
## Prerequisites (a missing one FAILS the row, it never skips): the built
## `ct` and `db-backend-record` under `src/build-debug-repro/bin` (or
## CODETRACER_E2E_CT_PATH), and `ct-native-replay` on PATH.
##
## Compile and run:
##   nim c -r src/tests/cli/recorder_env_e2e_test.nim

import std/[os, osproc, sequtils, strutils, unittest]

proc repoRoot(): string =
  currentSourcePath.parentDir.parentDir.parentDir.parentDir

proc ctBinary(): string =
  result = getEnv("CODETRACER_E2E_CT_PATH", "")
  if result.len > 0:
    return
  result = getEnv("CODETRACER_BUILD_DIR", repoRoot() / "src" / "build-debug-repro") /
           "bin" / "ct"

const ScrubbedVariables = ["CT_MODE", "CT_INTERPOSE", "CT_PORTABLE"]
  ## Removed from the environment of every `ct record` line this suite runs,
  ## so that only what `ct` itself forwards can reach the recorder.

type
  ChainRun = object
    ## What one `ct record` line did, through the real chain.
    missing: string      ## non-empty: a prerequisite is missing (FAILS the row)
    exitCode: int        ## `ct record`'s exit code
    output: string       ## what `ct record` printed, stdout and stderr merged
    invoked: bool        ## the recorder stub was started
    program: string      ## the program the line records
    args: seq[string]    ## the recorder's argv, one element per argument
    env: seq[string]     ## the `CT_` variables the recorder got, `NAME=value`

proc recordThroughChain(ctOptions: openArray[string]): ChainRun =
  ## Runs `ct record -o <out> <ctOptions> <program> alpha beta` with only the
  ## recorder replaced and `ScrubbedVariables` removed from its environment,
  ## and reports what reached the recorder's door.
  let ct = ctBinary()
  if not (fileExists(ct) and fileExists(ct.parentDir / "db-backend-record") and
          findExe("ct-native-replay").len > 0):
    result.missing = "PREREQUISITE MISSING: ct and db-backend-record at " &
                     ct.parentDir & ", and ct-native-replay on PATH"
    return
  # A real native program for `ct` to recognise and send to the MCR backend;
  # it never runs (the stub does not run it).
  result.program = findExe("true")
  if result.program.len == 0:
    result.missing = "PREREQUISITE MISSING: `true` on PATH"
    return
  let work = getTempDir() / ("ct_recorder_env_e2e_" & $getCurrentProcessId())
  removeDir(work)
  createDir(work)
  defer: removeDir(work)
  let capture = work / "recorder-saw.txt"
  let stub = work / "ct-mcr-stub.sh"
  # The stub recorder: one line per argument, then the CT_ variables.
  writeFile(stub, "#!/bin/sh\n" &
    "{ for a in \"$@\"; do printf 'ARG %s\\n' \"$a\"; done; " &
    "env | grep '^CT_' | sed 's/^/ENV /'; } > " & quoteShell(capture) & "\n" &
    "exit 1\n")
  setFilePermissions(stub, {fpUserRead, fpUserWrite, fpUserExec})
  var options = ""
  for option in ctOptions:
    options.add " " & quoteShell(option)
  # `env -u` removes each variable for `ct` and so for the whole chain.
  var scrub = ""
  for variable in ScrubbedVariables:
    scrub.add " -u " & variable
  let cmd = "cd " & quoteShell(work) &
    " && env" & scrub & " CODETRACER_CT_MCR_CMD=" & quoteShell(stub) &
    " timeout 300 " & quoteShell(ct) &
    " record -o " & quoteShell(work / "out") & options & " " &
    quoteShell(result.program) & " alpha beta 2>&1"
  (result.output, result.exitCode) = execCmdEx(cmd)
  result.invoked = fileExists(capture)
  if result.invoked:
    for line in readFile(capture).splitLines:
      if line.startsWith("ARG "): result.args.add line[4 .. ^1]
      elif line.startsWith("ENV "): result.env.add line[4 .. ^1]

proc deliveredFailures(run: ChainRun;
                       wantEnv, notInArgv: openArray[string]): seq[string] =
  ## The failures, by name; empty when the recorder was started with every
  ## `wantEnv` variable, no `notInArgv` word is in its argv, and the program's
  ## argv is exactly what was written.
  template need(cond: bool, msg: string) =
    if not cond: result.add msg
  if run.missing.len > 0:
    return @[run.missing]
  if not run.invoked:
    return @["the recorder stub was never invoked; ct said:\n" & run.output]
  let seen = " (recorder argv " & $run.args & ", CT_ env " & $run.env & ")"
  # The options arrive as their twins ...
  for variable in wantEnv:
    need(variable in run.env, variable & " did not reach the recorder" & seen)
  # ... and nowhere in the argv, before `--` or after it, alone or with a
  # value attached.
  for word in notInArgv:
    let leaked = run.args.anyIt(it == word or it.startsWith(word & "="))
    need(not leaked, word & " is in the recorder's argv" & seen)
  # The program and exactly its arguments follow `--`.
  let dd = run.args.find("--")
  need(dd >= 0 and run.args[dd + 1 .. ^1] == @[run.program, "alpha", "beta"],
       "the program's argv is not exactly [" & run.program & ", alpha, beta]" &
       seen)

proc refusedFailures(run: ChainRun; mustSay: openArray[string]): seq[string] =
  ## The failures, by name; empty when `ct record` exited 1 without starting
  ## the recorder, and its message holds every `mustSay` fragment.
  template need(cond: bool, msg: string) =
    if not cond: result.add msg
  if run.missing.len > 0:
    return @[run.missing]
  need(not run.invoked, "the recorder was started (argv " & $run.args &
       ", CT_ env " & $run.env & ")")
  need(run.exitCode == 1, "ct record exited " & $run.exitCode & ", not 1")
  for fragment in mustSay:
    need(fragment in run.output,
         "ct record did not say `" & fragment & "`; it said:\n" & run.output)

suite "ct record: recorder options arrive at ct-mcr as environment twins":
  test "--use-interpose and --portable reach the recorder; the program's argv is untouched":
    let failures = deliveredFailures(
      recordThroughChain(["--backend=mcr", "--use-interpose", "--portable"]),
      wantEnv = ["CT_INTERPOSE=on", "CT_PORTABLE=on"],
      notInArgv = ["--interpose", "--use-interpose", "--portable"])
    for f in failures: checkpoint(f)
    check failures.len == 0

suite "ct record: --mode is refused while ct-mcr does not act on a recording mode":
  test "--mode, in either spelling, is refused by name and the recorder never starts":
    for spelling in [@["--mode=instrumented"], @["--mode", "hook"]]:
      let failures = refusedFailures(
        recordThroughChain(@["--backend=mcr"] & spelling),
        mustSay = ["Unrecognized option 'mode'"])
      for f in failures: checkpoint($spelling & ": " & f)
      check failures.len == 0
