## ``ct test run --request=<file>`` and ``ct test list --request=<file>``:
## the test programs a build system declared and built, run one test per
## process.
##
## Spec: codetracer-specs ``spec/Planned-Features/Nim-Parallel-Test-Framework.md``
## §2.4 ("Discovery", "Execution", "Judging a failure"); the request
## (``ct-test-request/1``) and the results (``ct-test-results/1``) are
## reprobuild-pm ``spec/Clispec-Library.md`` "Round 12", "The ``TestRunner``
## adapter for ``ct test``"; the ``test/2`` protocol is reprobuild-pm
## ``spec/Executable-Protocols/test-2.md``.
##
## Under reprobuild, reprobuild builds the programs and hands them here in a
## request; ``ct test`` asks it for nothing. Each program is declared with a
## kind:
##
## * ``test/2``: listed with ``--exec-protocol=test/2 --out=<f> --list`` and
##   each selected test run alone, ``--exec-protocol=test/2 --out=<f>
##   --run-exact=<name>``, judged by test-2.md's "What the caller concludes";
## * ``whole``: a binary with no test protocol (a classic ``std/unittest``
##   file) is one test, named after the program, judged by its exit status.
##
## Every process's standard output and standard error are captured
## separately and persisted in the request's evidence directory, beside the
## answer file the program wrote; the results document points at them.
## Paths in the request are relative to the working directory (the package
## root).

import std/[json, os, strutils, times]

import process_exec
import recording
import recording_runquota

const
  RequestSchema* = "ct-test-request/1"
  ResultsSchema* = "ct-test-results/1"
  DefaultTestTimeoutMs* = 10 * 60 * 1000

type
  ProgramKind* = enum
    pkTest2 = "test/2"
    pkWhole = "whole"

  RequestProgram* = object
    name*: string
    binary*: string
    kind*: ProgramKind
    backend*: string

  TestRequest* = object
    outRoot*: string
    results*: string
    evidence*: string
    programs*: seq[RequestProgram]
    selection*: seq[string]
    record*: JsonNode   ## the ``record`` member, nil when absent

  ListedTest* = object
    name*: string
    qualified*: string
    id*: string
    xfail*: string

  TestRow* = object
    program*: string
    name*: string
    qualified*: string
    id*: string
    status*: string       ## pass | fail | skip | xfail | error
    durationMs*: int      ## in-process, from the answer (-1 when none)
    processMs*: int
    message*: string
    stdout*: string       ## evidence paths, relative to the results document
    stderr*: string
    answer*: string
    argv*: seq[string]    ## the process this row ran, for recording
    exitCode*: int
    timedOut*: bool
    extra*: JsonNode      ## further members (``recordings``), nil when none

proc parseRequest*(node: JsonNode): TestRequest =
  if node.kind != JObject:
    raise newException(ValueError, "request: not a JSON object")
  let schema = node{"schema"}.getStr
  if schema != RequestSchema:
    raise newException(ValueError, "request: unknown schema '" & schema &
      "' (this ct test reads " & RequestSchema & ")")
  result.outRoot = node{"outRoot"}.getStr
  result.results = node{"results"}.getStr
  result.evidence = node{"evidence"}.getStr
  if result.results.len == 0 or result.evidence.len == 0:
    raise newException(ValueError,
      "request: 'results' and 'evidence' are required")
  for p in node{"programs"}.getElems:
    let kindText = p{"kind"}.getStr
    let kind =
      case kindText
      of "test/2": pkTest2
      of "whole": pkWhole
      else:
        raise newException(ValueError, "request: program '" &
          p{"name"}.getStr & "' has unknown kind '" & kindText &
          "' (expected test/2 or whole)")
    let prog = RequestProgram(name: p{"name"}.getStr,
      binary: p{"binary"}.getStr, kind: kind,
      backend: p{"backend"}.getStr("c"))
    if prog.name.len == 0 or prog.binary.len == 0:
      raise newException(ValueError,
        "request: every program needs a name and a binary")
    if prog.backend != "c":
      raise newException(ValueError, "request: program '" & prog.name &
        "' has backend '" & prog.backend & "'; this ct test runs c programs")
    result.programs.add prog
  if result.programs.len == 0:
    raise newException(ValueError, "request: no programs")
  for n in node{"selection"}{"names"}.getElems:
    result.selection.add n.getStr
  let rec = node{"record"}
  if not rec.isNil and rec.kind != JNull:
    discard parseRecordSet(rec)  # refuse a bad record member before any run
    result.record = rec

proc readRequest*(path: string): TestRequest =
  parseRequest(parseJson(readFile(path)))

