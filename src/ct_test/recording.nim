## Recorded test runs: record one test execution under a CodeTracer recorder,
## replay it to its end and judge the result.
##
## Spec: codetracer-specs ``spec/Planned-Features/CT-Test-Recorded-Runs.md``
## (§1 the sequence, §2 outcomes, §3 recorders, §4 replay, §6 results and
## RunQuota rows, §7 retention). The verdicts and failure classes are
## ``spec/Testing/Recorder-Compatibility-Sweep.md`` §2: the sweep and
## ``ct test`` share one definition, so their rows compare directly.
##
## This module is the executor both entry paths of ``ct test run`` use
## (``--workspace`` and ``--request``): it is given a test execution that has
## already run natively (its argument list, environment, working directory,
## timeout and native exit status) and records it again under each recorder
## of the record set. It never decides the test's own result.
##
## Layout: the parts that read a recorder's output and decide the verdict are
## pure procedures over strings and numbers, so they are tested without a
## recorder. ``recordExecution`` is the one procedure that starts processes.

import std/[json, options, os, sequtils, strutils]

import process_exec

type
  RecorderName* = enum
    rnMcr = "mcr"    ## the multi-core recorder (codetracer-native-recorder)
    rnRr = "rr"      ## rr (codetracer-rr)
    rnLang = "lang"  ## the program's language's own recorder

  RecorderSpec* = object
    name*: RecorderName
    program*: string  ## the recorder's executable
    build*: string    ## its build (commit), reported as ``recorder_build``

  RecordKeep* = enum
    rkNever = "never"
    rkFailed = "failed"
    rkAlways = "always"

  RecordGate* = enum
    rgNone = "none"
    rgPass = "pass"

  RecordSet* = object
    recorders*: seq[RecorderSpec]
    keep*: RecordKeep
    gate*: RecordGate

  RecordVerdict* = enum
    rvPass = "pass"
    rvExcluded = "excluded"
    rvRecordFail = "record_fail"
    rvReplayFail = "replay_fail"
    rvOutcomeDiffers = "outcome_differs"
    rvTimeout = "timeout"
    rvNotRun = "not_run"

  TestExecution* = object
    ## One test process as the native run started it.
    argv*: seq[string]
    cwd*: string
    env*: seq[string]       ## ``NAME=value`` layered over the inherited one
    timeoutMs*: int         ## the test's own timeout; < 0 means none
    nativeExit*: int        ## the native run's exit status
    nativeTimedOut*: bool

  RecordingOutcome* = object
    recorder*: RecorderName
    recorderBuild*: string
    verdict*: RecordVerdict
    failureClass*: string   ## "" when the verdict is pass
    firstError*: string
    traceBytes*: int64
    recordRc*: int
    recordMs*: int
    recordPeakRss*: uint64
    recordedExit*: Option[int]
    replayRc*: int
    replayMs*: int
    replayPeakRss*: uint64
    replayExit*: Option[int]
    replayStop*: string
    outputMatch*: Option[bool]
    trace*: string          ## kept trace path, "" when deleted

const
  DefaultSlowdown*: array[RecorderName, int] = [10, 20, 20]
    ## A recording's timeout is the test's times this (spec §5).
  ReplayTimeoutMs* = 30 * 60 * 1000
    ## A replay with no test timeout to scale from gets this bound.

# ---------------------------------------------------------------------------
# The record set: from the request's ``record`` member or the command line.
# ---------------------------------------------------------------------------

proc parseRecorderName*(raw: string): RecorderName =
  case raw.strip.toLowerAscii
  of "mcr": rnMcr
  of "rr": rnRr
  of "lang": rnLang
  else:
    raise newException(ValueError,
      "unknown recorder '" & raw & "' (expected mcr, rr or lang)")

proc parseKeep*(raw: string): RecordKeep =
  case raw.strip.toLowerAscii
  of "never": rkNever
  of "failed": rkFailed
  of "always": rkAlways
  else:
    raise newException(ValueError,
      "unknown record keep '" & raw & "' (expected never, failed or always)")

