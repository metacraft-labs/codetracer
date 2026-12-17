## Tier 1 debugger-motion conformance: each scripted language's
## `motion_reference` port, recorded and replayed for real, must pass every
## applicable corner case of `motion_conformance_harness`.
##
## A language whose recorder is not built FAILS here with the command that
## builds it; it is never skipped.

import std/[strutils, unittest]

import ./motion_conformance_harness

const MinAssertionsPerLanguage = 25
  ## The vacuity guard: a language that ran fewer motion assertions than
  ## this did not exercise the contract, whatever it reported.

proc checkLanguage(record: proc (): Port) =
  let replayServer = requireReplayServer()
  let port = record()
  let results = runConformance(port, replayServer)
  echo port.language, ":", summary(results)
  check totalAssertions(results) >= MinAssertionsPerLanguage
  for r in results:
    check r.findings.len == 0

suite "Tier 1 motion conformance":

  test "python":
    checkLanguage(recordPython)

  test "ruby":
    checkLanguage(recordRuby)

  test "javascript":
    checkLanguage(recordJavaScript)

  test "php":
    checkLanguage(recordPhp)

  test "bash":
    checkLanguage(recordBash)
