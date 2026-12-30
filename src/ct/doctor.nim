## ``ct doctor`` — recorder readiness probe.
##
## P7.1 introduced the user-facing ``ct doctor`` subcommand so that
## the book never has to ask users to invoke recorder binaries
## directly (e.g. ``python -m codetracer_python_recorder --help``).
## ``ct doctor`` answers a single question: "are my recorders ready
## to record?" Without arguments it probes every known recorder and
## prints a summary table. With an explicit language argument
## (``ct doctor python``) it runs a focused, single-language probe
## that reports PASS or FAIL along with diagnostic hints.
##
## Each probe reports the path used and the discovered version, and converts
## a failure into a hint without crashing ``ct``. This module
## is designed to be safe to call from CI and integration tests; in
## particular, it never raises.
##
## The Python probe asks ``trace/python_recorder.nim``, which is what `ct
## record` asks: both find the same recorder, refuse the same ones and say why
## in the same words.

import std/[strformat, strutils]
import trace/[python_recorder, recorder_version_probe]

type
  ProbeStatus* = enum
    probePass,    ## Recorder is importable and reports a version (or no version is exposed).
    probeFail,    ## Recorder discovery failed — actionable diagnostic in ``details``.
    probeSkip     ## Probe is not implemented for this recorder yet.

  ProbeResult* = object
    language*: string   ## Public language identifier (``python``, ``ruby`` ...).
    status*: ProbeStatus
    binary*: string     ## Resolved interpreter / recorder binary path.
    version*: string    ## Reported version string, or "".
    details*: string    ## Why it failed and what to do, or a note on PASS.

const
  KnownLanguages* = ["python"]
    ## Recorder languages that ``ct doctor`` (no-arg) iterates.  This
    ## list is intentionally short to start — other languages can be
    ## added incrementally as we wire their probes in.  Keeping the
    ## list narrow avoids spurious FAILs that would force users to
    ## install recorders they do not actually need.

proc probePython*(): ProbeResult =
  ## Whether `ct record` would record a Python program here, and with what.
  let recorder = resolvePythonRecorder()
  result.language = "python"
  if not recorder.found:
    result.status = probeFail
    result.details = recorder.errorLines.join("\n")
    return
  result.status = probePass
  result.binary = recorder.command.exe
  result.version =
    if recorder.version.len > 0: recorder.version
    else: recorderVersionLine(recorder.command.exe, args = recorder.command.args)
  result.details = recorder.note

proc renderProbe(p: ProbeResult): string =
  ## Single-line summary for the table output.  The first token is
  ## the PASS/FAIL/SKIP keyword so callers can grep for it.
  let statusLabel =
    case p.status
    of probePass: "PASS"
    of probeFail: "FAIL"
    of probeSkip: "SKIP"
  result = fmt"  {statusLabel:<5} {p.language:<12}"
  if p.binary.len > 0:
    result.add fmt"  binary={p.binary}"
  if p.version.len > 0:
    result.add fmt"  version={p.version}"
  if p.details.len > 0:
    result.add "\n        " & p.details.replace("\n", "\n        ")

proc runProbe(language: string): ProbeResult =
  ## Dispatch the probe by language.  Add new arms here as more
  ## recorder probes are implemented.
  case language.toLowerAscii
  of "python", "py":
    return probePython()
  else:
    result.language = language
    result.status = probeSkip
    result.details = "No probe implemented for language '" & language &
      "' yet. ``ct doctor`` will gain coverage as more recorders ship."

proc doctorCommand*(language: string): int =
  ## Public entry point.  Returns an exit code so that the caller can
  ## decide whether to ``quit()``.  Returns ``0`` when every probe
  ## reports PASS (or is intentionally SKIP), ``1`` when at least one
  ## probe reports FAIL.
  let targets =
    if language.len == 0:
      @KnownLanguages
    else:
      @[language]

  echo "ct doctor: recorder readiness check"
  echo "-----------------------------------"

  var anyFail = false
  for target in targets:
    let probe = runProbe(target)
    echo renderProbe(probe)
    if probe.status == probeFail:
      anyFail = true

  echo ""
  if anyFail:
    echo "Result: FAIL (one or more recorders are not ready)."
    return 1
  echo "Result: PASS"
  return 0