proc parseGate*(raw: string): RecordGate =
  case raw.strip.toLowerAscii
  of "none": rgNone
  of "pass": rgPass
  else:
    raise newException(ValueError,
      "unknown record gate '" & raw & "' (expected none or pass)")

proc parseRecordSet*(node: JsonNode): RecordSet =
  ## The request's ``record`` member (spec §3). Every recorder names its
  ## program: under reprobuild ``ct test`` finds no recorder of its own.
  result = RecordSet(keep: rkFailed, gate: rgNone)
  if node.isNil or node.kind == JNull:
    return
  if node.kind != JObject:
    raise newException(ValueError, "record: expected an object")
  if node.hasKey("keep"): result.keep = parseKeep(node["keep"].getStr)
  if node.hasKey("gate"): result.gate = parseGate(node["gate"].getStr)
  for entry in node{"recorders"}.getElems:
    let name = parseRecorderName(entry{"name"}.getStr)
    let program = entry{"program"}.getStr
    if program.len == 0 and name != rnLang:
      raise newException(ValueError,
        "record: recorder '" & $name & "' names no program")
    result.recorders.add RecorderSpec(name: name, program: program,
      build: entry{"build"}.getStr)

proc parseRecordFlag*(value: string): seq[RecorderName] =
  ## ``--record=mcr,rr,lang``. Duplicates are refused: each recorder records
  ## a test once.
  for part in value.split(','):
    if part.strip.len == 0: continue
    let name = parseRecorderName(part)
    if name in result:
      raise newException(ValueError, "--record names '" & $name & "' twice")
    result.add name

# ---------------------------------------------------------------------------
# Command lines.
# ---------------------------------------------------------------------------

proc recordCommand*(spec: RecorderSpec; trace: string;
                    argv: openArray[string]): seq[string] =
  case spec.name
  of rnMcr: @[spec.program, "record", "-o", trace, "--"] & @argv
  of rnRr: @[spec.program, "record", "--output-trace-dir", trace] & @argv
  of rnLang: @[]

proc replayCommand*(spec: RecorderSpec; trace: string): seq[string] =
  ## MCR replays on its emulator, the engine that enforces versioned reads;
  ## the native in-process path does not.
  case spec.name
  of rnMcr: @[spec.program, "replay-worker", "--verify", "--emulator", trace]
  of rnRr: @[spec.program, "replay", "-a", trace]
  of rnLang: @[]

# ---------------------------------------------------------------------------
# Reading the recorders' output (pure).
# ---------------------------------------------------------------------------

type
  McrRecordResult* = object
    complete*: bool
    exitCode*: Option[int]

  ReplayResult* = object
    reachedEnd*: bool
    stop*: string
    exitCode*: Option[int]
    capturedOutput*: Option[string]

proc leadingInt(s: string): Option[int] =
  ## The integer ``s`` starts with (an optional ``-`` and digits).
  var i = 0
  if i < s.len and s[i] == '-': inc i
  let digitsStart = i
  while i < s.len and s[i].isDigit: inc i
  if i == digitsStart: return none(int)
  try: some(parseInt(s[0 ..< i]))
  except ValueError: none(int)

proc leadingWord(s: string): string =
  var i = 0
  while i < s.len and (s[i].isAlphaNumeric or s[i] == '_'): inc i
  s[0 ..< i]

proc lastAfter(text, marker: string; within = ""): Option[string] =
  ## The rest of the line after ``marker`` on the last line holding it (and,
  ## when given, ``within`` before it).
  var found = none(string)
  for line in text.splitLines:
    var from0 = 0
    if within.len > 0:
      from0 = line.find(within)
      if from0 < 0: continue
    let at = line.find(marker, from0)
    if at >= 0:
      found = some(line[at + marker.len .. ^1])
  found

