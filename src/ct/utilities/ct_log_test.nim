## ct_log_test.nim — `ct`'s log records are written only on request.
##
## Subject: `src/ct/utilities/ct_log.nim`, and the shared
## `CODETRACER_LOG_LEVEL` reader in `src/common/ct_logging.nim`.
##
## The process-level cases run THIS executable a second time as a probe (the
## `CT_LOG_PROBE` branch at the bottom): the probe does what `ct`'s entry point
## does — `initCtLogging(commandLineParams())` — then prints one output line
## and writes one record at each of debug and info. So the cases read a real
## process's real stdout and stderr, and nothing is mocked. The real `ct`
## binary's run is the end-to-end case of the logging milestone; it needs the
## full build and is not this file's job.

import std/[options, os, osproc, streams, strtabs, strutils, unittest]
import ct_log
import ../../common/ct_logging

const ProbeEnv = "CT_LOG_PROBE"

let probeDir = getTempDir() / ("ct-log-test-" & $getCurrentProcessId())

proc runProbe(args: seq[string], logLevelEnv = none(string)):
    tuple[stdout, stderr: string, code: int] =
  var env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key != LogLevelEnv:
      env[key] = value
  env[ProbeEnv] = "1"
  if logLevelEnv.isSome:
    env[LogLevelEnv] = logLevelEnv.get
  # In a directory of its own, so the case below can see that no record
  # went to a file in the current directory.
  let p = startProcess(getAppFilename(), workingDir = probeDir, args = args,
                       env = env, options = {})
  let output = p.outputStream.readAll()
  let errors = p.errorStream.readAll()
  let code = p.waitForExit()
  p.close()
  (output, errors, code)

proc recordLines(stderrText: string): seq[string] =
  for line in stderrText.splitLines:
    if line.len > 0:
      result.add line

if existsEnv(ProbeEnv):
  # The probe: `ct`'s entry point, cut down to what logging touches.
  let rest = initCtLogging(commandLineParams())
  stdout.writeLine("output: " & rest.join(" "))
  stdout.writeLine("exported: " & getEnv(LogLevelEnv, "<unset>"))
  stdout.writeLine("shared reader: " & $ct_logging.LOG_LEVEL)
  ctDebug "probe debug record", n = 1
  ctInfo "probe info record", n = 2
  quit(0)

# Levels are compared by name, as a user writes them.
proc named(level: auto): string =
  if level.isSome: $level.get else: "-"

let accepted = {
  "trace": "TRACE", "DEBUG": "DEBUG", "Info": "INFO", "notice": "NOTICE",
  "warn": "WARN", "warning": "WARN", "error": "ERROR", "FATAL": "FATAL",
  "none": "NONE", "off": "NONE"}

suite "the level names":
  test "every name is read in any case, and nothing else is":
    var count = 0
    for (name, level) in accepted:
      check named(parseCtLogLevel(name)) == level
      inc count
    check count == 10
    for bad in ["", "verbose", "dbg", "5", "debugg"]:
      check parseCtLogLevel(bad).isNone

  test "the shared reader takes the same names and never raises":
    check parseCtLogLevel("debug", CtLogLevel.Info) == CtLogLevel.Debug
    check parseCtLogLevel("DEBUG", CtLogLevel.Info) == CtLogLevel.Debug
    check parseCtLogLevel("trace", CtLogLevel.Info) == CtLogLevel.Debug
    check parseCtLogLevel("notice", CtLogLevel.Warn) == CtLogLevel.Info
    check parseCtLogLevel("fatal", CtLogLevel.Info) == CtLogLevel.Error
    check parseCtLogLevel("none", CtLogLevel.Info) == CtLogLevel.None
    check parseCtLogLevel("bogus", CtLogLevel.Warn) == CtLogLevel.Warn

suite "the flags come off the front of the line only":
  test "--debug is --log-level debug":
    let claim = claimLogArgs(["--debug", "replay", "x"])
    check claim.error == ""
    check named(claim.level) == "DEBUG"
    check claim.rest == @["replay", "x"]

  test "both spellings of --log-level, and the last flag wins":
    let spaced = claimLogArgs(["--log-level", "warn", "record", "p"])
    check named(spaced.level) == "WARN"
    check spaced.rest == @["record", "p"]
    let joined = claimLogArgs(["--debug", "--log-level=error", "record"])
    check named(joined.level) == "ERROR"
    check joined.rest == @["record"]

  test "a flag after the subcommand belongs to the subcommand":
    let claim = claimLogArgs(["record", "prog", "--debug", "--log-level", "x"])
    check claim.level.isNone
    check claim.error == ""
    check claim.rest == @["record", "prog", "--debug", "--log-level", "x"]

  test "a missing or unknown level is a usage error naming the levels":
    let missing = claimLogArgs(["--log-level"])
    check "needs a level" in missing.error
    check "debug" in missing.error
    let unknown = claimLogArgs(["--log-level=loud", "replay"])
    check "unknown log level 'loud'" in unknown.error

createDir(probeDir)

suite "a real process writes records only on request":
  test "by default: the output line and no record at all":
    let run = runProbe(@["replay", "trace-1"])
    check run.code == 0
    check run.stdout.splitLines[0] == "output: replay trace-1"
    check run.stderr == ""

  test "--debug writes the debug and info records to stderr, output unchanged":
    let plain = runProbe(@["replay", "trace-1"])
    let run = runProbe(@["--debug", "replay", "trace-1"])
    check run.code == 0
    check run.stdout.splitLines[0] == plain.stdout.splitLines[0]
    let records = recordLines(run.stderr)
    check records.len == 2
    check records[0].startsWith("DBG ")
    check "probe debug record" in records[0]
    check "n=1" in records[0]
    check records[1].startsWith("INF ")
    check "probe info record" in records[1]

  test "--log-level info drops the debug record":
    let records = recordLines(runProbe(@["--log-level", "info", "replay"]).stderr)
    check records.len == 1
    check "probe info record" in records[0]

  test "CODETRACER_LOG_LEVEL does what the flag does, in lower case too":
    let run = runProbe(@["replay"], some("debug"))
    check run.code == 0
    check recordLines(run.stderr).len == 2
    check "shared reader: Debug" in run.stdout

  test "the flag outranks the variable":
    let run = runProbe(@["--log-level=error", "replay"], some("debug"))
    check recordLines(run.stderr).len == 0

  test "no record goes to a file: the probe's directory stays empty":
    removeDir(probeDir)
    createDir(probeDir)
    discard runProbe(@["--debug", "replay"])
    discard runProbe(@["replay"], some("trace"))
    var files: seq[string]
    for kind, path in walkDir(probeDir):
      files.add path.extractFilename
    check files.len == 0

  test "a level given by flag is exported for the processes ct starts":
    check "exported: debug" in runProbe(@["--debug", "replay"]).stdout
    check "exported: <unset>" in runProbe(@["replay"]).stdout

  test "an unknown variable value is ignored, not fatal":
    let run = runProbe(@["replay"], some("loud"))
    check run.code == 0
    check run.stderr == ""
    check "shared reader: Info" in run.stdout

  test "a bad flag exits 2 with one line on stderr and no output":
    let run = runProbe(@["--log-level=loud", "replay"])
    check run.code == 2
    check run.stdout == ""
    check recordLines(run.stderr).len == 1

removeDir(probeDir)
