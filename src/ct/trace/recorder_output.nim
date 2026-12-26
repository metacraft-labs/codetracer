## recorder_output — the `recordingId:` marker a recorder prints when it has
## made a recording.
##
## The marker is not reliably on any fixed line. A recorder runs the traced
## program as a child with its stdout merged into the recorder's, so a
## trailing banner from the program can land after the marker, and output
## need not end in a newline. Every captured line is scanned and the last
## marker wins; a fixed index such as `lines[^2]` both misses a late marker
## and, behind a guard that does not establish it, raises an `IndexDefect`.
##
## PURE: asserted by `src/tests/cli/recorder_output_test.nim`.

import std/strutils

const RecordingIdMarker* = "recordingId:"

proc recordingIdFromLines*(lines: openArray[string]): string =
  ## The id on the last line that starts with the marker, or "" when no line
  ## does or the last marker carries no id.
  for line in lines:
    if line.startsWith(RecordingIdMarker):
      result = line[RecordingIdMarker.len .. ^1].strip

proc recordingIdFromOutput*(output: string): string =
  ## `recordingIdFromLines` over `output` split into lines.
  recordingIdFromLines(output.splitLines())

const
  RecordTestErrorStem* = "ct record-test error: "
    ## The prefix every failed `ct record-test` run is reported under, so a
    ## reader (and the Test Results pane's failure block) can tell the
    ## recorder's sentence from the host's own.

  RecordErrorStem* = "ct record error: "
    ## The same for the project's Run (`ct record <project folder>`).

  RecorderDetailMaxChars* = 400
    ## How much of the recorder's own output a failure sentence may carry. A
    ## sentence, not a log: the full output is in the CodeTracer log.

  RecorderDetailMaxLines = 3

proc recorderDetail*(output: string): string =
  ## The last few non-blank lines of `output`, joined with " ", bounded to
  ## `RecorderDetailMaxChars` (the END is kept: a recorder states its reason
  ## last). "" when `output` has nothing to say.
  var lines: seq[string]
  for raw in output.splitLines():
    let line = raw.strip()
    if line.len > 0:
      lines.add line
  if lines.len > RecorderDetailMaxLines:
    lines = lines[^RecorderDetailMaxLines .. ^1]
  result = lines.join(" ")
  if result.len > RecorderDetailMaxChars:
    result = "…" & result[result.len - RecorderDetailMaxChars .. ^1]

proc recordFailureSentence*(stem: string; exitCode: int; signal, stdoutText,
                            stderrText, spawnError: string): string =
  ## Why a recorder run made no recording, in the recorder's OWN words,
  ## under `stem` (`RecordTestErrorStem`, `RecordErrorStem`).
  ##
  ## `ct record-test` states its reason and exits 1 — for a language it has
  ## no test route for, "Assuming recording language <lang>: currently
  ## `ct record-test` not supported for this db-based language", on STDOUT —
  ## and the Electron main process used to keep only "Exit with code 1",
  ## because `electron_lib.readProcessOutput` discards output on a non-zero
  ## exit. A user was told the run failed and never why.
  ##
  ## Stderr is preferred when it has anything, since that is where a crash
  ## or a loader lands; otherwise stdout, where `recordTest` prints its own
  ## `error:` / "Assuming recording language" sentences. The exit status (or
  ## signal) is appended in parentheses so the sentence still carries it.
  ##
  ## PURE: asserted by `src/tests/cli/recorder_output_test.nim`.
  if spawnError.len > 0:
    return stem & "could not be started: " & spawnError
  let fromStderr = recorderDetail(stderrText)
  let detail = if fromStderr.len > 0: fromStderr else: recorderDetail(stdoutText)
  let status =
    if signal.len > 0: "ended by signal " & signal
    else: "exit code " & $exitCode
  if detail.len == 0:
    return stem & "the recorder gave no reason (" & status & ")"
  stem & detail & " (" & status & ")"

proc recordTestFailureSentence*(exitCode: int; signal, stdoutText,
                                stderrText, spawnError: string): string =
  ## Why a `ct record-test` run made no recording (`recordFailureSentence`
  ## under `RecordTestErrorStem`).
  recordFailureSentence(RecordTestErrorStem, exitCode, signal, stdoutText,
                        stderrText, spawnError)

proc recordProgramFailureSentence*(exitCode: int; signal, stdoutText,
                                   stderrText, spawnError: string): string =
  ## Why the project's Run — `ct record <project folder>` — made no recording
  ## (Edit-Mode-Toolbar.md §9.4), under `RecordErrorStem`.
  recordFailureSentence(RecordErrorStem, exitCode, signal, stdoutText,
                        stderrText, spawnError)

proc exitCodeToQuitWith*(code: int): int =
  ## What to give `quit` so that this process exits with `code`, the exit code
  ## of another process. On POSIX an exit code is 0 to 255, but `quit` makes
  ## 127 of everything above 127; it takes -128 to 127, and the system keeps
  ## the low 8 bits of that.
  when defined(posix):
    ((code and 0xff) xor 0x80) - 0x80
  else:
    code

proc recordingMadeSince*(recordingId: string; sinceMs: float): bool =
  ## Whether `recordingId` was made at `sinceMs` (Unix time in milliseconds) or
  ## later. The id is a UUIDv7: its first 48 bits are the time it was made. A
  ## float, because an `int` of the JS backend cannot hold that number.
  ##
  ## For a caller that finds a recording by the process id of the `ct record`
  ## it ran: the system uses process ids again, so the one found can be older.
  var madeMs = 0.0
  var digits = 0
  for c in recordingId:
    if digits == 12: break
    if c == '-': continue
    if c notin HexDigits: return false
    madeMs = madeMs * 16.0 + float(parseHexInt($c))
    inc digits
  digits == 12 and madeMs >= sinceMs

proc shouldPreserveNonZeroMcrTrace*(exitCode: int; traceExists: bool;
                                    traceSize: int64): bool =
  ## True when `ct-mcr record` exited non-zero because the recorded target
  ## failed (e.g. a failing unit test or assertion) YET still wrote a non-empty
  ## CTFS container (`trace.ct`) that must be imported and registered.
  exitCode != 0 and traceExists and traceSize > 0

proc shouldAcceptRecordedTrace*(exitCode: int; recordingId: string): bool =
  ## True when `recordInternal` should accept and register a recording produced
  ## by the recorder subprocess: either the recorder exited 0, or it emitted a
  ## valid `recordingId:` after importing a failing target's complete trace.
  exitCode == 0 or recordingId.strip().len > 0