proc lastIntAfter(text, marker: string; within = ""): Option[int] =
  let rest = lastAfter(text, marker, within)
  if rest.isSome: leadingInt(rest.get) else: none(int)

proc parseMcrRecordOutput*(text: string): McrRecordResult =
  ## ``ct-mcr record`` prints ``recording complete:`` when it wrote a whole
  ## trace, and ``exit_code: <n>`` with the recorded program's exit status.
  result.complete = "recording complete:" in text
  for line in text.splitLines:
    if line.startsWith("exit_code: "):
      let v = leadingInt(line["exit_code: ".len .. ^1])
      if v.isSome: result.exitCode = v

proc unescapeCaptured(raw: string): string =
  ## The replay prints captured output with C-style escapes.
  var i = 0
  while i < raw.len:
    if raw[i] == '\\' and i + 1 < raw.len:
      let c = raw[i + 1]
      case c
      of 'n': result.add '\n'; i += 2
      of 't': result.add '\t'; i += 2
      of 'r': result.add '\r'; i += 2
      of '\\': result.add '\\'; i += 2
      of '"': result.add '"'; i += 2
      of 'x':
        if i + 3 < raw.len:
          try:
            result.add chr(parseHexInt(raw[i + 2 .. i + 3]))
            i += 4
            continue
          except ValueError: discard
        result.add raw[i]; i += 1
      else: result.add raw[i]; i += 1
    else:
      result.add raw[i]; i += 1

proc parseMcrReplayOutput*(text: string; timedOut: bool): ReplayResult =
  ## ``replay-worker --verify`` reports ``M-RTI-3: stop=<reason>`` and the
  ## exit it reached. The end of the program is ``rsrExit``; a recording that
  ## itself ends in a signal death is replayed faithfully when every recorded
  ## event was consumed.
  let stopRest = lastAfter(text, "M-RTI-3: stop=")
  result.stop =
    if stopRest.isSome and leadingWord(stopRest.get).len > 0:
      leadingWord(stopRest.get)
    elif timedOut: "timeout"
    else: "none"
  result.exitCode = lastIntAfter(text, ", exit=", within = "replay completed (rsr")
  if result.exitCode.isNone:
    result.exitCode = lastIntAfter(text, "exitCode=",
      within = "SIG-6b: termination ")
  result.reachedEnd = result.stop == "rsrExit"
  if result.stop == "rsrTerminatedBySignal" and
      "every recorded event and turn is consumed" in text:
    let sig = lastIntAfter(text, "signum=", within = "stop=rsrTerminatedBySignal ")
    if sig.isSome:
      result.reachedEnd = true
      result.exitCode = some(-sig.get)
  let cap = lastAfter(text, "M-RTI-3: capturedOutput=\"")
  if cap.isSome:
    let raw = cap.get
    let close = raw.rfind('"')
    result.capturedOutput = some(unescapeCaptured(
      if close >= 0: raw[0 ..< close] else: raw))

proc parseRrPsOutput*(text: string): Option[int] =
  ## ``rr ps <trace>``: a header, then ``PID PPID EXIT CMD`` rows; the first
  ## row is the recorded program.
  let lines = text.splitLines
  for i in 1 ..< lines.len:
    let cols = lines[i].splitWhitespace
    if cols.len >= 3:
      try: return some(parseInt(cols[2]))
      except ValueError: return none(int)
  none(int)

proc parseRrReplayOutput*(rc: int; text: string; timedOut: bool): ReplayResult =
  ## ``rr replay -a`` exits 0 after replaying to the end; a fatal rr
  ## diagnostic means it did not get there.
  var fatal = "[FATAL" in text
  for line in text.splitLines:
    let a = line.find("Assertion ")
    if a >= 0 and line.find(" failed", a) >= 0: fatal = true
  result.reachedEnd = rc == 0 and not fatal and not timedOut
  result.stop =
    if result.reachedEnd: "end"
    elif timedOut: "timeout"
    else: "fatal"

