## ct_logging_test.nim — `CODETRACER_LOG_LEVEL` in any case never stops a
## program that imports `ct_logging` from starting.
##
## Subject: `src/common/ct_logging.nim`, whose level is read when the module
## is initialised. The process cases run THIS executable again with the
## variable set (the `CT_LOGGING_PROBE` branch), because module
## initialisation happens once per process and only a fresh process shows
## what a user's `ct` or desktop would do at start.

import std/[os, osproc, streams, strtabs, strutils, unittest]
import ct_logging

if existsEnv("CT_LOGGING_PROBE"):
  stdout.writeLine("level: " & $LOG_LEVEL)
  quit(0)

proc probe(value: string): tuple[output: string, code: int] =
  var env = newStringTable(modeCaseSensitive)
  for key, v in envPairs():
    env[key] = v
  env["CT_LOGGING_PROBE"] = "1"
  env["CODETRACER_LOG_LEVEL"] = value
  let p = startProcess(getAppFilename(), env = env,
                       options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (output, code)

suite "CODETRACER_LOG_LEVEL":
  test "every spelling of every level starts the program, in any case":
    for (value, shown) in [("debug", "Debug"), ("DEBUG", "Debug"),
                           ("Info", "Info"), ("warn", "Warn"),
                           ("warning", "Warn"), ("error", "Error"),
                           ("trace", "Debug"), ("notice", "Info"),
                           ("fatal", "Error"), ("none", "None")]:
      let run = probe(value)
      check run.code == 0
      check run.output.strip == "level: " & shown

  test "an unknown value means the default, not a crash":
    let run = probe("loud")
    check run.code == 0
    check run.output.strip == "level: Info"

  test "the parser on its own":
    check parseCtLogLevel(" Debug ", CtLogLevel.Info) == CtLogLevel.Debug
    check parseCtLogLevel("", CtLogLevel.Warn) == CtLogLevel.Warn