# ---------------------------------------------------------------------------
# Selection. A name is ``<program>`` (all of it), ``<program>::<test>`` (one
# test by its short name, qualified name or id, as test/2 reads them) or
# ``<program>::<qualified prefix>::*`` (a group). An empty selection is every
# test.
# ---------------------------------------------------------------------------

proc programSelected*(req: TestRequest; program: string): bool =
  if req.selection.len == 0: return true
  for n in req.selection:
    if n == program or n.startsWith(program & "::"): return true
  false

proc testSelected*(req: TestRequest; program: string; t: ListedTest): bool =
  if req.selection.len == 0: return true
  for n in req.selection:
    if n == program: return true
    if not n.startsWith(program & "::"): continue
    let rest = n[program.len + 2 .. ^1]
    if rest.endsWith("::*"):
      let prefix = rest[0 .. ^4]
      if t.qualified.startsWith(prefix & "::"): return true
    elif rest == t.name or rest == t.qualified or rest == t.id:
      return true
  false

# ---------------------------------------------------------------------------
# test/2 documents.
# ---------------------------------------------------------------------------

proc parseListing*(text: string): seq[ListedTest] =
  let doc = parseJson(text)
  if doc{"schema"}.getStr != "test-list/2":
    raise newException(ValueError, "listing: schema is not test-list/2")
  for t in doc{"tests"}.getElems:
    result.add ListedTest(name: t{"name"}.getStr,
      qualified: t{"qualified"}.getStr, id: t{"id"}.getStr,
      xfail: t{"xfail"}.getStr)

proc selector*(listing: seq[ListedTest]; t: ListedTest): string =
  ## The name a runner passes: the qualified name, or the id when the listing
  ## has two tests with that qualified name (test-2.md "Naming a test").
  var same = 0
  for o in listing:
    if o.qualified == t.qualified: inc same
  if same > 1: t.id else: t.qualified

type Judged* = object
  status*: string
  durationMs*: int
  message*: string

proc judgeTest2*(exitCode: int; answer: string; t: ListedTest): Judged =
  ## test-2.md "What the caller concludes", for a run of one test.
  result.durationMs = -1
  if exitCode == 64 or exitCode == 70:
    return Judged(status: "error", durationMs: -1,
      message: "the program refused the run (exit " & $exitCode & ")")
  if exitCode != 0 and exitCode != 1:
    return Judged(status: "fail", durationMs: -1,
      message: "the process crashed (exit " & $exitCode & ")")
  var found = false
  if answer.len > 0:
    try:
      let doc = parseJson(answer)
      if doc{"schema"}.getStr == "test-result/2":
        for r in doc{"tests"}.getElems:
          if r{"qualified"}.getStr == t.qualified and r{"id"}.getStr == t.id:
            found = true
            result.status = r{"status"}.getStr
            result.durationMs = r{"durationMs"}.getInt(-1)
            result.message = r{"message"}.getStr
    except CatchableError:
      found = false
  if not found:
    return Judged(status: "fail", durationMs: -1,
      message: "no answer for this test (exit " & $exitCode & ")")
  let agrees =
    case result.status
    of "pass", "skip", "xfail": exitCode == 0
    of "fail": exitCode == 1
    else: false
  if not agrees:
    return Judged(status: "fail", durationMs: result.durationMs,
      message: "the answer (" & result.status & ") disagrees with exit " &
        $exitCode & "; a fault of the program" &
        (if result.message.len > 0: ": " & result.message else: ""))

# ---------------------------------------------------------------------------
# Running.
# ---------------------------------------------------------------------------

proc safeName(s: string): string =
  for c in s:
    result.add(if c.isAlphaNumeric or c in {'-', '_', '.'}: c else: '_')

proc relTo(path, base: string): string =
  relativePath(absolutePath(path), absolutePath(base))

proc runOne(argv: seq[string]; stem, resultsDir: string;
            row: var TestRow; timeoutMs: int) =
  createDir(stem.parentDir)
  let run = execCaptured(argv, timeoutMs = timeoutMs)
  writeFile(stem & ".stdout", run.stdout)
  writeFile(stem & ".stderr", run.stderr)
  row.argv = argv
  row.exitCode = run.exitCode
  row.timedOut = run.timedOut
  row.processMs = run.durationMs
  row.stdout = relTo(stem & ".stdout", resultsDir)
  row.stderr = relTo(stem & ".stderr", resultsDir)