# ---------------------------------------------------------------------------
# The verdict (pure).
# ---------------------------------------------------------------------------

type
  Judgement* = object
    verdict*: RecordVerdict
    failureClass*: string
    firstError*: string

  JudgeInput* = object
    recorder*: RecorderName
    nativeExit*: int
    recordTimedOut*: bool
    recordOk*: bool          ## the recorder wrote a whole trace
    recordedExit*: Option[int]
    recordError*: string
    recordedOutput*: string  ## the recorded run's own output, for crash triage
    replayTimedOut*: bool
    replay*: ReplayResult
    replayError*: string

const crashSignals = [4, 6, 7, 8, 11]  # SIGILL, SIGABRT, SIGBUS, SIGFPE, SIGSEGV

proc judge*(input: JudgeInput): Judgement =
  ## Recorder-Compatibility-Sweep.md §2, after a native run that passed.
  let be = $input.recorder
  if input.recordTimedOut:
    return Judgement(verdict: rvTimeout, failureClass: "timeout-under-load",
      firstError: "recording timed out")
  if not input.recordOk:
    return Judgement(verdict: rvRecordFail, failureClass: "recorder-" & be,
      firstError: if input.recordError.len > 0: input.recordError
                  else: "the recorder wrote no complete trace")
  if input.replayTimedOut:
    return Judgement(verdict: rvTimeout, failureClass: "timeout-under-load",
      firstError: "replay timed out")
  if not input.replay.reachedEnd:
    return Judgement(verdict: rvReplayFail, failureClass: "replay-" & be,
      firstError: "replay stopped at " & input.replay.stop &
        (if input.replayError.len > 0: ": " & input.replayError else: ""))
  let recorded =
    if input.recordedExit.isSome: input.recordedExit
    else: input.replay.exitCode
  if recorded.isNone or recorded.get != input.nativeExit:
    let r = if recorded.isSome: $recorded.get else: "unknown"
    var crash = recorded.isSome and recorded.get < 0 and
      -recorded.get in crashSignals
    if crash and ["Check failed", "[FAILED]", "assertion failed",
        "panicked at"].anyIt(it in input.recordedOutput):
      # the test failed first, by its own check, and its failure path crashed
      crash = false
    return Judgement(verdict: rvOutcomeDiffers,
      failureClass: if crash: "crash-under-" & be else: "timing",
      firstError: "recorded run exited " & r & ", native " &
        $input.nativeExit)
  if input.replay.exitCode.isSome and input.replay.exitCode != recorded:
    return Judgement(verdict: rvReplayFail, failureClass: "replay-" & be,
      firstError: "replay reached exit " & $input.replay.exitCode.get &
        ", recording exited " & $recorded.get)
  Judgement(verdict: rvPass)

proc keepTrace*(keep: RecordKeep; verdict: RecordVerdict): bool =
  ## Spec §7: ``failed`` keeps what is evidence of a recorder defect.
  case keep
  of rkNever: false
  of rkAlways: true
  of rkFailed: verdict notin {rvPass, rvExcluded, rvNotRun}

proc gateFails*(gate: RecordGate; outcomes: openArray[RecordingOutcome]): bool =
  ## Spec §2: outcomes change the test's result only under a gate.
  if gate == rgNone: return false
  for o in outcomes:
    if o.verdict notin {rvPass, rvExcluded, rvNotRun}:
      return true
  false

# ---------------------------------------------------------------------------
# Running it.
# ---------------------------------------------------------------------------

proc pathBytes*(path: string): int64 =
  ## A trace is a file (MCR) or a directory (rr).
  if fileExists(path):
    return getFileSize(path)
  if dirExists(path):
    for f in walkDirRec(path):
      try: result += getFileSize(f)
      except OSError: discard

proc removeTrace(path: string) =
  if dirExists(path): removeDir(path)
  elif fileExists(path): removeFile(path)

