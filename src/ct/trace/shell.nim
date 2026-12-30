import ../utilities/ct_output
import
  std/[strformat, strutils, os, options],
  ../../common/[trace_index, types, paths, recording_id]

proc scriptSessionLogPath*(sessionId: int): string =
  let bashLogFile = getEnv("CODETRACER_SHELL_BASH_LOG_FILE", "")
  if bashLogFile.len == 0:
    codetracerTmpPath / fmt"session-{sessionId}-script.log"
  else:
    bashLogFile

proc markShellTerminal*(actionId: int; status: string) =
  ## The Shell pane's action mark (CodeTracer-Shell.md §7.4): an OSC written
  ## to this process's terminal — the pane's pty — just before the session's
  ## report line, so the pane knows exactly which output line a recording
  ## started or ended on. `status` is `working`, `ok` or `error`. Nothing is
  ## written without a terminal, or outside a pane's session.
  when defined(posix):
    if getEnv("CODETRACER_SHELL_REPORT_FILE", "").len == 0:
      return
    var tty: File
    if not open(tty, "/dev/tty", fmWrite):
      return
    try:
      tty.write("\e]6973;action=" & $actionId & ";status=" & status & "\a")
      tty.flushFile()
    except CatchableError:
      discard
    finally:
      tty.close()

proc loadSessionId*: int =
  let sessionIdRaw = getEnv("CODETRACER_SESSION_ID", "-1")
  var sessionId = -1
  try:
    sessionId = sessionIdRaw.parseInt
  except ValueError:
    sessionId = -1
  sessionId

proc loadLine*(sessionId: int, sessionLogPath: string): int =
  ## The shell's current output line from the session's line file (§2.5), or
  ## `NO_LINE` when the session keeps none: the Shell pane stamps lines itself
  ## (CodeTracer-Shell.md §7.4) and writes no such file, and a recording must
  ## not fail over a missing or half-written one.
  if sessionId == -1 or not fileExists(sessionLogPath):
    return NO_LINE
  try:
    let useScript = getEnv("CODETRACER_SHELL_USE_SCRIPT", "0") == "1"
    let raw = readFile(sessionLogPath)
    if not useScript:
      raw.strip.parseInt
    else:
      raw.splitLines.len - 1
  except CatchableError:
    NO_LINE

proc resolveRecordingId*(arg: string): Trace =
  ## M-REC-6: resolve a user-supplied recording-id argument.  Accepts:
  ## - canonical 36-char UUIDv7 form → direct lookup.
  ## - 8+ hex-char short prefix → ``findByRecordingIdPrefix``.  Unique
  ##   matches succeed; ambiguous prefixes print the candidate list and
  ##   exit; not-found and too-short surface as ``quit(1)`` with a
  ##   targeted error message.
  ##
  ## M-REC-10: when the argument is a canonical UUIDv7 but no matching
  ## DB row exists, this returns ``nil`` rather than terminating.  The
  ## caller (``ct replay``) then gets a chance to attempt an on-disk
  ## fallback: if ``<codetracerTraceDir>/<recording_id>/`` exists with a
  ## ``trace.ct`` (the canonical post-``scp`` shape per parent spec §4),
  ## the caller can auto-import that folder and continue without forcing
  ## the user to either copy the folder elsewhere first or learn the
  ## ``--trace-folder`` flag shape.  Callers that do not want the
  ## fallback (``ct list``, ``ct online-sharing``) should fail loudly on
  ## a ``nil`` return; only ``replay`` currently knows how to materialise
  ## a missing row from disk.
  ##
  ## The short-prefix path keeps its terminate-on-failure semantics
  ## because a short prefix never names an on-disk folder (folders are
  ## the bare 36-char UUIDv7); auto-import requires the full id.
  let trimmed = arg.strip
  if trimmed.len == 0:
    outputLine "error: empty recording id"
    quit(1)
  if recording_id.isCanonicalUuidV7(trimmed):
    return trace_index.find(trimmed, test = false)
  # Not canonical: try the short-prefix path.
  let res = trace_index.findByRecordingIdPrefix(trimmed, test = false)
  if res.isOk:
    return res.trace
  case res.error
  of trace_index.rieTooShort:
    outputLine fmt"error: recording-id prefix '{trimmed}' is too short; need at least " &
      $trace_index.MIN_RECORDING_ID_PREFIX_LEN & " hex chars"
    quit(1)
  of trace_index.rieNotFound:
    outputLine fmt"error: no recording matches prefix '{trimmed}'"
    quit(1)
  of trace_index.rieAmbiguous:
    outputLine fmt"error: ambiguous prefix '{trimmed}' matches " &
      $res.matches.len & " recordings:"
    for m in res.matches:
      outputLine "  " & m
    quit(1)

proc findTraceForArgs*(
    patternArg: Option[string],
    recordingIdArg: Option[string],
    traceFolderArg: Option[string]): Trace =
  ## M-REC-3: ``recordingIdArg`` is a UUIDv7 recording-id string.
  ## M-REC-6: also accepts an 8+ hex-char short prefix; resolution is
  ## delegated to ``resolveRecordingId`` which terminates on ambiguity.
  # if no trace found, returning nil for now
  if recordingIdArg.isSome:
    return resolveRecordingId(recordingIdArg.get)
  elif traceFolderArg.isSome:
    let folder = traceFolderArg.get
    var trace = trace_index.findByPath(expandFilename(expandTilde(folder)), test=false)
    if trace.isNil:
      trace = trace_index.findByPath(expandFilename(expandTilde(folder)) & "/", test=false)
    if not trace.isNil:
      return trace
    else:
      return nil
  else:
    assert patternArg.isSome
    let programPattern = patternArg.get
    #var traceID = -1
    # for now:
    #   no program args match
    #   i think i haven't used it lately
    #   but this can be re-added
    #   either by configuration  update
    #   or maybe a custom flag/restArgs
    # var runArgs: seq[string]
    # for i in 1 ..< args.len:
    #   runArgs.add(args[i])
    # if runArgs.len > 0:
    #   runTrace(
    #     program,
    #     runArgs,
    #     "",
    #     LangUnknown,
    #     test=false,
    #     repl=repl,
    #     traceID=traceID,
    #     recordCore=recordCore)
    # else:
    # if true:
    let trace = if '#' in programPattern:
        let localTrace = trace_index.findByProgramPattern(programPattern, test=false)
        if localTrace.isNil:
          outputLine "trace not found locally: do you want to download it from registry and replay? y/n"
          outputLine "  WARNING: might include sensitive data/foreign code"
          let userInput = readLine(stdin)
          if userInput.toLowerAscii() != "y":
            outputLine "no download and replay!"
            quit(1)
          else:
            # downloadTrace(programPattern)
            outputLine "error: unsupported currently!"
            quit(1)
        else:
          localTrace
      else:
        trace_index.findByProgramPattern(programPattern, test=false)
    if not trace.isNil:
      return trace
    else:
      return nil
