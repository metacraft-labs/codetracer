import std/[algorithm, options, os, osproc, sequtils, strutils, tables, times]
import ../../common/tool_lookup
import ../recorder_location
from ../../ct/trace/ctfs_sources import unusableContainer

import ../contracts
import ../discovery
import ../process_exec

proc quoteCommandArg*(value: string): string =
  quoteShell(value)

proc commandLine*(args: seq[string]): string =
  args.mapIt(quoteCommandArg(it)).join(" ")

proc toolAvailable*(name: string): bool =
  findTool(name).len > 0

proc nixAvailable*(): bool =
  findTool("nix").len > 0

proc argvWithNixFallback*(args, nixPackages: seq[string]): seq[string] =
  ## `args`, or `nix shell` with the packages around it when its tool is not
  ## installed. That environment has the packages in front of PATH, so the bare
  ## name in the command is found there.
  if args.len > 0 and toolAvailable(args[0]):
    return args
  if nixPackages.len > 0 and nixAvailable():
    var prefixed = @["nix", "shell"]
    for pkg in nixPackages:
      prefixed.add "nixpkgs#" & pkg
    prefixed.add @["-c", "/bin/sh", "-lc", commandLine(args)]
    return prefixed
  args

proc commandWithNixFallback*(args, nixPackages: seq[string]): string =
  ## The same as one line, for a reader.
  commandLine(argvWithNixFallback(args, nixPackages))

proc missingToolDiagnostic*(tool: string; nixPackages: seq[string];
    file = ""): TestDiagnostic =
  let suffix =
    if nixPackages.len > 0:
      " Install it or run through Nix packages: " &
        nixPackages.mapIt("nixpkgs#" & it).join(" ")
    else:
      " Install it or put it on PATH."
  diagnostic(dsError, tool & " is required but was not found on PATH." & suffix,
      file)

proc event*(
    kind: TestEventKind;
    providerId, runId, testId: string;
    status = none(TestResultStatus);
    message = "";
    output = "";
    durationMs = 0): TestEvent =
  TestEvent(
    schemaVersion: TestEventSchemaVersion,
    kind: kind,
    providerId: providerId,
    runId: runId,
    testId: testId,
    status: status,
    message: message,
    output: output,
    durationMs: durationMs,
    trace: none(TraceMetadata),
    diagnostic: none(TestDiagnostic))

proc statusForExitCode*(exitCode: int): TestResultStatus =
  ## The pass/fail rule for a unit whose only evidence is a process exit code:
  ## **exactly zero is a pass, and every other value is a failure.**
  ##
  ## One copy, shared by every caller, and written as ``== 0`` rather than as
  ## ``> 0``, because the NEGATIVE half of the range is reachable:
  ## ``process_exec.execCaptured`` reports a child killed by a SIGNAL as
  ## ``-1``, since runquota's ``waitForCompletion`` takes the ``WIFSIGNALED``
  ## branch — which records the signal — and leaves the ``exitCode: -1`` the
  ## completion was initialised with. A predicate spelled "greater than zero"
  ## therefore reports a segfaulting test binary, or a recorder killed
  ## mid-trace, as ``tsPassed``: a positive claim for a process that crashed,
  ## which test-certificates-spec ``Standard.md`` §3.1 (``passed`` is the only
  ## value supporting a positive claim) forbids outright.
  if exitCode == 0: tsPassed else: tsFailed