proc runWhole*(req: TestRequest; p: RequestProgram;
               timeoutMs = DefaultTestTimeoutMs): TestRow =
  ## A program with no test protocol is one test, named after it, judged by
  ## its exit status.
  result = TestRow(program: p.name, name: p.name, qualified: p.name,
    id: "#1", durationMs: -1)
  let stem = req.evidence / p.name.safeName / p.name.safeName
  runOne(@[absolutePath(p.binary)], stem, req.results.parentDir, result,
    timeoutMs)
  if result.timedOut:
    result.status = "fail"
    result.message = "timed out after " & $timeoutMs & " ms"
  elif result.exitCode == 0:
    result.status = "pass"
  else:
    result.status = "fail"
    result.message = "exit " & $result.exitCode

proc listTest2*(req: TestRequest; p: RequestProgram;
                error: var string): seq[ListedTest] =
  let dir = req.evidence / p.name.safeName
  createDir(dir)
  let answer = dir / "list.json"
  if fileExists(answer): removeFile(answer)
  let run = execCaptured([absolutePath(p.binary), "--exec-protocol=test/2",
    "--out=" & absolutePath(answer), "--list"], timeoutMs = DefaultTestTimeoutMs)
  writeFile(dir / "list.stderr", run.stderr)
  if run.exitCode != 0 or not fileExists(answer):
    error = "listing '" & p.name & "' failed (exit " & $run.exitCode &
      "); its tests are refused rather than guessed"
    return @[]
  try:
    result = parseListing(readFile(answer))
  except CatchableError as err:
    error = "listing '" & p.name & "' is unreadable: " & err.msg

proc runTest2*(req: TestRequest; p: RequestProgram; listing: seq[ListedTest];
               t: ListedTest; timeoutMs = DefaultTestTimeoutMs): TestRow =
  result = TestRow(program: p.name, name: t.name, qualified: t.qualified,
    id: t.id, durationMs: -1)
  let stem = req.evidence / p.name.safeName / t.qualified.safeName
  let answer = stem & ".result.json"
  createDir(stem.parentDir)
  if fileExists(answer): removeFile(answer)
  runOne(@[absolutePath(p.binary), "--exec-protocol=test/2",
    "--out=" & absolutePath(answer), "--run-exact=" & selector(listing, t)],
    stem, req.results.parentDir, result, timeoutMs)
  let text = if fileExists(answer): readFile(answer) else: ""
  if text.len > 0:
    result.answer = relTo(answer, req.results.parentDir)
  if result.timedOut:
    result.status = "fail"
    result.message = "timed out after " & $timeoutMs & " ms"
    return
  let j = judgeTest2(result.exitCode, text, t)
  result.status = j.status
  result.durationMs = j.durationMs
  result.message = j.message

proc rowJson*(r: TestRow): JsonNode =
  result = %*{"program": r.program, "name": r.name, "qualified": r.qualified,
    "id": r.id, "status": r.status, "processMs": r.processMs,
    "stdout": r.stdout, "stderr": r.stderr}
  result["durationMs"] = (if r.durationMs >= 0: %r.durationMs else: newJNull())
  if r.message.len > 0: result["message"] = %r.message
  if r.answer.len > 0: result["answer"] = %r.answer
  if not r.extra.isNil:
    for k, v in r.extra: result[k] = v

proc rowPasses*(r: TestRow): bool = r.status in ["pass", "skip", "xfail"]

type
  RequestRun* = object
    rows*: seq[TestRow]
    errors*: seq[string]
    rowsSent*: int
    rowsError*: string
      ## Whether the rows reached RunQuota (``recording_runquota``); they are
      ## in ``recordings.ndjson`` either way.
    recordRows*: seq[JsonNode]
      ## One ``ext_codetracer_test`` row per recorded execution
      ## (CT-Test-Recorded-Runs.md §6), also written to
      ## ``<evidence>/recordings.ndjson``.

proc recordedArgv(argv: seq[string]; workDir: string): seq[string] =
  ## The test's own argument list, with a test/2 answer file of the
  ## recording's own, so a recorded run never overwrites the native run's
  ## evidence.
  for a in argv:
    if a.startsWith("--out="):
      result.add "--out=" & absolutePath(workDir / "answer.json")
    else:
      result.add a