proc firstLine(text: string): string =
  for line in text.splitLines:
    let l = line.strip
    if l.len > 0 and ("error" in l.toLowerAscii or "fatal" in l.toLowerAscii):
      return l
  ""

proc scaled(timeoutMs, factor: int): int =
  if timeoutMs < 0: -1 else: timeoutMs * factor

proc notRun*(spec: RecorderSpec; reason: string): RecordingOutcome =
  RecordingOutcome(recorder: spec.name, recorderBuild: spec.build,
    verdict: rvNotRun, failureClass: "unsupported", firstError: reason,
    recordRc: -1, replayRc: -1)

proc excluded*(spec: RecorderSpec): RecordingOutcome =
  RecordingOutcome(recorder: spec.name, recorderBuild: spec.build,
    verdict: rvExcluded, failureClass: "native-fail",
    firstError: "the test fails natively", recordRc: -1, replayRc: -1)

proc recordExecution*(exec: TestExecution; spec: RecorderSpec;
                      keep: RecordKeep; workDir: string;
                      slowdown = DefaultSlowdown[spec.name]): RecordingOutcome =
  ## Record ``exec`` under ``spec``, replay it to the end and judge it (spec
  ## §1 steps 2-5). ``workDir`` is this recording's own directory; a kept
  ## trace stays there.
  if exec.nativeTimedOut or exec.nativeExit != 0:
    return excluded(spec)
  if spec.name == rnLang:
    return notRun(spec, "no language recorder for this program")
  # A bare tool name (``ct-mcr``, ``rr``) is found on PATH, where a build
  # system's tool provisioning put the declared recorder (spec §3).
  let program =
    if spec.program.len > 0 and DirSep notin spec.program and
        '/' notin spec.program:
      findExe(spec.program)
    else:
      spec.program
  if program.len == 0 or not fileExists(program):
    return notRun(spec, "recorder '" & $spec.name & "' not found: " &
      spec.program)
  var spec = spec
  spec.program = program
  if spec.build.len == 0:
    spec.build = program
  createDir(workDir)
  let trace = workDir / (if spec.name == rnMcr: "trace.ct" else: "trace")
  removeTrace(trace)
  result = RecordingOutcome(recorder: spec.name, recorderBuild: spec.build,
    replayRc: -1)

  let rec = execCaptured(recordCommand(spec, trace, exec.argv), exec.cwd,
    exec.env, scaled(exec.timeoutMs, slowdown))
  result.recordRc = rec.exitCode
  result.recordMs = rec.durationMs
  result.recordPeakRss = rec.peakResidentMemoryBytes
  result.traceBytes = pathBytes(trace)
  var input = JudgeInput(recorder: spec.name, nativeExit: exec.nativeExit,
    recordTimedOut: rec.timedOut, recordedOutput: rec.output,
    recordError: firstLine(rec.output))
  case spec.name
  of rnMcr:
    let parsed = parseMcrRecordOutput(rec.output)
    input.recordOk = parsed.complete and fileExists(trace)
    input.recordedExit = parsed.exitCode
  of rnRr:
    input.recordOk = dirExists(trace)
    if input.recordOk:
      let ps = execCaptured([spec.program, "ps", trace], exec.cwd)
      input.recordedExit = parseRrPsOutput(ps.stdout)
      input.recordOk = input.recordedExit.isSome
  of rnLang: discard
  result.recordedExit = input.recordedExit

  if input.recordOk and not rec.timedOut:
    let rep = execCaptured(replayCommand(spec, trace), exec.cwd, exec.env,
      if exec.timeoutMs < 0: ReplayTimeoutMs
      else: scaled(exec.timeoutMs, slowdown * 2))
    result.replayRc = rep.exitCode
    result.replayMs = rep.durationMs
    result.replayPeakRss = rep.peakResidentMemoryBytes
    input.replayTimedOut = rep.timedOut
    input.replayError = firstLine(rep.output)
    case spec.name
    of rnMcr:
      input.replay = parseMcrReplayOutput(rep.output, rep.timedOut)
      if input.replay.capturedOutput.isSome:
        let replayed = input.replay.capturedOutput.get
        result.outputMatch = some(replayed.len > 0 and replayed in rec.stdout)
    of rnRr:
      input.replay = parseRrReplayOutput(rep.exitCode, rep.output,
        rep.timedOut)
      input.replay.exitCode = input.recordedExit
      result.outputMatch = some(rep.stdout == rec.stdout)
    of rnLang: discard
    result.replayExit = input.replay.exitCode
    result.replayStop = input.replay.stop

  let j = judge(input)
  result.verdict = j.verdict
  result.failureClass = j.failureClass
  result.firstError = j.firstError
  if keepTrace(keep, result.verdict) and pathBytes(trace) > 0:
    result.trace = trace
  else:
    removeTrace(trace)