proc unitOutcomeEvents*(providerId, runId, testId: string;
    status: TestResultStatus; failureMessage: string; output = "";
    durationMs = 0; finishedKind = tekRunFinished;
    trace = none(TraceMetadata)): seq[TestEvent] =
  ## The terminal events for a provider that runs one whole unit as a single
  ## subprocess and reports one outcome for it.
  ##
  ## **``tekTestFinished`` is emitted on EVERY branch, and that is the point.**
  ## ``run_orchestration.summarize`` and
  ## ``certificate_issuance.recordUnitResult`` count ``tekTestFinished`` and
  ## nothing else — ``tekFailure``, ``tekRunFinished`` and
  ## ``tekRecordFinished`` are invisible to both. A failure branch that emitted
  ## only those therefore contributed *zero* to ``executed`` and zero to
  ## ``failed``, so a suite in which every unit failed reported ``executed 0,
  ## failed 0``, took the ``rvNothingExecuted`` verdict and exited
  ## ``ExitNothingExecuted`` (2) instead of ``ExitTestsFailed`` (1). That makes
  ## a genuinely failing suite indistinguishable from one that never ran, which
  ## is precisely the distinction exit code 2 was introduced to draw — and
  ## which ``Standard.md`` §8 ("producers MUST NOT claim targets that did not
  ## run") relies on being drawn honestly in both directions. ``ruby_common``'s
  ## exit-code fallback and ``js_common``'s run path already emit it; the
  ## callers of this proc did not.
  ##
  ## **Granularity: one event per UNIT, not per test.** These providers run a
  ## whole file (or project) as one subprocess and never see individual test
  ## results, so the single ``tekTestFinished`` here stands for the unit. A
  ## reader expecting one event per test case will not find one, and must not
  ## read the count as a test count. That is the same honest coarse granularity
  ## ``ruby_common``'s minitest branch reports at; making it finer needs
  ## per-test parsing in each runner, which is tracked separately.
  ##
  ## The ``tekFailure`` carries the reason and the captured output where a
  ## human looks for them; the ``tekTestFinished`` beside it is what the
  ## counters read. Both are needed — neither substitutes for the other. It is
  ## emitted for ``tsFailed`` and ``tsErrored`` and for nothing else: a
  ## ``tsSkipped`` unit did not fail, and a passing one has no reason to give.
  ##
  ## ``finishedKind`` is ``tekRunFinished`` for a run and ``tekRecordFinished``
  ## for a recording, and ``trace`` rides on that closing event **only** — the
  ## recording paths attach the trace they produced there and leave the
  ## ``tekTestFinished`` without one, which is exactly where each of the
  ## hand-written copies of this tail put it.
  result = @[]
  if status in {tsFailed, tsErrored}:
    result.add event(tekFailure, providerId, runId, testId, some(status),
        failureMessage, output, durationMs = durationMs)
  result.add event(tekTestFinished, providerId, runId, testId, some(status),
      $status, durationMs = durationMs)
  result.add TestEvent(schemaVersion: TestEventSchemaVersion,
      kind: finishedKind, providerId: providerId, runId: runId,
      testId: testId, status: some(status), message: $status, output: "",
      durationMs: durationMs, trace: trace, diagnostic: none(TestDiagnostic))

proc unitOutcomeEvents*(providerId, runId, testId: string; exitCode: int;
    failureMessage: string; output = ""; durationMs = 0): seq[TestEvent] =
  ## The exit-code spelling of the emitter above, for the run paths that have
  ## nothing but an exit code to go on.
  ##
  ## The predicate itself lives in ``statusForExitCode`` so that "which exit
  ## codes are a pass" is decided in one place for every provider in this
  ## family, including the recording paths that cannot use this overload
  ## because they have a third outcome (``tsErrored``: the command succeeded
  ## and produced no artifact).
  unitOutcomeEvents(providerId, runId, testId, statusForExitCode(exitCode),
      failureMessage, output, durationMs)

proc runCommand*(providerId: string; scope: TestScope; args,
    nixPackages: seq[string]): ProviderResult[seq[TestEvent]] {.gcsafe.} =
  {.cast(gcsafe).}:
    if args.len == 0:
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError, "empty test command", scope.file)],
        value: @[])
    if not toolAvailable(args[0]) and not nixAvailable():
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[missingToolDiagnostic(args[0], nixPackages, scope.file)],
        value: @[])

    let
      command = commandWithNixFallback(args, nixPackages)
      runId = providerId & ":" & $scope.kind & ":" & scope.selector
      testId = if scope.testId.len > 0: scope.testId else: scope.selector
    var events = @[
      event(tekRunStarted, providerId, runId, testId, message = command),
      event(tekTestStarted, providerId, runId, testId, message = scope.selector)
    ]
    let started = epochTime()
    let outcome = execCaptured(argvWithNixFallback(args, nixPackages),
        cwd = scope.projectRoot)
    let duration = int((epochTime() - started) * 1000)
    if outcome.output.len > 0:
      events.add event(tekOutput, providerId, runId, testId,
          output = outcome.output, durationMs = duration)
    # These adapters launch one framework command per requested scope and read
    # only its exit code here, so each call contributes one unit-level
    # `tekTestFinished` on either branch. `rust_libtest.runRust` is the one
    # caller that then checks that pass against the framework's own summary.
    events.add unitOutcomeEvents(providerId, runId, testId, outcome.exitCode,
        "test command exited with " & $outcome.exitCode, outcome.output,
        duration)
    if outcome.exitCode == 0:
      ProviderResult[seq[TestEvent]](diagnostics: @[], value: events)
    else:
      ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError,
            "test execution failed with exit code " & $outcome.exitCode,
            scope.file)],
        value: events)