proc recordRow*(req: TestRequest; recordSet: RecordSet; row: var TestRow;
                timeoutMs: int; rows: var seq[JsonNode]) =
  ## CT-Test-Recorded-Runs.md §1 steps 2-5 for one test that ran natively:
  ## one recording per recorder, each replayed to its end and judged; the
  ## outcomes go in the row's ``recordings`` member. Under a gate a non-pass
  ## outcome fails the test (§2).
  let base = req.evidence / row.program.safeName /
    (row.qualified.safeName & ".record")
  var outcomes: seq[RecordingOutcome]
  var entries = newJArray()
  for spec in recordSet.recorders:
    let workDir = base / $spec.name
    createDir(workDir)
    let exec = TestExecution(argv: recordedArgv(row.argv, workDir), cwd: "",
      timeoutMs: timeoutMs, nativeExit: row.exitCode,
      nativeTimedOut: row.timedOut)
    let o = recordExecution(exec, spec, recordSet.keep, workDir)
    outcomes.add o
    entries.add o.toJson(relativeTo = req.results.parentDir)
    rows.add extCodetracerTestRow(o, exec, RowContext(
      runId: req.results.parentDir.lastPathPart, repo: getCurrentDir().lastPathPart,
      testId: row.program & "::" & row.qualified,
      nativeWallMs: row.processMs))
  if row.extra.isNil: row.extra = newJObject()
  row.extra["recordings"] = entries
  if gateFails(recordSet.gate, outcomes) and rowPasses(row):
    row.status = "fail"
    row.message = "a recording did not pass and the record set is gated" &
      (if row.message.len > 0: "; " & row.message else: "")

proc runRequestTests*(req: TestRequest;
                      timeoutMs = DefaultTestTimeoutMs): RequestRun =
  ## Every selected test of every program, each in its own process; with a
  ## ``record`` member, each one recorded too (CT-Test-Recorded-Runs.md).
  createDir(req.evidence)
  let recordSet = parseRecordSet(req.record)
  for p in req.programs:
    if not req.programSelected(p.name): continue
    if not fileExists(p.binary):
      result.errors.add "program '" & p.name & "': no binary at " & p.binary
      continue
    case p.kind
    of pkWhole:
      result.rows.add runWhole(req, p, timeoutMs)
    of pkTest2:
      var error = ""
      let listing = listTest2(req, p, error)
      if error.len > 0:
        result.errors.add error
        continue
      for t in listing:
        if req.testSelected(p.name, t):
          result.rows.add runTest2(req, p, listing, t, timeoutMs)
  if recordSet.recorders.len > 0:
    for row in result.rows.mitems:
      recordRow(req, recordSet, row, timeoutMs, result.recordRows)
    var lines = ""
    for r in result.recordRows: lines.add $r & "\n"
    writeFile(req.evidence / "recordings.ndjson", lines)
    # CT_TEST_RUNQUOTA=off keeps them local (a test suite's stand-in
    # recorders must not reach the host's store).
    if getEnv("CT_TEST_RUNQUOTA", "on") != "off":
      var pairs: seq[tuple[test, ct: JsonNode]]
      for r in result.recordRows:
        let status = if r{"verdict"}.getStr == "pass": "pass" else: "fail"
        pairs.add (test: testExecutionRow(r, "ct-test", status), ct: r)
      let report = sendRecordingRows(pairs)
      result.rowsSent = report.sent
      result.rowsError = report.error

proc resultsJson*(run: RequestRun): JsonNode =
  var tests = newJArray()
  for r in run.rows: tests.add rowJson(r)
  result = %*{"schema": ResultsSchema, "tests": tests}
  if run.errors.len > 0:
    result["errors"] = %run.errors
  if run.recordRows.len > 0:
    result["runquota"] = %*{"rows": run.recordRows.len, "sent": run.rowsSent,
      "error": (if run.rowsError.len > 0: %run.rowsError else: newJNull())}

proc requestExitCode*(run: RequestRun): int =
  ## ``0`` every selected test passed, was skipped or failed as expected;
  ## ``1`` a test failed or a program could not be run; ``2`` no test ran.
  if run.errors.len > 0: return 1
  if run.rows.len == 0: return 2
  for r in run.rows:
    if not rowPasses(r): return 1
  0

proc writeResults*(req: TestRequest; run: RequestRun) =
  createDir(req.results.parentDir)
  writeFile(req.results, pretty(resultsJson(run)))

proc listRequestTests*(req: TestRequest; errors: var seq[string]): seq[string] =
  ## ``ct test list --request``: ``<program>`` for a whole program,
  ## ``<program>::<qualified name>`` for each listed test of a test/2 one.
  for p in req.programs:
    if not req.programSelected(p.name): continue
    case p.kind
    of pkWhole: result.add p.name
    of pkTest2:
      var error = ""
      let listing = listTest2(req, p, error)
      if error.len > 0:
        errors.add error
        continue
      for t in listing:
        if req.testSelected(p.name, t):
          result.add p.name & "::" & selector(listing, t)