# ---------------------------------------------------------------------------
# Reporting: the results member (spec §6) and the RunQuota row.
# ---------------------------------------------------------------------------

proc optJson[T](v: Option[T]): JsonNode =
  if v.isSome: %v.get else: newJNull()

proc strOrNull(s: string): JsonNode =
  if s.len == 0: newJNull() else: %s

proc toJson*(o: RecordingOutcome; relativeTo = ""): JsonNode =
  ## One entry of a result row's ``recordings`` member.
  let trace =
    if o.trace.len == 0: newJNull()
    elif relativeTo.len > 0: %relativePath(o.trace, relativeTo)
    else: %o.trace
  %*{"recorder": $o.recorder, "recorderBuild": strOrNull(o.recorderBuild),
     "verdict": $o.verdict, "failureClass": strOrNull(o.failureClass),
     "firstError": strOrNull(o.firstError), "traceBytes": o.traceBytes,
     "recordMs": o.recordMs, "replayMs": o.replayMs,
     "replayExit": optJson(o.replayExit), "replayStop": strOrNull(o.replayStop),
     "outputMatch": optJson(o.outputMatch), "trace": trace}

type
  RowContext* = object
    ## What the row needs beyond the outcome (Recorder-Compatibility-Sweep.md
    ## §3.2; spec §6).
    runId*: string
    repo*: string
    mainline*: string
    repoSha*: string
    testId*: string
    nativeWallMs*: int
    load1*: float
    loadEnd*: float

proc extCodetracerTestRow*(o: RecordingOutcome; exec: TestExecution;
                           ctx: RowContext): JsonNode =
  ## The ``ext_codetracer_test`` (version 1) row of one recorded execution.
  %*{"sweep_id": ctx.runId, "repo": ctx.repo, "mainline": ctx.mainline,
     "repo_sha": ctx.repoSha, "test_id": ctx.testId, "runner": "ct-test",
     "backend": $o.recorder, "recorder": $o.recorder,
     "recorder_build": o.recorderBuild,
     "native_rc": exec.nativeExit, "native_wall_ms": ctx.nativeWallMs,
     "record_rc": o.recordRc, "record_wall_ms": o.recordMs,
     "record_cpu_ms": newJNull(), "record_peak_rss": o.recordPeakRss,
     "replay_rc": o.replayRc, "replay_exit": optJson(o.replayExit),
     "replay_wall_ms": o.replayMs, "replay_cpu_ms": newJNull(),
     "replay_peak_rss": o.replayPeakRss,
     "replay_stop": strOrNull(o.replayStop),
     "replay_ok": (if o.verdict == rvPass: 1 else: 0),
     "output_match": (if o.outputMatch.isSome: %(if o.outputMatch.get: 1 else: 0)
                      else: newJNull()),
     "trace_bytes": o.traceBytes, "recording_path": strOrNull(o.trace),
     "verdict": $o.verdict, "failure_class": strOrNull(o.failureClass),
     "first_error": strOrNull(o.firstError), "contaminated": 0,
     "load1": ctx.load1, "load_end": ctx.loadEnd}