proc nativeRecorderPrefix*(): seq[string] =
  let configured = getEnv("CODETRACER_CT_MCR_CMD", "")
  if configured.len > 0:
    let named = configuredTool("CODETRACER_CT_MCR_CMD", configured)
    return if named.len > 0: @[named] else: @[]
  let onPath = findTool("ct-mcr")
  if onPath.len > 0:
    return @[onPath]
  for found in [recorderBesideCt("ct-mcr"),
                developmentRecorder("codetracer-native-recorder/ct_cli/ct_cli-debug",
                                    "codetracer-native-recorder/ct_cli/ct_cli")]:
    if found.len > 0:
      return @[found]
  @[]

proc nativeRecorderEnvironmentPrefix*(): seq[string] =
  if getEnv("CT_LICENSE_DEV_NO_FFI", "").len > 0:
    @[]
  else:
    @["env", "CT_LICENSE_DEV_NO_FFI=1"]

proc ctFilesUnder(root: string): seq[string] =
  if not dirExists(root):
    return @[]
  for path in walkDirRec(root):
    if fileExists(path) and splitFile(path).ext == ".ct":
      result.add path
  result.sort(system.cmp[string])

proc recordCommand*(providerId: string; scope: TestScope; args,
    nixPackages: seq[string]; entryPoint: string): ProviderResult[
    seq[TestEvent]] {.gcsafe.} =
  {.cast(gcsafe).}:
    let recorder = nativeRecorderPrefix()
    if recorder.len == 0:
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError,
            "ct-mcr native recorder is required for file-level native " &
            "test recording. Set CODETRACER_CT_MCR_CMD or put ct-mcr on " &
            "PATH",
            scope.file)],
        value: @[])
    if args.len == 0:
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError, "empty test command", scope.file)],
        value: @[])

    if not toolAvailable(args[0]) and not (nixPackages.len > 0 and nixAvailable()):
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[missingToolDiagnostic(args[0], nixPackages, scope.file)],
        value: @[])

    let
      outputRoot = getTempDir() / ("ct-m11-record-" & $getCurrentProcessId() &
          "-" & $epochTime().int & "-" & $cpuTime())
      tracePath = outputRoot / "file.ct"
      # The recorder starts it, and would search for a bare name itself: the
      # first word, the test's tool or `nix`, is an absolute path.
      started = argvWithNixFallback(args, nixPackages)
      traceTargetArgs =
        @[if started[0].isBareName: resolvedTool(started[0]) else: started[0]] &
        started[1 .. ^1]
      # ``--interpose`` is the recorder's spelling; ct's own public flag is
      # ``--use-interpose`` and the two must not be confused. ``recorder`` here
      # is ct_cli/ct-mcr, whose parser retired ``--use-interpose`` and rejects
      # unknown options outright
      # (``codetracer-native-recorder/ct_cli/src/ct_cli/arg_parser.nim:695``).
      recordArgs = nativeRecorderEnvironmentPrefix() & recorder & @["record",
          "--interpose", "--source", scope.file, "--output", tracePath,
          "--"] & traceTargetArgs
      command = commandLine(recordArgs)
      runId = providerId & ":record:" & $scope.kind & ":" & scope.selector
      testId = if scope.testId.len > 0: scope.testId else: scope.selector
    createDir(outputRoot)

    var events = @[
      event(tekRecordStarted, providerId, runId, testId, message = command),
      event(tekTestStarted, providerId, runId, testId, message = scope.selector)
    ]
    let outcome = execCaptured(recordArgs, cwd = scope.projectRoot)
    if outcome.output.len > 0:
      events.add event(tekOutput, providerId, runId, testId,
          output = outcome.output)
    # All three outcomes below close through the one shared emitter, so this
    # RECORDING path cannot lose the `tekTestFinished` the counters read the
    # way its run-path twin above did. One event per unit: `ct-mcr` is launched
    # once per file here and only its exit code and its artifact are read.
    # ct-mcr exits with the program's status: with a recording there, a status
    # that is not 0 is the program's, not a recorder that failed.
    let traces =
      if fileExists(tracePath): @[tracePath] else: ctFilesUnder(outputRoot)
    if outcome.exitCode != 0 and
        (traces.len == 0 or unusableContainer(traces[0], withSteps = false).len > 0):
      let signalled = outcome.endedBySignal
      events.add unitOutcomeEvents(providerId, runId, testId,
          if signalled: tsErrored else: statusForExitCode(outcome.exitCode),
          if signalled: "the recorder was ended by a signal"
          else: "ct-mcr exited with " & $outcome.exitCode, outcome.output,
          finishedKind = tekRecordFinished)
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError,
            if signalled: "native recording failed: the recorder was ended by a signal"
            else: "native recording failed with exit code " & $outcome.exitCode,
            scope.file)],
        value: events)

    if traces.len == 0 or getFileSize(traces[0]) <= 0:
      # `tsErrored`, not `tsFailed`: the recorder reported success and left
      # nothing to replay, which is a broken harness rather than a failing
      # test. `summarize` folds both into `failed` and neither may be attested,
      # so the distinction is for the reader — but the unit must still be
      # COUNTED as having run, which is what the `tekTestFinished` inside the
      # emitter does.
      events.add unitOutcomeEvents(providerId, runId, testId, tsErrored,
          "ct-mcr did not produce a non-empty .ct artifact", outcome.output,
          finishedKind = tekRecordFinished)
      return ProviderResult[seq[TestEvent]](
        diagnostics: @[diagnostic(dsError,
            "native recording did not produce a non-empty .ct artifact",
            scope.file)],
        value: events)

    var metadata = initTable[string, string]()
    metadata["frameworkSelector"] = scope.selector
    metadata["catalogTestId"] = testId
    metadata["recordCommand"] = command
    metadata["artifactSize"] = $getFileSize(traces[0])
    let trace = TraceMetadata(
      traceId: splitFile(traces[0]).name,
      recordingId: splitFile(traces[0]).name,
      path: parentDir(traces[0]),
      backend: "native",
      entryPoint: entryPoint,
      metadata: metadata)
    events.add TestEvent(schemaVersion: TestEventSchemaVersion,
        kind: tekRecordingCreated, providerId: providerId, runId: runId,
        testId: testId, status: none(TestResultStatus), message: "recorded",
        output: "", durationMs: 0, trace: some(trace),
        diagnostic: none(TestDiagnostic))
    # A signal ended ct-mcr, not the program: ct-mcr gives a status for that.
    let status = if outcome.endedBySignal: tsErrored
                 else: statusForExitCode(outcome.exitCode)
    let reason = if outcome.endedBySignal: "the recorder was ended by a signal"
                 else: "the recorded program exited with " & $outcome.exitCode
    events.add unitOutcomeEvents(providerId, runId, testId, status, reason,
        outcome.output, finishedKind = tekRecordFinished, trace = some(trace))
    var diagnostics: seq[TestDiagnostic]
    if status != tsPassed:
      diagnostics.add diagnostic(dsError, reason &
          "; its recording is kept and reported", scope.file)
    ProviderResult[seq[TestEvent]](diagnostics: diagnostics, value: events)

proc parseProviderEventLine*(providerId: string; raw: string): ProviderResult[
    TestEvent] =
  try:
    ProviderResult[TestEvent](diagnostics: @[], value: eventFromJsonLine(raw))
  except CatchableError as err:
    ProviderResult[TestEvent](
      diagnostics: @[diagnostic(dsError,
          providerId & " could not parse normalized event line: " & err.msg)],
      value: TestEvent(schemaVersion: TestEventSchemaVersion,
          providerId: providerId))

proc mapTraceByCatalogId*(catalog: TestCatalog; traces: seq[
    TraceMetadata]): ProviderResult[Table[string, TraceMetadata]] =
  var mapped = initTable[string, TraceMetadata]()
  for trace in traces:
    let catalogId = trace.metadata.getOrDefault("catalogTestId", "")
    if catalogId.len > 0:
      mapped[catalogId] = trace
      continue
    let selector = trace.metadata.getOrDefault("frameworkSelector", "")
    if selector.len == 0:
      continue
    for item in catalog.items:
      if item.selector == selector:
        mapped[item.id] = trace
  ProviderResult[Table[string, TraceMetadata]](diagnostics: @[], value: mapped)
